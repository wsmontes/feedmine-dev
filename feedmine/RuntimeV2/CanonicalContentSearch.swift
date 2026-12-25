import Foundation
import FeedDomain
import FeedStorage

/// The canonical content index as the app's local content search reads it (plan §14 PR-14, clause two:
/// *Search de conteúdo usa FTS canônica*).
///
/// This is the read half of the index Admission writes: `origin_search` over `runtime-v2.sqlite`,
/// queried through `CanonicalSearchRepository` and mapped onto the value the search list already
/// renders. It is installed once the runtime's database is open.
///
/// What the canonical schema does not carry, and where the value comes from instead:
///
/// * **language and region**: `origin_revision` has no language, and a canonical record cannot be
///   given one by guessing. The legacy reader takes both from the *source* (`FeedItem.language` is the
///   OPML/feed code), so this mapping reads the same source through the registry — the same catalogue
///   entry the launch acquired from — rather than inventing a per-item answer. A record whose source
///   the registry does not know is mapped with no language, which is what the legacy reader would do
///   for the same unknown source.
/// * **the item id**: the bridge's durable legacy id (`legacy_item_map`, ADR-003 D18) when one exists,
///   so read state, bookmarks and the online sweep's source priority address the subject the legacy
///   database knows. Content only V2 has ever seen has no such id and gets a canonical one that cannot
///   collide with a legacy item id.
/// * **read/bookmark overlays**: not part of this read. The runtime's own projection
///   (`user_state_projection`, PR-04) is the authority for a runtime card's overlay, and mapping it
///   onto a search row is the card-identity slice's work, not an index switch's. A canonical hit is
///   therefore returned un-stamped, and the gap is named in the report.
@MainActor
final class CanonicalContentSearch {
    private let database: RuntimeDatabase
    private let registry: SourceRegistry
    private let repository = CanonicalSearchRepository()
    private let userState: UserStateProjectionStore

    init(database: RuntimeDatabase, registry: SourceRegistry) {
        self.database = database
        self.registry = registry
        self.userState = UserStateProjectionStore(database: database)
    }

    /// The rows the canonical index matched, in the order it returns them (newest first).
    ///
    /// The index is the authority for *what matches*: the FTS query and the projection it searches are
    /// the definition of the content scope, and there is no second substring pass to disagree with it.
    /// The legacy path carries such a pass because its FTS table physically holds several scopes and
    /// the query's column filter and the in-Swift check have to be kept in step; `origin_search` has
    /// one column and one scope, so a re-check could only remove rows the index deliberately matched.
    func items(matching match: String, limit: Int) async -> [FeedItem] {
        await reader().items(matching: match, limit: limit)
    }

    /// What a read needs, taken at once: from there on it never waits for a turn on the main actor, where the screen
    /// is being drawn while the reader types.
    func reader() -> Reader {
        Reader(database: database, repository: repository, userState: userState,
               catalogue: registry.lookupSnapshot().sourcesByNormalizedURL)
    }

    struct Reader: Sendable {
        fileprivate let database: RuntimeDatabase
        fileprivate let repository: CanonicalSearchRepository
        fileprivate let userState: UserStateProjectionStore
        fileprivate let catalogue: [String: FeedSource]

        @concurrent nonisolated func items(matching match: String, limit: Int) async -> [FeedItem] {
            await items { try await repository.search(match, limit: limit, in: database) }
        }

        @concurrent fileprivate nonisolated func items(_ read: @Sendable () async throws -> [CanonicalSearchHit]) async -> [FeedItem] {
            let hits: [CanonicalSearchHit]
            do {
                hits = try await read()
            } catch {
                Log.db.error("canonical content search failed: \(error.localizedDescription)")
                return []
            }
            let known = await CanonicalContentSearch.items(for: hits, in: catalogue)
            let baseItems = known.map(\.item), subjectIDs = known.map(\.subjectID)
            async let bookmarkTask = userState.projections(kind: .bookmark, subjectIDs: subjectIDs)
            async let readTask = userState.projections(kind: .read, subjectIDs: subjectIDs)
            let bookmarks = (try? await bookmarkTask) ?? [:]
            let reads = (try? await readTask) ?? [:]

            return zip(baseItems, subjectIDs).map { item, subjectID in
                var overlaid = item
                overlaid.isBookmarked = bookmarks[subjectID]?.wanted == true
                overlaid.isRead = reads[subjectID]?.wanted == true
                return overlaid
            }
        }
    }

    /// What was published since then, newest first.
    func latest(since start: Date, limit: Int) async -> [FeedItem] {
        await reader().items { [repository, database] in
            try await repository.latest(since: start, until: Date(), limit: limit, in: database)
        }
    }

    /// The stories these ids stand for: the ids this search gives, or the durable ones.
    func items(ids: [String]) async -> [FeedItem] {
        let prefix = Self.canonicalItemIDPrefix
        return await reader().items { [repository, database] in
            try await repository.stories(
                records: ids.filter { $0.hasPrefix(prefix) }.compactMap { Int64($0.dropFirst(prefix.count)) },
                legacyItemIDs: ids.filter { !$0.hasPrefix(prefix) }, in: database
            )
        }
    }

    /// The durable subject used by runtime user actions.
    ///
    /// A V2-only hit has no `legacy_item_map` row until an action needs one. The action bridge derives
    /// that subject from source + link/title/date, so Search must use the same derivation instead of its
    /// display-only `origin:<record>` id. Once an alias exists, `item.id` is already that same subject.
    private nonisolated static func userStateSubjectID(for item: FeedItem) -> String {
        if !item.id.hasPrefix(canonicalItemIDPrefix) { return item.id }
        return FeedItem.generateID(
            sourceURL: item.sourceURL,
            guid: nil,
            link: item.url.isEmpty ? nil : item.url,
            title: item.title,
            publishedAt: item.publishedAt
        )
    }

    /// Every core cleans its share: a reader waits for this at each letter typed.
    @concurrent
    fileprivate nonisolated static func items(
        for hits: [CanonicalSearchHit], in catalogue: [String: FeedSource]
    ) async -> [(item: FeedItem, subjectID: String)] {
        let share = 24
        return await withTaskGroup(of: (Int, [(item: FeedItem, subjectID: String)]).self) { group in
            for start in stride(from: 0, to: hits.count, by: share) {
                group.addTask {
                    (start, hits[start..<min(start + share, hits.count)].map {
                        let item = item(for: $0, in: catalogue)
                        return (item, userStateSubjectID(for: item))
                    })
                }
            }
            var shares: [Int: [(item: FeedItem, subjectID: String)]] = [:]
            for await (start, items) in group { shares[start] = items }
            return shares.sorted { $0.key < $1.key }.flatMap(\.value)
        }
    }

    /// The reader opened a story found here: the feed knows it as read too.
    func opened(_ story: FeedItem) {
        let userState = userState
        Task.detached {
            do {
                try userState.apply(
                    kind: .read, subjectID: story.id, wanted: true, operationID: UUID().uuidString, at: Date()
                )
            } catch {
                Log.db.error("opened from the search, not marked in the feed: \(error.localizedDescription)")
            }
        }
    }

    /// The same story under its durable id.
    static func durable(_ item: FeedItem) -> FeedItem {
        guard item.id.hasPrefix(canonicalItemIDPrefix) else { return item }
        return FeedItem(
            id: userStateSubjectID(for: item), sourceTitle: item.sourceTitle, sourceURL: item.sourceURL,
            category: item.category, title: item.title, excerpt: item.excerpt, url: item.url, imageURL: item.imageURL,
            publishedAt: item.publishedAt, audioURL: item.audioURL, region: item.region, language: item.language
        )
    }

    /// One canonical hit in the shape the search list renders.
    private nonisolated static func item(
        for hit: CanonicalSearchHit, in catalogue: [String: FeedSource]
    ) -> FeedItem {
        let source = catalogueSource(for: hit, in: catalogue)
        return FeedItem(
            id: hit.legacyItemID ?? canonicalItemIDPrefix + String(hit.originRecordID.rawValue),
            sourceTitle: source?.title ?? hit.sourceTitle ?? "",
            sourceURL: source?.url ?? hit.legacySourceURL ?? hit.sourceKey ?? "",
            category: source?.category ?? "",
            title: FeedTextSanitizer.displayExcerpt(hit.headline ?? hit.summary ?? ""),
            excerpt: FeedTextSanitizer.displayExcerpt(hit.summary ?? hit.bodyExcerpt ?? ""),
            url: hit.primaryLink ?? "",
            imageURL: hit.imageURL,
            publishedAt: hit.authoredAt ?? hit.observedAt,
            audioURL: hit.audioURL,
            region: source?.region ?? "global",
            language: source?.language
        )
    }

    /// The catalogue source a hit belongs to, resolved through the registry the launch acquires from.
    ///
    /// Two candidate identities, in the order that survives the composition that actually ships:
    ///
    /// 1. the source's durable key — `FeedSource.id`, the normalized fetch URL the catalogue keys on,
    ///    which is what `V2Acquisition` records as `source.editorial_key` and what the runtime's own
    ///    `source` row holds;
    /// 2. `legacy_source_map.legacy_url`, the bridge row ADR-003 D18 defines, which the acquiring
    ///    composition now writes on the production path (it records the catalogue's own compact id).
    ///
    /// The registry is the validator, not the guess: a key the registry does not know as a source URL
    /// is skipped, so a composition that keyed its sources by something else cannot turn that value into
    /// a source address. The bridge row stays second on its merits, not because it is absent: candidate
    /// 1 is the identity the runtime allocated and keyed its source by, while the bridge's `legacy_url`
    /// is the address the *catalogue* knew the source by and is stored as evidence (ADR-003 D18).
    private nonisolated static func catalogueSource(
        for hit: CanonicalSearchHit, in catalogue: [String: FeedSource]
    ) -> FeedSource? {
        for candidate in [hit.sourceKey, hit.legacySourceURL] {
            if let candidate, let source = catalogue[OPMLParser.normalizeURL(candidate)] {
                return source
            }
        }
        return nil
    }

    /// The namespace of an id no legacy row owns. A legacy item id is a hex digest
    /// (`FeedItem.generateID`), so this prefix cannot name one.
    nonisolated static let canonicalItemIDPrefix = "origin:"
}
