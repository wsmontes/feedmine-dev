import Foundation
import GRDB

struct SearchTerm: Identifiable, Equatable, Hashable, Sendable {
    let text: String
    let isExcluded: Bool

    init?(input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Only a LEADING hyphen means exclusion. Internal hyphens in terms such
        // as "post-punk", "e-mail", and "Jean-Michel" remain ordinary text.
        if trimmed.hasPrefix("-") {
            let excludedText = String(trimmed.dropFirst())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !excludedText.isEmpty else { return nil }
            self.text = excludedText
            self.isExcluded = true
        } else {
            self.text = trimmed
            self.isExcluded = false
        }
    }

    init?(text: String, isExcluded: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.text = trimmed
        self.isExcluded = isExcluded
    }

    var id: String {
        "\(isExcluded ? "-" : "+")\(SearchExpression.normalized(text))"
    }

    var displayText: String {
        let word = text.contains(where: \.isWhitespace) ? "\"\(text)\"" : text
        return isExcluded ? "-\(word)" : word
    }
}

struct SearchExpression: Equatable, Hashable, Sendable {
    let requiredTerms: [String]
    let excludedTerms: [String]
    /// The terms as texts are compared, worked out once and not again for each of hundreds of texts.
    private let requiredKeys: [String]
    private let excludedKeys: [String]

    static let empty = SearchExpression(requiredTerms: [], excludedTerms: [])

    init(terms: [SearchTerm]) {
        self.init(
            requiredTerms: terms.filter { !$0.isExcluded }.map(\.text),
            excludedTerms: terms.filter(\.isExcluded).map(\.text)
        )
    }

    init(requiredTerms: [String], excludedTerms: [String]) {
        self.requiredTerms = Self.uniqueTerms(requiredTerms)
        self.excludedTerms = Self.uniqueTerms(excludedTerms)
        requiredKeys = self.requiredTerms.map(Self.normalized)
        excludedKeys = self.excludedTerms.map(Self.normalized)
    }

    /// Compatibility parser for existing one-line searches and previously
    /// saved Smart Feeds. Each whitespace-delimited word keeps the old AND
    /// semantics; only a hyphen at the beginning of a word makes it negative.
    init(legacyQuery: String) {
        self.init(terms: Self.words(of: legacyQuery))
    }

    /// Each word is a term of its own, and the words between quotes are one: `"Clint Eastwood" -Trump`.
    static func words(of query: String) -> [SearchTerm] {
        let straight = query.replacing(/[“”„«»]/, with: "\"")
        return straight.matches(of: /-?"[^"]*"?|\S+/).compactMap { match in
            SearchTerm(input: String(match.output).replacing("\"", with: ""))
        }
    }

    /// The words run together: "nerd cast" also names NerdCast.
    var joinedName: String? {
        requiredTerms.count > 1 ? requiredTerms.joined() : nil
    }

    nonisolated func isJoined(in name: String) -> Bool {
        requiredTerms.count > 1 && !excludesWords(in: name) && Self.normalized(name).contains(Self.normalized(requiredTerms.joined()))
    }

    /// Whether a source is about the term, and not only a mention of it: it is called that, or carries it in its name
    /// and has it as a subject. Without known subjects (`nil`) the name is enough.
    nonisolated func isSubject(ofSourceNamed name: String, tags: [String]?) -> Bool {
        if isJoined(in: name) || Self.normalized(name) == Self.normalized(requiredTerms.joined(separator: " ")) {
            return true
        }
        guard matchesWords(name) else { return false }
        guard let tags else { return true }
        let subjects = Set(tags.map(Self.normalized))
        return subjects.contains(Self.normalized(requiredTerms.joined(separator: " ")))
            || requiredTerms.allSatisfy { subjects.contains(Self.normalized($0)) }
    }

    var terms: [SearchTerm] {
        requiredTerms.compactMap { SearchTerm(text: $0, isExcluded: false) }
            + excludedTerms.compactMap { SearchTerm(text: $0, isExcluded: true) }
    }

    var isEmpty: Bool {
        requiredTerms.isEmpty && excludedTerms.isEmpty
    }

    /// A negative-only query would mean "download everything except…", which
    /// is not a bounded search. At least one positive tag starts the search.
    var canSearch: Bool {
        !requiredTerms.isEmpty
    }

    var displayQuery: String {
        terms.map(\.displayText).joined(separator: " ")
    }

    nonisolated func matches(_ text: String) -> Bool {
        let searchable = Self.normalized(text)
        return requiredKeys.allSatisfy { searchable.contains($0) } && !excludesWords(in: searchable)
    }

    /// Whole words, as the search index has them: "nerd cast" is not in "micknerd podcast".
    nonisolated func matchesWords(_ text: String) -> Bool {
        let normalized = Self.normalized(text)
        guard requiredKeys.allSatisfy({ normalized.contains($0) }), !excludesWords(in: normalized) else { return false }
        let spaced = { (text: String) in
            " " + Self.normalized(text).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        }
        let words = spaced(text)
        // Other scripts do not space their words, or attach particles to them, and an emoji is no word: there the
        // term is enough.
        return requiredTerms.allSatisfy {
            !$0.contains(/[\p{L}\p{N}]/) || $0.contains(/[\p{L}--\p{Latin}--\p{Greek}--\p{Cyrillic}]/)
                || words.contains(spaced($0))
        }
    }

    nonisolated func excludesWords(in text: String) -> Bool {
        guard !excludedKeys.isEmpty else { return false }
        let normalized = Self.normalized(text)
        return excludedKeys.contains { key in
            guard normalized.contains(key) else { return false }
            if !key.contains(/[\p{L}\p{N}]/) || key.contains(/[\p{L}--\p{Latin}--\p{Greek}--\p{Cyrillic}]/) { return true }
            func spaced(_ value: String) -> String {
                " " + value.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
            }
            return spaced(normalized).contains(spaced(key))
        }
    }

    nonisolated static func normalized(_ text: String) -> String {
        text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
    }

    private static func uniqueTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return terms.compactMap { raw in
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return nil }
            return seen.insert(normalized(term)).inserted ? term : nil
        }
    }
}

/// Where the posts of a source the search lists stand.
enum SearchSourcePosts: Equatable, Sendable {
    case loading
    case ready(Int)
    case unavailable
}

struct SourceSearchResult: Equatable, Identifiable, Sendable {
    let id: Int64
    let title: String
    let feedURL: String
    let siteURL: String?
    let displayHost: String?
    let mediaKind: MediaKind
    let language: String?
    let sourceDescription: String?
    let tags: [String]
    let nature: String?
    let activity: String?
    let qualityScore: Int?
    let defaultEnabled: Bool
    var topic: String?

    var sourceReference: SourceReference {
        SourceReference(
            title: title,
            feedURL: feedURL,
            siteURL: siteURL,
            displayHost: displayHost,
            mediaKind: mediaKind,
            language: language,
            sourceDescription: sourceDescription,
            tags: tags,
            nature: nature,
            activity: activity,
            qualityScore: qualityScore,
            defaultEnabled: defaultEnabled,
            topic: topic
        )
    }
}

struct UnifiedSearchResults: Equatable, Sendable {
    var sources: [SourceSearchResult]
    var savedItems: [FeedItem]
    var localItems: [FeedItem]

    static let empty = UnifiedSearchResults(sources: [], savedItems: [], localItems: [])
    var isEmpty: Bool { sources.isEmpty && savedItems.isEmpty && localItems.isEmpty }
}

@MainActor
final class SearchEngine {
    let db: DatabaseQueue
    private let userDB: DatabaseQueue?
    private var catalogDB: DatabaseQueue?

    /// The feed's own content index. `nil` when its database could not open.
    var canonicalContentSearch: CanonicalContentSearch?

    /// The result bound of the canonical read, matching the legacy read's own bound so switching
    /// source cannot silently change how many local results a search can show.
    nonisolated static let localContentLimit = 180
    /// How many of them the search list shows.
    nonisolated static let localContentResultCount = 100

    init(db: DatabaseQueue, userDB: DatabaseQueue? = nil, catalogURL: URL? = nil) {
        self.db = db
        self.userDB = userDB
        if let catalogURL {
            var configuration = Configuration()
            configuration.readonly = true
            self.catalogDB = try? DatabaseQueue(path: catalogURL.path, configuration: configuration)
        } else {
            self.catalogDB = nil
        }
    }

    /// Switch source search to a newly activated local catalog. Existing
    /// searches retain their queue until they finish; subsequent searches use
    /// the new snapshot.
    func replaceCatalog(at catalogURL: URL?) {
        guard let catalogURL else {
            catalogDB = nil
            return
        }
        var configuration = Configuration()
        configuration.readonly = true
        catalogDB = try? DatabaseQueue(path: catalogURL.path, configuration: configuration)
    }

    /// Search is intentionally tiered by user value:
    /// 1. content-analyzed sources and their tags;
    /// 2. items explicitly saved by the user;
    /// 3. everything else stored on the device: what the feed downloaded and what the reader's own searches,
    ///    sources and collections did.
    func unifiedSearch(
        _ query: String,
        includeSources: Bool = true,
        includeContents: Bool = true
    ) async -> UnifiedSearchResults {
        await unifiedSearch(
            SearchExpression(legacyQuery: query),
            includeSources: includeSources,
            includeContents: includeContents
        )
    }

    /// - Parameter isTyping: the last word may be unfinished, so what starts with it counts too.
    func unifiedSearch(
        _ expression: SearchExpression,
        includeSources: Bool = true,
        includeContents: Bool = true,
        isTyping: Bool = false
    ) async -> UnifiedSearchResults {
        let reading = reading(
            expression, includeSources: includeSources, includeContents: includeContents, isTyping: isTyping
        )
        return await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
    }

    /// The same search, already under way when this returns.
    func reading(
        _ expression: SearchExpression, includeSources: Bool, includeContents: Bool, isTyping: Bool
    ) -> Task<UnifiedSearchResults, Never> {
        let (db, userDB, catalogDB, feed) = (db, userDB, catalogDB, canonicalContentSearch?.reader())
        return Task.detached(priority: .userInitiated) {
            guard expression.canSearch, includeSources || includeContents else { return .empty }
            return await Self.read(
                expression, sources: includeSources, contents: includeContents, isTyping: isTyping,
                db: db, userDB: userDB, catalogDB: catalogDB, feed: feed
            )
        }
    }

    /// Hundreds of texts to read, compare and sort, away from the main actor from beginning to end: each return to it
    /// waited behind the screen being drawn.
    @concurrent
    private nonisolated static func read(
        _ expression: SearchExpression, sources: Bool, contents: Bool, isTyping: Bool,
        db: DatabaseQueue, userDB: DatabaseQueue?, catalogDB: DatabaseQueue?, feed: CanonicalContentSearch.Reader?
    ) async -> UnifiedSearchResults {
        // The catalogue, the feed and the reader's own stories are databases of their own: all three are asked at once.
        async let listed = sources ? searchSources(expression, isTyping: isTyping, in: catalogDB) : []
        async let downloaded = contents ? feed?.items(
            matching: canonicalContentFTSQuery(for: expression, isTyping: isTyping), limit: localContentLimit
        ) ?? [] : []
        async let own = contents ? ownItems(expression, isTyping: isTyping, in: db) : []
        let savedIDs = contents ? await loadBookmarkedIDs(in: userDB) : []
        FeedMetrics.stopwatch("search bookmarks read")
        let savedRecords = contents
            ? await searchSavedRecords(expression, itemIDs: savedIDs, isTyping: isTyping, in: db)
            : []
        let localItems = merged(own: await own, feed: await downloaded, excluding: savedIDs)
        FeedMetrics.stopwatch("search stories read")
        return UnifiedSearchResults(
            sources: await listed,
            savedItems: savedRecords.prefix(40).map {
                $0.toFeedItem().stamped(
                    readItemIDs: $0.isRead ? [$0.id] : [],
                    bookmarkItemIDs: [$0.id]
                )
            },
            localItems: localItems
        )
    }

    /// What the feed downloaded about a term, under the ids the rest of the app keeps its stories by.
    func feedStories(matching expression: SearchExpression) async -> [FeedItem] {
        await canonicalContentSearch?.items(
            matching: Self.canonicalContentFTSQuery(for: expression),
            limit: Self.localContentLimit
        ).map(CanonicalContentSearch.durable) ?? []
    }

    /// The local half of a search: what the feed stored and what the reader's own surfaces did, each story once.
    private nonisolated static func merged(own: [FeedItem], feed: [FeedItem], excluding savedIDs: Set<String>) -> [FeedItem] {
        var ids = savedIDs
        var links = Set<String>()
        let all = (own + feed).filter {
            ids.insert($0.id).inserted && ($0.url.isEmpty || links.insert($0.url).inserted)
        }
        guard !feed.isEmpty else { return Array(all.prefix(Self.localContentResultCount)) }
        return Array(all.sorted { $0.publishedAt > $1.publishedAt }.prefix(Self.localContentResultCount))
    }

    private nonisolated static func ownItems(_ expression: SearchExpression, isTyping: Bool, in db: DatabaseQueue) async -> [FeedItem] {
        let items = await searchLocalRecords(expression, isTyping: isTyping, in: db).map {
            $0.toFeedItem().stamped(readItemIDs: $0.isRead ? [$0.id] : [], bookmarkItemIDs: [])
        }
        FeedMetrics.stopwatch("search own read")
        return items
    }

    private nonisolated static func searchSavedRecords(
        _ expression: SearchExpression,
        itemIDs: Set<String>,
        isTyping: Bool,
        in db: DatabaseQueue
    ) async -> [FeedItemRecord] {
        guard !itemIDs.isEmpty else { return [] }
        let match = Self.contentFTSQuery(for: expression, isTyping: isTyping)
        let allIDs = Array(itemIDs)
        let records: [FeedItemRecord] = (try? await db.read { db in
            var matches: [FeedItemRecord] = []
            // Stay below SQLite's bound-variable limit even for large bookmark libraries.
            for start in stride(from: 0, to: allIDs.count, by: 400) {
                let chunk = Array(allIDs[start..<min(start + 400, allIDs.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                matches.append(contentsOf: try FeedItemRecord.fetchAll(db, sql: """
                    SELECT fi.*
                    FROM feed_item fi
                    JOIN feed_item_fts ON feed_item_fts.rowid = fi.rowid
                    WHERE feed_item_fts MATCH ? AND fi.id IN (\(placeholders))
                    ORDER BY fi.published_at DESC
                    LIMIT 40
                    """, arguments: StatementArguments([match] + chunk)))
            }
            return Array(matches.sorted { $0.publishedAt > $1.publishedAt }.prefix(40))
        }) ?? []
        return records.filter {
            expression.matches([$0.title, $0.excerpt].joined(separator: " "))
        }
    }

    private nonisolated static func loadBookmarkedIDs(in userDB: DatabaseQueue?) async -> Set<String> {
        guard let userDB else { return [] }
        return (try? await userDB.read { db in
            try Set(String.fetchAll(db, sql: "SELECT DISTINCT item_id FROM bookmark_item"))
        }) ?? []
    }

    private nonisolated static func searchLocalRecords(
        _ expression: SearchExpression, isTyping: Bool, in db: DatabaseQueue
    ) async -> [FeedItemRecord] {
        let match = Self.contentFTSQuery(for: expression, isTyping: isTyping)
        let records: [FeedItemRecord] = (try? await db.read { db in
            try FeedItemRecord.fetchAll(db, sql: """
                SELECT fi.*
                FROM feed_item fi
                JOIN feed_item_fts ON feed_item_fts.rowid = fi.rowid
                WHERE feed_item_fts MATCH ?
                ORDER BY fi.published_at DESC
                LIMIT 180
                """, arguments: [match])
        }) ?? []
        return records.filter {
            expression.matches([$0.title, $0.excerpt].joined(separator: " "))
        }.sorted { lhs, rhs in
            let lhsHistory = lhs.openedAt != nil || lhs.isRead
            let rhsHistory = rhs.openedAt != nil || rhs.isRead
            if lhsHistory != rhsHistory { return lhsHistory }
            return lhs.publishedAt > rhs.publishedAt
        }
    }

    private nonisolated static func searchSources(
        _ expression: SearchExpression, isTyping: Bool, in catalogDB: DatabaseQueue?
    ) async -> [SourceSearchResult] {
        guard let catalogDB else { return [] }
        let match = Self.ftsQuery(
            requiredTerms: expression.requiredTerms,
            excludedTerms: expression.excludedTerms,
            joinedName: expression.joinedName,
            isTyping: isTyping
        )
        let joinedName = expression.joinedName.map(SearchExpression.normalized)
        let results: [SourceSearchResult] = (try? await catalogDB.read { db in
            let topic = try SQLiteCatalogCompiler.hasTopics(db) ? "s.topic" : "NULL"
            let rows = try Row.fetchAll(db, sql: """
                SELECT
                    s.id, s.title, s.request_url, s.site_url, s.display_host,
                    s.media_kind, s.language, s.description, s.tags, s.nature,
                    s.activity, s.quality_score, s.default_enabled, \(topic) AS topic
                FROM catalog_source_fts
                JOIN catalog_source s ON s.id = catalog_source_fts.rowid
                WHERE catalog_source_fts MATCH ?
                ORDER BY
                    bm25(catalog_source_fts, 9.0, 2.5, 6.0, 1.0, 1.0, 1.0, 3.0),
                    s.default_enabled DESC,
                    s.quality_score DESC,
                    s.title COLLATE NOCASE
                LIMIT 200
                """, arguments: [match])
            return rows.map { row in
                let rawTags: String? = row["tags"]
                let kindValue: String = row["media_kind"]
                let enabled: Int = row["default_enabled"] ?? 1
                return SourceSearchResult(
                    id: row["id"],
                    title: row["title"],
                    feedURL: row["request_url"],
                    siteURL: row["site_url"],
                    displayHost: row["display_host"],
                    mediaKind: MediaKind(rawValue: kindValue) ?? .text,
                    language: row["language"],
                    sourceDescription: row["description"],
                    tags: (rawTags ?? "").split(separator: ",").map(String.init).filter { !Showcase.isMark($0) },
                    nature: row["nature"],
                    activity: row["activity"],
                    qualityScore: row["quality_score"],
                    defaultEnabled: enabled != 0,
                    topic: (row["topic"] as String?).map(OPMLParser.topic(atPath:))
                )
            }
        }) ?? []
        return results.filter { result in
            if let joinedName, SearchExpression.normalized(result.title).contains(joinedName) { return true }
            return expression.matches([
                result.title,
                result.feedURL,
                result.siteURL ?? "",
                result.displayHost ?? "",
                result.sourceDescription ?? "",
                result.tags.joined(separator: " "),
                result.nature ?? "",
                result.activity ?? "",
            ].joined(separator: " "))
        }
    }

    private nonisolated static func ftsQuery(
        requiredTerms: [String],
        excludedTerms: [String],
        joinedName: String? = nil,
        isTyping: Bool = false
    ) -> String {
        func quoted(_ term: String) -> String { "\"\(term.replacingOccurrences(of: "\"", with: "\"\""))\"" }
        var escapedTerms = requiredTerms.map(quoted)
        if isTyping, let last = escapedTerms.popLast() { escapedTerms.append(last + "*") }
        if let joinedName {
            escapedTerms = ["((\(escapedTerms.joined(separator: " AND "))) OR \(quoted(joinedName))\(isTyping ? "*" : ""))"]
        }
        let exclusions = excludedTerms.map { term in
            "NOT \"\(term.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return escapedTerms.isEmpty
            ? "\"\""
            : (escapedTerms + exclusions).joined(separator: " ")
    }

    /// The content scope is deliberately limited to article title + excerpt.
    /// Source title/category live in the same physical FTS table for legacy
    /// reasons, but belong exclusively to the Sources search scope.
    private nonisolated static func contentFTSQuery(for expression: SearchExpression, isTyping: Bool) -> String {
        let query = ftsQuery(
            requiredTerms: expression.requiredTerms,
            excludedTerms: expression.excludedTerms,
            isTyping: isTyping
        )
        return "{title excerpt} : (\(query))"
    }

    /// The `MATCH` string for the canonical content index (plan §14 PR-14 clause two).
    ///
    /// `origin_search` has a single column — the current revision's `search_projection`, which
    /// Admission builds from the headline, the summary and the body — so the query needs no scope
    /// prefix. That is the whole difference from `contentFTSQuery`: one physical table carrying several
    /// scopes needs the filter, one column holding one scope must not have it.
    nonisolated static func canonicalContentFTSQuery(for expression: SearchExpression, isTyping: Bool = false) -> String {
        ftsQuery(requiredTerms: expression.requiredTerms, excludedTerms: expression.excludedTerms, isTyping: isTyping)
    }

    // Legacy entry points remain for persistent-search callers and tests.
    func search(_ query: String, region: String?, category: String?) async -> [FeedItem] {
        let unified = await unifiedSearch(query)
        let results = unified.savedItems + unified.localItems
        return results.filter { item in
            (region == nil || item.region == region) && (category == nil || item.category == category)
        }
    }

    func search(_ query: String, region: String?, taxonomyNodeIDs: Set<String>) async -> [FeedItem] {
        let unified = await unifiedSearch(query)
        let results = unified.savedItems + unified.localItems
        return results.filter { item in
            guard region == nil || item.region == region else { return false }
            guard !taxonomyNodeIDs.isEmpty else { return true }
            return taxonomyNodeIDs.contains { nodeID in
                TaxonomyStore.shared.isFeedInSubtree(feedURL: item.sourceURL, nodeID: nodeID)
            }
        }
    }
}
