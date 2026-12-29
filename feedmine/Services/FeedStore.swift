import Foundation
import UIKit
import GRDB
import NaturalLanguage
import Observation
import FeedRuntime
import FeedDomain

private actor CuratedStarterSourceCache {
    static let shared = CuratedStarterSourceCache()
    /// Keyed by language *and* catalogue identity. The catalogue is not a process constant: a managed update
    /// is activated without a relaunch, and a language-only key kept serving the previous revision's starter
    /// set (its regions, types and URLs) until the next launch.
    private var sourcesByKey: [String: [FeedSource]] = [:]

    func sources(cacheKey: String, minimumCount: Int) -> [FeedSource]? {
        guard let sources = sourcesByKey[cacheKey],
              sources.count >= minimumCount else { return nil }
        return Array(sources.prefix(minimumCount))
    }

    func store(_ sources: [FeedSource], cacheKey: String) {
        // Only ever grow an entry: a later call with a smaller `limit` must not shrink a set another caller
        // already asked a larger one for.
        guard sources.count > (sourcesByKey[cacheKey]?.count ?? 0) else { return }
        sourcesByKey[cacheKey] = sources
    }
}

@MainActor
@Observable
final class FeedStore {
    // MARK: - Subcomponents
    let db: DatabaseQueue
    let registry = SourceRegistry()
    let scheduler = AdaptiveScheduler()
    let reservoir = Reservoir()
    /// The process's one fetcher. Injectable so a test can script and count the requests a demand
    /// makes — the no-double-acquisition proof in PR-15 counts attempts, and a counter over the real
    /// network is neither scriptable nor offline.
    let fetcher: RSSFetcher
    let prefetcher = ImagePrefetcher()
    let cardQueue = ReadyCardQueue()
    private(set) var imageResolutionQueue: ImageResolutionQueue!

    // MARK: - Prepared feed pipeline (Phase 3+)
    /// Which path publishes. The prepared pipeline is the production path — the legacy synchronous path survives only
    /// as the in-memory affordance that lets unit tests assert on `visibleItems` without waiting for preparation.
    ///
    /// This used to be `usesPersistentStorage && Settings.preparedFeedPipelineEnabled`, which made the legacy branch
    /// *selectable in production* through a UserDefaults key that nothing exposed (`feedmineApp.swift` set it to true
    /// on every boot and no view offered it). Selection by UserDefaults was the duality; `usesPersistentStorage` is the
    /// seam the tests actually need. See review P1.3.
    private var usePreparedPipeline: Bool {
        usesPersistentStorage
    }

    // MARK: - Display State (extracted to FeedDisplayState)

    /// Extracted display state component.
    let display = FeedDisplayState()

    /// Monotonic counter incremented on filter/preset/mode changes.
    var presentationEpoch: UInt64 { display.presentationEpoch }
    /// Current feed mode — updated when switching between main/collection/bookmark/etc.
    private var currentMode: FeedPresentationMode = .main
    /// New pipeline components — initialized after DB is ready.
    private var mediaAssetStore: MediaAssetStore!
    private var runwayPolicy: RunwayPolicy!
    private var preparationCoordinator: CardPreparationCoordinator!
    private var runwayController: FeedRunwayController!
    private var pipelineTask: Task<Void, Never>?
    private var cardPreparationTask: Task<Void, Never>?
    let networkMonitor = NetworkMonitor()
    let userRepo: UserStateStore
    /// The sources the reader added and then took away: what is stored of them is not shown again.
    @ObservationIgnored lazy var removedSourceURLs = userRepo.removedSourceURLs()
    let bookmarkStore: BookmarkStore
    let smartFeedStore: SmartFeedStore
    let curatedFeedStore: CuratedFeedStore
    let sourceCollectionStore: SourceCollectionStore
    let searchEngine: SearchEngine

    // MARK: - Public state
    var visibleItems: [FeedItem] { display.visibleItems }
    /// Pre-resolved card presentations for the main feed.
    var visibleCards: [FeedCardPresentation] { display.visibleCards }
    /// Monotonic generation counter — incremented on every visibleItems change.
    var visibleItemsGeneration: UInt64 { display.visibleItemsGeneration }
    /// Monotonic counter incremented on every visibleCards change (card-only
    /// swaps like placeholder → resolved image). FeedLoader includes this in
    /// its cache keys so resolved images actually render.
    var visibleCardsGeneration: UInt64 { display.visibleCardsGeneration }
    /// Monotonic counter incremented on in-place item mutations that skip
    /// the generation bump. FeedLoader includes this in its cache keys so
    /// read/bookmark state always re-renders.
    var readStateRevision: UInt64 { display.readStateRevision }
    private(set) var reservoirCount: Int = 0
    /// The reader is at the end of what this composition has: the page stopped growing, the reservoir is
    /// empty and no source was eligible. The app said nothing there — a feed that ends in silence reads as
    /// a broken feed, not as a feed that finished. The surface has a footer for this and nothing else.
    private(set) var hasReachedTheEnd = false
    var lastToggleMessage: String?
    var loadingState: FeedLoadingState { display.loadingState }
    /// Current display phase — governs what the feed UI shows (loading, ready, empty, failed).
    /// Replaces the error-prone pattern of inferring state from items.isEmpty + loadingState.
    var feedDisplayPhase: FeedDisplayPhase { display.feedDisplayPhase }
    private(set) var lastRefreshDate: Date?
    private(set) var totalFetched = 0
    private(set) var fetchErrorCount = 0
    private(set) var lastFetchSucceeded = false  // reset error banner on success
    private(set) var emptyFeedCount = 0
    private(set) var totalDiscarded = 0
    var emptyStateFetchedCount: Int = 0
    var emptyStateFetchTotal: Int = 0
    private(set) var hasPreviouslyLoadedContent = false
    private(set) var startupFetchedSourceCount = 0
    private(set) var startupTargetSourceCount = 100
    private(set) var startupTotalSourceCount = 0
    private(set) var startupRecentSourceNames: [String] = []
    private(set) var startupRunwayReady = false

    /// True while a user-initiated composition is being fetched and prepared. The surface uses it to show
    /// the in-progress view instead of "no results": a type filter whose content is not local yet has
    /// nothing to show for several seconds, and an absence screen there is the user's own complaint
    /// ("empty screens appearing for no reason") — while a genuinely finished empty answer still settles.
    var isPreparingFilteredComposition: Bool { display.isFilteredCompositionInFlight }

    /// Items already fetched toward the first screen. This is what actually releases the page
    /// (`coldStartImmediateItemCount`), so the progress surface states it beside the source count —
    /// the same distinction that had to be made in the publication gate.
    private(set) var startupItemsReady = 0
    private var startupSeenItemIDs = Set<String>()

    /// Items that make a first screen.
    var startupItemsTarget: Int { Self.coldStartImmediateItemCount }
    var isPreparingInitialRunway: Bool { display.isPreparingInitialRunway }
    /// True while an urgent taxonomy fetch is in-flight — FeedScreen uses this
    /// to keep the empty state in .fetching mode until items actually arrive.
    private(set) var isUrgentFetching = false

    /// Cached podcast counts — updated after fetch batches, not on every access (#24)
    private(set) var podcastItemCount = 0
    private(set) var podcastSourceCount = 0

    private func refreshPodcastCounts() {
        Task {
            do {
                let (items, sources) = try await db.read { db -> (Int, Int) in
                    let items = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feed_item WHERE audio_url IS NOT NULL") ?? 0
                    let sources = try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT source_url) FROM feed_item WHERE audio_url IS NOT NULL") ?? 0
                    return (items, sources)
                }
                podcastItemCount = items
                podcastSourceCount = sources
            } catch {}
        }
    }

    // MARK: - Filter state (bidirectional)
    var activeRegion: String?
    var activeNodeIDs: Set<String> = []
    var activeContentType: FeedLoader.ContentType = .all
    var activeLanguages: Set<String> = []
    /// True when the user explicitly chose "all languages" (cleared filter).
    /// Reset when the user toggles a specific language. Not persisted — on
    /// next launch the device-language default is applied again.
    var hasUserClearedLanguageFilter = false

    /// Per-language item buffer. When the user switches from English to
    /// Portuguese and back, the English items are restored instantly from
    /// this buffer rather than requiring a full reload+fetch cycle.
    /// Max 2 language slots (current + previous); LRU eviction on third.
    private var languageItemBuffer: [String: [FeedItem]] = [:]
    private var languageBufferOrder: [String] = []  // LRU tracking, max 2

    // MARK: - Preset state

    /// The active feed preset. Drives scoring multipliers across the entire
    /// fetch pipeline (scheduler, reservoir, coverage mining, cold start).
    private(set) var activePreset: PresetSelector = Settings.activePreset {
        didSet {
            if activePreset.curatedFeedID != oldValue.curatedFeedID { readActiveRecipe() }
        }
    }

    /// The recipe of the feed that is open, as it was when it opened or was last edited. What the feed learns from the
    /// openings counts from the next time on: the page being read does not change under the reader.
    private(set) var activeRecipe: FeedRecipe? {
        didSet { activeRecipeDigest = activeRecipe?.editorialDigest }
    }
    private var activeRecipeDigest: String?

    /// The preset as a plan names it: with its recipe, when it has one.
    var presetIdentity: String { activePreset.identity(digest: activeRecipeDigest) }

    /// Read here and now, because the first plan of the feed has to name it.
    private func readActiveRecipe() {
        do {
            activeRecipe = try activePreset.curatedFeedID.flatMap { try curatedFeedStore.recipe(id: $0) }
        } catch {
            Log.db.error("The open feed could not be read, the general one opens: \(error)")
            activeRecipe = nil
            // Without its recipe it would be the general feed under its name. The settings keep the reader's choice.
            activePreset = .opening
        }
    }

    /// Precomputed dictionary of source URL → scoring multiplier for the
    /// current activePreset. Rebuilt when the preset changes. Missing keys
    /// default to 1.0. Passed to scheduler, reservoir, and fetch methods.
    /// Only used for editorial presets; nil/empty for collection presets.
    private(set) var presetMultipliers: [String: Double] = [:]

    /// When the active preset is a `.collection`, this contains the **normalized**
    /// source URLs of all collection members. The fetch pipeline uses it as an
    /// **exclusive allowlist** — only these sources are fetched and displayed.
    /// `nil` for editorial presets (permissive scoring), non-nil for
    /// collection presets (exclusive filtering).
    /// URLs are normalized to match FeedItem.sourceURL in SQLite (which is
    /// stored normalized via `withNormalizedSourceURL`).
    private(set) var presetSourceFilter: Set<String>?

    /// Raw source URLs of collection members. Used by `rebuildPresetMultipliers`
    /// to build `presetSourceFilter`. Kept separately for cache invalidation.
    private var activeCollectionMemberURLs: Set<String> = []
    /// Cached identities for the active Smart Feed. Smart Feeds deliberately
    /// keep consumed items, so this set replaces the normal consumed-item
    /// exclusion while the preset is open.
    private var activeSmartFeedItemIDs: Set<String> = []
    /// The cached Smart Feed items that survived the active filters and were
    /// handed to the display. Empty while nothing matched is an answer, not a
    /// page still being prepared.
    private var activeSmartFeedFilteredItemIDs: Set<String> = []
    /// A Smart Feed created inside a collection keeps the collection's own
    /// members, including sources outside the catalogue, so it does not apply
    /// the catalogue's source-enablement toggles.
    private var activeSmartFeedIsCollectionScoped = false
    /// True while the active Smart Feed is asking its sources for matches.
    private(set) var isRefreshingSmartFeed = false
    /// Measured arrivals for the waiting screen while a Smart Feed is refreshing.
    private(set) var smartFeedArrivals = FeedArrivals()
    private(set) var smartFeedArrivalKinds: [MediaKind: Int] = [:]
    /// The source funnel of the active Smart Feed's current filter combination.
    private(set) var smartFeedFilterReport: SmartFeedFilterReport?
    private var smartFeedArrivalWatch = 0
    private var lastSmartFeedTailRefreshAt: Date?

    /// Handle for the in-flight rebuildPresetMultipliers task. Cancelled before
    /// starting a new rebuild to prevent stale writes from the previous preset.
    private var presetRebuildTask: Task<Void, Never>?

    /// Cached set of feed URLs that match the current taxonomy selection.
    /// Invalidated when activeNodeIDs changes. Makes applyFilters O(items) instead
    /// of O(items x selectedNodes).
    private(set) var cachedTaxonomyFeedURLs: Set<String> = []
    private var cachedTaxonomyNodeIDs: Set<String> = []
    /// Size of the taxonomy tree when `cachedTaxonomyFeedURLs` was filled, so a refresh that ran
    /// before the tree existed can be redone once it appears.
    private var cachedTaxonomyShape: Int = -1
    /// Monotonic counter incremented on every filter change. Async operations
    /// (urgent fetch, reloadFromSQLite pipeline) capture the generation at launch
    /// and discard results if a newer filter has been applied in the meantime.
    private var filterGeneration: Int64 = 0
    /// Public read-only access for cache invalidation keys (FeedLoader).
    var activeFilterGeneration: Int64 { filterGeneration }
    /// Monotonic counter incremented on every preset change. Async operations
    /// originated by a preset selection (rebuild, source-enablement refresh,
    /// collection hydration, filter reloads) capture the generation at launch
    /// and discard results if a newer preset has been selected in the meantime.
    /// This prevents a stale editorial source-enablement flush from clearing
    /// correctly-hydrated collection content.
    private var presetGeneration: Int64 = 0
    /// When set, the feed shows only items from this bookmark list.
    var selectedBookmarkListID: Int64?
    /// Preferred box for saving bookmarks. Defaults to the "Favorites" list.
    var preferredBookmarkListID: Int64? = Settings.preferredBookmarkListID {
        didSet { Settings.preferredBookmarkListID = preferredBookmarkListID }
    }
    private(set) var isBookmarkFeed = false

    /// Load a fixed bookmark feed — all items from the box, ordered by save date.
    /// Pauses all background processes that would modify the screen.
    func loadBookmarkFeed(items: [FeedItem]) {
        isBookmarkFeed = true
        currentMode = .bookmarks(selectedBookmarkListID)
        pipelineTask?.cancel()
        cardPreparationTask?.cancel()
        trimDebounceTask?.cancel()
        progressiveFetchTask?.cancel()
        coverageMiningTask?.cancel()
        backgroundRefreshTask?.cancel()
        // The reader opened the box or changed what is in it: the list replaces the one on screen.
        setVisibleItems(items, isUserInitiated: true)
        reservoirCount = 0
        reservoir.clear()
    }

    /// Choosing what the feed shows closes the open box. A box takes no reload (see `applyUpdate`), so a filter
    /// chosen over it emptied the screen and left it loading for good.
    private func leaveBookmarkBox() {
        guard isBookmarkFeed || selectedBookmarkListID != nil else { return }
        selectedBookmarkListID = nil
        guard isBookmarkFeed else { return }
        isBookmarkFeed = false
        currentMode = .main
        // The box's posts are not the feed's: none may stay under the new choice, or be kept as its language's page.
        setVisibleItems([], settlesPhase: false, isUserInitiated: true)
        startBackgroundRefresh()
    }

    /// Clear bookmark mode and reload the normal feed.
    func clearBookmarkFeed() {
        isBookmarkFeed = false
        currentMode = .main
        startBackgroundRefresh()
        applyUpdate(.flush())
    }
    /// Single eligibility rule — used by fetch and in-memory filter paths.
    /// (The SQL path loads items from taxonomy URLs unconditionally; the
    /// in-memory applyFilters pass then applies this rule to cull individually
    /// disabled sources.)
    ///
    /// - When taxonomy is active AND the item's source URL is in the taxonomy
    ///   set: bypass category/region disables but still respect individual
    ///   per-source opt-outs. An explicit taxonomy selection acts as a temporary
    ///   query over the full catalogue.
    /// - Otherwise: delegate to the normal SourceRegistry enablement check.
    private func isSourceEligible(sourceURL: String, taxonomySelectionActive: Bool) -> Bool {
        let isExplicitCatalogueQuery = activeContentType != .all
            || (taxonomySelectionActive
                && cachedTaxonomyFeedURLs.contains(OPMLParser.normalizeURL(sourceURL)))
        if isExplicitCatalogueQuery {
            // Bypass inherited disables (category, region) but respect individual off
            return !registry.isSourceExplicitlyDisabled(sourceURL)
        }
        return registry.isSourceEnabled(sourceURL)
    }

    /// Safety filter: excludes items from disabled regions/categories/feeds.
    /// Respects taxonomy override — see isSourceEligible for semantics.
    private func isItemEnabled(_ item: FeedItem) -> Bool {
        isSourceEligible(sourceURL: item.sourceURL, taxonomySelectionActive: !cachedTaxonomyFeedURLs.isEmpty)
    }

    /// Resolve article-page artwork in parallel background tasks so images
    /// are cached before cards render. Does NOT block the feed pipeline —
    /// items enter the reservoir immediately. Sentinel writes on failure
    /// prevent redundant resolution on future launches.
    private func resolveArticleImagesInBackground(_ items: [FeedItem]) {
        // When the prepared pipeline is active, CardPreparationCoordinator and
        // MediaAssetStore handle all image resolution. Skip legacy resolution
        // to avoid duplicate network and disk work.
        guard !usePreparedPipeline else { return }
        let needsResolution = items.filter {
            $0.bestImageURL == nil && $0.canResolveArticleImage
        }
        guard !needsResolution.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                var iterator = needsResolution.makeIterator()
                let maxConcurrent = 4  // match ArticleImageResolver's limit
                var running = 0

                while running < maxConcurrent, let item = iterator.next() {
                    group.addTask { await self.resolveOneArticleImage(item) }
                    running += 1
                }
                while await group.next() != nil {
                    if let item = iterator.next() {
                        group.addTask { await self.resolveOneArticleImage(item) }
                    }
                }
            }
        }
    }

    private func resolveOneArticleImage(_ item: FeedItem) async {
        guard let articleURL = URL(string: item.url) else { return }
        // Skip if the article image is already cached from a previous session.
        guard !ImageCache.hasCachedImageData(for: articleURL) else { return }
        let found = await prefetcher.prefetchArticleImage(for: articleURL)
        if !found {
            // Instead of writing a permanent empty sentinel, enqueue for
            // background retry. The ImageResolutionQueue will retry with
            // exponential backoff and update the card in-place on success.
            Task { [weak self] in
                await self?.imageResolutionQueue.enqueue(itemID: item.id)
            }
        }
    }

    /// Normalize a set of language codes to ISO 639-1 base codes.
    /// Used to ensure selected languages, persisted settings, and any
    /// BCP 47 input from external sources all converge on the same keys.
    static func normalizedLanguageSet(_ languages: some Sequence<String>) -> Set<String> {
        Set(languages.compactMap(normalizedLanguageCode))
    }

    /// Fast-path language filter — assumes `selectedLanguages` and
    /// `deviceLanguage` are already normalized to ISO 639-1 base codes.
    /// Only `itemLanguage` is normalized (items may carry raw BCP 47 tags
    /// or unrecognized input from feeds).
    ///
    /// Used in hot paths (`applyFilters`) where the set and device language
    /// are normalized once before the per-item loop.
    nonisolated static func languageFilterMatchesNormalized(
        itemLanguage: String?,
        selectedLanguages: Set<String>,
        deviceLanguage _: String?
    ) -> Bool {
        guard !selectedLanguages.isEmpty else { return true }
        if let lang = normalizedLanguageCode(itemLanguage) {
            return selectedLanguages.contains(lang)
        }
        return false
    }

    /// Public defensive wrapper — normalizes all three inputs before
    /// delegating to the fast path. Safe for external callers, tests,
    /// and any code that may receive unnormalized BCP 47 input.
    static func languageFilterMatches(
        itemLanguage: String?,
        selectedLanguages: Set<String>,
        deviceLanguage: String?
    ) -> Bool {
        languageFilterMatchesNormalized(
            itemLanguage: itemLanguage,
            selectedLanguages: normalizedLanguageSet(selectedLanguages),
            deviceLanguage: normalizedLanguageCode(deviceLanguage)
        )
    }

    /// Normalize a language tag to its ISO 639-1 base code.
    /// - Trims whitespace, normalizes underscores to hyphens
    /// - Extracts the primary language subtag from BCP 47 / RFC 5646 tags
    ///   (e.g. "pt-BR" → "pt", "en_US" → "en", "zh-Hant" → "zh")
    /// - Returns lowercase code, or nil for empty/whitespace-only input
    nonisolated static func normalizedLanguageCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !trimmed.isEmpty else { return nil }
        // Use Foundation's Locale.Language to extract the primary language
        // subtag — handles arbitrary BCP 47 complexity correctly.
        if let code = Locale.Language(identifier: trimmed).languageCode?.identifier {
            return currentLanguageCode(code.lowercased())
        }
        // Fallback: split on first hyphen (covers codes Foundation may reject)
        return trimmed
            .split(separator: "-", maxSplits: 1)
            .first
            .map { currentLanguageCode(String($0).lowercased()) }
    }

    /// Codes ISO 639 replaced, which feeds still write, and the two written forms of Norwegian: each is one
    /// language to the reader, so it is one entry in the filter and one key everywhere.
    nonisolated static func currentLanguageCode(_ code: String) -> String {
        switch code {
        case "in": "id"
        case "iw": "he"
        case "ji": "yi"
        case "mo": "ro"
        case "tl": "fil"
        case "nb", "nn": "no"
        default: code
        }
    }

    /// Lightweight, Sendable input for off‑main‑actor language detection.
    private struct LanguageDetectionInput: Sendable {
        let title: String
        let excerpt: String
        /// Language declared by the item/feed or inherited from the catalogue.
        /// It is a fallback, not an authority: publishers often ship stale or
        /// incorrect language metadata.
        let explicitLanguage: String?
    }

    /// Scripts with a dependable one-language answer for Feedmine's supported
    /// language codes. This also handles short headlines that are too small for
    /// NLLanguageRecognizer and mixed feeds whose XML incorrectly declares en.
    nonisolated private static func distinctiveScriptLanguage(in text: String) -> String? {
        let scalars = text.unicodeScalars
        func count(in range: ClosedRange<UInt32>) -> Int {
            scalars.reduce(into: 0) { total, scalar in
                if range.contains(scalar.value) { total += 1 }
            }
        }

        if count(in: 0x0980...0x09FF) >= 2 { return "bn" } // Bengali
        if count(in: 0x0530...0x058F) >= 2 { return "hy" } // Armenian
        if count(in: 0x10A0...0x10FF) >= 2 { return "ka" } // Georgian
        if count(in: 0x0E00...0x0E7F) >= 2 { return "th" } // Thai
        if count(in: 0x1780...0x17FF) >= 2 { return "km" } // Khmer
        if count(in: 0xAC00...0xD7AF) >= 2 { return "ko" } // Hangul
        if count(in: 0x0590...0x05FF) >= 2 { return "he" } // Hebrew
        if count(in: 0x0370...0x03FF) >= 2 { return "el" } // Greek
        let kanaCount = count(in: 0x3040...0x30FF)
        if kanaCount >= 2 { return "ja" }
        // Han characters are not distinctive to Chinese: Japanese uses them
        // heavily, and an otherwise English article may quote a Chinese name.
        // Let NLLanguageRecognizer evaluate the complete text instead.
        return nil
    }

    /// Run language detection for a batch of items off the main actor.
    /// Reuses a single NLLanguageRecognizer across the batch to avoid
    /// per‑item allocation overhead. Returns resolved language codes in the
    /// same order as the input array.
    nonisolated private static func detectLanguages(_ inputs: [LanguageDetectionInput]) -> [String?] {
        guard !inputs.isEmpty else { return [] }
        let recognizer = NLLanguageRecognizer()
        let minimumTextForDetection = 12
        let minimumTextForSourceOverride = 48
        let minimumOverrideConfidence = 0.80
        let minimumOverrideMargin = 0.15
        return inputs.map { input in
            let text = (input.title + " " + input.excerpt)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // NaturalLanguage has no Azerbaijani model and commonly reports
            // Turkish instead. Schwa is distinctive in Azerbaijani Latin text.
            if text.rangeOfCharacter(from: CharacterSet(charactersIn: "Əə")) != nil {
                return "az"
            }
            if let scriptLanguage = distinctiveScriptLanguage(in: text) {
                return scriptLanguage
            }
            // Run detection when there's enough text. Source-level OPML tags
            // can be wrong for multilingual feeds (e.g. youtube.opml tagged
            // "en" with content in many languages).
            if text.count >= minimumTextForDetection {
                recognizer.reset()
                recognizer.processString(text)
                let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
                    .compactMap { language, confidence -> (language: String, confidence: Double)? in
                        guard let code = normalizedLanguageCode(language.rawValue) else { return nil }
                        return (code, confidence)
                    }
                    .sorted { $0.confidence > $1.confidence }
                if let best = hypotheses.first {
                    let detected = best.language
                    let runnerUp = hypotheses.dropFirst().first?.confidence ?? 0
                    if let explicit = input.explicitLanguage, !explicit.isEmpty {
                        if explicit == detected { return explicit }
                        let margin = best.confidence - runnerUp
                        if text.count >= minimumTextForSourceOverride,
                           best.confidence >= minimumOverrideConfidence,
                           margin >= minimumOverrideMargin {
                            return detected
                        }
                        return explicit
                    }
                    return detected
                }
            }
            // Fall back to explicit source language (OPML header)
            if let lang = input.explicitLanguage, !lang.isEmpty {
                return lang
            }
            return nil
        }
    }

    nonisolated static func resolvedLanguage(
        title: String,
        excerpt: String,
        explicitLanguage: String? = nil
    ) -> String? {
        detectLanguages([
            LanguageDetectionInput(
                title: title,
                excerpt: excerpt,
                explicitLanguage: normalizedLanguageCode(explicitLanguage)
            )
        ]).first ?? nil
    }

    nonisolated static func googleNewsPublisher(fromArticleTitle title: String) -> String? {
        guard let separator = title.range(of: " - ", options: .backwards) else { return nil }
        let publisher = title[separator.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard publisher.count >= 2, publisher.count <= 80 else { return nil }
        return publisher
    }

    /// Apply all active filters to a list of items — single source of truth.
    /// Hit recording is NOT performed here; it happens once at ingestion time
    /// in persistFetchedItems so each item is counted exactly once regardless
    /// of how many times applyFilters runs on the same items.
    // Cache content filter results per item ID to avoid O(k) string
    // scanning on every applyFilters call (called on each reservoir operation).
    private var contentFilterExcludeCache: [String: Bool] = [:]
    private var contentFilterCacheKey: String = ""

    /// Nonisolated, Sendable filter input — all state needed for a filter pass.
    /// Captured from the main actor and passed to a detached task so the
    /// per-item loop runs off the main thread.
    struct FilterInput: Sendable {
        let region: String?
        let contentType: FeedLoader.ContentType
        let languages: Set<String>
        let deviceLanguage: String?
        let sourceFilter: Set<String>?
        let isClickHistory: Bool
        let isSmartFeed: Bool
        let smartFeedIsCollectionScoped: Bool
        let clickIDs: Set<String>
        let smartFeedIDs: Set<String>
        let consumedIDs: Set<String>
        let taxonomyURLs: Set<String>
        let includeConsumed: Bool
        /// Snapshot of the user's enabled content filters. The off-main pass
        /// MUST apply the same keyword rule as the main-actor pass: without
        /// this, an item hidden by a content filter reappears through every
        /// path that filters off-main (startup, filter changes, append).
        let contentFilters: [(id: UUID, keywords: [String])]
        /// Key of the filter set above, as recorded in `contentFilterCacheKey`.
        /// Carried so the merge-back can be discarded when the filters change
        /// while this pass is still running off-main.
        let contentFilterKey: String
        // Snapshot of the cache — read-only on the filtering side
        let contentExcludeSnapshot: [String: Bool]
        /// Pre-computed set of explicitly disabled source URLs (normalized).
        /// Used instead of calling isSourceEnabled from off-main context.
        let disabledSourceURLs: Set<String>
        /// Normalized URLs the user turned off individually. An explicit catalogue
        /// query — a content-type filter, or a taxonomy selection that names the
        /// source — bypasses inherited disables (category, region) but not these,
        /// mirroring `isSourceEligible` on the main-actor path.
        let explicitlyDisabledSourceURLs: Set<String>
    }

    /// Off-main filter: runs the full predicate loop in a detached task.
    /// Returns filtered items + the updated content cache for the caller
    /// to merge back on the main actor.
    static func applyFiltersOffMain(
        _ items: [FeedItem],
        input: FilterInput
    ) async -> (filtered: [FeedItem], contentCache: [String: Bool]) {
        await Task.detached(priority: .userInitiated) {
            var contentCache = input.contentExcludeSnapshot
            let filtered = items.filter { item in
                let normalizedSourceURL = OPMLParser.normalizeURL(item.sourceURL)
                // Mirrors `isSourceEligible` on the main-actor path: an explicit
                // catalogue query — a content-type filter, or a taxonomy selection
                // that names this source — bypasses inherited disables (category,
                // region) but still respects a source the user turned off by hand.
                let isExplicitCatalogueQuery = input.contentType != .all
                    || (!input.taxonomyURLs.isEmpty
                        && input.taxonomyURLs.contains(normalizedSourceURL))
                let enabledByUser = input.sourceFilter?.contains(normalizedSourceURL)
                    ?? (isExplicitCatalogueQuery
                        ? !input.explicitlyDisabledSourceURLs.contains(normalizedSourceURL)
                        : !input.disabledSourceURLs.contains(normalizedSourceURL))
                let sourceEnabled: Bool
                if input.isClickHistory {
                    sourceEnabled = true
                } else if input.isSmartFeed {
                    // Collection-fed Smart Feeds keep their members; a catalogue
                    // Smart Feed also obeys the Countries/source toggles.
                    sourceEnabled = input.smartFeedIsCollectionScoped
                        || !input.disabledSourceURLs.contains(normalizedSourceURL)
                } else {
                    sourceEnabled = enabledByUser
                }
                guard sourceEnabled else { return false }
                guard !input.isClickHistory || input.clickIDs.contains(item.id) else { return false }
                guard !input.isSmartFeed || input.smartFeedIDs.contains(item.id) else { return false }
                guard input.includeConsumed || input.isClickHistory || input.isSmartFeed
                        || !input.consumedIDs.contains(item.id) else { return false }
                guard input.region == nil || item.region == input.region
                        || item.region.hasPrefix(input.region! + "/") else { return false }
                guard input.taxonomyURLs.isEmpty
                        || input.taxonomyURLs.contains(normalizedSourceURL) else { return false }
                guard languageFilterMatchesNormalized(
                    itemLanguage: item.language,
                    selectedLanguages: input.languages,
                    deviceLanguage: input.deviceLanguage
                ) else { return false }
                switch input.contentType {
                case .all: break
                case .text:  guard !item.isYouTube && !item.isPodcast && !item.isForum else { return false }
                case .video: guard item.isYouTube else { return false }
                case .audio: guard item.isPodcast else { return false }
                case .forum: guard item.isForum else { return false }
                }

                // Content filter check — mirrors the main-actor pass exactly.
                if !input.contentFilters.isEmpty {
                    if let cached = contentCache[item.id] { guard !cached else { return false } }
                    else {
                        let excluded = Self.firstMatchingContentFilterID(
                            in: item, filters: input.contentFilters
                        ) != nil
                        contentCache[item.id] = excluded
                        guard !excluded else { return false }
                    }
                }
                return true
            }
            return (filtered, contentCache)
        }.value
    }

    /// Identity of the composition the feed is currently showing, used to key the
    /// cached first page so a warm start can only restore a page built under the
    /// same filters. Composition inputs only — the click/consumed history is
    /// deliberately excluded, because it changes on every interaction and a
    /// signature that volatile would leave the cache permanently unreachable.
    var pageCacheSignature: String {
        let contentFilterKey = ContentFilterStore.shared.activeFilters
            .map { "\($0.id):\($0.keywords.joined(separator: ","))" }
            .joined(separator: "|")
        return [
            activePreset.cacheKey,
            activeRegion ?? "",
            activeContentType.rawValue,
            activeLanguages.sorted().joined(separator: ","),
            presetSourceFilter?.sorted().joined(separator: "|") ?? "",
            cachedTaxonomyFeedURLs.sorted().joined(separator: "|"),
            contentFilterKey
        ].joined(separator: "\u{1F}")
    }

    /// Disabled-source URL snapshot for the off-main filter pass.
    ///
    /// It used to be recomputed inside `buildFilterInput` on every call — a walk over
    /// the whole catalogue plus a URL normalisation for each entry — so even a small
    /// append during scroll paid catalogue-sized work on the main actor (review
    /// finding 2). It is rebuilt only when the catalogue or the enablement changed, and
    /// that rebuild now happens off the main actor (see `eligibilitySets()`).
    ///
    /// Invalidation compares the registry's own `disabled` and `enabledOverrides` sets
    /// against copies, *in addition* to the revisions: the revision is bumped by the counts
    /// recompute, which the bulk toggles defer by ~120 ms (and `resetAllToggles` can skip),
    /// while the action's own reload runs inside that window. Comparing each set separately
    /// catches every mutation of either — including a source moving from one to the other,
    /// which a combined comparison would miss.
    private var eligibilityCache: (
        sourceRevision: UInt64,
        enablementRevision: UInt64,
        disabledKeys: Set<String>,
        overrideKeys: Set<String>,
        sets: (disabled: Set<String>, explicitlyDisabled: Set<String>)
    )?

    /// The filter pass's eligibility sets, rebuilt **in a detached task** when the
    /// catalogue or the enablement changed.
    ///
    /// `applyFiltersAsync` is already async, so the suspension is free — and the rebuild is
    /// regex work over 77,443 URLs that measured 1,599 ms on the main actor, which is why it
    /// does not happen there. (The synchronous `applyFilters` never asks for these sets: it
    /// resolves enablement per item.) `buildFilterInput` has exactly one caller, this one.
    private func eligibilitySets() async -> (disabled: Set<String>, explicitlyDisabled: Set<String>) {
        let inputs = registry.eligibilityInputs()
        let sourceRevision = registry.sourceRevision
        let enablementRevision = registry.enablementRevision
        if let cached = eligibilityCache,
           cached.sourceRevision == sourceRevision,
           cached.enablementRevision == enablementRevision,
           cached.disabledKeys == inputs.disabled,
           cached.overrideKeys == inputs.enabledOverrides {
            return cached.sets
        }
        let endMetric = FeedMetrics.beginInterval("Eligibility.snapshot")
        let sets = await Task.detached(priority: .userInitiated) {
            SourceRegistry.eligibilitySets(
                sources: inputs.sources,
                normalizedURLs: inputs.normalizedURLs,
                disabled: inputs.disabled,
                enabledOverrides: inputs.enabledOverrides
            )
        }.value
        endMetric()
        eligibilityCache = (
            sourceRevision,
            enablementRevision,
            inputs.disabled,
            inputs.enabledOverrides,
            sets
        )
        return sets
    }

    /// Build a FilterInput snapshot from current actor state so filtering
    /// can run off the main actor in a detached task. The eligibility sets are passed in
    /// because building them is catalogue-sized work that happens off the main actor.
    private func buildFilterInput(
        includeConsumed: Bool,
        eligibility: (disabled: Set<String>, explicitlyDisabled: Set<String>)
    ) -> FilterInput {
        let contentFilterState = activeContentFiltersForFilterPass()
        return FilterInput(
            region: activeRegion,
            contentType: activeContentType,
            languages: activeLanguages,
            deviceLanguage: Self.normalizedLanguageCode(Locale.current.language.languageCode?.identifier),
            sourceFilter: presetSourceFilter,
            isClickHistory: activePreset.isLastClicked,
            isSmartFeed: activePreset.isSmartFeed,
            smartFeedIsCollectionScoped: activeSmartFeedIsCollectionScoped,
            clickIDs: clickedItemIDs,
            smartFeedIDs: activeSmartFeedItemIDs,
            consumedIDs: consumedItemIDs,
            taxonomyURLs: cachedTaxonomyFeedURLs,
            includeConsumed: includeConsumed,
            contentFilters: contentFilterState.filters,
            contentFilterKey: contentFilterState.key,
            contentExcludeSnapshot: contentFilterExcludeCache,
            disabledSourceURLs: eligibility.disabled,
            explicitlyDisabledSourceURLs: eligibility.explicitlyDisabled
        )
    }

    /// Content-filter snapshot for a filter pass, with the cache invalidation
    /// that makes it safe to reuse. Both filter paths call this, so the
    /// per-item exclusion cache can never serve a verdict computed under a
    /// different filter set. The key is returned so the off-main caller can
    /// re-check it after the pass.
    private func activeContentFiltersForFilterPass()
        -> (filters: [(id: UUID, keywords: [String])], key: String) {
        let filters = ContentFilterStore.shared.activeFilters
        if filters.isEmpty {
            contentFilterExcludeCache.removeAll()
        }
        let filterKey = filters.map { "\($0.id):\($0.keywords.joined(separator: ","))" }.joined(separator: "|")
        if filterKey != contentFilterCacheKey {
            contentFilterExcludeCache.removeAll()
            contentFilterCacheKey = filterKey
        }
        return (filters, filterKey)
    }

    /// Run applyFilters off the main actor. Used in hot paths (startup,
    /// filter changes, append/refresh) to keep the main thread responsive.
    func applyFiltersAsync(_ items: [FeedItem], includeConsumed: Bool = true) async -> [FeedItem] {
        guard !items.isEmpty else { return [] }
        // The synchronous `applyFilters` refreshes this cache as its first step; the async pass
        // must do the same, or the two disagree exactly when a taxonomy selection is active:
        // without the URLs, an explicit catalogue query is not recognised as one, the selected
        // source is treated as merely disabled, and its items are dropped from the page.
        refreshCachedTaxonomyFeedURLsIfNeeded()
        let eligibility = await eligibilitySets()
        let input = buildFilterInput(includeConsumed: includeConsumed, eligibility: eligibility)
        let (filtered, contentCache) = await Self.applyFiltersOffMain(items, input: input)
        // Merge the cache back so subsequent synchronous applyFilters calls benefit —
        // but only while its key still matches the pass that produced it. The
        // user can change filters while the detached pass runs, and the verdicts
        // it computed under the previous set must not survive that change.
        if !contentCache.isEmpty, input.contentFilterKey == contentFilterCacheKey {
            contentFilterExcludeCache.merge(contentCache) { _, new in new }
        }
        return filtered
    }

    /// - Parameter searching: the reader asked for this by name. A source that is merely off by default counts,
    ///   and the language orders the results instead of hiding them.
    func applyFilters(_ items: [FeedItem], includeConsumed: Bool = true, searching: Bool = false) -> [FeedItem] {
        refreshCachedTaxonomyFeedURLsIfNeeded()
        let region = activeRegion
        let contentType = filterContentType
        let languages = activeLanguages
        let contentFilters = activeContentFiltersForFilterPass().filters
        let deviceLanguage = Self.normalizedLanguageCode(Locale.current.language.languageCode?.identifier)
        let sourceFilter = presetSourceFilter
        let isClickHistory = activePreset.isLastClicked
        // A search from inside a followed term looks everywhere: what the term holds is already on screen.
        let isSmartFeed = activePreset.isSmartFeed && !searching
        let clickIDs = clickedItemIDs
        let smartFeedIDs = activeSmartFeedItemIDs
        let consumedIDs = consumedItemIDs

        return items.filter { item in
            let normalizedSourceURL = OPMLParser.normalizeURL(item.sourceURL)
            let isEligibleSource: Bool
            if isClickHistory {
                isEligibleSource = true
            } else if isSmartFeed {
                isEligibleSource = activeSmartFeedIsCollectionScoped
                    || registry.isSourceEnabled(item.sourceURL)
            } else {
                isEligibleSource = sourceFilter?.contains(normalizedSourceURL)
                    ?? (searching ? !registry.isSourceExplicitlyDisabled(item.sourceURL) : isItemEnabled(item))
            }
            guard isEligibleSource else { return false }
            guard !isClickHistory || clickIDs.contains(item.id) else { return false }
            guard !isSmartFeed || smartFeedIDs.contains(item.id) else { return false }
            guard includeConsumed || isClickHistory || isSmartFeed || !consumedIDs.contains(item.id) else { return false }
            guard region == nil || item.region == region || item.region.hasPrefix(region! + "/") else { return false }
            guard cachedTaxonomyFeedURLs.isEmpty || cachedTaxonomyFeedURLs.contains(normalizedSourceURL) else { return false }
            guard searching || Self.languageFilterMatchesNormalized(itemLanguage: item.language, selectedLanguages: languages, deviceLanguage: deviceLanguage) else { return false }
            guard contentType(item) else { return false }

            // Content filter check — cached per item ID
            if !contentFilters.isEmpty {
                if let cached = contentFilterExcludeCache[item.id] { guard !cached else { return false } }
                else {
                    let excluded = contentFilterExcludes(item, filters: contentFilters)
                    contentFilterExcludeCache[item.id] = excluded
                    guard !excluded else { return false }
                }
            }

            return true
        }
    }

    /// Matching engine shared by every filter path: returns the id of the first
    /// filter with a keyword present in the item's searchable text, or nil.
    /// `nonisolated` so the off-main pass applies the identical rule — the two
    /// paths must never disagree about which items a filter hides.
    ///
    /// Performance: plain `contains()` on pre-normalized strings. Keywords are
    /// already lowercased + diacritic-folded by ContentFilterStore.activeFilters;
    /// item text is computed once by FeedItem.searchableText.
    nonisolated static func firstMatchingContentFilterID(
        in item: FeedItem,
        filters: [(id: UUID, keywords: [String])]
    ) -> UUID? {
        guard !filters.isEmpty else { return nil }
        let text = item.searchableText
        for filter in filters {
            for keyword in filter.keywords where text.contains(keyword) {
                return filter.id
            }
        }
        return nil
    }

    private func _contentFilterExcludes(_ item: FeedItem, filters: [(id: UUID, keywords: [String])], hitIDs: inout [UUID]) -> Bool {
        guard let id = Self.firstMatchingContentFilterID(in: item, filters: filters) else { return false }
        hitIDs.append(id)
        return true
    }

    /// Pure predicate — no side effects. Used by applyFilters where hits are
    /// recorded once at ingestion time in persistFetchedItems instead of on
    /// every filter pass.
    private func contentFilterExcludes(_ item: FeedItem, filters: [(id: UUID, keywords: [String])]) -> Bool {
        var unused: [UUID] = []
        return _contentFilterExcludes(item, filters: filters, hitIDs: &unused)
    }

    /// Records a hit for each matching filter. Used at item ingestion time
    /// (persistFetchedItems) so each item is counted exactly once.
    private func contentFilterExcludesAndRecord(_ item: FeedItem, filters: [(id: UUID, keywords: [String])]) -> Bool {
        var hitIDs: [UUID] = []
        let excluded = _contentFilterExcludes(item, filters: filters, hitIDs: &hitIDs)
        for id in hitIDs {
            ContentFilterStore.shared.recordHit(id)
        }
        return excluded
    }

    private var filterContentType: (FeedItem) -> Bool {
        switch activeContentType {
        case .all: return { _ in true }
        case .text: return { !$0.isYouTube && !$0.isPodcast && !$0.isForum }
        case .video: return { $0.isYouTube }
        case .audio: return { $0.isPodcast }
        case .forum: return { $0.isForum }
        }
    }
    var isSearching = false
    private(set) var isSearchLoading = false
    private(set) var isSearchScanning = false
    private(set) var searchScannedSourceCount = 0
    private(set) var searchTotalSourceCount = 0
    /// The last source that answered, held long enough to be read.
    private(set) var searchLatestSource: String?
    @ObservationIgnored private var searchLatestSourceAt = Date.distantPast
    /// What the search knows of the posts of the sources it lists, by normalized address.
    private(set) var searchSourcePosts: [String: SearchSourcePosts] = [:]
    /// The online half was wanted and there was no network for it.
    private(set) var isSearchOffline = false
    @ObservationIgnored private var searchHealth: [(url: String, itemCount: Int?)] = []
    private(set) var searchFailedSourceCount = 0
    private(set) var searchScanCompleted = false
    /// Whether there are sources this search has not asked yet.
    private(set) var searchCanContinue = false
    @ObservationIgnored private var searchPlan: SearchPlan?
    @ObservationIgnored private var isLettingPostsGo = false
    private(set) var unifiedSearchResults = UnifiedSearchResults.empty
    private var searchGeneration: UInt64 = 0
    private var searchTask: Task<Void, Never>?
    private var activeSearchExpression = SearchExpression.empty
    private var activeSearchIncludesSources = true
    private var activeSearchIncludesContents = false
    private var activeSearchIsTyping = false
    /// Whether the active search's *online* content demand was requested. Separate from
    /// `activeSearchIncludesContents` so the local FTS query and the network sweep are two
    /// decisions: the sweep is explicit and never an implicit effect of the local search.
    private(set) var activeSearchDemandsOnlineContent = false
    private var searchNeedsRestartAfterFilterEditing = false

    // MARK: - Read & Seen state
    private(set) var readItemIDs: Set<String> = []
    private(set) var consumedItemIDs: Set<String> = []
    private(set) var clickedItemIDs: Set<String> = []
    private(set) var clickedSourceURLs: Set<String> = []
    /// Items that the user has bookmarked — loaded at startup and kept in sync
    /// with every toggle so `setVisibleItems` can stamp `isBookmarked` correctly.
    private(set) var bookmarkedItemIDs: Set<String> = []
    private(set) var loadedIDsCount: Int = 0
    private var loadedIDs: Set<String> = []  // Bloom filter for dedup
    private static let hasPreviouslyLoadedContentKey = "has_previously_loaded_feed_content"

    private var hasStarted = false             // guards one-time startup work
    /// The saved filters, or the first launch's language default, are in effect.
    @ObservationIgnored private var hasSettledFilters = false
    /// The launch is under way and the filters read as empty because they have not been restored yet.
    /// Whoever fetches for the reader's filters waits for this instead of fetching for none.
    var isRestoringFilters: Bool { hasStarted && !hasSettledFilters }
    private let usesPersistentStorage: Bool
    /// An in-memory store reaches the network only through a fetcher it was handed.
    private let searchesOnline: Bool
    nonisolated private static let coldStartMinimumSourceCount = 100
    nonisolated private static let coldStartCatalogSourceCount = 240
    nonisolated private static let coldStartFetchChunkSize = 240
    /// The cold start's **starter slice**: a handful of sources fetched on their own short lane and
    /// published before the runway pass begins. Measured without it (clean install, 2026-10-06): the
    /// surface appeared at 0,7 s, the runway fetch ran 16 s, the first card became ready at 22 s and the
    /// page landed at 26 s — twenty-five seconds of empty screen behind a counter stuck at `3/100`. The
    /// product answer is not a faster counter, it is content: show what the first few sources give and
    /// let the rest of the runway arrive behind a page that is already on screen.
    nonisolated private static let coldStartStarterSourceCount = 24
    /// What the starter slice must produce before it is worth publishing: a few cards, not a page.
    nonisolated private static let coldStartStarterItemFloor = 3
    /// Publishers the starter slice wants before its cards are worth the reader's first impression. One
    /// productive feed can fill a page by itself (measured: 19 cards from a single magazine), and that
    /// reads as a broken app rather than as a feed.
    nonisolated private static let coldStartStarterSourceFloor = 2
    /// How long the starter slice waits. Short on purpose — the runway pass is the one that is allowed
    /// to be patient.
    nonisolated private static let coldStartStarterDeadline: TimeInterval = 4
    nonisolated static let sourceCoverageTarget = 100
    nonisolated static let immediateFilteredSourceTarget = 20
    private var coldStartPendingItems: [FeedItem] = []
    @ObservationIgnored private var startupSuccessfulSourceURLs: Set<String> = []
    /// Cancel every piece of background work this store owns and stop its network
    /// monitor. Distinct from what a flush does — a flush cancels the pipeline to
    /// rebuild the same feed and keeps monitoring — this is for ending the store's
    /// life. Tests that start a store use it so no fetch or preparation task runs
    /// into the next test, which is the leakage finding 10 attributes the suite's
    /// remaining timing failures to.
    func cancelAllWork() {
        pipelineTask?.cancel()
        cardPreparationTask?.cancel()
        progressiveFetchTask?.cancel()
        trimDebounceTask?.cancel()
        coverageMiningTask?.cancel()
        firstLaunchBootstrapTask?.cancel()
        tailTopUpTask?.cancel()
        tailTopUpAttempts = 0
        // Every task this store owns, not only the pipeline's. Both maintenance loops hold `self` for the
        // life of the loop (`guard let self` inside the task), so leaving their handles out kept the store —
        // and its DB, preparation and network work — alive after "cancel all": the loop only stops by
        // observing cancellation on its own handle, and stopping `networkMonitor` does not cancel a task.
        backgroundRefreshTask?.cancel()
        smartFeedMaintenanceTask?.cancel()
        searchTask?.cancel()
        urgentFetchTask?.cancel()
        reservoirFlushTask?.cancel()
        presetRebuildTask?.cancel()
        regionToggleTask?.cancel()
        sourceToggleTask?.cancel()
        filterDebounceTask?.cancel()
        filterPersistenceTask?.cancel()
        sourceEnablementRefreshTask?.cancel()
        // The retry queue polls SQLite every 15 s and outlives the store (weak delegate, own poll task):
        // without this every store a test builds leaves one poller behind.
        let retryQueue = imageResolutionQueue
        Task { await retryQueue?.stop() }
        removeMemoryPressureObserver()
        networkMonitor.stop()
    }

    /// Drops the memory-pressure handler installed in `init`, if any.
    private func removeMemoryPressureObserver() {
        guard let token = memoryWarningObserver else { return }
        NotificationCenter.default.removeObserver(token)
        memoryWarningObserver = nil
    }

    private var firstLaunchBootstrapTask: Task<Void, Never>?
    private var curatedOnboardingLastFetchAt: [String: Date] = [:]
    private var progressiveFetchTask: Task<Void, Never>?
    private var coverageMiningTask: Task<Void, Never>?
    private var isCoverageMiningActive = false
    private(set) var backgroundRefreshTask: Task<Void, Never>?
    private var smartFeedMaintenanceTask: Task<Void, Never>?
    private struct SmartRefreshKey: Hashable {
        let id: Int64
        let preset: Int64?
        let filters: Int64?
        let enablement: UInt64
    }
    private struct SmartSourceSelection {
        let revision: UInt64
        let allowed: Set<String>?
        let urls: Set<String>
    }
    @ObservationIgnored private var smartSourceSelections: [SmartFeedDefinition: SmartSourceSelection] = [:]
    private var smartFeedRefreshesInFlight: [SmartRefreshKey: Task<Bool, Never>] = [:]
    private var activityState: FeedActivityState = .active
    private var isRegularBackgroundFetchActive = false
    private var regionToggleTask: Task<Void, Never>?
    private var sourceToggleTask: Task<Void, Never>?
    private var filterDebounceTask: Task<Void, Never>?
    private var filterPersistenceTask: Task<Void, Never>?
    private var isEditingFilters = false
    private var pendingFilterReloadGeneration: Int64?
    private var sourceEnablementRefreshTask: Task<Void, Never>?
    private var urgentFetchTask: Task<Void, Never>?
    private var taxonomyCoverageCursor = 0
    private var backgroundCoverageCursor = 0

    // MARK: - Throttled reservoir append
    // Accumulates items from progressive/background fetches and flushes them
    // to the reservoir in a single interleave pass every few seconds, reducing
    // 10+ interleave passes to 2-3 during startup.
    private var pendingReservoirItems: [FeedItem] = []
    private var reservoirFlushTask: Task<Void, Never>?
    private static let reservoirFlushInterval: Duration = .seconds(3)

    /// Queue items for eventual reservoir append. Flushes after a debounce
    /// interval or when the pending batch reaches a size threshold.
    func throttledReservoirAppend(_ items: [FeedItem]) {
        pendingReservoirItems.append(contentsOf: items)
        reservoirFlushTask?.cancel()
        // Flush immediately if large batch (user might be scrolling).
        // Schedule via reservoirFlushTask so that flushPendingReservoir()
        // can await it when a pipeline op needs ordering guarantees.
        if pendingReservoirItems.count >= 100 {
            reservoirFlushTask = Task { [weak self] in
                guard let self else { return }
                self.reservoirFlushTask = nil
                await self.flushPendingReservoir()
            }
            return
        }
        reservoirFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reservoirFlushInterval)
            guard !Task.isCancelled, let self else { return }
            self.reservoirFlushTask = nil
            await self.flushPendingReservoir()
        }
    }

    /// Flush pending reservoir items — interleave + append — and return when
    /// the items are fully committed to the reservoir. Await this before any
    /// pipeline operation (.refresh, .append) that must see the new items.
    ///
    /// Drains any scheduled `reservoirFlushTask` before proceeding so that
    /// items batched by the throttled path are always committed before a
    /// refresh sees them. The task body clears its own reference before
    /// calling us, preventing a circular await.
    private func flushPendingReservoir() async {
        // Cancel and drain any scheduled flush task that hasn't started
        // executing yet so callers that need ordering guarantees do not wait
        // for the debounce interval before committing pending items.
        // (Tasks that already started clear reservoirFlushTask before calling us.)
        if let task = reservoirFlushTask {
            reservoirFlushTask = nil
            task.cancel()
            await task.value
        }

        // Keep background collection off the main feed while a filter sheet is
        // open. The pending items stay in memory and are published as soon as
        // editing ends, so a local toggle never competes with an interleave.
        guard !isEditingFilters, !pendingReservoirItems.isEmpty else { return }
        let batch = pendingReservoirItems

        // Compute interleave off the main actor — this is the expensive part
        // (O(n × sources) with multiple spread passes). Only the final
        // assignment to reservoir arrays needs MainActor.
        let readIDs = reservoir.readItemIDs
        let surfacedTs = reservoir.surfacedTimestamps
        let regionMap = reservoir.sourceRegionMap
        let visibleIDs = Set(reservoir.visibleItems.map(\.id))
        let trulyNew = batch.filter { !visibleIDs.contains($0.id) }
        guard !trulyNew.isEmpty else {
            pendingReservoirItems = []
            return
        }

        let interleaved = await Task.detached(priority: .userInitiated) {
            Reservoir.interleaveOffMain(
                trulyNew, readItemIDs: readIDs,
                surfacedTimestamps: surfacedTs, sourceRegionMap: regionMap
            )
        }.value

        // Drain the batch only after the interleave completes — otherwise a
        // concurrent caller during the suspension would see an empty queue
        // and proceed without waiting for the in-flight items.
        let batchIDs = Set(batch.map(\.id))
        pendingReservoirItems.removeAll { batchIDs.contains($0.id) }

        self.reservoir.appendPreInterleaved(interleaved)
        if !self.isSearching && self.visibleItems.isEmpty && !self.reservoir.reservoir.isEmpty {
            self.reservoir.moveToVisible(count: Reservoir.pageSize)
            // The published order is the sequencer's, not the Reservoir's (review P0.5): the Reservoir's interleave is an
            // input, and every path that reaches the reader goes through this single policy.
            self.setVisibleItems(EditorialSequencer.sequence(self.applyFilters(self.reservoir.visibleItems)))
        }
        self.reservoirCount = self.reservoir.reservoirCount
    }

    #if DEBUG
    func flushPendingReservoirForTesting() async {
        await flushPendingReservoir()
    }
    #endif

    /// Token for the memory-pressure observer installed in `init`, kept so `cancelAllWork()` can remove it.
    /// Without the token the handler — and the preparation coordinator it captures — lived for the life of
    /// the process, and every store a test built added another one on top.
    private var memoryWarningObserver: NSObjectProtocol?

    // MARK: - Init
    init(inMemory: Bool = false, fetcher: RSSFetcher? = nil, userState: UserStateStore? = nil) throws {
        let endInitMetric = FeedMetrics.beginInterval("FeedStore.init")
        defer { endInitMetric() }
        self.fetcher = fetcher ?? RSSFetcher()
        self.usesPersistentStorage = !inMemory
        self.searchesOnline = !inMemory || fetcher != nil
        self.hasPreviouslyLoadedContent = !inMemory
            && UserDefaults.standard.bool(forKey: Self.hasPreviouslyLoadedContentKey)
        if inMemory {
            self.db = try DatabaseQueue(configuration: Self.dbConfig)
        } else {
            self.db = try DatabaseQueue(path: Self.dbPath, configuration: Self.dbConfig)
        }
        try Self.migrate(db)
        // Image resolution retry queue — starts polling after migration
        // creates the image_retry_queue table.
        self.imageResolutionQueue = ImageResolutionQueue(db: db)
        let assetStore = MediaAssetStore(db: db)
        let policy = RunwayPolicy.forDevice()
        self.mediaAssetStore = assetStore
        self.runwayPolicy = policy
        let coordinator = CardPreparationCoordinator(
            mediaStore: assetStore, policy: policy
        )
        self.preparationCoordinator = coordinator
        self.runwayController = FeedRunwayController(
            policy: policy, coordinator: coordinator
        )
        // user.sqlite — owns bookmark identity, survives catalog rebuilds
        self.userRepo = try userState ?? UserStateStore(inMemory: inMemory)
        self.bookmarkStore = BookmarkStore(userDB: userRepo.db, contentDB: db)
        self.smartFeedStore = SmartFeedStore(userDB: userRepo.db, contentDB: db)
        self.curatedFeedStore = CuratedFeedStore(db: userRepo.db)
        self.sourceCollectionStore = SourceCollectionStore(db: userRepo.db)
        self.searchEngine = SearchEngine(
            db: db,
            userDB: userRepo.db,
            catalogURL: CatalogRuntime.activeCatalogURL()
        )
        // Migrate legacy bookmark data from feedmine.sqlite → user.sqlite
        // if this is the first launch after the split.
        if !inMemory {
            Task { [weak self] in
                guard let self else { return }
                do {
                    if try self.userRepo.needsLegacyMigration(legacyDB: self.db) {
                        try await self.userRepo.migrateFromLegacy(legacyDB: self.db)
                    }
                    try await self.bookmarkStore.synchronizeRetentionPins()
                } catch {
                    Log.db.error("Bookmark migration to user.sqlite failed: \(error)")
                }
            }
        }
        // Create default "Favorites" list if not exists. Not `try?`: a swallowed write
        // failure here leaves later code assuming a list that was never created, and
        // the failure disappears from diagnostics. The block above already logs its own
        // migration failure for the same reason.
        do {
            try db.write { db in
                let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM bookmark_list WHERE is_default = 1") ?? 0
                if count == 0 {
                    try db.execute(sql: """
                        INSERT INTO bookmark_list (name, sort_order, created_at, is_default)
                        VALUES ('Favorites', 0, \(Int(Date().timeIntervalSince1970)), 1)
                    """)
                }
            }
        } catch {
            Log.db.error("default bookmark list creation failed: \(error)")
        }
        readActiveRecipe()

        // Source health/validators are loaded in start() (deferred off the
        // init path — the synchronous GRDB read can stall first paint).

        // Memory pressure: forward to the coordinator to release decoded images
        // beyond the published window and trim the memory cache.
        //
        // Persistent stores only: this is a lifetime-of-the-app hook, and a store built for a test (always
        // in-memory) used to add one handler per instance, each holding the coordinator it captured for the
        // life of the process. The token is kept so `cancelAllWork()` can remove it.
        if !inMemory {
            let prepCoordinator = self.preparationCoordinator
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"),
                object: nil, queue: .main
            ) { _ in
                Task { await prepCoordinator?.handleMemoryPressure() }
            }
        }
    }

    /// Last-resort fallback: creates an in-memory store. Uses try! because if
    /// even an in-memory SQLite database cannot be created, the device is in a
    /// state where no app using SQLite can run (out of memory, broken OS
    /// libraries). This is the one acceptable crash point — the app literally
    /// cannot function without a database.
    static func empty() -> FeedStore {
        try! FeedStore(inMemory: true)
    }

    // MARK: - Source Health Persistence

    private func loadSourceHealth() async {
        // GRDB's async read runs off the main actor — the synchronous
        // variant used to run in init and stall first paint by 100-500ms.
        do {
            let records = try await db.read { db in try SourceHealthRecord.loadAll(db) }
            for r in records {
                scheduler.loadHealth(
                    url: r.url,
                    lastFetchAt: Date(timeIntervalSince1970: TimeInterval(r.lastFetchAt)),
                    consecutiveFailures: r.consecutiveFailures
                )
                // Load HTTP validators from expanded health record.
                // A record whose only Cache-Control signal is a flag (`no-store`, `no-cache`, `must-revalidate`)
                // carries no max-age, and rebuilding only when max-age exists reloaded it as "no cache-control
                // at all": the scheduler lost `no-store` (interval 0) and fell back to the cadence default on
                // every restart.
                let hasCacheControl = r.cacheControlMaxAge != nil
                    || r.cacheControlNoCache
                    || r.cacheControlNoStore
                    || r.cacheControlMustRevalidate
                let v = HTTPValidators(
                    etag: r.etag,
                    lastModified: r.lastModified,
                    cacheControl: hasCacheControl ? HTTPValidators.ParsedCacheControl(
                        maxAge: r.cacheControlMaxAge,
                        noCache: r.cacheControlNoCache,
                        noStore: r.cacheControlNoStore,
                        mustRevalidate: r.cacheControlMustRevalidate
                    ) : nil,
                    expires: r.expires.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    canonicalURL: r.canonicalURL,
                    lastFetchAt: r.lastFetchAt > 0 ? Date(timeIntervalSince1970: TimeInterval(r.lastFetchAt)) : nil,
                    lastOutcome: r.lastOutcome.flatMap(HTTPValidators.FetchOutcomeKind.init(rawValue:)),
                    retryAfter: r.retryAfter.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    ttl: r.ttl,
                    skipHours: r.skipHours.flatMap { try? Self.decodeJSON($0) },
                    skipDays: r.skipDays.flatMap { try? Self.decodeJSON($0) },
                    lastBuildDate: r.lastBuildDate.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    capabilities: r.capabilities.flatMap { try? Self.decodeJSON($0) },
                    publicationInterval: r.publicationInterval,
                    publicationIntervalConfidence: r.publicationIntervalConfidence
                )
                scheduler.loadValidators(url: r.url, v)
                let estimator = CadenceEstimator(
                    publicationInterval: r.publicationInterval ?? 3600,
                    confidence: r.publicationIntervalConfidence ?? 0,
                    lastPublication: r.lastFetchAt > 0 ? Date(timeIntervalSince1970: TimeInterval(r.lastFetchAt)) : .distantPast
                )
                scheduler.loadEstimator(url: r.url, estimator)
            }
        } catch {
            Log.db.error("loadSourceHealth failed: \(error.localizedDescription)")
        }
    }

    private func saveSourceHealth(for sourceURL: String) async {
        // Single-source write — used for one-off toggles. Bulk paths use
        // saveSourceHealthBatch for efficiency.
        await saveSourceHealthBatch([(sourceURL, nil)])
    }

    /// Batch-save source health for multiple URLs in a single transaction.
    /// Dramatically faster than N individual writes for 800+ sources.
    private func saveSourceHealthBatch(_ entries: [(url: String, itemCount: Int?)]) async {
        guard !entries.isEmpty else { return }
        let states = entries.map { ($0.url, scheduler.healthSnapshot(for: $0.url, itemCount: $0.itemCount)) }
        do {
            try await db.write { db in
                for (sourceURL, health) in states {
                    let v = health.validators
                    let e = health.estimator
                    try db.execute(sql: """
                        INSERT INTO source_health (
                            url, last_fetch_at, consecutive_failures, last_status, last_item_count,
                            etag, last_modified, cache_control_max_age, cache_control_no_cache,
                            cache_control_no_store, cache_control_must_revalidate, expires,
                            canonical_url, last_outcome, retry_after, ttl, skip_hours, skip_days,
                            capabilities, last_build_date, publication_interval, publication_interval_confidence
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(url) DO UPDATE SET
                            last_fetch_at = excluded.last_fetch_at,
                            consecutive_failures = excluded.consecutive_failures,
                            last_status = excluded.last_status,
                            last_item_count = excluded.last_item_count,
                            etag = excluded.etag,
                            last_modified = excluded.last_modified,
                            cache_control_max_age = excluded.cache_control_max_age,
                            cache_control_no_cache = excluded.cache_control_no_cache,
                            cache_control_no_store = excluded.cache_control_no_store,
                            cache_control_must_revalidate = excluded.cache_control_must_revalidate,
                            expires = excluded.expires,
                            canonical_url = excluded.canonical_url,
                            last_outcome = excluded.last_outcome,
                            retry_after = excluded.retry_after,
                            ttl = excluded.ttl,
                            skip_hours = excluded.skip_hours,
                            skip_days = excluded.skip_days,
                            capabilities = excluded.capabilities,
                            last_build_date = excluded.last_build_date,
                            publication_interval = excluded.publication_interval,
                            publication_interval_confidence = excluded.publication_interval_confidence
                        """, arguments: [
                            sourceURL,
                            Int(health.lastFetchAt.timeIntervalSince1970),
                            health.consecutiveFailures,
                            health.lastStatus,
                            health.lastItemCount,
                            v.etag,
                            v.lastModified,
                            v.cacheControl?.maxAge,
                            v.cacheControl?.noCache ?? false,
                            v.cacheControl?.noStore ?? false,
                            v.cacheControl?.mustRevalidate ?? false,
                            v.expires.map { Int($0.timeIntervalSince1970) },
                            v.canonicalURL,
                            v.lastOutcome?.rawValue,
                            v.retryAfter.map { Int($0.timeIntervalSince1970) },
                            v.ttl,
                            v.skipHours.flatMap { try? Self.encodeJSON($0) },
                            v.skipDays.flatMap { try? Self.encodeJSON($0) },
                            v.capabilities.flatMap { try? Self.encodeJSON($0) },
                            v.lastBuildDate.map { Int($0.timeIntervalSince1970) },
                            e.publicationInterval,
                            e.confidence
                        ])
                }
            }
        } catch {
            Log.db.error("saveSourceHealthBatch error: \(error.localizedDescription)")
        }
    }

    nonisolated static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    nonisolated static func decodeJSON<T: Decodable>(_ text: String) throws -> T {
        let data = Data(text.utf8)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static var dbPath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("feedmine.sqlite").path
    }

    private static var dbConfig: Configuration {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            // Posts can be fetched again, so a write need not wait for the disk. The file stays whole either way.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        return config
    }

    /// Epoch-seconds cutoff for the 30-day retention window. All feed_item date
    /// columns are stored as epoch-second integers, so every comparison uses
    /// integers too — mixing GRDB's default TEXT date encoding with integer
    /// cutoffs produced always-true/always-false comparisons (dead expurgo).
    nonisolated private static var thirtyDayCutoffEpoch: Int {
        Int(Date().addingTimeInterval(-2592000).timeIntervalSince1970)
    }

    /// Read a small, varied starter set from the active local catalog. This is
    /// intentionally not a replacement for SourceRegistry:
    /// it only overlaps first-install network latency with the authoritative
    /// OPML/taxonomy reconstruction.
    nonisolated static func activeStarterSources(
        language: String,
        limit: Int = coldStartCatalogSourceCount
    ) async -> [FeedSource] {
        guard limit > 0,
              let catalogURL = CatalogRuntime.activeCatalogURL() else { return [] }

        let normalizedLanguage = normalizedLanguageCode(language) ?? "en"
        // Identity + revision, not language alone: `activeSnapshot()` is what picks between the bundled and
        // the managed catalogue, and that pick can change inside the process (an update is activated without
        // a relaunch), so a language-only key kept serving the previous revision's sources.
        let snapshot = CatalogRuntime.activeSnapshot()
        let cacheKey = "\(normalizedLanguage)|\(snapshot?.catalogURL.path ?? catalogURL.path)|\(snapshot?.manifest.revision ?? -1)"
        if let cached = await CuratedStarterSourceCache.shared.sources(
            cacheKey: cacheKey,
            minimumCount: limit
        ) {
            return cached
        }
        let selected = await Task.detached(priority: .userInitiated) {
            do {
                var configuration = Configuration()
                configuration.readonly = true
                let catalog = try DatabaseQueue(path: catalogURL.path, configuration: configuration)
                let candidatesPerTopic = 80
                let candidateLimit = max(
                    limit * 6,
                    candidatesPerTopic * CuratedTopic.allCases.count
                )
                let sourceCandidateLimit = max(5_000, candidateLimit * 4)
                let rows = try catalog.read { db in
                    let topic = try SQLiteCatalogCompiler.hasTopics(db) ? "s.topic" : "NULL"
                    return try Row.fetchAll(db, sql: """
                        WITH source_candidates AS (
                            SELECT *
                            FROM catalog_source
                            WHERE (
                                    LOWER(REPLACE(language, '_', '-')) = ?
                                    OR LOWER(REPLACE(language, '_', '-')) LIKE ?
                                  )
                              AND request_url LIKE 'https://%'
                              AND default_enabled = 1
                            ORDER BY
                                COALESCE(quality_score, 0) DESC,
                                title COLLATE NOCASE ASC,
                                request_url ASC
                            LIMIT ?
                        ),
                        grouped AS (
                            SELECT
                                s.id AS source_id,
                                s.title AS title,
                                s.request_url AS url,
                                s.media_kind AS media_kind,
                                s.language AS language,
                                s.description AS description,
                                s.tags AS tags,
                                s.nature AS nature,
                                s.activity AS activity,
                                s.quality_score AS quality_score,
                                s.default_enabled AS default_enabled,
                                \(topic) AS topic,
                                COALESCE(
                                    MIN(CASE
                                        WHEN n.key NOT LIKE '90_countries/%'
                                        THEN parent.name
                                        ELSE NULL
                                    END),
                                    MIN(CASE
                                        WHEN n.key LIKE '90_countries/%'
                                        THEN parent.name
                                        ELSE NULL
                                    END),
                                    'General Interests'
                                ) AS category,
                                MIN(CASE
                                    WHEN n.key LIKE '90_countries/%' THEN n.key
                                    ELSE NULL
                                END) AS country_key
                            FROM source_candidates s
                            JOIN catalog_placement p ON p.source_id = s.id
                            JOIN catalog_node n ON n.id = p.node_id
                            LEFT JOIN catalog_node parent ON parent.id = n.parent_id
                            WHERE n.kind = 3
                              AND n.key NOT LIKE 'languages/%'
                            GROUP BY
                                s.id, s.title, s.request_url,
                                s.media_kind, s.language
                        ),
                        ranked AS (
                            SELECT
                                *,
                                ROW_NUMBER() OVER (
                                    PARTITION BY category
                                    ORDER BY
                                        COALESCE(quality_score, 0) DESC,
                                        title COLLATE NOCASE ASC,
                                        url ASC
                                ) AS topic_rank
                            FROM grouped
                        )
                        SELECT *
                        FROM ranked
                        WHERE topic_rank <= ?
                        ORDER BY
                            topic_rank ASC,
                            category COLLATE NOCASE ASC,
                            title COLLATE NOCASE ASC
                        LIMIT ?
                        """, arguments: [
                            normalizedLanguage,
                            "\(normalizedLanguage)-%",
                            sourceCandidateLimit,
                            candidatesPerTopic,
                            candidateLimit,
                        ])
                }
                let candidates: [FeedSource] = rows.compactMap { row in
                    guard let title: String = row["title"],
                          let url: String = row["url"],
                          let kindValue: String = row["media_kind"],
                          let kind = MediaKind(rawValue: kindValue) else { return nil }
                    let countryKey: String? = row["country_key"]
                    let countryComponents = countryKey?
                        .split(separator: "/")
                        .map(String.init) ?? []
                    let category: String = row["category"] ?? "General Interests"
                    let region: String = {
                        guard countryComponents.first == "90_countries",
                              countryComponents.count >= 2 else { return "global" }
                        return "countries/\(countryComponents[1])"
                    }()
                    let tags: String? = row["tags"]
                    let rawLanguage: String? = row["language"]
                    return FeedSource(
                        title: title,
                        url: url,
                        category: category,
                        region: region,
                        mediaKind: kind,
                        language: normalizedLanguageCode(rawLanguage),
                        sourceDescription: row["description"],
                        tags: tags?
                            .split(separator: ",")
                            .map {
                                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                            } ?? [],
                        nature: row["nature"],
                        activity: row["activity"],
                        qualityScore: row["quality_score"],
                        defaultEnabled: row["default_enabled"] ?? true,
                        topic: (row["topic"] as String?).map(OPMLParser.topic(atPath:))
                    )
                }
                return CuratedPreferenceEngine.showcaseSources(
                    from: candidates,
                    limit: limit
                )
            } catch {
                Log.feed.error("Active starter catalog failed: \(error.localizedDescription)")
                return []
            }
        }.value
        await CuratedStarterSourceCache.shared.store(
            selected,
            cacheKey: cacheKey
        )
        return selected
    }

    /// Compatibility entry point retained for tests and older callers. The
    /// returned data now comes from the active local snapshot, which may be the
    /// bundled bootstrap or a verified managed update.
    nonisolated static func bundledStarterSources(
        language: String,
        limit: Int = coldStartCatalogSourceCount
    ) async -> [FeedSource] {
        await activeStarterSources(language: language, limit: limit)
    }

    nonisolated static func coldStartRunwayIsUseful(
        _ items: [FeedItem],
        targetSourceCount: Int = coldStartMinimumSourceCount
    ) -> Bool {
        let target = max(1, min(coldStartMinimumSourceCount, targetSourceCount))
        return items.count >= target && Set(items.map(\.sourceURL)).count >= target
    }

    /// The cold-start **publish** gate: a complete page with a diversity floor — not a screenful.
    ///
    /// `coldStartImmediateItemCount` (12) used to be enough to publish, which is the "Loading → partial → better"
    /// sequence the release review forbids: twelve items appeared, the reader started scrolling, and the page grew
    /// underneath them. A page is published once it is complete: `Reservoir.pageSize` items, which the Reservoir
    /// front-loads across unique providers. The 100-source target stays a *background* fill goal
    /// (`coldStartMinimumSourceCount`), exactly as the bootstrap comment says.
    ///
    /// A first screen: `Reservoir.pageSize` publishable items with a diversity floor of
    /// `coldStartMinimumPageSources` **providers**.
    ///
    /// It is deliberately *not* "one distinct provider per item". What the release review made immutable
    /// is the publication — a full page published once, never grown underneath the reader — not how many
    /// publishers the supply universe happened to hold at that instant. Requiring a provider count equal
    /// to the item count made the gate unreachable: the fetch stops at three successful sources by
    /// design, so `distinct >= 20` could not be satisfied by the batch that produced 70 real items, and
    /// the measured result was that batch withheld behind a false "No articles found for…" surface for
    /// the last 18 s of a 54 s cold start.
    ///
    /// Diversity counts providers, not URLs: several URLs can belong to one publisher and must not each
    /// occupy a slot (`Reservoir.providerKey`), which the previous `Set(sourceURL)` did not measure even
    /// though its comment claimed to.
    nonisolated static func coldStartPageIsReady(_ items: [FeedItem]) -> Bool {
        items.count >= Reservoir.pageSize
            && Set(items.map { Reservoir.providerKey($0) }).count >= coldStartMinimumPageSources
    }

    // MARK: - Source demand ledger (PR-14)

    /// One refill per endpoint, shared by every producer that draws from this store.
    ///
    /// The twelve acquisition pairs the map in `local://recon-acquisition.md` §3 names all come from
    /// producers calling `fetcher` directly with overlapping endpoint sets. The ledger is the value that
    /// decides — synchronously on the main actor, before any `await` — which endpoints a demand may
    /// refill and which it must join or answer from what is already retained locally.
    private var sourceDemandLedger = SourceDemandLedger()

    /// Observability for PR-14: how many demands this store led, joined and answered from a fresh refill.
    var sourceDemandCounters: SourceDemandLedger.Counters { sourceDemandLedger.counters }
    var sourcesInFlight: Int { sourceDemandLedger.inFlightCount }

    private static func sourceDemandTimestampMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// Claims `[[urls]]` for one producer. The caller fetches only `grant.led`.
    ///
    /// `urls` are normalized with `OPMLParser.normalizeURL` and the grant's arrays are converted back to
    /// the normalized form, so every producer compares endpoints by the same identity.
    func claimSourceDemand(
        _ urls: [String],
        purpose: SourceDemandLedger.Purpose,
        freshnessWindowMs: Int64? = nil
    ) -> SourceDemandLedger.Grant {
        sourceDemandLedger.demand(
            urls.map { OPMLParser.normalizeURL($0) },
            purpose: purpose,
            atMs: Self.sourceDemandTimestampMs(),
            freshnessWindowMs: freshnessWindowMs
        )
    }

    /// Ends a claim. `outcomes` is the fetch result's per-source outcome map (keys are the raw source urls as the
    /// fetcher reports them); an endpoint whose outcome is `.failed` is not recorded as fresh, so the next demand
    /// retries it. The in-flight marks for `grant.led` are always cleared, including when `outcomes` is empty.
    func finishSourceDemand(
        _ grant: SourceDemandLedger.Grant,
        outcomes: [String: FeedFetchOutcome]
    ) {
        let succeeded = Set(outcomes.compactMap { url, outcome in
            outcome.isFailed ? nil : OPMLParser.normalizeURL(url)
        })
        sourceDemandLedger.finish(
            grant.led,
            atMs: Self.sourceDemandTimestampMs(),
            succeeded: succeeded
        )
    }

    nonisolated private static func activeCatalogSourceCount() -> Int {
        if let count = CatalogRuntime.activeManifest()?.sourceCount {
            return count
        }
        guard let url = Bundle.main.url(
            forResource: "catalog-manifest",
            withExtension: "json",
            subdirectory: "FeedEngine"
        ) ?? Bundle.main.url(
            forResource: "catalog-manifest",
            withExtension: "json"
        ),
        let data = try? Data(contentsOf: url),
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let count = object["source_count"] as? Int else { return 0 }
        return count
    }

    func configureStartupProgress(targetSourceCount: Int) {
        // Reverted: the bar and its percentage read this pair, and the chip beside them counts the
        // *catalogue total* (`FeedScreen` uses `max(startupTotalSourceCount, sourceCount)`), so pointing
        // the bar at the page criterion made it fill at three sources while the chip read "3/77,443".
        // Which denominators these two should use — catalogue total, or "enough for the first screen"
        // with a separate signal for releasability — is a surface decision, recorded in
        // `docs/release/1.0-checklist.md`, not something to improvise here.
        startupTargetSourceCount = max(1, min(Self.coldStartMinimumSourceCount, targetSourceCount))
        startupFetchedSourceCount = min(startupTargetSourceCount, startupSuccessfulSourceURLs.count)
        startupRunwayReady = startupFetchedSourceCount >= startupTargetSourceCount
        startupItemsReady = 0
        startupSeenItemIDs.removeAll()
    }

    func recordStartupFetchProgress(_ result: FeedFetchResult) {
        guard result.status == .success else { return }
        let normalizedURL = OPMLParser.normalizeURL(result.source.url)
        guard startupSuccessfulSourceURLs.insert(normalizedURL).inserted else { return }

        startupFetchedSourceCount = min(startupTargetSourceCount, startupSuccessfulSourceURLs.count)
        startupRecentSourceNames.append(result.source.title)
        startupRunwayReady = startupFetchedSourceCount >= startupTargetSourceCount
    }

    /// Build a useful first-session runway instead of returning as soon as a
    /// handful of prolific feeds produce many items. Distinct sources are the
    /// release criterion; item count is only the secondary buffer criterion.
    ///
    /// - Parameter totalDeadline: Optional wall-clock ceiling across ALL
    ///   chunked attempts. Without it, 8 chunks × 10s timeouts can hold the
    ///   first-install bootstrap for ~80s while the loading screen shows.
    private func fetchColdStartRunway(
        from sources: [FeedSource],
        totalDeadline: Date? = nil,
        minimumSuccessfulSources: Int? = nil,
        minimumItemCount: Int? = nil,
        chunkDeadline: Duration = .seconds(10),
        reportsProgress: Bool = true
    ) async -> FeedFetchBatch {
        // Don't burn 10+ seconds on chunked timeouts when offline.
        guard !networkMonitor.isKnownOffline else {
            Log.feed.info("fetchColdStartRunway skipped: offline")
            return FeedFetchBatch(
                items: [], fetchedSourceCount: 0, failedSourceCount: 0,
                emptySourceCount: 0, notModifiedCount: 0, throttledCount: 0,
                sourceOutcomes: [:]
            )
        }
        // Sort by preset multiplier so high-quality sources are fetched first
        let multipliers = presetMultipliers
        let sorted = sources.sorted { lhs, rhs in
            (multipliers[lhs.url] ?? 1.0) > (multipliers[rhs.url] ?? 1.0)
        }
        let targetSourceCount = max(
            1,
            min(Self.coldStartMinimumSourceCount, Set(sorted.map(\.url)).count)
        )
        if reportsProgress { configureStartupProgress(targetSourceCount: targetSourceCount) }
        var items: [FeedItem] = []
        var fetchedSourceCount = 0
        var failedSourceCount = 0
        var emptySourceCount = 0
        var statuses: [String: FeedFetchOutcome] = [:]
        var notModifiedCount = 0
        var throttledCount = 0

        for start in stride(from: 0, to: sorted.count, by: Self.coldStartFetchChunkSize) {
            // Honor the overall deadline across chunks — never let the
            // bootstrap run past it even when every chunk times out.
            if let totalDeadline, Date() >= totalDeadline { break }
            guard !Task.isCancelled else { break }
            let end = min(start + Self.coldStartFetchChunkSize, sorted.count)
            let chunk = Array(sorted[start..<end])
            let usefulSourceCount = Set(items.map(\.sourceURL)).count
            let remainingSources = max(1, targetSourceCount - usefulSourceCount)
            // Count what the caller actually needs. With a content type active, an early return on
            // "a screenful" can hand back a screenful of the *wrong* kind, and the filtered page is
            // then empty — measured: the podcast combo went from 4–5 cards to 0 after the speed-up.
            // Same distinction as `localOfActiveType` uses when deciding whether a fetch can defer.
            let relevantItems = self.activeContentType == .all
                ? items.count
                : items.filter { self.activeContentType.matches($0) }.count
            let remainingItems = max(1, Self.coldStartImmediateItemCount - relevantItems)
            // P1: the bootstrap leads its chunk; endpoints another producer is already refilling are joined,
            // and a chunk with nothing left to lead is answered by that producer instead of fetched again.
            let grant = claimSourceDemand(chunk.map(\.url), purpose: .bootstrap)
            let grantedURLs = Set(grant.led)
            let grantedChunk = chunk.filter {
                grantedURLs.contains($0.id)
            }
            guard !grantedChunk.isEmpty else { break }
            let result = await fetcher.fetchStarter(
                grantedChunk,
                maxConcurrent: min(48, chunk.count),
                // Stop a chunk at a *screenful* from a few publishers, not at the runway's
                // diversity target: with `coldStartFetchChunkSize = 240` equal to the measured source
                // count, the outer `totalDeadline` never fires (one chunk), so these two numbers plus
                // the soft internal deadline are the only brake — and ~100 sources/items each is why a
                // chunk ran 29.9 s. Speed comes from the item count; first-page diversity from the
                // source floor, so it stays at three rather than one.
                minimumSuccessfulSources: minimumSuccessfulSources ?? (self.activeContentType == .all
                    ? min(remainingSources, Self.coldStartMinimumPageSources, chunk.count)
                    : min(remainingSources, max(Self.coldStartMinimumPageSources, 6), chunk.count)),
                minimumItemCount: min(remainingItems, minimumItemCount ?? Self.coldStartImmediateItemCount),
                deadline: chunkDeadline,
                onProgress: { [weak self] result in
                    self?.recordStartupFetchProgress(result)
                }
            )
            finishSourceDemand(grant, outcomes: result.sourceOutcomes)
            items.append(contentsOf: result.items)
            fetchedSourceCount += result.fetchedSourceCount
            failedSourceCount += result.failedSourceCount
            emptySourceCount += result.emptySourceCount
            notModifiedCount += result.notModifiedCount
            throttledCount += result.throttledCount
            statuses.merge(result.sourceOutcomes) { _, newest in newest }

            if Self.coldStartRunwayIsUseful(items, targetSourceCount: targetSourceCount) {
                break
            }
        }

        return FeedFetchBatch(
            items: items,
            fetchedSourceCount: fetchedSourceCount,
            failedSourceCount: failedSourceCount,
            emptySourceCount: emptySourceCount,
            notModifiedCount: notModifiedCount,
            throttledCount: throttledCount,
            sourceOutcomes: statuses
        )
    }

    private func startFirstLaunchBootstrapIfNeeded() -> Task<Void, Never>? {
        guard !Settings.hasInitializedLanguageDefault else { return nil }
        let storedItemCount: Int
        do {
            storedItemCount = try db.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feed_item") ?? 0
            }
        } catch {
            // A failed count is not an empty database. Treating it as one would
            // rewrite the reader's language and filter preferences on an install
            // that already has content.
            Log.db.error("first-launch bootstrap refused: item count unreadable: \(error)")
            return nil
        }
        guard storedItemCount == 0 else { return nil }

        let language = Self.normalizedLanguageCode(
            Locale.current.language.languageCode?.identifier
        ) ?? "en"
        activeLanguages = [language]
        Settings.filterLanguages = [language]
        Settings.hasInitializedLanguageDefault = true
        let generation = filterGeneration
        let startedAt = Date()

        return Task { [weak self] in
            guard let self else { return }
            let sourcesStartedAt = Date()
            let sources = await Self.activeStarterSources(language: language)
            let sourcesMs = Int(Date().timeIntervalSince(sourcesStartedAt) * 1000)
            guard !Task.isCancelled, !sources.isEmpty else { return }

            // Keep bootstrap items eligible until the full registry replaces
            // this temporary source set a few moments later.
            if self.registry.sources.isEmpty {
                self.registry.sources = sources
                self.reservoir.sourceRegionMap = self.registry.regionMap
            }

            // The starter slice first: a few sources on their own short lane, published as soon as they
            // answer. This is what turns the cold start from "26 s of counter" into "content, then more
            // content" — the runway pass below still runs, and what it brings lands *behind* a page that is
            // already on screen instead of in front of an empty one.
            let starterStartedAt = Date()
            let starter = await self.fetchColdStartRunway(
                from: Array(sources.prefix(Self.coldStartStarterSourceCount)),
                totalDeadline: Date().addingTimeInterval(Self.coldStartStarterDeadline),
                // Two publishers or the budget, whichever comes first: one productive feed filling the
                // first page (19 cards from a single magazine, measured) reads as a broken app, so a slice
                // with a single provider is not worth publishing — the runway below owns first paint then.
                minimumSuccessfulSources: Self.coldStartStarterSourceFloor,
                minimumItemCount: Self.coldStartStarterItemFloor,
                // The lane's own brake, not the runway's: the soft deadline is what actually bounds a
                // chunk, and without it the slice ran until its source floor was met (measured 8,0 s
                // against a 4 s budget).
                chunkDeadline: .seconds(Self.coldStartStarterDeadline),
                reportsProgress: false
            )
            let starterProviders = Set(starter.items.map(\.sourceURL)).count
            if starterProviders >= Self.coldStartStarterSourceFloor,
               !Task.isCancelled,
               generation == self.filterGeneration {
                let starterPublished = await self.publishBootstrapSlice(starter.items, generation: generation)
                Log.feed.info(
                    "coldStart starter published: providers=\(starterProviders) sources=\(starter.fetchedSourceCount) items=\(starterPublished.count) visible=\(self.visibleItems.count) elapsed=\(Date().timeIntervalSince(startedAt), format: .fixed(precision: 3))s"
                )
            } else if !starter.items.isEmpty {
                Log.feed.info(
                    "coldStart starter skipped: providers=\(starterProviders)<\(Self.coldStartStarterSourceFloor) items=\(starter.items.count) — the runway owns first paint"
                )
                self.coldStartPendingItems = starter.items
            }

            // Bound the whole bootstrap: without a total deadline the
            // chunked 10s timeouts can block first paint for ~80s.
            let fetchStartedAt = Date()
            let result = await self.fetchColdStartRunway(
                from: sources,
                totalDeadline: Date().addingTimeInterval(15)
            )
            let fetchMs = Int(Date().timeIntervalSince(fetchStartedAt) * 1000)
            Log.feed.info("firstLaunchBootstrap stages: sourcesMs=\(sourcesMs) sources=\(sources.count) fetchMs=\(fetchMs) items=\(result.items.count)")
            guard !Task.isCancelled, generation == self.filterGeneration else { return }

            let targetSourceCount = min(Self.coldStartMinimumSourceCount, sources.count)
            let usefulSourceCount = Set(result.items.map(\.sourceURL)).count
            // The gate is stated over what can actually be *published*, not over the raw batch: an item the
            // active composition (content type, language, region, presets) drops is not a card, so a batch
            // that satisfies the numbers before filtering can still publish an empty page — the gate would
            // be measuring volume it cannot show.
            let publishableBootstrap = self.applyFilters(result.items)
            // Enough for the first screen is enough to publish. Withholding the whole batch until the
            // full source target is met is what starves first paint: measured on a clean install, the
            // bootstrap held 552 items from 15 sources back (`withheld: sources=15/100 items=552/100`)
            // and the page showed 13 items until the ~100-source threshold was reached — the "0/100"
            // the progress surface displays, and the reason a filter tap seconds after launch saw an
            // empty feed.
            guard Self.coldStartRunwayIsUseful(
                publishableBootstrap,
                targetSourceCount: targetSourceCount
            ) || Self.coldStartPageIsReady(publishableBootstrap)
              || publishableBootstrap.count >= Self.coldStartPublicationItemFloor else {
                self.coldStartPendingItems = result.items
                Log.feed.info(
                    "firstLaunchBootstrap withheld: sources=\(usefulSourceCount)/\(targetSourceCount) items=\(result.items.count)/\(targetSourceCount) publishable=\(publishableBootstrap.count)"
                )
                return
            }

            for (url, status) in result.sourceOutcomes {
                self.scheduler.recordFetch(sourceURL: url, outcome: status)
            }
            let appendStartedAt = Date()
            let actualNew = await self.publishBootstrapSlice(result.items, generation: generation)
            let publishHopMs = Int(Date().timeIntervalSince(appendStartedAt) * 1000)
            Log.feed.info("firstLaunchBootstrap append→flush: items=\(actualNew.count) appendHopMs=\(publishHopMs) reservoir=\(self.reservoir.reservoirCount) visible=\(self.visibleItems.count)")
            // Fill the screen *behind* the starter page. The flush only publishes when the page is empty,
            // so on the starter lane the runway's items would otherwise wait for a scroll that a reader
            // sitting on a six-card page has no reason to make.
            if self.visibleItems.count < Reservoir.pageSize,
               self.reservoir.reservoirCount > 0,
               generation == self.filterGeneration {
                self.applyUpdate(.append)
            }
            if generation != self.filterGeneration {
                Log.feed.info("firstLaunchBootstrap publication skipped: generation moved (\(generation) → \(self.filterGeneration))")
            }
            Log.feed.info(
                "firstLaunchBootstrap published: sources=\(result.fetchedSourceCount) items=\(actualNew.count) visible=\(self.visibleItems.count) elapsed=\(Date().timeIntervalSince(startedAt), format: .fixed(precision: 3))s generation=\(generation)"
            )
        }
    }

    /// Persist one cold-start batch and let it reach the page.
    ///
    /// Both the starter slice and the runway pass come through here, so the two cannot diverge in how a
    /// fetched batch becomes cards: persist, prefetch while the reservoir interleaves, append, flush, and
    /// settle the phase only for the generation that is still the composition in effect.
    @discardableResult
    private func publishBootstrapSlice(_ items: [FeedItem], generation: Int64) async -> [FeedItem] {
        let actualNew = await self.persistInSlices(items)
        guard !Task.isCancelled, !actualNew.isEmpty else { return [] }

        // Prefetch BEFORE enqueuing — downloads start while reservoir
        // processes interleaving/filtering, so images are cached by render time.
        self.throttledReservoirAppend(actualNew)
        await self.flushPendingReservoir()
        // A bootstrap that finishes after the user changed the composition must not force `.ready` over
        // the newer generation's `.preparing`: this runs outside the flush's guards, so it needs its own.
        // `generation` is the composition this run fetched under — captured before the first suspension.
        // Reading a fresh generation here and comparing it with itself made the guard tautological.
        if !self.visibleItems.isEmpty, generation == self.filterGeneration {
            display.setIsPreparingInitialRunway(false)
            display.setLoadingState(.idle)
            display.setFeedDisplayPhase(.ready(contextID: self.presentationEpoch))
        }
        return actualNew
    }

    // MARK: - Start (cold + warm)

    #if DEBUG
    /// The environment this launch's timings were measured in.
    ///
    /// Free space is not decoration: on this machine the *same* SQLite read took 24 894 ms with 1,4 GiB free
    /// and 128 ms with 2,7 GiB free (`[Reload] phases dbMs=…`), a factor of 194. A timing without the
    /// free-space figure beside it cannot be compared with any other run — including a run of the release
    /// bar on a different day. Debug only: reading free space for a log is not a use the App Store accepts.
    private func logPerformanceEnvironment() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        let important = values?.volumeAvailableCapacityForImportantUsage
            .map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "-"
        let available = values?.volumeAvailableCapacity
            .map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "-"
        let memory = ByteCountFormatter.string(
            fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .file
        )
        Log.feed.info("[PerfEnv] freeImportant=\(important) freeAvailable=\(available) physicalMemory=\(memory) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
    }
    #endif

    /// Publish the page a cold-start batch has earned, and end the initial runway.
    ///
    /// One path for the three places a cold start can conclude it has a page: the loop's page-ready break, the
    /// leftover batch after the loop, and the below-gate salvage. They shared a defect by not existing — the
    /// items were persisted, the run ended, and the surface declared `.empty` (measured: `pageReady=1` at
    /// 14:52:38 followed by `feedDisplayPhase: preparing → empty` and "No articles found for" at 14:53:07,
    /// with the 79 published items sitting in SQLite).
    private func publishColdStartPage(_ items: [FeedItem], reason: String) {
        let publishable = applyFilters(items)
        guard !publishable.isEmpty else { return }
        setVisibleItems(publishable)
        reservoirCount = reservoir.reservoirCount
        // The phase is **not** settled here: the publication is promoted asynchronously (cards must be
        // terminal), and `publishCards` is the code that knows whether a page actually arrived. Settling
        // `.ready` at this point claimed a page the reader could not see yet — and would hide a promotion
        // that produced nothing.
        Log.feed.info("cold start published \(reason): scheduled=\(publishable.count) — phase and page settle when the pipeline promotes the cards")
    }

    /// Wire the pipeline's late-artwork consumer.
    ///
    /// The coordinator refreshes its own render-ready entry when artwork finally resolves; that entry is
    /// only republished on the next composition, which on a stalled or finished feed never comes. This
    /// handler heals the card that is already on screen instead.
    private func installMediaUpgradeHandler() {
        let coordinator = preparationCoordinator
        Task { [weak self] in
            await coordinator?.setMediaUpgradeHandler { [weak self] card in
                self?.healPublishedMedia(card)
            }
        }
    }

    /// Give one published card the artwork that arrived after its deadline.
    ///
    /// `FeedDisplayState.healPublishedMedia` is the gate: it refuses unless the card's layout is
    /// unchanged, so this can never grow a hero slot under a reader mid-scroll — it only fills a frame
    /// that was already reserved.
    private func healPublishedMedia(_ card: PreparedFeedCard) {
        guard currentMode == .main else { return }
        var stamped = card
        stamped.item.stamp(readItemIDs: readItemIDs, bookmarkItemIDs: bookmarkedItemIDs)
        let presentation = FeedCardPresentation(
            from: stamped,
            isRead: stamped.item.isRead,
            isBookmarked: stamped.item.isBookmarked
        )
        var cacheKey: String?
        if case .image(let renderImage) = stamped.media { cacheKey = renderImage.cacheKey }
        if display.healPublishedMedia(presentation, cacheKey: cacheKey) {
            Log.feed.info("[Media] healed published card item=\(card.item.id)")
        }
    }

    /// Set language default on first launch — only applies when no
    /// persisted language filter was restored before it.
    private func applyLanguageDefaultIfNeeded() {
        guard !Settings.hasInitializedLanguageDefault else { return }
        if let lang = Locale.current.language.languageCode?.identifier {
            let availableLangs = Self.normalizedLanguageSet(registry.sources.compactMap(\.language))
            if availableLangs.contains(lang) {
                activeLanguages = [lang]
                persistFilters()
            }
        }
        Settings.hasInitializedLanguageDefault = true
    }

    /// One-time startup: parse OPML, start the network monitor, hydrate from
    /// SQLite, and kick off the first fetch.
    /// Idempotent — calling it again (e.g. the view reappearing) is a no-op;
    /// use `refreshNow()` to pull fresh content after startup.
    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        installMediaUpgradeHandler()
        #if DEBUG
        logPerformanceEnvironment()
        #endif
        // What the app actually sees in `Settings`, before anything can clear it: a filter that never reaches
        // `restoreFilters` (because it was never visible here) and one that is cleared by the restore are
        // different defects with the same symptom — an unfiltered feed and no explanation.
        Log.feed.info("[FilterPersist] taxonomyNodes=\(Settings.filterTaxonomyNodes.count) languages=\(Settings.filterLanguages.count) type=\(Settings.filterContentType) autoExpire=\(Settings.filterAutoExpire ? 1 : 0) setAt=\(Settings.filterSetAt)")
        display.setLoadingState(.initial)
        display.setIsPreparingInitialRunway(true)
        startupFetchedSourceCount = 0
        startupTargetSourceCount = Self.coldStartMinimumSourceCount
        startupTotalSourceCount = Self.activeCatalogSourceCount()
        startupRecentSourceNames = []
        startupRunwayReady = false
        startupSuccessfulSourceURLs.removeAll(keepingCapacity: true)
        FeedMetrics.event("Backend.start")
        networkMonitor.start()

        // Start the image retry queue — processes items whose images
        // failed during initial pipeline resolution.
        await imageResolutionQueue.configure(delegate: self)

        // Source health + HTTP validators were deferred out of init; load
        // them before any fetch scheduling begins. The GRDB read runs off
        // the main actor.
        await loadSourceHealth()

        // A persisted collection is already a complete source allowlist. Build
        // it before touching the bundled catalogue so a retained personal feed
        // can paint from SQLite while OPML/taxonomy startup continues.
        activePreset = Settings.activePreset
        // With the gate closed the runtime runs the Main Feed, and this store prepares no page for it. The rest
        // of the launch still runs: the surfaces this store serves need it.
        let legacyOwnsMainFeedPage = !LegacyAcquisitionGate.isClosed
        if legacyOwnsMainFeedPage {
            // Phase 1: what the legacy lane can put on screen before the catalogue is ready — the whole point
            // of its ordering, since the cached page is published first and re-stamped as the rest of the
            // launch completes. Phase 2 is at the end of the launch, once the state it needs is in.
            if case .collection(let collectionID, _) = activePreset {
                await rebuildPresetMultipliers(for: activePreset)

                // Taxonomy needs the catalogue before it can be restored safely.
                // Every other persisted overlay is independent, so restore those
                // now and apply them to the cache-only first paint as usual.
                if Settings.hasInitializedLanguageDefault,
                   Settings.filterTaxonomyNodes.isEmpty,
                   case .collection(let currentID, _) = activePreset,
                   currentID == collectionID {
                    restoreFilters()
                    do {
                        try await hydrateCollectionPresetFromCache(collectionID: collectionID)
                        if !visibleItems.isEmpty {
                            display.setIsPreparingInitialRunway(false)
                            display.setLoadingState(.idle)
                            display.setFeedDisplayPhase(.ready(contextID: presentationEpoch))
                        }
                    } catch {
                        Log.feed.error("early collection preset cache hydration failed: \(error)")
                    }
                }
            } else if activePreset.collectionID == nil,
                      !activePreset.isSmartFeed,
                      !activePreset.isLastClicked,
                      !activePreset.isCuratedFeed {
                // The same rule, for the common feed, and it is the case that
                // actually needs it: a warm install already holds a valid page in
                // SQLite plus a ~14 KB `visible-page-cache.json`, yet that page was
                // only published after the OPML parse (118 bundled files, ~26 MB
                // parse cache), the taxonomy load or build (~8.8 MB cache), the
                // filter restore, the read state and the bookmarks. Measured on a
                // warm simulator container: first content at ~23 s, against the
                // release target of one second for a *local* page.
                //
                // Restoring the persisted filters first is exactly what makes the
                // cached page's composition match the one now in effect — the
                // filters and the cache are both written from `Settings`, so they
                // agree by construction. Taxonomy-node filters are the exception:
                // they can only be validated once the taxonomy exists, so that case
                // keeps the old order and simply waits. Scoring multipliers are not
                // rebuilt here: the cached page needs filters, not ranking, and the
                // existing call later in `start()` stays the only writer.
                if Settings.filterTaxonomyNodes.isEmpty {
                    restoreFilters()
                    await loadReadState()
                    reservoir.readItemIDs = consumedItemIDs
                    bookmarkedItemIDs = await bookmarkStore.allBookmarkedItemIDsAsync()
                    // Publish before the catalogue finishes. The rest of `start()` no longer finds an empty feed, so the
                    // restored items are kept and only re-stamped once the full registry, taxonomy and read state are in —
                    // the page never goes back to the waiting screen.
                    await restorePreparedPageIfAny(generation: filterGeneration, reason: "launch")
                }
            }

            // On the first installation the full OPML registry and taxonomy still
            // need to be reconstructed. Start a small, language-matched network
            // race from the bundled compiled catalog while that CPU work runs so
            // first content is not serialized behind thousands of OPML files.
            if activePreset.collectionID == nil, !activePreset.isSmartFeed {
                firstLaunchBootstrapTask = startFirstLaunchBootstrapIfNeeded()
            }
        }

        let endOPMLMetric = FeedMetrics.beginInterval("OPML.load")
        await registry.loadCatalogue(adding: storedAddedSources())
        // The runtime's first page waits for the filters. Only a saved topic needs the taxonomy to be
        // validated, so every other launch settles them here rather than after the taxonomy is built.
        if !legacyOwnsMainFeedPage, Settings.filterTaxonomyNodes.isEmpty {
            restoreFilters()
            applyLanguageDefaultIfNeeded()
            turnOnCountriesOfChosenLanguages()
            hasSettledFilters = true
        }
        startupTotalSourceCount = registry.sourceCount
        // Dynamic target: the progress bar denominator reflects the actual
        // number of enabled sources, not a hardcoded 100. Capped at 100
        // so the loading screen never over-promises. When fewer sources
        // are enabled, the bar fills faster and shows accurate progress.
        startupTargetSourceCount = max(1, min(Self.coldStartMinimumSourceCount, registry.enabledSources.count))
        endOPMLMetric()
        FeedMetrics.event("OPML.sourceCount", "count=\(self.registry.sources.count)")
        FeedMetrics.memory("afterOPML")
        reservoir.sourceRegionMap = registry.regionMap

        let endTaxonomyMetric = FeedMetrics.beginInterval("Taxonomy.build")
        await TaxonomyStore.shared.build(
            from: registry.sources,
            sharedCountrySourceURLs: registry.sharedCountrySourceURLs
        )
        endTaxonomyMetric()
        FeedMetrics.event(
            "Taxonomy.objectCounts",
            "nodes=\(TaxonomyStore.shared.flatIndex.count) sources=\(self.registry.sources.count)"
        )
        FeedMetrics.memory("afterTaxonomy")

        // Invalidate taxonomy filter cache after rebuild
        cachedTaxonomyNodeIDs = []
        cachedTaxonomyShape = -1
        cachedTaxonomyFeedURLs = []

        // Restore persisted filters FIRST so the first render shows
        // correctly filtered content, not a flash of unfiltered items.
        restoreFilters()

        // Restore the active preset and rebuild scoring multipliers.
        // Must happen after registry is populated but before first fetch.
        activePreset = Settings.activePreset
        if activePreset.isCollection || activePreset.isCuratedFeed {
            // Collection presets must populate their allowlist; Curated Feeds
            // must restore their language lens and learned multipliers before
            // the first SQLite paint.
            await rebuildPresetMultipliers()
        } else {
            Task { await rebuildPresetMultipliers() }
        }

        applyLanguageDefaultIfNeeded()
        turnOnCountriesOfChosenLanguages()
        hasSettledFilters = true

        let endReadStateMetric = FeedMetrics.beginInterval("ReadState.load")
        await loadReadState()
        endReadStateMetric()
        reservoir.readItemIDs = consumedItemIDs
        // Async variant — the synchronous GRDB read used to block the
        // main actor during startup.
        bookmarkedItemIDs = await bookmarkStore.allBookmarkedItemIDsAsync()
        startSmartFeedMaintenance(initialDelay: 30)

        // Maintenance is deliberately outside the startup runway. On a fresh
        // database even VACUUM can contend with ingestion and delay first paint.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            await self?.performLightExpurgo()
        }
        Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            await self?.performHeavyMaintenance()
        }

        // Everything below is the Main Feed page and nothing else: the late cached-page restore, the
        // collection/last-clicked/smart-feed branches, the cold-start bootstrap with its whole-catalogue
        // deadlines, the slow-drip refresh, the coverage mining, and the watchdog that settles the page's
        // phase. Everything a surface still needs has already run — the catalogue, the taxonomy, the filters,
        // the preset multipliers, the read state, the bookmarks and the database
        // maintenance.
        //
        // So this is the same statement as above, at the phase boundary the interleaving forced: the last
        // part of the launch a launching app needs is done, and the rest is a page. With the gate closed it
        // is not built (contract P1.2).
        guard legacyOwnsMainFeedPage else {
            await loadStoredSelection()
            return
        }

        // Warm start: collection presets can address sources that are absent
        // from the bundled registry, so hydrate their exact member URLs instead
        // of sampling the global SQLite candidate window first. Both paths feed
        // the same reservoir and apply the same user filters.
        //
        // Fast-restore: if a cached first page exists from a previous launch,
        // publish it immediately via the legacy path so the UI paints before
        // SQLite or the card-preparation pipeline complete. The async pipeline
        // replaces the cached items with fresh cards later. Using the legacy
        // display.setVisibleItems directly (not the prepared-pipeline-gated
        // setVisibleItems) ensures instant paint — CachedAsyncImage handles
        // images until the coordinator produces terminal cards.
        let endReservoirLoadMetric = FeedMetrics.beginInterval("Reservoir.load")
        // Mode-blind restore guard: the page cache only ever holds MAIN
        // mode content. Smart/last-clicked/collection/curated presets must
        // not paint the main-feed cache and then skip their own loading.
        if visibleItems.isEmpty,
           !activePreset.isSmartFeed,
           !activePreset.isLastClicked,
           activePreset.collectionID == nil,
           !activePreset.isCuratedFeed,
           let cached = await display.restoreCachedPage() {
            let stamped = await applyFiltersAsync(cached.items)
            let cards = await PreparedPageRestoration.cards(for: stamped, projection: cached.cards,
                                                            mediaAssets: mediaAssetStore)
            display.publishCards(cards, items: stamped,
                                 readItemIDs: readItemIDs,
                                 bookmarkItemIDs: bookmarkedItemIDs,
                                 isAppend: false,
                                 mediaCacheKeys: Self.restoredMediaKeys(cached.cards))
            let withMedia = cards.filter { if case .image = $0.media { return true }; return false }.count
            Log.feed.info("restored cached page (late): items=\(stamped.count) withMedia=\(withMedia) generation=\(cached.generation)")
        }
        if let smartFeedID = activePreset.smartFeedID, visibleItems.isEmpty {
            await openSmartFeed(id: smartFeedID)
        } else if activePreset.isLastClicked, visibleItems.isEmpty {
            await loadLastClickedFeed()
        } else if let collectionID = activePreset.collectionID,
           presetSourceFilter != nil,
           visibleItems.isEmpty {  // skip if early-collection path already painted
            do {
                try await hydrateCollectionPresetFromCache(collectionID: collectionID)
            } catch {
                Log.feed.error("collection preset cache hydration failed: \(error)")
            }
        } else if visibleItems.isEmpty {
            await reloadFromSQLite()
        } else {
            // The parallel first-launch bootstrap may already have published a
            // page. Keep its stable IDs/order and only apply the now-complete
            // registry plus read/bookmark state.
            setVisibleItems(await applyFiltersAsync(visibleItems))
            reservoirCount = reservoir.reservoirCount
            // A restored page is a page, not the whole feed — and nothing on this path hydrates the reservoir
            // from SQLite. A thin restore therefore left the reader with whatever the cache happened to hold:
            // the first scroll (or the first filter change) had nothing local to append and went to the network
            // with thousands of matching rows on disk. Measured: filters `[es]` showed **1 card for 45 s** while
            // `feed_item` held 413 Spanish rows. Only a thin page pays for the reload, and it merges into what
            // is displayed (the display keeps the shown order and appends what the batch adds).
            if self.visibleItems.count < Reservoir.pageSize {
                Log.feed.info("thin restored page (\(self.visibleItems.count) < \(Reservoir.pageSize)): reloading the supply from SQLite in the background")
                Task { [weak self] in
                    guard let self else { return }
                    await self.reloadFromSQLite()
                }
            }
        }
        endReservoirLoadMetric()
        if !visibleItems.isEmpty {
            display.setIsPreparingInitialRunway(false)
            FeedMetrics.event("FirstVisibleItems", "count=\(visibleItems.count)")
            FeedMetrics.memory("afterFirstVisible")
            display.setLoadingState(.idle)
            // Phase must flip to .ready right here — the prepared pipeline's
            // card publish may still be in flight, and the loading screen
            // must not linger on .preparing while the network fetch fills
            // in behind (cached page / SQLite first paint).
            display.setFeedDisplayPhase(.ready(contextID: presentationEpoch))
            // Warm-up image resolution/prefetch (no-ops when prepared pipeline is active).
            resolveArticleImagesInBackground(visibleItems)
        }

        // Collection presets own an explicit source set, including personal
        // sources that do not exist in (or depend on) the enabled catalogue.
        // Cache hydration above owns first paint; refresh the same members
        // asynchronously without holding FeedLoader.start() open.
        if presetSourceFilter != nil,
           case .collection(let cid, _) = activePreset {
            display.setLoadingState(visibleItems.isEmpty ? .initial : .idle)
            let capturedPreset = activePreset
            let capturedGen = presetGeneration
            progressiveFetchTask = Task { [weak self] in
                guard let self else { return }
                await self.loadCollectionPresetFeed(
                    collectionID: cid,
                    expectedPreset: capturedPreset,
                    expectedGeneration: capturedGen
                )
            }
            return
        }
        if activePreset.isLastClicked {
            display.setIsPreparingInitialRunway(false)
            display.setLoadingState(.idle)
            // Empty preset load must settle the phase — otherwise the
            // loading screen stays on .preparing forever.
            if visibleItems.isEmpty {
                display.setFeedDisplayPhase(.empty(contextID: presentationEpoch))
            }
            return
        }
        if activePreset.isSmartFeed {
            display.setIsPreparingInitialRunway(false)
            display.setLoadingState(.idle)
            // Empty smart feed with no cache — settle the phase explicitly.
            if visibleItems.isEmpty {
                display.setFeedDisplayPhase(.empty(contextID: presentationEpoch))
            }
            return
        }

        guard !registry.enabledSources.isEmpty else {
            display.setIsPreparingInitialRunway(false)
            display.setLoadingState(.idle)
            if visibleItems.isEmpty {
                display.setFeedDisplayPhase(.empty(contextID: presentationEpoch))
            }
            return
        }

        // A warm cache can render immediately. A gated cold start stays in its
        // preparation state until the 100-source runway is actually ready;
        // showing "no articles" while useful collection is in flight is false.
        display.setLoadingState(visibleItems.isEmpty ? .initial : .idle)

        // Offline fast path: skip the cold-start network loop entirely when
        // connectivity is already KNOWN to be unavailable. Each fetch attempt
        // wastes 7–10 seconds on timeouts, and with the bootstrap await the
        // loading screen can persist for 35–45 seconds before hitting the
        // 30-second deadline. Going straight to empty/cached state gives the
        // user a responsive UI immediately.
        //
        // hasReceivedFirstPath gates the gate: NWPathMonitor's first path
        // callback is asynchronous, so isConnected == false before it fires
        // means "unknown", not "offline". An online launch that hits this
        // check before the callback would be misclassified as offline and
        // sent straight to .empty with no recovery.
        if networkMonitor.isKnownOffline && visibleItems.isEmpty {
            display.setIsPreparingInitialRunway(false)
            display.setLoadingState(.idle)
            display.setFeedDisplayPhase(.empty(contextID: presentationEpoch))
            Log.feed.info("cold start skipped: offline, no cached content")
            return
        }

        progressiveFetchTask = Task {
            await self.firstLaunchBootstrapTask?.value
            self.firstLaunchBootstrapTask = nil

            // A populated warm cache or the first-launch bootstrap already
            // owns first paint. Otherwise keep collecting distinct providers;
            // never fall through to the normal progressive path with a thin
            // four- or five-source sample.
            //
            // First attempt: fast deadline (12s) for first paint. Subsequent
            // attempts: full deadline for runway depth. This gets content on
            // screen quickly while background fills build the buffer.
            //
            // Connectivity check inside the loop: if the network drops mid-startup,
            // stop burning time on doomed fetch attempts.
            var coldStartAttempts = 0
            /// The best publishable batch the run has seen. Kept because the page it earns must not depend on
            /// the batch still being in memory when the deadline fires: measured, 89 fetched / 49 publishable
            /// items were persisted, `pageReady` was 0 (the active language filter collapsed the providers),
            /// and the terminal verdict declared "no publishable supply" with those 49 items in SQLite.
            var coldStartPublishable: [FeedItem] = []
            let firstPaintDeadline = Date().addingTimeInterval(12)
            let runwayDeadline = Date().addingTimeInterval(30)
            while self.visibleItems.isEmpty,
                  self.reservoir.reservoirCount == 0,
                  coldStartAttempts < 4,
                  Date() < runwayDeadline,
                  !self.networkMonitor.isKnownOffline {
                coldStartAttempts += 1
                // First attempt: quick deadline via modified fetchNextBatch path
                await self.fetchNextBatch()
                // fetchNextBatch returns immediately when searching;
                // only count real network attempts against the limit.
                if self.isSearching { coldStartAttempts -= 1 }
                // After first paint, bail the tight loop and let progressive
                // fetch fill the runway in background.
                if !self.visibleItems.isEmpty { break }
                // Publish the moment a page exists. The batch is already fetched and the loop's own gate is
                // currently the only thing that would act on it — two full network rounds later (measured:
                // the reader waited ~36 s of rounds with 39 publishable items in hand).
                if !self.coldStartPendingItems.isEmpty {
                    let publishableNow = self.applyFilters(self.coldStartPendingItems)
                    if publishableNow.count >= Self.coldStartPublicationItemFloor {
                        let persisted = await self.persistInSlices(self.coldStartPendingItems)
                        self.coldStartPendingItems.removeAll()
                        let persistedPublishable = self.applyFilters(persisted)
                        coldStartPublishable = persistedPublishable.isEmpty ? publishableNow : persistedPublishable
                        publishColdStartPage(coldStartPublishable, reason: "the first publishable page (\(publishableNow.count) items)")
                        return
                    }
                }
                // If first paint missed the 12s window, keep trying — but only a **complete page** ends the loop.
                if Date() > firstPaintDeadline, coldStartAttempts >= 2, !self.coldStartPendingItems.isEmpty {
                    // Persist everything gathered, not just the visible prefix: those items are
                    // already fetched, and discarding them threw away ~532 of a 552-item batch. The
                    // page only needs a prefix; storage wants all of it.
                    let pending = self.coldStartPendingItems
                    let persisted = await self.persistInSlices(pending)
                    self.coldStartPendingItems.removeAll()
                    // Same unit as the gate itself: what counts is the publishable set, not the raw batch.
                    let publishable = self.applyFilters(persisted)
                    coldStartPublishable = publishable
                    let pageReady = Self.coldStartPageIsReady(publishable)
                    Log.feed.info("cold start persisted pending: items=\(persisted.count)/\(pending.count) publishable=\(publishable.count) pageReady=\(pageReady ? 1 : 0) after deadline")
                    // A page's worth of publishable items ends the run **and is published here**. What the
                    // release review made immutable is the *publication* — a full page published once, never
                    // grown underneath the reader — so the item floor is the publication condition; the
                    // provider floor above is the breadth goal that decides whether to keep fetching. Breaking
                    // with the items only in SQLite is how a page-ready cold start still ended on
                    // "No articles found for" (measured: `pageReady=1` at 14:52:38, then `preparing → empty`).
                    if publishable.count >= Self.coldStartPublicationItemFloor {
                        publishColdStartPage(publishable, reason: "the persisted batch (\(publishable.count) publishable, \(pageReady ? "page-ready" : "below the provider floor"))")
                        return
                    }
                }
            }
            // Review P0.3 — a partial page is never *grown* underneath the reader: the publication gate is
            // "a complete page", never "the reservoir has something". What the verdict must not do is claim
            // there is nothing when there is: `.empty` means "preparation finished and confirmed zero
            // results", and the measured run declared it while 70 fetched items were already persisted —
            // the reader saw "No articles found for…" for the last 18 s of a 54 s cold start.
            if self.visibleItems.isEmpty, !self.coldStartPendingItems.isEmpty {
                let pending = self.coldStartPendingItems
                let persisted = await self.persistInSlices(pending)
                self.coldStartPendingItems.removeAll()
                let publishable = self.applyFilters(persisted)
                coldStartPublishable = publishable
                let pageReady = Self.coldStartPageIsReady(publishable)
                Log.feed.info("cold start persisted leftover: items=\(persisted.count)/\(pending.count) publishable=\(publishable.count) pageReady=\(pageReady ? 1 : 0)")
                if publishable.count >= Self.coldStartPublicationItemFloor {
                    publishColdStartPage(publishable, reason: "the leftover batch (\(publishable.count) publishable)")
                    return
                }
            }
            guard !self.visibleItems.isEmpty || Self.coldStartPageIsReady(self.reservoir.visibleItems) else {
                display.setIsPreparingInitialRunway(false)
                // Prefer the live reservoir; fall back to the best publishable batch the run saw, which is the
                // one that was persisted. Without the fallback the verdict claimed "no publishable supply"
                // while 49 such items sat in SQLite (measured 14:56:00).
                let salvaged = self.reservoir.visibleItems.isEmpty ? coldStartPublishable : self.reservoir.visibleItems
                // A screenful counts as a page here — see `coldStartPublicationItemFloor`. Publishing one item
                // and letting the next batch append nineteen is what the release review forbids; publishing a
                // screen and growing it at the end is what every load-more in this app already does.
                if salvaged.count >= Self.coldStartPublicationItemFloor {
                    publishColdStartPage(salvaged, reason: "a below-gate salvage of \(salvaged.count) items")
                    return
                }
                display.setLoadingState(.idle)
                // Nothing publishable for *this composition* and the runway is over: that is a confirmed
                // zero for the composition, which is what `.empty` states. Keying this on `totalFetched`
                // was wrong — the network returning items says nothing about whether any of them can be
                // shown. The background refill below replaces the surface if it later finds content.
                display.setFeedDisplayPhase(.empty(contextID: self.presentationEpoch))
                Log.feed.info("cold start withheld: no publishable supply for this composition after \(coldStartAttempts) attempts (30 s deadline) fetched=\(self.totalFetched) reservoir=\(self.reservoir.reservoirCount)")
                if self.reservoir.reservoirCount < Reservoir.progressiveFillTarget {
                    await progressiveFetch()
                }
                return
            }
            // Bulk-fill only when the local runway is genuinely shallow. A
            // warm reservoir should stay quiet while the user starts reading.
            if self.reservoir.reservoirCount < Reservoir.progressiveFillTarget {
                await progressiveFetch()
            } else {
                Log.feed.info("progressiveFetch skipped: runway=\(self.reservoir.reservoirCount)")
            }
            guard !Task.isCancelled else { return }
            self.startCoverageMining(generation: self.filterGeneration)
        }

        // Slow-drip background refresh — keeps the database
        // fed with fresh content continuously while the app is in foreground.
        startBackgroundRefresh()

        // Startup watchdog: if the phase never left .preparing, force the
        // transition so the loading screen can never linger forever. Fires
        // when loadingState is .idle (a publish raced ahead of the phase
        // transition, or a preset path forgot to settle it) AND when the
        // pipeline stalls in .initial without runway preparation running.
        //
        // A page on screen is always an answer, so it settles `.ready`. An
        // *empty* page is only an answer once the runway has stopped preparing
        // one: a transient clear during a rebuild leaves loadingState .idle with
        // nothing visible, and settling `.empty` there is what put "No sources
        // enabled" on screen while the catalogue was still loading.
        if case .preparing = display.feedDisplayPhase,
           display.loadingState == .idle
                || (display.loadingState == .initial && !isPreparingInitialRunway) {
            // A page on screen is always an answer, so it settles `.ready`. An
            // *empty* page is only an answer once the runway has stopped preparing
            // one: a transient clear during a rebuild leaves loadingState .idle with
            // nothing visible, and settling `.empty` there is what put "No sources
            // enabled" on screen while the catalogue was still loading.
            let hasPage = !display.visibleItems.isEmpty
            if hasPage || !isPreparingInitialRunway {
                display.setFeedDisplayPhase(hasPage
                    ? .ready(contextID: presentationEpoch)
                    : .empty(contextID: presentationEpoch))
                Log.feed.warning("startup watchdog: forced phase out of .preparing")
            }
        }
    }

    /// The sources the reader brought, as `user.sqlite` has them.
    private func storedAddedSources() -> [FeedSource] {
        // One-time migration from legacy JSON to SQLite
        userRepo.migrateImportedSourcesFromJSONIfNeeded()
        do {
            return try userRepo.loadImportedSources()
        } catch {
            Log.import_.error("Failed to restore imported sources: \(error)")
            return []
        }
    }

    /// Rebind runtime consumers after a verified managed snapshot is activated.
    /// Feed items, bookmarks, history, collections, and user-imported sources
    /// live outside the managed catalog and are deliberately preserved.
    func reloadActiveCatalogAfterUpdate() async {
        let importedSources = registry.addedSources
        await registry.loadFromOPML(adding: importedSources)

        reservoir.sourceRegionMap = registry.regionMap
        await TaxonomyStore.shared.build(
            from: registry.sources,
            sharedCountrySourceURLs: registry.sharedCountrySourceURLs
        )
        cachedTaxonomyNodeIDs = []
        cachedTaxonomyShape = -1
        cachedTaxonomyFeedURLs = []
        startupTotalSourceCount = registry.sourceCount
        searchEngine.replaceCatalog(at: CatalogRuntime.activeCatalogURL())

        setFilter(
            region: activeRegion,
            nodeIDs: activeNodeIDs,
            type: activeContentType,
            languages: activeLanguages
        )
        FeedMetrics.event(
            "CatalogUpdate.reloaded",
            "sources=\(registry.sourceCount) revision=\(CatalogRuntime.activeManifest()?.revision ?? 0)"
        )
    }

    /// The same sources in a file built again: the search must leave the old file, which is no longer on the disk.
    func reopenCatalogForSearch() {
        searchEngine.replaceCatalog(at: CatalogRuntime.activeCatalogURL())
    }

    // MARK: - UI Pipeline
    /// All visibleItems writes route through this single pipeline.
    /// Category‑A triggers (.flush) cancel everything; scroll/fetch/trim
    /// chain behind the current task so only one actor mutates the UI.
    private enum FeedUIUpdate {
        case flush(
            forceFetch: Bool = false,
            skipRead: Bool = false,
            skipNetworkFetch: Bool = false,
            generation: Int64 = 0
        )
        case append         // Move from reservoir → visible (scroll)
        case refresh(generation: Int64 = 0)  // Sync visible from reservoir (after fetch)
        case trim(Int, generation: Int64 = 0)      // Trim buffer with currentVisibleIndex
        case replace([FeedItem])  // Full replace (search, toggle)
    }
    /// Single writer for `visibleItems`. Every mutation routes through here.
    /// Stamps each item with isRead/isBookmarked so views don't observe the
    /// global sets directly — reading one item won't invalidate all cards.
    /// Increments `visibleItemsGeneration` so FeedLoader caches invalidate reliably.


    /// Persist a batch in slices. `persistFetchedItems` is all-or-nothing — one language-resolution
    /// mismatch drops the entire call — so handing a cold-start batch of ~550 items to it is strictly
    /// more fragile than the 20-item path it replaced. Slicing keeps one bad row from discarding the
    /// work, which is the whole point of persisting it instead of throwing it away.
    @discardableResult
    private func persistInSlices(_ items: [FeedItem]) async -> [FeedItem] {
        var persisted: [FeedItem] = []
        for start in stride(from: 0, to: items.count, by: Self.coldStartPersistChunk) {
            let slice = Array(items[start..<min(start + Self.coldStartPersistChunk, items.count)])
            persisted.append(contentsOf: await persistFetchedItems(slice))
        }
        // New supply means the feed is not at its end any more, whatever it said before.
        if !persisted.isEmpty { hasReachedTheEnd = false }
        return persisted
    }


    /// Rebuild the presentations of a restored page from their persisted media projection, decoding
    /// through the same store the pipeline uses. The restored card then carries the very image the
    /// pipeline would publish for it, so the first prepared batch is not a visible change — which is
    /// the whole point: the page the reader sees first is the page they keep.
    ///
    /// The rule mirrors `CardPreparationCoordinator.decodeToRenderReady`: an image means a hero slot,
    /// and a card without its image must never take one.
    /// Ordered fingerprint of a published page: `id|layout|hasMedia` per card, joined. Used to prove
    /// that the page restored from cache and the pipeline's own first batch are the *same* page, which
    /// is what "the reader sees the page they keep" means. `FeedCardPresentation` itself cannot be
    /// compared: it carries `preparedAt: Date`, so `Equatable` is never equal across publications.
    private func pageFingerprint(_ cards: [FeedCardPresentation], prefix: Int) -> String {
        let parts = cards.prefix(prefix).map { card -> String in
            let layout: String
            switch card.layout {
            case .hero: layout = "hero"
            case .thumbnail: layout = "thumb"
            case .textOnly: layout = "text"
            }
            let hasMedia: String
            if case .image = card.media { hasMedia = "img" } else { hasMedia = "no" }
            return "\(card.item.id)|\(layout)|\(hasMedia)"
        }
        return parts.joined(separator: ",")
    }

    /// The media identity of a restored page: itemID → cache key, taken from the persisted projection.
    ///
    /// `publishCards` *replaces* `visibleCardCacheKeys` with what it is handed, so a restore that hands it nothing
    /// leaves the display believing no card on the page has an image — and the next write then persists cards that
    /// carry media with no way to rebuild it. Measured on a warm reopen: `page[restore] items=20 withMedia=17`
    /// followed by `page[cache] write sig=filtered items=20 cards=20 mediaKeys=0`, i.e. the launch after that got a
    /// page of placeholders where this one had images.
    nonisolated static func restoredMediaKeys(
        _ projection: [FeedDisplayState.CachedCardMedia]?
    ) -> [String: String] {
        (projection ?? []).reduce(into: [String: String]()) { keys, entry in
            guard let key = entry.cacheKey else { return }
            keys[entry.itemID] = key
        }
    }

    /// Elapsed milliseconds since `start`, for the reload phase line: the filtered composition is the
    /// biggest remaining wait, and "23 s" is not actionable without knowing which phase owns it.
    private nonisolated static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock().now - start
        return Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Publish the prepared page for the **current** composition from disk, if the repository holds one.
    ///
    /// One lookup serves both entry points, because the page cache is keyed by the composition signature (review P0.2):
    ///   * the launch path (`start()`), so a warm reopen paints the prepared page before the catalogue parses;
    ///   * the filter-change path (`setFilter`), so a context that was prepared before switches **without the network** —
    ///     the `filter tap → composição local → feed` step review P1.2 asks for, taken before the debounced reload and
    ///     its network work even start.
    ///
    /// Contract: publishes only a non-empty composition whose generation is still current, settles `.ready` (publishing
    /// alone does not leave `.preparing` while `loadingState == .refreshing`), and returns whether it published. Cards go
    /// through the same filter pass and the same persisted-media restoration as the launch path, so a restored page can
    /// never show an item the active filter excludes.
    @discardableResult
    private func restorePreparedPageIfAny(generation: Int64, reason: String) async -> Bool {
        guard let cached = await display.restoreCachedPage(filterSignature: pageCacheSignature),
              generation == filterGeneration else { return false }
        let stamped = await applyFiltersAsync(cached.items)
        guard generation == filterGeneration, !stamped.isEmpty else { return false }
        let cards = await PreparedPageRestoration.cards(for: stamped, projection: cached.cards,
                                                        mediaAssets: mediaAssetStore)
        guard generation == filterGeneration else { return false }
        display.publishCards(cards, items: stamped,
                             readItemIDs: readItemIDs,
                             bookmarkItemIDs: bookmarkedItemIDs,
                             isAppend: false,
                             mediaCacheKeys: Self.restoredMediaKeys(cached.cards))
        display.setIsPreparingInitialRunway(false)
        display.setLoadingState(.idle)
        display.setFeedDisplayPhase(.ready(contextID: presentationEpoch))
        let withMedia = cards.filter { if case .image = $0.media { return true }; return false }.count
        Log.feed.info("page[restore] items=\(stamped.count) withMedia=\(withMedia) fp=\(self.pageFingerprint(cards, prefix: 20)) reason=\(reason)")
        return true
    }

    /// How many fetched items are enough to paint the first page instead of waiting for the full
    /// cold-start source target. A screen, not a budget: the runway can keep filling behind it.
    /// `nonisolated` because the publication floor below is derived from it and is consumed by
    /// `nonisolated` gates (`coldStartPageIsReady`).
    nonisolated private static let coldStartImmediateItemCount = 12

    /// Publishers that must have delivered before a cold-start chunk stops early. One source is a
    /// single channel and a thin first page; the floor keeps the page interleaved. `nonisolated` because
    /// the publish gate that consumes it is itself `nonisolated`.
    nonisolated private static let coldStartMinimumPageSources = 3

    /// Items per write when persisting a cold-start batch.
    private static let coldStartPersistChunk = 64

    /// The smallest batch that counts as a page *for publication*. One screen, not `Reservoir.pageSize`.
    ///
    /// The release review rejected "twelve items that appear and then grow underneath the reader", and the
    /// gate above answers that with a page-sized target plus a provider floor. But the item floor is a knife
    /// edge: measured, a run that fetched **230 items with 19 publishable** withheld everything and showed
    /// nothing for over 60 s — one item short of twenty — while the same tree published a 20-item page in
    /// 26,7 s when the batch happened to contain twenty. Showing a screenful and letting the page grow is
    /// what the app does on every load-more (append at the end only: no reorder, no shrink), so the floor
    /// here is a screen; `coldStartPageIsReady` (page size + provider floor) stays the *preferred* target
    /// that also ends the fetch loop early, and `coldStartMinimumSourceCount` stays the runway goal.
    nonisolated private static let coldStartPublicationItemFloor = coldStartImmediateItemCount

    private func setVisibleItems(
        _ items: [FeedItem],
        isAppend: Bool = false,
        settlesPhase: Bool = true,
        isUserInitiated: Bool = false
    ) {
        // Prepared pipeline: defer publication until cards are terminal.
        // The UI must never see a card without its resolved media, then
        // see an image appear later — that violates the "feed is sacred"
        // contract. Items go to the coordinator first; promotePreparedCards
        // publishes both visibleItems and visibleCards together.
        if usePreparedPipeline, !items.isEmpty {
            let ctx = display.activePresentationContext
            cardPreparationTask?.cancel()
            cardPreparationTask = Task { [weak self] in
                guard let self else { return }
                // Guard against stale work from a cancelled predecessor.
                guard !Task.isCancelled, ctx.epoch == self.presentationEpoch else { return }

                if isAppend {
                    await self.preparationCoordinator.appendEditorialSequence(items, context: ctx)
                    guard !Task.isCancelled, ctx.epoch == self.presentationEpoch else { return }
                    await self.preparationCoordinator.fillRunway(
                        targetRenderReady: self.runwayPolicy.renderReadyTarget,
                        context: ctx
                    )
                } else {
                    await self.preparationCoordinator.replaceEditorialSequence(items, context: ctx)
                    guard !Task.isCancelled, ctx.epoch == self.presentationEpoch else { return }
                    await self.preparationCoordinator.fillRunway(
                        targetRenderReady: self.runwayPolicy.initialPublishedCount,
                        context: ctx
                    )
                }
                guard !Task.isCancelled, ctx.epoch == self.presentationEpoch else { return }
                let pageSize = isAppend ? Reservoir.pageSize : self.runwayPolicy.initialPublishedCount
                await self.promotePreparedCards(context: ctx, isAppend: isAppend, maxCount: pageSize, isUserInitiated: isUserInitiated)
            }
            return  // <-- DO NOT publish items yet; wait for terminal cards
        }

        // Legacy path (or prepared pipeline with empty items):
        //
        // An *empty* publication that claims to be an answer (`settlesPhase`) is refused while the initial
        // runway is still being prepared: nothing has been published yet, so the pipeline's own terminal
        // state — the cold-start verdict and the flush tail — is what answers "nothing here". Measured on a
        // Podcasts+EN launch, an empty publication settled `.empty` at 16 s and the surface claimed
        // "No articles found for" at 41 s while the fetch that would fill it kept running past 60 s.
        // The display still honours `settlesPhase` (it is the caller's statement); this layer is where the
        // caller's own preparation state is known.
        //
        // It is *not* bounded by a timer: a bound was tried here and it reintroduces a measured bug — the
        // guard's own comment above cites a run where an empty publication settled `.empty` at 16 s and the
        // surface claimed "No articles found for" while the fetch that would fill it kept running. The
        // composition's own verdict (the cold-start attempt limit, the flush tail) is what answers, and it
        // arrives: measured with an `Acoustics & Sound` filter over a database with no matching row —
        // `.empty` at ~24 s, the surface naming the filter, and the background fill bringing 480 items
        // afterwards.
        if items.isEmpty, settlesPhase, isPreparingInitialRunway, !isUserInitiated {
            Log.feed.info("[SetVisible] refused an empty answer while the initial runway is still preparing")
            return
        }
        let countBefore = display.visibleItems.count
        display.setVisibleItems(items, readItemIDs: readItemIDs, bookmarkItemIDs: bookmarkedItemIDs,
            shouldCache: !isAppend && currentMode == .main,
            filterSignature: pageCacheSignature,
            settlesPhase: settlesPhase,
            isUserInitiated: isUserInitiated)
        if display.visibleItems.count > 0 || countBefore > 0 {
            markPreviouslyLoadedContentIfNeeded(items)
        }
    }

    /// Promote render-ready cards from the coordinator into visibleCards
    /// AND visibleItems simultaneously. No card is ever visible without
    /// its terminal media already resolved — the feed contract is preserved.
    ///
    /// Both first-paint and append paths wait for the contiguous prefix
    /// to become ready. First paint gets the full initial-viewport deadline
    /// (6s) and waits for at least initialPublishedCount cards; append gets
    /// a shorter 3s window. Cards that miss their deadline are terminal-
    /// fallbacked by the coordinator — the wait here just ensures the UI
    /// batch is contiguous.
    ///
    /// Uses ContinuousClock to compare against a deadline — never computes
    /// iteration count from Duration components (`.milliseconds(300).seconds`
    /// is 0, so division would fatal-error).
    private func promotePreparedCards(
        context: FeedPresentationContext,
        isAppend: Bool = false,
        maxCount: Int = 20,
        isUserInitiated: Bool = false
    ) async {
        let ready: [PreparedFeedCard]
        let clock = ContinuousClock()
        // The wait has to *outlast* the deadline it is waiting for. `initialViewportDeadline` (6 s) is the
        // per-item budget inside the initial viewport: the coordinator only turns a slow card into its
        // terminal stand-in when that budget expires, so a wait of exactly 6 s races the very fallback it
        // needs and loses — measured, `page[pipeline] items=2 withMedia=2` published at exactly 6.0 s with
        // 18 cards still resolving, and the rest of the page arrived in a later composition.
        let maxWait: Duration = isAppend
            ? .seconds(3)
            : runwayPolicy.initialViewportDeadline + .seconds(2)
        let deadline = clock.now.advanced(by: maxWait)

        // First paint: wait until the full initial page is ready (or fewer
        // if the editorial sequence is shorter — a feed with only 5 items
        // should show 5 cards, not wait 6s for 20).
        // Append: accept any non-empty contiguous prefix.
        let editorialRemaining = await preparationCoordinator.editorialAheadCount
        let minimumCount: Int
        if isAppend {
            minimumCount = 1
        } else {
            minimumCount = min(runwayPolicy.initialPublishedCount, editorialRemaining)
        }

        // Suspend until the contiguous prefix is ready, or the deadline
        // fires, or the context changes. waitForContiguousPrefix is driven
        // by storeRenderReady signals — no polling, no race window, no
        // duplicate accumulation.
        let candidate = await preparationCoordinator.waitForContiguousPrefix(
            minimumCount: minimumCount,
            maximumCount: maxCount,
            deadline: deadline,
            context: context
        )

        guard !Task.isCancelled else { return }
        guard !candidate.isEmpty else {
            // Silence here is how a scheduled page never appeared and left no trace: the reader got the
            // loading surface or a blank feed with nothing in the log to say why.
            let diag = await preparationCoordinator.editorialDiagnostics
            Log.feed.info("page[pipeline] nothing published: editorialRemaining=\(editorialRemaining) minimumCount=\(minimumCount) maxCount=\(maxCount) waitedMs=\(Int(maxWait.components.seconds * 1000)) append=\(isAppend ? 1 : 0) ctxEpoch=\(context.epoch) presentationEpoch=\(self.presentationEpoch) \(diag)")
            return
        }
        guard context.epoch == presentationEpoch else { return }

        // All checks passed — commit the cards as published.
        // commitPublished validates that the context is still active and
        // that the prefix hasn't changed since we peeked.
        let committed = await preparationCoordinator.commitPublished(
            expectedIDs: candidate.map(\.id),
            context: context
        )
        guard committed else { return }
        // Re-validate AFTER the commit hops: the epoch can change while that
        // await is in flight, and publishing now would show cards from the old
        // composition under the new one.
        guard !Task.isCancelled, context.epoch == presentationEpoch else { return }
        ready = candidate

        // Stamp before creating cards so FeedCardPresentation gets correct
        // isRead/isBookmarked. display.publishCards re-stamps for latest
        // state (idempotent, read/bookmark may have changed during prep).
        var stampedCards = ready
        for i in stampedCards.indices {
            stampedCards[i].item.stamp(
                readItemIDs: readItemIDs,
                bookmarkItemIDs: bookmarkedItemIDs
            )
        }

        let items = stampedCards.map(\.item)
        let cards = stampedCards.map { card in
            FeedCardPresentation(
                from: card,
                isRead: card.item.isRead,
                isBookmarked: card.item.isBookmarked
            )
        }

        // itemID → cache key, so the warm start can rebuild these exact cards. `reduce(into:)` on
        // purpose: a duplicate id must degrade, not crash.
        let mediaKeys = ready.reduce(into: [String: String]()) { acc, card in
            if case .image(let renderImage) = card.media { acc[card.item.id] = renderImage.cacheKey }
        }
        if !isAppend {
            let hasMedia = cards.filter { if case .image = $0.media { return true }; return false }.count
            Log.feed.info("page[pipeline] items=\(items.count) withMedia=\(hasMedia) fp=\(self.pageFingerprint(cards, prefix: 20))")
        }
        display.publishCards(cards, items: items,
            readItemIDs: readItemIDs, bookmarkItemIDs: bookmarkedItemIDs,
            isAppend: isAppend,
            // Appends are published too, not only replaces: a feed grows after its first page, so an append-only
            // writer freezes the cache at whatever the first flush happened to hold (measured: 2 items). The
            // display owns the depth, the no-shrink and the still-building-runway rules.
            shouldCache: currentMode == .main,
            filterSignature: pageCacheSignature,
            isUserInitiated: isUserInitiated,
            mediaCacheKeys: mediaKeys)

        if !isAppend {
            hasPreviouslyLoadedContent = true
            // What the reader actually keeps. The batch above can arrive with less media than is on
            // screen (the pipeline republishes ids it has not resolved yet); the display's upgrade-only
            // merge is what stops that from stripping images, so this is the number to watch.
            let shown = display.visibleCards
            let shownMedia = shown.filter { if case .image = $0.media { return true }; return false }.count
            Log.feed.info("page[visible] items=\(shown.count) withMedia=\(shownMedia) fp=\(self.pageFingerprint(shown, prefix: 20))")
        }

        // After publishing a batch, let the runway controller re-evaluate
        // whether preparation intensity needs adjustment.
        if usePreparedPipeline {
            Task { [weak self] in
                guard let self else { return }
                let idx = self.visibleItems.count - max(ready.count, 0)
                await self.runwayController.reportViewport(
                    currentIndex: max(0, idx),
                    publishedCount: self.visibleItems.count
                )
                await self.runwayController.evaluate()
            }
        }
    }

    private func markPreviouslyLoadedContentIfNeeded(_ items: [FeedItem]) {
        guard !items.isEmpty, !hasPreviouslyLoadedContent else { return }
        hasPreviouslyLoadedContent = true
        if usesPersistentStorage {
            UserDefaults.standard.set(true, forKey: Self.hasPreviouslyLoadedContentKey)
        }
    }

    /// Single writer for `visibleItems`. Every mutation routes through here.
    /// - `.flush`: cancels all competing work, clears, then reloads from SQLite.
    /// - `.append` / `.refresh` / `.trim`: serialized behind the current pipeline.
    /// - `.replace`: immediate (search results, source toggle — caller owns the data).
    private func applyUpdate(_ update: FeedUIUpdate) {
        // Bookmark mode is a fixed snapshot — no screen mutations allowed
        guard !isBookmarkFeed else { return }
        // Smart Feeds are also fixed cached queues. They are refreshed only by
        // the Smart Feed pipeline, never by the global reservoir.
        guard !activePreset.isSmartFeed else { return }
        switch update {
        case .flush(let forceFetch, let skipRead, let skipNetworkFetch, let generation):
            pipelineTask?.cancel()
            cardPreparationTask?.cancel()
            progressiveFetchTask?.cancel()
            trimDebounceTask?.cancel()
            setVisibleItems([], settlesPhase: false)
            reservoirCount = 0
            reservoir.clear()
            if !usePreparedPipeline {
                cardQueue.reset()
                display.setVisibleCards([])
            }
            guard !runtimeComposesPage else {
                display.setLoadingState(.idle)
                display.setFeedDisplayPhase(.empty(contextID: presentationEpoch))
                return
            }
            Log.feed.info("[TaxonomyTrace] flush gen=\(generation) clearing visible+reservoir, will reloadFromSQLite")
            pipelineTask = Task { [weak self] in
                guard let self else { return }
                await self.reloadFromSQLite(skipRead: skipRead, generation: generation)
                guard !Task.isCancelled else { return }
                // Drop stale pipeline results — only when generation is explicitly tracked
                if generation != 0, generation != self.filterGeneration {
                    Log.feed.info("[TaxonomyTrace] flush gen=\(generation) dropping stale (current=\(self.filterGeneration))")
                    return
                }
                // Present the local composition now instead of holding it behind the
                // fetch below. "Has something valid to show" and "is fetching more"
                // are different states: the loader used to stay up until the network
                // returned, so changing a filter with a slow or unreachable server
                // showed nothing even though matching articles were already in
                // SQLite. The fetch below still appends in the background and the
                // terminal state further down is unchanged — it only decides
                // `.empty` when nothing was found at all.
                if !self.visibleItems.isEmpty,
                   generation == 0 || generation == self.filterGeneration {
                    self.display.setLoadingState(.idle)
                    self.display.setFeedDisplayPhase(.ready(contextID: self.presentationEpoch))
                    Log.feed.info("[TaxonomyTrace] flush gen=\(generation) local page published items=\(self.visibleItems.count)")
                }
                let sourcesBefore = Set(self.visibleItems.map(\.sourceURL)).count
                let needsFilteredBreadth = self.activeContentType != .all
                    && sourcesBefore < Self.immediateFilteredSourceTarget
                // Timed because this pair is the first-paint critical path for a content-type filter:
                // a filtered page has few distinct providers, so it always fetches over the network
                // and then reloads the whole page again to interleave whatever the fetch added.
                let fetchesBefore = self.totalFetched
                let fetchStart = ContinuousClock().now
                // Deferring the fetch is only a win when the page already holds content *of the type
                // being asked for*: otherwise the deferral also defers the filtered content, which is
                // worse than waiting (measured: the filter acceptance went from 6.7 s to 11.8 s when
                // the deferral did not check the type).
                let localOfActiveType = self.activeContentType == .all
                    ? self.visibleItems.count
                    : self.visibleItems.filter { self.activeContentType.matches($0) }.count
                let hasLocalPage = !self.visibleItems.isEmpty
                // OFF until the cold start is fixed. Head-to-head on the same combo in the same
                // position of the run: with the deferral off, `videos` showed 5 cards @1813 ms —
                // matching the pre-change baseline of 5 @1277 ms — and with it on, 0 cards. The one
                // benefit cited for it (podcast 6.68 s → 5.76 s) was a single sample contradicted by
                // the next on-run (10.4 s) and beaten by the off-run (2.03 s). Do not re-enable on
                // n=1; re-measure each configuration at least twice, and note `all` fails in both.
                let wantsFetch = !skipNetworkFetch
                    && (forceFetch || self.visibleItems.count < Reservoir.pageSize || needsFilteredBreadth)
                // The reader who already has a page must not wait on the network for it. Measured on a
                // content-type filter, the awaited fetch was the whole first-paint cost — 27.9 s and
                // 10.8 s against a 0.7 s reload — while the fetch's own job (finding more providers for
                // this content type) can happen behind the painted page: the display's upgrade-only
                // merge keeps the page steady when the interleaved batch lands.
                // A user-initiated composition change must not inherit the cold-start runway. The
                // first-launch bootstrap that owns first paint can run for ~80 s (its own comment), and
                // `progressiveFetchTask` awaits it; the flush cancels that waiter but not the bootstrap,
                // so while `isPreparingInitialRunway` stayed true the filter's fetch took the cold-start
                // branch and waited behind it — measured: 5.5 s and 10.6 s with 0 cards. The runway
                // belongs to the initial page; once the user asks for a different composition, the
                // bounded path is the right one.
                if generation != 0 {
                    self.display.setIsPreparingInitialRunway(false)
                }
                self.display.setFilteredCompositionInFlight(true)
                var fetchRanInline = false
                if wantsFetch {
                    // The deferral is gone, not disabled: it was never validated (the blind version measured
                    // as a regression, the type-gated benefit was n=1), and leaving a flag at `false` with a
                    // helper behind it made that helper dead code which silently disabled the idea.
                    await self.fetchNextBatch()
                    fetchRanInline = true
                }
                let fetchMs = Int((ContinuousClock().now - fetchStart).components.seconds * 1000
                    + (ContinuousClock().now - fetchStart).components.attoseconds / 1_000_000_000_000_000)
                // A filtered fetch may add providers after the cached page was
                // seeded. Rebuild once so those providers are interleaved into
                // the first page instead of waiting behind a prolific channel.
                let reloadStart = ContinuousClock().now
                var reloaded = false
                // Only the inline fetch is followed by this rebuild: it exists to interleave what the
                // fetch just added. When the fetch went to the background, the helper owns the pair and
                // rebuilding here would republish from SQLite without those providers — a second full
                // reload serving nothing, and the batch whose cards have no resolved media yet.
                if needsFilteredBreadth,
                   fetchRanInline,
                   !Task.isCancelled,
                   (generation == 0 || generation == self.filterGeneration) {
                    await self.reloadFromSQLite(skipRead: skipRead, generation: generation)
                    reloaded = true
                }
                let reloadMs = Int((ContinuousClock().now - reloadStart).components.seconds * 1000
                    + (ContinuousClock().now - reloadStart).components.attoseconds / 1_000_000_000_000_000)
                if needsFilteredBreadth || reloadMs > 50 {
                    let sourcesAfter = Set(self.visibleItems.map(\.sourceURL)).count
                    Log.feed.info("[Latency] flush gen=\(generation) type=\(String(describing: self.activeContentType)) localOfType=\(localOfActiveType) preparingRunway=\(self.display.isPreparingInitialRunway) bootstrap=\(self.firstLaunchBootstrapTask != nil) fetchMs=\(fetchMs) fetched=\(self.totalFetched - fetchesBefore) inline=\(fetchRanInline) reloadMs=\(reloadMs) reloaded=\(reloaded) sourcesBefore=\(sourcesBefore) sourcesAfter=\(sourcesAfter) items=\(self.visibleItems.count)")
                }
                if self.usesPersistentStorage,
                   !Task.isCancelled,
                   generation == self.filterGeneration {
                    self.startCoverageMining(generation: generation)
                }
                // The terminal state belongs to the operation that asked for it.
                // Without this guard a stale flush stamps `.empty`/`.ready` for the
                // *current* epoch after its network wait, flashing the wrong state
                // over a newer composition that is still working.
                // The composition for *this* generation is done: the surface may settle, even to empty.
                if generation == 0 || generation == self.filterGeneration {
                    self.display.setFilteredCompositionInFlight(false)
                }
                guard !Task.isCancelled,
                      generation == 0 || generation == self.filterGeneration else {
                    Log.feed.info("[TaxonomyTrace] flush gen=\(generation) dropping stale terminal state (current=\(self.filterGeneration))")
                    return
                }
                display.setLoadingState(.idle)
                display.setFeedDisplayPhase(self.visibleItems.isEmpty
                    ? .empty(contextID: self.presentationEpoch)
                    : .ready(contextID: self.presentationEpoch))
                Log.feed.info("[TaxonomyTrace] flush gen=\(generation) complete visibleItems=\(self.visibleItems.count)")
            }

        case .append:
            let prev = pipelineTask
            pipelineTask = Task { [weak self] in
                await prev?.value
                guard !Task.isCancelled, let self else { return }
                // This operation's inputs are collected right here — the reservoir
                // as it stands once `prev` finished — so the composition carried to
                // the publish below is the one in effect now. No guard is needed
                // before the mutations that follow: nothing suspends between this
                // capture and them.
                let ctx = self.display.activePresentationContext
                let publishedBefore = self.display.visibleItems.count
                self.reservoir.moveToVisible(count: Reservoir.pageSize)
                let upcoming = self.reservoir.visibleItems
                // Run filter off main actor — keeps UI responsive during scroll-driven appends.
                let filtered = await self.applyFiltersAsync(upcoming)
                guard !Task.isCancelled, ctx.epoch == self.presentationEpoch else { return }
                // The appended page is the reader's next page, so it goes through the same editorial policy
                // every other publish uses (`flushPendingReservoir`, `.refresh` and `reloadFromSQLite` all
                // sequence before publishing). Without it the append kept the reservoir's raw order and a
                // prolific publisher arrived as a run of its own cards — measured on the running app: three
                // episodes of one show in a row, and a cold starter page of nineteen cards from a single
                // magazine. The sequencer drops nothing; it reorders so one provider cannot own the screen.
                let editorial = EditorialSequencer.sequence(filtered)

                if self.usePreparedPipeline {
                    // New pipeline: CardPreparationCoordinator handles everything.
                    // setVisibleItems appends items to the coordinator, fills the
                    // runway, and promotes render-ready cards — all async.
                    // visibleItems and visibleCards are set atomically inside
                    // promotePreparedCards when the contiguous prefix is ready.
                    self.setVisibleItems(editorial, isAppend: true)
                    // The publish runs in `cardPreparationTask`; awaiting it here makes this append
                    // observable, which is what the load-more path needs to decide between "served" and
                    // "the page did not move" (the second one used to be indistinguishable, and the
                    // reservoir kept handing over batches the page never showed).
                    await self.cardPreparationTask?.value
                    if self.display.visibleItems.count == publishedBefore {
                        Log.feed.info("[Append] no-growth moved=\(upcoming.count) filtered=\(filtered.count) published=\(self.display.visibleItems.count) reservoir=\(self.reservoir.reservoirCount) — nothing reached the page")
                        // The page did not move while the reservoir still has items: the batch's cards are
                        // not render-ready yet, and nothing else will ask again — a reader sitting at the
                        // end of the list produces no further viewport change. Measured: `published=237`
                        // with `reservoir=450` and twenty seconds of continuous swiping that produced no
                        // request at all: the feed simply ended.
                        self.scheduleTailTopUp()
                    }
                } else {
                    // Legacy pipeline: ReadyCardQueue + CardPreparationPipeline.
                    self.cardQueue.enqueue(upcoming)
                    await self.cardQueue.waitForReady(count: min(Reservoir.pageSize, upcoming.count))
                    let presMap = Dictionary(uniqueKeysWithValues: self.cardQueue.presentations.map { ($0.id, $0) })
                    self.setVisibleItems(editorial, isAppend: true)
                    display.setVisibleCards(editorial.compactMap { presMap[$0.id] })
                    self.enqueueFailedCardsForRetry(presMap: presMap, filtered: editorial)
                }
                self.reservoirCount = self.reservoir.reservoirCount
            }

        case .refresh(let generation):
            let prev = pipelineTask
            pipelineTask = Task { [weak self] in
                await prev?.value
                guard !Task.isCancelled, let self else { return }
                // Drop stale refresh — a newer filter may have been applied
                if generation != 0, generation != self.filterGeneration {
                    Log.feed.info("[TaxonomyTrace] refresh gen=\(generation) dropping stale (current=\(self.filterGeneration))")
                    return
                }
                // Move any new items from reservoir buffer to visible
                let oldCount = self.reservoir.visibleItems.count
                // The composition this refresh carries is the one in effect when it
                // collects its inputs (the reservoir, just now) — capturing at
                // request time would abort refreshes whose epoch moved while this
                // task waited for `prev`, leaving the feed empty.
                let ctx = self.display.activePresentationContext
                if self.reservoir.reservoirCount > 0 && oldCount < Reservoir.pageSize {
                    self.reservoir.moveToVisible(count: Reservoir.pageSize)
                }
                let upcoming = self.reservoir.visibleItems
                let filtered = await self.applyFiltersAsync(upcoming)
                guard !Task.isCancelled, ctx.epoch == self.presentationEpoch else { return }

                if self.usePreparedPipeline {
                    self.setVisibleItems(filtered, isAppend: true)
                    if !filtered.isEmpty {
                        // The prepared path publishes asynchronously, in `cardPreparationTask`; the terminal
                        // verdict below reads `visibleItems` in the same turn and would stamp `.empty` over a
                        // page whose preparation has not committed yet. Same wait the append branch does.
                        await self.cardPreparationTask?.value
                    }
                } else {
                    self.cardQueue.enqueue(upcoming)
                    await self.cardQueue.waitForReady(count: min(Reservoir.pageSize, upcoming.count))
                    let presMap = Dictionary(uniqueKeysWithValues: self.cardQueue.presentations.map { ($0.id, $0) })
                    self.setVisibleItems(filtered, isAppend: true)
                    display.setVisibleCards(filtered.compactMap { presMap[$0.id] })
                    self.enqueueFailedCardsForRetry(presMap: presMap, filtered: filtered)
                }
                self.reservoirCount = self.reservoir.reservoirCount
                // Transition from preparing → ready/empty after filter reload completes.
                if case .preparing = self.feedDisplayPhase {
                    display.setFeedDisplayPhase(self.visibleItems.isEmpty
                        ? .empty(contextID: self.presentationEpoch)
                        : .ready(contextID: self.presentationEpoch))
                }
                Log.feed.info("[TaxonomyTrace] refresh gen=\(generation) visibleItems=\(self.visibleItems.count) (was \(oldCount))")
            }

        case .trim(let idx, let generation):
            let prev = pipelineTask
            pipelineTask = Task { [weak self] in
                await prev?.value
                guard !Task.isCancelled, let self else { return }
                // Drop stale trim — a newer filter may have triggered a more
                // recent pipeline that already seeded fresher data.
                if generation != 0, generation != self.filterGeneration { return }
                self.reservoir.trimBuffer(currentVisibleIndex: idx)
                if self.usePreparedPipeline {
                    // The prepared coordinator manages its own editorial sequence.
                    // Trim only affects the reservoir buffer — the coordinator's
                    // published cards are preserved. Calling setVisibleItems here
                    // would trigger a full replaceEditorialSequence, truncating
                    // the feed back to the initial page.
                    self.reservoirCount = self.reservoir.reservoirCount
                } else {
                    let filtered = EditorialSequencer.sequence(self.applyFilters(self.reservoir.visibleItems))
                    self.setVisibleItems(filtered)
                    // Rebuild visibleCards from legacy queue, keeping only items still visible
                    let presMap = Dictionary(uniqueKeysWithValues: self.cardQueue.presentations.map { ($0.id, $0) })
                    display.setVisibleCards(filtered.compactMap { presMap[$0.id] })
                    self.reservoirCount = self.reservoir.reservoirCount
                }
            }

        case .replace(let items):
            pipelineTask?.cancel()
            // This channel answers on its own, empty or not: the in-flight state ends here.
            display.setFilteredCompositionInFlight(false)
            if !usePreparedPipeline {
                cardQueue.reset()
                display.setVisibleCards([])
            }
            // `.replace` is the user-action channel (search results, source toggle, presets): the
            // caller owns the data, so an empty replacement is an answer — turning off the last
            // enabled source must empty the feed, not leave articles from the source just disabled.
            setVisibleItems(items, isUserInitiated: true)
        }
    }

    // MARK: - Scroll
    private var lastLoadedIndex = -1
    private var lastLoadMoreAttempt: Date?
    /// How much supply the reservoir held when the last tail serve produced no page growth. A re-serve is
    /// allowed when the reservoir has grown since (new supply) or when the pipeline reports publishable
    /// cards — never on a timer, which would move another page out of the reservoir for nothing. Measured
    /// dead end: `item=499 lastLoaded=499 published=500 reservoir=131` repeating on every scroll event.
    private var lastNoGrowthReservoirCount = 0
    /// Rate limit for the fetch a stalled tail issues, so a retry loop cannot hammer the network.
    private var lastTailFetchAt: Date?
    /// Minimum spacing between the fetches a stalled tail issues.
    private static let tailFetchInterval: TimeInterval = 10
    /// The tail's own top-up. Load-more is edge-driven — a viewport change asks for the next page — and a
    /// reader sitting at the end of the list produces no further change, so a batch whose cards were not
    /// render-ready never got asked about again. Measured on a warm relaunch: `published=237` with
    /// `reservoir=450`, and twenty seconds of continuous swiping afterwards produced *no* request at all —
    /// the feed ended with the supply still there. The top-up publishes what the coordinator already has,
    /// without moving another page out of the reservoir, until the page stops growing.
    private var tailTopUpTask: Task<Void, Never>?
    private var tailTopUpAttempts = 0
    private static let tailTopUpInterval: Duration = .milliseconds(1200)
    private static let tailTopUpMaxAttempts = 20
    private var trimDebounceTask: Task<Void, Never>?

    /// User-initiated refresh (pull-to-refresh, retry, empty-state button).
    /// Forces a fresh fetch WITHOUT re-running one-time startup — no re-parsing
    /// OPML, no restarting the network monitor, no re-hydrating SQLite, no
    /// baseline reset. Falls back to full startup if the store never started.
    func refreshNow() async {
        guard hasStarted else { await start(); return }
        if let smartFeedID = activePreset.smartFeedID {
            await refreshSmartFeed(id: smartFeedID)
            return
        }
        guard !activePreset.isLastClicked else {
            await loadLastClickedFeed()
            return
        }
        // Collection presets may reference personal sources that are absent
        // from the bundled registry. Route through the collection-aware path
        // which queries exact member URLs instead of requiring enabledSources.
        if case .collection(let cid, _) = activePreset, presetSourceFilter != nil {
            display.setLoadingState(.refreshing)
            lastRefreshDate = nil
            let capturedPreset = activePreset
            let capturedGen = presetGeneration
            await loadCollectionPresetFeed(
                collectionID: cid,
                expectedPreset: capturedPreset,
                expectedGeneration: capturedGen
            )
            return
        }
        guard !registry.enabledSources.isEmpty else { return }
        display.setLoadingState(.refreshing)
        lastRefreshDate = nil   // bypass the staleness gate
        await fetchNextBatch()
        display.setLoadingState(.idle)
    }

    /// Replenishment scheduled from a viewport observation (PR-13).
    ///
    /// The per-item callback this replaces fired when a card appeared, so its demand signal was "a card
    /// exists" rather than "the viewport is here": it could not tell a fling from a settle, and with
    /// filters active it compared an index in the filtered page against the unfiltered count. The
    /// observation below states both numbers in the same space — the page the reader is looking at.
    ///
    /// The work is still bounded the same way: a 300 ms throttle that rejects the rapid-fire updates a
    /// scroll produces, one append of a reservoir page, and a trim debounce. The observation itself
    /// performs no selection, decode or fetch.
    private func loadMoreSmartFeedIfNeeded(
        viewportLastVisibleOrdinal: Int,
        publishedOrdinalCount: Int
    ) async {
        guard !isSearching, let id = activePreset.smartFeedID else { return }
        let now = Date()
        if let last = lastLoadMoreAttempt, now.timeIntervalSince(last) < 0.3 { return }
        let smartEpoch = presentationEpoch
        let itemIndex = viewportLastVisibleOrdinal
        guard publishedOrdinalCount > 0, itemIndex >= 0 else { return }
        guard itemIndex >= publishedOrdinalCount - Reservoir.loadMoreThreshold else { return }
        lastLoadMoreAttempt = now

        if usePreparedPipeline {
            let aheadBefore = await preparationCoordinator.editorialAheadCount
            guard smartEpoch == presentationEpoch else { return }
            if aheadBefore > 0 {
                let ctx = display.activePresentationContext
                await preparationCoordinator.fillRunway(
                    targetRenderReady: runwayPolicy.renderReadyTarget,
                    context: ctx
                )
                guard !Task.isCancelled, smartEpoch == presentationEpoch else { return }
                let before = visibleItems.count
                await promotePreparedCards(
                    context: ctx,
                    isAppend: true,
                    maxCount: Reservoir.pageSize
                )
                let grew = visibleItems.count > before
                let ahead = await preparationCoordinator.editorialAheadCount
                guard smartEpoch == presentationEpoch else { return }
                if grew {
                    hasReachedTheEnd = false
                    return
                }
                if ahead > 0 { scheduleTailTopUp(); return }
            }
        }

        // No cached match left ahead: ask fresh sources, scoped by the active
        // filters, for new content and append what comes back.
        guard !isRefreshingSmartFeed, !networkMonitor.isKnownOffline else { return }
        let since = Date().timeIntervalSince(lastSmartFeedTailRefreshAt ?? .distantPast)
        guard since >= 12 else { return }
        lastSmartFeedTailRefreshAt = Date()
        let before = visibleItems.count
        let succeeded = await refreshSmartFeed(
            id: id,
            sourceLimit: 48,
            maxConcurrent: 8,
            presentWhenActive: false,
            merge: .appendNew
        )
        let queued = usePreparedPipeline ? await preparationCoordinator.editorialAheadCount : 0
        guard smartEpoch == presentationEpoch, !Task.isCancelled else { return }
        if !succeeded { lastSmartFeedTailRefreshAt = nil }
        if queued > 0 { scheduleTailTopUp() }
        hasReachedTheEnd = succeeded && queued == 0 && visibleItems.count == before && !isPreparingSmartFeedPage
            && smartFeedFilterReport?.failed == 0 && smartFeedFilterReport?.shared == 0
    }

    func loadMoreIfNeeded(viewportLastVisibleOrdinal: Int, publishedOrdinalCount: Int) async {
        guard !isSearching else { return }
        guard !isBookmarkFeed else { return }
        if activePreset.isSmartFeed {
            await loadMoreSmartFeedIfNeeded(
                viewportLastVisibleOrdinal: viewportLastVisibleOrdinal,
                publishedOrdinalCount: publishedOrdinalCount
            )
            return
        }
        guard !activePreset.isLastClicked else { return }

        // Fast reject: if the last load-more was within 300ms, skip the O(1) threshold check.
        // The viewport moves in rapid succession during scroll; only the last position matters.
        let now = Date()
        if let last = lastLoadMoreAttempt, now.timeIntervalSince(last) < 0.3 { return }
        lastLoadMoreAttempt = now

        let itemIndex = viewportLastVisibleOrdinal
        guard publishedOrdinalCount > 0, itemIndex >= 0 else {
            Log.feed.info("[LoadMore] drop item=\(itemIndex) published=\(publishedOrdinalCount) — index not usable")
            return
        }
        guard itemIndex >= publishedOrdinalCount - Reservoir.loadMoreThreshold else { return }
        if itemIndex == lastLoadedIndex {
            // A tail that produced nothing is retried only when there is something to show — otherwise this
            // is a *presentation* stall (media still resolving), not a supply stall, and re-serving would
            // move another page out of the reservoir without ever displaying it. The measured dead end was
            // 20 + 20 items consumed with `published=500` unchanged.
            let ready = await preparationCoordinator.renderReadyCount
            let refilled = reservoir.reservoirCount > lastNoGrowthReservoirCount
            guard ready > 0 || refilled else {
                Log.feed.info("[LoadMore] skip item=\(itemIndex) lastLoaded=\(self.lastLoadedIndex) published=\(publishedOrdinalCount) reservoir=\(self.reservoir.reservoirCount) renderReady=\(ready) — presentation stall, nothing to serve")
                return
            }
        }
        lastLoadedIndex = itemIndex
        Log.feed.info("[LoadMore] serve item=\(itemIndex) published=\(publishedOrdinalCount) reservoir=\(self.reservoir.reservoirCount)")

        scheduler.recordConsumption()
        let publishedBefore = display.visibleItems.count
        applyUpdate(.append)
        // The append publishes inside its own task; waiting for it is what makes "did the page grow?"
        // answerable here instead of guessed from the reservoir's count.
        await pipelineTask?.value
        let grew = display.visibleItems.count > publishedBefore
        if !grew {
            lastNoGrowthReservoirCount = reservoir.reservoirCount
            Log.feed.info("[LoadMore] no-growth item=\(itemIndex) published=\(self.display.visibleItems.count) reservoir=\(self.reservoir.reservoirCount) — the page did not advance; a re-serve waits for publishable cards or new supply")
        }
        // Report viewport position and let the runway controller evaluate
        // whether preparation intensity needs adjustment.
        if usePreparedPipeline {
            Task { [weak self] in
                guard let self else { return }
                await self.runwayController.reportViewport(
                    currentIndex: itemIndex,
                    publishedCount: publishedOrdinalCount
                )
                await self.runwayController.evaluate()
            }
        }
        // Defer trimming: cancel previous, schedule new after 1.5s pause.
        trimDebounceTask?.cancel()
        let idx = itemIndex
        trimDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.applyUpdate(.trim(idx, generation: self.filterGeneration))
        }

        // The reservoir's raw count says nothing about how many of its items pass the active filters, and
        // a tail that produced no page must fetch even when that count looks healthy. That is the dead
        // end measured on a podcast feed: `reservoir=131` (nothing of it publishable for Podcasts+EN)
        // and no request issued, because the threshold only ever looked at the raw number.
        let shouldFetch = !grew || reservoir.reservoirCount < Reservoir.reservoirLowWatermark
        if shouldFetch {
            let sinceFetch = Date().timeIntervalSince(lastTailFetchAt ?? .distantPast)
            if sinceFetch >= Self.tailFetchInterval {
                lastTailFetchAt = Date()
                Log.feed.info("[LoadMore] fetch from tail grew=\(grew ? 1 : 0) reservoir=\(self.reservoir.reservoirCount) sinceLast=\(String(format: "%.1f", sinceFetch))s")
                await fetchNextBatch()
            }
        }
        // A serve that published only part of what it moved (the coordinator promotes the contiguous
        // render-ready prefix, so a batch with slow media publishes one card and keeps the rest in its
        // runway) leaves the page short of the end again on the *next* append — and if the reader is
        // already at the end, there is no next append. Keep publishing what is already prepared.
        scheduleTailTopUp()
    }

    /// Publish what the coordinator already has, on a clock, while the reader's page stays at the tail.
    ///
    /// The missing half of load-more. The trigger is a viewport change; a reader sitting at the end of the
    /// list generates none, so a batch whose cards were not render-ready (media still resolving) was never
    /// asked about again — measured on a warm relaunch: `published=237 release reservoir=450`, then twenty
    /// seconds of continuous swiping with no request at all. This promotes from the coordinator's own
    /// runway, so it never moves another page out of the reservoir to show nothing, and it stops by itself:
    /// bounded when nothing is ready, reset whenever the page grows.
    private func scheduleTailTopUp() {
        guard usePreparedPipeline else { return }
        guard tailTopUpAttempts < Self.tailTopUpMaxAttempts else {
            Log.feed.info("[LoadMore] top-up stopped attempt=\(self.tailTopUpAttempts) published=\(self.display.visibleItems.count) reservoir=\(self.reservoir.reservoirCount)")
            if !self.activePreset.isSmartFeed, self.reservoir.reservoirCount == 0, !self.visibleItems.isEmpty {
                self.hasReachedTheEnd = true
            }
            return
        }
        tailTopUpTask?.cancel()
        tailTopUpTask = Task { [weak self] in
            try? await Task.sleep(for: Self.tailTopUpInterval)
            guard !Task.isCancelled, let self else { return }
            let ctx = self.display.activePresentationContext
            let before = self.display.visibleItems.count
            self.tailTopUpAttempts += 1
            await self.promotePreparedCards(
                context: ctx,
                isAppend: true,
                maxCount: Reservoir.pageSize
            )
            let grew = self.display.visibleItems.count > before
            Log.feed.info("[LoadMore] top-up attempt=\(self.tailTopUpAttempts) grew=\(grew ? 1 : 0) published=\(self.display.visibleItems.count) reservoir=\(self.reservoir.reservoirCount)")
            if grew {
                self.tailTopUpAttempts = 0
                let ahead = await self.preparationCoordinator.editorialAheadCount
                if self.reservoir.reservoirCount > 0 || ahead > 0 {
                    self.scheduleTailTopUp()
                }
            } else if self.activePreset.isSmartFeed {
                let ahead = await self.preparationCoordinator.editorialAheadCount
                if ahead > 0, ctx == self.display.activePresentationContext { self.scheduleTailTopUp() }
            } else if self.reservoir.reservoirCount > 0 {
                self.scheduleTailTopUp()
            }
        }
    }

    // MARK: - Stale refresh
    func refreshIfStale() async {
        if let smartFeedID = activePreset.smartFeedID {
            let epoch = presentationEpoch
            let states = (try? await smartFeedStore.refreshStates()) ?? []
            guard epoch == presentationEpoch, !Task.isCancelled else { return }
            let lastSuccess = states.first { $0.id == smartFeedID }?.lastSuccessAt
            if Date().timeIntervalSince(lastSuccess ?? .distantPast) > 900 {
                await refreshSmartFeed(id: smartFeedID, presentWhenActive: false, merge: .appendNew)
            }
            return
        }
        guard !activePreset.isLastClicked else { return }
        // Collection presets may reference personal sources outside the
        // bundled registry. Use the collection-aware path which queries
        // exact member URLs instead of depending on enabledSources.
        if case .collection(let cid, _) = activePreset, presetSourceFilter != nil {
            let shouldFetch: Bool
            if let last = lastRefreshDate {
                shouldFetch = Date().timeIntervalSince(last) > 900 || visibleItems.count < 10
            } else {
                shouldFetch = true
            }
            guard shouldFetch else { return }
            display.setLoadingState(.refreshing)
            let capturedPreset = activePreset
            let capturedGen = presetGeneration
            await loadCollectionPresetFeed(
                collectionID: cid,
                expectedPreset: capturedPreset,
                expectedGeneration: capturedGen
            )
            return
        }
        guard !registry.enabledSources.isEmpty else { return }
        let shouldFetch: Bool
        if let last = lastRefreshDate {
            shouldFetch = Date().timeIntervalSince(last) > 900 || visibleItems.count < 10
        } else {
            shouldFetch = true
        }
        guard shouldFetch else { return }
        display.setLoadingState(.refreshing)
        await fetchNextBatch()
        display.setLoadingState(.idle)
    }

    // MARK: - Filter

    /// Filters expire after 4 hours of inactivity so the user doesn't
    /// open the app to an empty or confusing feed. Cleared on restore if stale.
    private static let filterExpirySeconds: TimeInterval = 14400  // 4 hours

    private func persistFilters() {
        Settings.filterRegion = activeRegion
        Settings.filterTaxonomyNodes = Array(activeNodeIDs)
        Settings.filterContentType = activeContentType.rawValue
        Settings.filterLanguages = Array(activeLanguages)
        Settings.filterSetAt = Date().timeIntervalSince1970
        noteFilterUse()
    }

    private func noteFilterUse() {
        Settings.usedFilters = UsedFilter.noting(
            UsedFilter(
                region: activeRegion, nodeIDs: activeNodeIDs, contentType: activeContentType.rawValue,
                languages: activeLanguages
            ),
            in: Settings.usedFilters, at: Date()
        )
    }

    private func scheduleFilterPersistence(generation: Int64) {
        filterPersistenceTask?.cancel()
        filterPersistenceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, generation == self.filterGeneration else { return }
            self.persistFilters()
        }
    }

    private func refreshCachedTaxonomyFeedURLsIfNeeded() {
        // Guarding on the node ids alone is not enough: the taxonomy may not be loaded yet when
        // this is called first (the early restore runs before it), and an empty URL set cached
        // then would never be refreshed — the ids do not change until the user picks another
        // selection — so the taxonomy restriction would silently stop applying for the whole
        // session. The tree's size is the cheapest signal that it appeared or changed.
        let taxonomyShape = TaxonomyStore.shared.flatIndex.count
        guard activeNodeIDs != cachedTaxonomyNodeIDs
                || taxonomyShape != cachedTaxonomyShape else { return }
        cachedTaxonomyNodeIDs = activeNodeIDs
        cachedTaxonomyShape = taxonomyShape
        cachedTaxonomyFeedURLs = TaxonomyStore.shared.feedURLs(inSubtreesOf: activeNodeIDs)
    }

    /// Whether the reader has been away, or left the filters alone, for longer than they last.
    func filtersExpired(at now: Date) -> Bool {
        Settings.filterAutoExpire && Settings.filterSetAt > 0
            && now.timeIntervalSince1970 - Settings.filterSetAt > Self.filterExpirySeconds
    }

    /// Reads the saved filters before the first page is drawn, so that it opens as the page they ask for. False
    /// when they name topics: those are only known with the catalogue.
    @discardableResult
    func restoreFiltersForOpening() -> Bool {
        guard !hasStarted else { return true }
        guard Settings.filterTaxonomyNodes.isEmpty else { return false }
        restoreFilters()
        return true
    }

    /// Every country but the device's own starts off, so a chosen language brings the countries that speak it.
    private func turnOnCountriesOfChosenLanguages() {
        guard !registry.sources.isEmpty else { return }
        let new = activeLanguages.subtracting(Settings.languagesWithCountriesOn).sorted()
        guard !new.isEmpty else { return }
        for language in new { registry.turnOnCountries(speaking: language) }
        Settings.languagesWithCountriesOn += new
    }

    func restoreFilters() {
        let hasActiveFilters = Settings.filterRegion != nil
            || !Settings.filterTaxonomyNodes.isEmpty
            || (FeedLoader.ContentType(rawValue: Settings.filterContentType) ?? .all) != .all
            || !Settings.filterLanguages.isEmpty

        if hasActiveFilters, filtersExpired(at: Date()) {
            Settings.filterRegion = nil
            Settings.filterTaxonomyNodes = []
            Settings.filterContentType = "All"
            Settings.filterLanguages = []
            Settings.filterSetAt = 0
            // Without the reader's, the languages are the feed's own again.
            if activeRecipe != nil { speakTheRecipesLanguages() }
            return
        }

        activeRegion = Settings.filterRegion
        // Migrate persisted taxonomy node IDs: old flat global IDs
        // ("global/acoustics") may no longer exist after the topic-directory
        // reorganization.  Filter to only valid IDs; if every saved ID is
        // stale, clear the selection so the user doesn't see a ghost filter.
        let savedIDs = Settings.filterTaxonomyNodes
        let validIDs = savedIDs.filter { TaxonomyStore.shared.node(id: $0) != nil }
        if validIDs.count != savedIDs.count {
            Settings.filterTaxonomyNodes = validIDs
            if validIDs.isEmpty && !savedIDs.isEmpty {
                // All previously-saved IDs are gone — clear selection entirely.
                activeNodeIDs = []
                TaxonomyStore.shared.clearSelection()
            } else {
                activeNodeIDs = Set(validIDs)
                TaxonomyStore.shared.selectedNodeIDs = activeNodeIDs
            }
        } else {
            activeNodeIDs = Set(savedIDs)
            TaxonomyStore.shared.selectedNodeIDs = activeNodeIDs
        }
        // Rebuild taxonomy URL cache so applyFilters actually enforces the
        // restored taxonomy selection (cache is empty on cold start).
        cachedTaxonomyNodeIDs = activeNodeIDs
        cachedTaxonomyFeedURLs = TaxonomyStore.shared.feedURLs(inSubtreesOf: activeNodeIDs)
        // A taxonomy filter that cannot be validated is dropped, and the reader sees an unfiltered feed
        // with no explanation. The counts are logged together because "saved but invalid" (a stale id) and
        // "valid but empty" (a node with no feeds) are different defects with the same symptom.
        if !savedIDs.isEmpty || !activeNodeIDs.isEmpty {
            Log.feed.info("[FilterRestore] saved=\(savedIDs.count) valid=\(validIDs.count) active=\(self.activeNodeIDs.count) taxonomyURLs=\(self.cachedTaxonomyFeedURLs.count) ids=\(savedIDs.sorted().prefix(3).joined(separator: ","))")
        }
        activeLanguages = Self.normalizedLanguageSet(Settings.filterLanguages)
        if let type = FeedLoader.ContentType(rawValue: Settings.filterContentType) {
            activeContentType = type
        }
        noteFilterUse()
    }

    func setFilter(region: String?, nodeIDs: Set<String>, type: FeedLoader.ContentType, languages: Set<String>? = nil) {
        leaveBookmarkBox()
        // Increment generation BEFORE updating state — every async operation
        // captures this and discards results if a newer filter supersedes it.
        filterGeneration &+= 1
        if activePreset.isSmartFeed { resetSmartFeedProgress() }
        let (oldContext, newContext) = display.advanceEpoch(
            mode: currentMode,
            filterGeneration: filterGeneration,
            presetGeneration: presetGeneration
        )

        // Notify the runway controller of the context change so it can
        // adjust preparation targets for the new feed composition.
        if usePreparedPipeline {
            Task { [weak self] in
                guard let self else { return }
                await self.runwayController.stop(context: oldContext)
                await self.runwayController.start(context: newContext)
            }
        }
        let generation = filterGeneration

        // Update state immediately for UI responsiveness
        activeRegion = region
        activeNodeIDs = nodeIDs
        activeContentType = type
        let oldLanguages = activeLanguages
        if let langs = languages {
            activeLanguages = Self.normalizedLanguageSet(langs)
            turnOnCountriesOfChosenLanguages()
        }

        // Language buffer: save current items keyed by the OLD language
        // before clearing, so switching back is instant.
        if oldLanguages != self.activeLanguages, !self.visibleItems.isEmpty {
            saveLanguageBuffer(items: self.visibleItems, for: oldLanguages)
        }

        // Mark the feed as preparing and clear stale visible items immediately.
        // A new filter composition starts from scratch — no partial subsets
        // from the previous filter should flash on screen.
        display.setLoadingState(.refreshing)
        display.setFeedDisplayPhase(.preparing(contextID: presentationEpoch, reason: .filterChange))

        // Language buffer: if switching TO a previously-used language,
        // restore buffered items instantly instead of clearing.
        var publishedFromLanguageBuffer = false
        if !activePreset.isSmartFeed, oldLanguages != activeLanguages,
           let buffered = restoreLanguageBuffer(for: self.activeLanguages),
           !buffered.isEmpty {
            // Apply any additional filters before publishing.
            // Synchronous is fine here — buffer items are pre-filtered from a prior pass.
            let filtered = applyFilters(buffered)
            if !filtered.isEmpty {
                setVisibleItems(filtered)
                display.setLoadingState(.idle)
                display.setFeedDisplayPhase(.ready(contextID: presentationEpoch))
                Log.feed.info("language buffer restore: items=\(filtered.count) lang=\(self.activeLanguages)")
                publishedFromLanguageBuffer = true
                // Keep network fetch running so fresh items replace buffered ones
            } else {
                if !visibleItems.isEmpty { setVisibleItems([], settlesPhase: false) }
            }
        } else if !visibleItems.isEmpty {
            // Reverted: keeping the page through a filter change shows the *previous* composition under the
            // new chip (article cards while the chip reads Podcasts — the filter lying, the same class as the
            // bar/chip mismatch), it makes the matrix assertion stop being evidence (`:365` only checks that
            // some card exists, which a kept page satisfies), and it can dead-end: once the flush tail settles
            // `.ready` + `.idle`, a genuinely empty filtered composition arrives with `userInitiated` false
            // and the display's invariant refuses it, leaving the old page up indefinitely with no recovery.
            // The honest fix is the in-progress surface (phase/emptyMode mapping), not the clear semantics.
            setVisibleItems([], settlesPhase: false)
        }

        // P1.2 — consult the prepared repository for the composition being switched *into*, before the reload goes near
        // the network.
        //
        // The page cache is keyed by the composition signature, so a context the reader prepared earlier has its own
        // prepared page on disk. Only `start()` used to look it up, which meant a filter tap into a context already
        // visited cleared the feed and waited for the debounced reload — its SQLite pass and its network work — for a page
        // that was already written. Publishing it here is the `filter tap → composição local → feed` step: the clear above
        // has already run, so nothing of the previous composition is shown under the new chip, and the scheduled reload
        // still runs afterwards to extend the runway in the background.
        //
        // Persistent storage only. In-memory mode is the unit-test affordance (`usePreparedPipeline`) and must never
        // publish a page it did not compose: the cache file lives in the host's caches directory, shared across tests.
        // The language buffer wins when it published — its items are in memory and fresher than any cached page.
        if usePreparedPipeline, !activePreset.isSmartFeed, !publishedFromLanguageBuffer, !runtimeComposesPage {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.restorePreparedPageIfAny(generation: generation, reason: "filter")
            }
        }
        refreshCachedTaxonomyFeedURLsIfNeeded()

        Log.feed.info("[TaxonomyTrace] setFilter gen=\(generation) region=\(region ?? "nil") nodeIDs=\(self.activeNodeIDs)")

        scheduleFilterPersistence(generation: generation)

        // Cancel progressive fetch — waste of budget when user wants specific content
        progressiveFetchTask?.cancel()
        coverageMiningTask?.cancel()
        // Cancel any previous urgent fetch
        urgentFetchTask?.cancel()
        isUrgentFetching = false

        if isEditingFilters {
            // The sheet owns only selection state. Feed/DB/network work begins
            // once, after dismissal, so rapid taps remain purely interactive.
            filterDebounceTask?.cancel()
            pendingFilterReloadGeneration = generation
        } else {
            scheduleFilterReload(generation: generation, delay: .milliseconds(300))
        }
        restartActiveSearchIfNeeded()
    }

    func beginFilterEditing() {
        isEditingFilters = true
    }

    func endFilterEditing() {
        isEditingFilters = false
        if let generation = pendingFilterReloadGeneration {
            pendingFilterReloadGeneration = nil
            // Flush any items that accumulated during editing BEFORE the
            // reload so the reservoir starts clean. Without this, items
            // fetched under a now-stale language filter can enter the
            // reservoir after the reload and leak through to the feed.
            if !pendingReservoirItems.isEmpty {
                Task { [weak self] in
                    await self?.flushPendingReservoir()
                    guard let self else { return }
                    self.scheduleFilterReload(generation: generation, delay: .zero)
                }
                return
            }
            scheduleFilterReload(generation: generation, delay: .zero)
        } else if !pendingReservoirItems.isEmpty {
            Task { [weak self] in
                await self?.flushPendingReservoir()
            }
        }
        if searchNeedsRestartAfterFilterEditing {
            searchNeedsRestartAfterFilterEditing = false
            restartActiveSearchIfNeeded()
        }
    }

    /// The runtime draws every selection that is not made of stored posts. A page composed here for one of those is
    /// never on screen, and composing it stopped the screen for half a second after each filter.
    private var runtimeComposesPage: Bool {
        LegacyAcquisitionGate.isClosed && !activePreset.isSmartFeed && !activePreset.isLastClicked
    }

    private func scheduleFilterReload(generation: Int64, delay: Duration) {
        filterDebounceTask?.cancel()
        let capturedPreset = activePreset
        let capturedPresetGen = presetGeneration
        filterDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self,
                  generation == self.filterGeneration else { return }

            guard !self.runtimeComposesPage else {
                self.applyUpdate(.flush(generation: generation))
                return
            }
            self.refreshCachedTaxonomyFeedURLsIfNeeded()
            let priorityURLs = self.cachedTaxonomyFeedURLs
            display.setLoadingState(.refreshing)

            // When a collection preset is active, the generic reloadFromSQLite
            // path (global candidate windows, 30-day cutoff, is_read exclusion)
            // can miss retained external-source items that the collection's
            // exact-URL query finds instantly. Route through the collection-
            // aware hydration path instead so the allowlist contract holds
            // across filter changes.
            if case .collection(let cid, _) = capturedPreset,
               capturedPreset == self.activePreset,
               capturedPresetGen == self.presetGeneration {
                do {
                    try await self.hydrateCollectionPresetFromCache(collectionID: cid)
                } catch {
                    Log.feed.error("collection filter reload failed: \(error)")
                }
                // Optionally refresh the same members from the network so the
                // feed stays current after a filter change. Skip when the
                // last network fetch is recent and we have enough visible
                // items — the cache hydration alone is sufficient.
                let shouldNetworkRefresh: Bool
                if let last = lastRefreshDate {
                    shouldNetworkRefresh = Date().timeIntervalSince(last) > 900 || visibleItems.count < 10
                } else {
                    shouldNetworkRefresh = true
                }
                if self.usesPersistentStorage, shouldNetworkRefresh {
                    self.progressiveFetchTask?.cancel()
                    self.progressiveFetchTask = Task { [weak self] in
                        guard let self else { return }
                        await self.loadCollectionPresetFeed(
                            collectionID: cid,
                            expectedPreset: capturedPreset,
                            expectedGeneration: capturedPresetGen
                        )
                    }
                }
                return
            }
            if capturedPreset.isLastClicked,
               capturedPreset == self.activePreset,
               capturedPresetGen == self.presetGeneration {
                await self.loadLastClickedFeed()
                return
            }
            if let smartFeedID = capturedPreset.smartFeedID,
               capturedPreset == self.activePreset,
               capturedPresetGen == self.presetGeneration {
                await self.openSmartFeed(id: smartFeedID)
                return
            }

            // Render the matching local cache before dispatching network work.
            // Besides making a saved feed react immediately, this prevents a
            // slow source probe from competing with the first filtered frame.
            let reloadFromCacheBeforeUrgentFetch = !priorityURLs.isEmpty
            self.applyUpdate(.flush(
                skipNetworkFetch: reloadFromCacheBeforeUrgentFetch,
                generation: generation
            ))
            let reloadTask = self.pipelineTask

            // In-memory stores are test/preview sandboxes. Their filtered
            // pipeline must stay local and deterministic instead of leaving
            // network tasks alive after an XCTest has released the store.
            if !priorityURLs.isEmpty, self.usesPersistentStorage {
                self.isUrgentFetching = true
                self.urgentFetchTask = Task { [weak self] in
                    await reloadTask?.value
                    guard !Task.isCancelled else { return }
                    guard let self else { return }
                    await self.fetchUrgentTaxonomyBatch(sourceURLs: priorityURLs, generation: generation)
                    self.isUrgentFetching = false
                    self.startBackgroundRefresh()
                }
            }
        }
    }

    // MARK: - Language Buffer

    /// Save visible items keyed by language set so switching back is instant.
    /// Max 2 language slots; LRU eviction on overflow.
    private func saveLanguageBuffer(items: [FeedItem], for languages: Set<String>) {
        let key = languages.sorted().joined(separator: ",")
        guard !key.isEmpty, !items.isEmpty else { return }
        languageItemBuffer[key] = items
        languageBufferOrder.removeAll { $0 == key }
        languageBufferOrder.append(key)
        if languageBufferOrder.count > 2 {
            if let oldest = languageBufferOrder.first {
                languageItemBuffer.removeValue(forKey: oldest)
                languageBufferOrder.removeFirst()
            }
        }
    }

    /// Restore buffered items for a language set, if available.
    private func restoreLanguageBuffer(for languages: Set<String>) -> [FeedItem]? {
        let key = languages.sorted().joined(separator: ",")
        guard !key.isEmpty else { return nil }
        return languageItemBuffer[key]
    }

    func clearAllFilters() {
        leaveBookmarkBox()
        filterGeneration &+= 1
        if activePreset.isSmartFeed { resetSmartFeedProgress() }
        _ = display.advanceEpoch(mode: currentMode, filterGeneration: filterGeneration, presetGeneration: presetGeneration)
        let generation = filterGeneration

        activeRegion = nil
        activeNodeIDs = []
        activeContentType = .all
        activeLanguages = []
        hasUserClearedLanguageFilter = true
        cachedTaxonomyNodeIDs = []
        cachedTaxonomyShape = -1
        cachedTaxonomyFeedURLs = []
        // Without the reader's, the languages are the feed's own again.
        speakTheRecipesLanguages()
        scheduleFilterPersistence(generation: generation)

        progressiveFetchTask?.cancel()
        coverageMiningTask?.cancel()
        urgentFetchTask?.cancel()
        isUrgentFetching = false

        if isEditingFilters {
            filterDebounceTask?.cancel()
            pendingFilterReloadGeneration = generation
            if isSearching {
                searchNeedsRestartAfterFilterEditing = true
            }
        } else {
            scheduleFilterReload(generation: generation, delay: .milliseconds(100))
            restartActiveSearchIfNeeded()
        }
    }

    // MARK: - Search

    /// Installs the runtime's content index for the local search, or removes it.
    func useCanonicalContentSearch(_ source: CanonicalContentSearch?) {
        searchEngine.canonicalContentSearch = source
    }

    func reportAnswers(to handler: @escaping @Sendable (FeedAnswer) -> Void) {
        Task { await fetcher.reportAnswers(to: handler) }
    }

    func search(
        _ query: String,
        includeSources: Bool = true,
        includeContents: Bool = true,
        demandOnlineContent: Bool
    ) {
        search(
            SearchExpression(legacyQuery: query),
            includeSources: includeSources,
            includeContents: includeContents,
            demandOnlineContent: demandOnlineContent
        )
    }

    func search(
        _ expression: SearchExpression,
        includeSources: Bool = true,
        includeContents: Bool = true,
        demandOnlineContent: Bool,
        isTyping: Bool = false
    ) {
        searchTask?.cancel()
        isSearching = true
        isSearchLoading = true
        resetSearchScan()
        searchGeneration &+= 1
        let generation = searchGeneration
        activeSearchExpression = expression
        activeSearchIncludesSources = includeSources
        activeSearchIncludesContents = includeContents
        activeSearchDemandsOnlineContent = demandOnlineContent
        activeSearchIsTyping = isTyping
        guard expression.canSearch else {
            unifiedSearchResults = .empty
            isSearchLoading = false
            return
        }
        // A submitted search is direct user intent. Keep its local query and
        // live source sweep at the highest practical structured-task priority
        // until the search is changed or closed.
        FeedMetrics.stopwatch("search begin")
        // Under way before the screen is drawn for the new words, and not after.
        let reading = searchEngine.reading(
            expression, includeSources: includeSources, includeContents: includeContents, isTyping: isTyping
        )
        searchTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.refreshUnifiedSearchResults(
                reading,
                expression: expression,
                includeSources: includeSources,
                includeContents: includeContents,
                generation: generation
            )
            guard !Task.isCancelled,
                  self.isSearching,
                  generation == self.searchGeneration else { return }
            // The online half is an explicit demand, never an implicit effect of the local one.
            guard demandOnlineContent, self.searchesOnline else { return }
            guard !self.networkMonitor.isKnownOffline else {
                self.isSearchOffline = true
                return
            }
            await self.runRemoteSearchSweep(
                expression: expression,
                includeContents: includeContents,
                generation: generation
            )
        }
    }

    private func resetSearchScan() {
        isSearchScanning = false
        searchScannedSourceCount = 0
        searchTotalSourceCount = 0
        searchFailedSourceCount = 0
        searchLatestSource = nil
        searchLatestSourceAt = .distantPast
        searchSourcePosts = [:]
        isSearchOffline = false
        searchScanCompleted = false
        searchCanContinue = false
        searchPlan = nil
    }

    private func isCurrentSearch(_ generation: UInt64) -> Bool {
        !Task.isCancelled && isSearching && generation == searchGeneration
    }

    private func refreshUnifiedSearchResults(
        _ reading: Task<UnifiedSearchResults, Never>,
        expression: SearchExpression,
        includeSources: Bool,
        includeContents: Bool,
        generation: UInt64
    ) async {
        let rawResults = await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
        guard isCurrentSearch(generation) else { return }
        // The search reads the catalogue, which does not know the sources the reader added.
        let added = includeSources ? addedSources(matching: expression) : []
        let addedURLs = Set(added.map { OPMLParser.normalizeURL($0.feedURL) })
        let listed = addedURLs.isEmpty ? rawResults.sources
            : rawResults.sources.filter { !addedURLs.contains(OPMLParser.normalizeURL($0.feedURL)) }
        let shown = (added + listed).filter(sourceMatchesActiveSearchFilters)
        let names = await Self.names(of: shown, for: expression)
        guard isCurrentSearch(generation) else { return }
        unifiedSearchResults = UnifiedSearchResults(
            sources: bestSourcesFirst(shown, names: names),
            savedItems: readersLanguageFirst(applyFilters(rawResults.savedItems, searching: true), \.language),
            localItems: readersLanguageFirst(found(rawResults.localItems), \.language)
        )
        isSearchLoading = false
        FeedMetrics.stopwatch("search end")
    }

    /// Those known to be in another language go last; the order is otherwise kept.
    private func readersLanguageFirst<Result>(_ results: [Result], _ language: (Result) -> String?) -> [Result] {
        let isForeign = results.map { result in
            guard !activeLanguages.isEmpty, let code = Self.normalizedLanguageCode(language(result)) else { return false }
            return !activeLanguages.contains(code)
        }
        return zip(results, isForeign).filter { !$0.1 }.map(\.0) + zip(results, isForeign).filter(\.1).map(\.0)
    }

    /// The sources called exactly that, and the ones that carry the words in their name.
    @concurrent
    private nonisolated static func names(
        of sources: [SourceSearchResult], for expression: SearchExpression
    ) async -> (same: Set<Int64>, carried: Set<Int64>) {
        let name = SearchExpression.normalized(expression.requiredTerms.joined(separator: " "))
        return (
            Set(sources.filter { SearchExpression.normalized($0.title) == name }.map(\.id)),
            Set(sources.filter { expression.matches($0.title) || expression.isJoined(in: $0.title) }.map(\.id))
        )
    }

    /// The one called exactly that, then the ones that carry the words in their name, then the ones that only
    /// mention them. In each group the ones that stopped publishing go last.
    private func bestSourcesFirst(
        _ sources: [SourceSearchResult], names: (same: Set<Int64>, carried: Set<Int64>)
    ) -> [SourceSearchResult] {
        let isNamed = { (source: SourceSearchResult) in names.carried.contains(source.id) }
        let namesakes = names.same
        // A name that several share is a word, such as "Music", and says nothing about which one is meant.
        let isExact = { (source: SourceSearchResult) in namesakes.count < 3 && namesakes.contains(source.id) }
        let others = sources.filter { !isExact($0) && $0.activity != "dormant" }
            + sources.filter { !isExact($0) && $0.activity == "dormant" }
        return sources.filter(isExact)
            + readersLanguageFirst(others.filter(isNamed), \.language)
            + readersLanguageFirst(others.filter { !isNamed($0) }, \.language)
    }

    private func addedSources(matching expression: SearchExpression) -> [SourceSearchResult] {
        registry.addedSources
            .filter { expression.matches($0.title + " " + $0.url) }
            .enumerated()
            // Below zero: the catalogue numbers its own from one.
            .map { index, source in
                SourceSearchResult(
                    id: -Int64(index) - 1, title: source.title, feedURL: source.url, siteURL: nil,
                    displayHost: URL(string: source.url)?.host, mediaKind: source.mediaKind,
                    language: source.language, sourceDescription: source.sourceDescription, tags: source.tags,
                    nature: source.nature, activity: source.activity, qualityScore: source.qualityScore,
                    defaultEnabled: source.defaultEnabled
                )
            }
    }

    /// Away from the main actor: a group can bring thousands of texts.
    @concurrent
    private nonisolated static func items(_ items: [FeedItem], matching expression: SearchExpression) async -> [FeedItem] {
        items.filter { expression.matchesWords($0.title + " " + $0.excerpt) }
    }

    /// A podcast named after the term brings hundreds, which its own page shows; the list is everyone's.
    private static let searchStoriesPerSource = 10

    /// What a search may show of these stories. Those of a source the reader took away are not, unless saved.
    private func found(_ items: [FeedItem]) -> [FeedItem] {
        applyFilters(items, searching: true)
            .filter { !removedSourceURLs.contains(OPMLParser.normalizeURL($0.sourceURL)) }
    }

    /// Adds what a source just brought below what is already listed: a row on screen never moves.
    private func listFindings(_ found: [FeedItem]) {
        let listed = unifiedSearchResults.savedItems + unifiedSearchResults.localItems
        var ids = Set(listed.map(\.id))
        var links = Set(listed.map(\.url).filter { !$0.isEmpty })
        let new = self.found(found)
            .sorted { ($0.statedDate ?? .distantPast) > ($1.statedDate ?? .distantPast) }
            .filter { ids.insert($0.id).inserted && ($0.url.isEmpty || links.insert($0.url).inserted) }
            .prefix(Self.searchStoriesPerSource)
        guard !new.isEmpty else { return }
        unifiedSearchResults = UnifiedSearchResults(
            sources: unifiedSearchResults.sources,
            savedItems: unifiedSearchResults.savedItems,
            localItems: unifiedSearchResults.localItems + new
        )
        FeedMetrics.stopwatch("search online")
    }

    /// Runs `work` over the groups in order, `lanes` at a time. A group that answers `false` closes its lane.
    static func sweep<Group: Sendable>(
        _ groups: [Group],
        lanes: Int,
        _ work: @escaping @MainActor (Group) async -> Bool
    ) async {
        var waiting = groups.makeIterator()
        await withTaskGroup(of: Bool.self) { tasks in
            for _ in 0..<max(1, lanes) {
                guard let group = waiting.next() else { break }
                tasks.addTask { await work(group) }
            }
            while let goesOn = await tasks.next() {
                guard goesOn, let group = waiting.next() else { continue }
                tasks.addTask { await work(group) }
            }
        }
    }

    /// A search asks 200 sources; finding nothing, it goes on to 2,000, to 20,000 and to all of them.
    nonisolated static func searchRound(after asked: Int, of all: Int) -> Int {
        min(all, [searchStep, 2_000, 20_000].first { $0 > asked } ?? all)
    }

    /// How many are asked before looking at whether something was found.
    nonisolated private static let searchStep = 200
    /// How many sources named after the term are asked before the newspapers.
    nonisolated private static let searchSubjectLead = 60
    /// After so many refusals in a row, one search asks a site no more.
    nonisolated private static let searchRefusalsOfASite = 8
    /// The source cards whose posts are made ready before anything else.
    nonisolated static let searchReadySources = 5

    /// Who one search asks, in order: the first sources listed, the ones on the subject, the ones that already
    /// gave a result, the most active newspapers in the reader's language, and then whoever has waited longest.
    nonisolated static func searchOrder(
        listed: [FeedSource],
        onSubject: [FeedSource],
        gaveResults: Set<String>,
        eligible: [FeedSource],
        languages: Set<String>,
        lastFetched: [String: Date]
    ) -> [FeedSource] {
        func tier(_ source: FeedSource) -> Int {
            if gaveResults.contains(source.id) { return 0 }
            guard source.nature == "current-sensitive", source.mediaKind == .text else { return 4 }
            let speaksReadersLanguage = languages.isEmpty
                || normalizedLanguageCode(source.language).map(languages.contains) == true
            return (speaksReadersLanguage ? 1 : 2) + (source.activity == "prolific" ? 0 : 1)
        }
        let rest = eligible
            .map { ($0, tier($0), lastFetched[$0.url] ?? .distantPast) }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            .map(\.0)
        var seen = Set<String>()
        let ordered = listed + onSubject.prefix(searchSubjectLead) + rest.prefix(searchStep)
            + onSubject.dropFirst(searchSubjectLead) + rest.dropFirst(searchStep)
        return ordered.filter { seen.insert($0.id).inserted }
    }

    /// Whom one search asks, and whom it already asked.
    private struct SearchPlan {
        let expression: SearchExpression
        let includeContents: Bool
        let sources: [FeedSource]
        let listedIDs: Set<String>
        let readyIDs: Set<String>
        let aboutTerm: Set<String>
        var asked: Set<String> = []
    }

    private var searchStoryCount: Int {
        unifiedSearchResults.savedItems.count + unifiedSearchResults.localItems.count
    }

    /// The reader wants more than what was found.
    func continueSearch() {
        guard isSearching, !isSearchScanning, searchCanContinue else { return }
        let generation = searchGeneration, found = searchStoryCount
        isSearchScanning = true
        searchScanCompleted = false
        searchTask = Task(priority: .userInitiated) { [weak self] in
            await self?.askSources(until: found, generation: generation)
        }
    }

    /// Ends the search where it is. It can be continued.
    func stopSearch() {
        guard isSearchScanning else { return }
        searchTask?.cancel()
        searchTask = nil
        finishSearchScan()
    }

    private func finishSearchScan() {
        isSearchScanning = false
        searchScanCompleted = true
        searchCanContinue = searchPlan.map { $0.asked.count < $0.sources.count } ?? false
        let health = searchHealth
        let readMany = searchScannedSourceCount > Self.searchStep
        searchHealth = []
        Task {
            await saveSourceHealthBatch(health)
            if readMany { await performLightExpurgo() }
        }
    }

    private func runRemoteSearchSweep(
        expression: SearchExpression,
        includeContents: Bool,
        generation: UInt64
    ) async {
        isSearchScanning = true
        let cards = unifiedSearchResults.sources.map { registry.source(forURL: $0.feedURL) ?? $0.sourceReference.feedSource }
        let listedIDs = Set(cards.map(\.id))
        let first = Array(cards.prefix(Self.searchReadySources))
        for source in first { searchSourcePosts[source.id] = .loading }

        var sources = first
        var aboutTerm = listedIDs
        if includeContents {
            let eligible = await sourcesEligibleForActiveSearch()
            // Asked whether or not the reader wants to see them listed.
            let named = cards.isEmpty
                ? await searchEngine.unifiedSearch(expression, includeSources: true, includeContents: false).sources
                    .filter(sourceMatchesActiveSearchFilters)
                    .map { registry.source(forURL: $0.feedURL) ?? $0.sourceReference.feedSource }
                : cards
            guard isCurrentSearch(generation) else { return }
            aboutTerm.formUnion(named.map(\.id))
            sources = Self.searchOrder(
                listed: first,
                onSubject: named.filter { !registry.isSourceExplicitlyDisabled($0.url) },
                gaveResults: Set((unifiedSearchResults.savedItems + unifiedSearchResults.localItems)
                    .map { OPMLParser.normalizeURL($0.sourceURL) }),
                eligible: eligible,
                languages: activeLanguages,
                lastFetched: scheduler.lastFetchedAt
            )
        }
        searchPlan = SearchPlan(
            expression: expression, includeContents: includeContents, sources: sources, listedIDs: listedIDs,
            readyIDs: Set(first.map(\.id)), aboutTerm: aboutTerm
        )
        await askSources(until: 0, generation: generation)
    }

    /// Asks the sources of the plan, one group after another, until there are more stories than `found`.
    private func askSources(until found: Int, generation: UInt64) async {
        guard let plan = searchPlan else { return }
        var waiting = plan.sources.filter { !plan.asked.contains($0.id) }[...]
        var refusalsInARow: [String: Int] = [:]
        while !waiting.isEmpty {
            let group = Array(waiting.prefix(Self.searchStep - searchScannedSourceCount % Self.searchStep))
            waiting = waiting.dropFirst(group.count)
            searchTotalSourceCount = Self.searchRound(after: searchScannedSourceCount, of: plan.sources.count)
            // All that is read is stored here, where old posts leave. The feed's own store never forgets a story, and
            // thousands of sources would fill the device: it gets the first group, and asks the rest at its own pace.
            let feedsTheFeed = searchScannedSourceCount < Self.searchStep
            let answeredBefore = searchScannedSourceCount - searchFailedSourceCount

            await Self.sweep(group, lanes: 24) { [weak self] source in
                guard let self, isCurrentSearch(generation) else { return false }
                let isListed = plan.listedIDs.contains(source.id)
                let host = URL(string: source.url)?.host() ?? source.url
                // A site that refuses one source after another is refusing the search.
                let isRefusing = refusalsInARow[host, default: 0] >= Self.searchRefusalsOfASite
                let shares = feedsTheFeed && !plan.aboutTerm.contains(source.id)
                let posts = isRefusing ? nil : await RSSFetcher.$sharesAnswers.withValue(shares) {
                    await askForSearch(source, isListed: isListed, waits: plan.readyIDs.contains(source.id))
                }
                guard isCurrentSearch(generation) else { return false }
                refusalsInARow[host] = posts == nil ? refusalsInARow[host, default: 0] + 1 : 0
                if isListed {
                    searchSourcePosts[source.id] = posts.map { .ready($0.count) } ?? .unavailable
                }
                if let posts {
                    if plan.includeContents {
                        let matching = await Self.items(posts, matching: plan.expression)
                        guard isCurrentSearch(generation) else { return false }
                        listFindings(matching)
                    }
                    if Date().timeIntervalSince(searchLatestSourceAt) > 0.5 {
                        searchLatestSource = source.title
                        searchLatestSourceAt = Date()
                    }
                } else {
                    searchFailedSourceCount += 1
                }
                searchPlan?.asked.insert(source.id)
                searchScannedSourceCount += 1
                return true
            }
            guard isCurrentSearch(generation) else { return }
            // Nobody answering is the network, and thousands more would say the same.
            let someoneAnswered = searchScannedSourceCount - searchFailedSourceCount > answeredBefore
            if searchStoryCount > found || !someoneAnswered { break }
        }
        finishSearchScan()
    }

    /// Asks one source for its posts and stores them all, matching or not. `nil` when it did not answer.
    private func askForSearch(_ source: FeedSource, isListed: Bool, waits: Bool) async -> [FeedItem]? {
        // P3/P8: the search leads only what no other producer is already refilling.
        let grant = claimSourceDemand([source.url], purpose: .searchSweep)
        guard !grant.led.isEmpty else {
            await waitForRefill(of: source.url)
            return await cachedSourceItems(sourceURLs: [source.url], limit: nil)
        }
        let result = await LegacyAcquisitionGate.$readerAsked.withValue(true) {
            waits ? await fetcher.fetch(source) : await fetcher.fetchQuickly(source)
        }
        guard !Task.isCancelled else {
            finishSourceDemand(grant, outcomes: [:])
            return nil
        }
        let actualNew = await persistFetchedItems(result.items)
        // Stopped while it was being stored: it was not read, and is asked again.
        guard !Task.isCancelled else {
            finishSourceDemand(grant, outcomes: [:])
            return nil
        }
        scheduler.recordFetch(sourceURL: source.url, outcome: result.outcome)
        searchHealth.append((source.url, result.items.isEmpty ? nil : result.items.count))
        totalFetched += result.items.count
        // Stored before it counts as fresh: a source page opened meanwhile must find the posts.
        finishSourceDemand(grant, outcomes: [source.url: result.outcome])
        if !actualNew.isEmpty {
            await matchPersistentSearches(actualNew)
            // A listed source says how many posts are ready, and its page must then have them all.
            if !isListed { await capSourceItemsBatch(Array(Set(actualNew.map(\.sourceURL)))) }
        }
        if result.outcome.isFailed {
            fetchErrorCount += 1
            return nil
        }
        if result.items.isEmpty { emptyFeedCount += 1 }
        return result.items
    }

    /// Someone else is already asking this source: its answer is worth the wait.
    private func waitForRefill(of url: String) async {
        let endpoint = OPMLParser.normalizeURL(url)
        let deadline = Date().addingTimeInterval(20)
        while sourceDemandLedger.isInFlight(endpoint), Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Complete endpoint set for a live content search. This is intentionally
    /// independent from `feed_item`: a source remains eligible even when none
    /// of its content has reached the local database yet.
    func sourcesEligibleForActiveSearch() async -> [FeedSource] {
        refreshCachedTaxonomyFeedURLsIfNeeded()
        let lookup = registry.lookupSnapshot()
        let sourcePool: [FeedSource]

        if let collectionID = activePreset.collectionID {
            let members = (try? await sourceCollectionStore.members(
                collectionID: collectionID
            )) ?? []
            sourcePool = members.map { member in
                registry.source(forURL: member.sourceURL)
                    ?? sourceReference(for: member).feedSource
            }
        } else if !activeNodeIDs.isEmpty {
            sourcePool = cachedTaxonomyFeedURLs.compactMap { url in
                guard !lookup.explicitlyDisabledURLs.contains(url) else {
                    return nil
                }
                return lookup.sourcesByNormalizedURL[url]
            }
        } else if activeContentType != .all {
            sourcePool = lookup.sourcesByNormalizedURL.compactMap { url, source in
                lookup.explicitlyDisabledURLs.contains(url) ? nil : source
            }
        } else {
            sourcePool = registry.enabledSources
        }

        var seenURLs = Set<String>()
        return sourcePool.filter { source in
            let normalizedURL = source.id
            guard seenURLs.insert(normalizedURL).inserted else { return false }
            if activePreset.isLastClicked,
               !clickedSourceURLs.contains(normalizedURL) {
                return false
            }
            if let sourceFilter = presetSourceFilter,
               !sourceFilter.contains(normalizedURL) {
                return false
            }
            if let region = activeRegion,
               source.region != region,
               !source.region.hasPrefix(region + "/") {
                return false
            }
            if !activeLanguages.isEmpty,
               let language = Self.normalizedLanguageCode(source.language),
               !activeLanguages.contains(language) {
                return false
            }
            if !activeNodeIDs.isEmpty,
               !cachedTaxonomyFeedURLs.contains(normalizedURL) {
                return false
            }
            return sourceMatches(source, contentType: activeContentType)
        }
    }

    private func sourceMatchesActiveSearchFilters(_ result: SourceSearchResult) -> Bool {
        let normalizedURL = OPMLParser.normalizeURL(result.feedURL)
        if activePreset.isLastClicked, !clickedSourceURLs.contains(normalizedURL) {
            return false
        }
        if let sourceFilter = presetSourceFilter, !sourceFilter.contains(normalizedURL) {
            return false
        }

        let registered = registry.source(forURL: normalizedURL)
        if let region = activeRegion {
            guard let sourceRegion = registered?.region,
                  sourceRegion == region || sourceRegion.hasPrefix(region + "/")
            else { return false }
        }
        if !activeNodeIDs.isEmpty {
            refreshCachedTaxonomyFeedURLsIfNeeded()
            guard cachedTaxonomyFeedURLs.contains(normalizedURL) else { return false }
        }
        let mediaKind = registered?.mediaKind ?? result.mediaKind
        switch activeContentType {
        case .all: break
        case .text: guard mediaKind == .text else { return false }
        case .video: guard mediaKind == .video else { return false }
        case .audio: guard mediaKind == .audio else { return false }
        case .forum: guard mediaKind == .forum else { return false }
        }
        return true
    }

    func clearSearch() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        isSearchLoading = false
        resetSearchScan()
        activeSearchExpression = .empty
        activeSearchDemandsOnlineContent = false
        searchGeneration &+= 1
        unifiedSearchResults = .empty
    }

    func cancelSearchScan() {
        guard isSearchScanning else { return }
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        isSearchLoading = false
        isSearchScanning = false
        searchScanCompleted = false
    }

    private func restartActiveSearchIfNeeded() {
        guard isSearching, activeSearchExpression.canSearch else { return }
        if isEditingFilters {
            searchTask?.cancel()
            searchTask = nil
            isSearchLoading = false
            isSearchScanning = false
            searchNeedsRestartAfterFilterEditing = true
            return
        }
        search(
            activeSearchExpression,
            includeSources: activeSearchIncludesSources,
            includeContents: activeSearchIncludesContents,
            demandOnlineContent: activeSearchDemandsOnlineContent,
            isTyping: activeSearchIsTyping
        )
    }

    // MARK: - Read & Seen

    func markAsSeen(_ itemID: String) {
        guard consumedItemIDs.insert(itemID).inserted else { return }
        reservoir.readItemIDs = consumedItemIDs
        let now = Int(Date().timeIntervalSince1970)
        Task {
            try await db.write { db in
                try db.execute(
                    sql: "UPDATE feed_item SET consumed_at = COALESCE(consumed_at, ?) WHERE id = ?",
                    arguments: [now, itemID]
                )
            }
        }
    }

    func markAsRead(_ itemID: String) {
        readItemIDs.insert(itemID)
        consumedItemIDs.insert(itemID)
        reservoir.readItemIDs = consumedItemIDs
        // Update stamped item in-place so only this card re-renders.
        // Do NOT bump visibleItemsGeneration — read-state must not invalidate caches.
        if let idx = visibleItems.firstIndex(where: { $0.id == itemID }) {
            display.mutateVisibleItem(at: idx) { $0.isRead = true }
        }
        Task {
            try await db.write { db in
                try db.execute(sql: """
                    UPDATE feed_item
                    SET is_read = 1, consumed_at = COALESCE(consumed_at, ?)
                    WHERE id = ?
                """, arguments: [Int(Date().timeIntervalSince1970), itemID])
            }
        }
    }

    /// A story opened from a search. The feed may be the only one to have it: the reader's own database keeps it from
    /// here on, under the id its card has.
    func markAsClicked(_ item: FeedItem) {
        let story = CanonicalContentSearch.durable(item)
        markAsClicked(story.id, keeping: story)
        searchEngine.canonicalContentSearch?.opened(story)
    }

    func markAsClicked(_ itemID: String, keeping story: FeedItem? = nil) {
        let wasAlreadyClicked = clickedItemIDs.contains(itemID)
        let clickedItem = visibleItems.first(where: { $0.id == itemID })
        readItemIDs.insert(itemID)
        consumedItemIDs.insert(itemID)
        clickedItemIDs.insert(itemID)
        reservoir.readItemIDs = consumedItemIDs
        if let idx = visibleItems.firstIndex(where: { $0.id == itemID }) {
            display.mutateVisibleItem(at: idx) { $0.isRead = true }
        }
        let now = Int(Date().timeIntervalSince1970)
        let record = story.map { FeedItemRecord(from: $0, region: $0.region, language: $0.language) }
        Task {
            try await db.write { db in
                try record?.insert(db, onConflict: .ignore)
                try db.execute(sql: """
                    UPDATE feed_item
                    SET is_read = 1, opened_at = ?, clicked_at = ?,
                        consumed_at = COALESCE(consumed_at, ?)
                    WHERE id = ?
                """, arguments: [now, now, now, itemID])
            }
            if let sourceURL: String = try? await db.read({ db in
                try String.fetchOne(
                    db,
                    sql: "SELECT source_url FROM feed_item WHERE id = ?",
                    arguments: [itemID]
                )
            }) {
                clickedSourceURLs.insert(OPMLParser.normalizeURL(sourceURL))
            }
            if activePreset.isLastClicked {
                await loadLastClickedFeed()
            }
            if !wasAlreadyClicked, let clickedItem {
                await learnCuratedPreference(from: clickedItem)
            }
        }
    }

    /// A curated feed that adjusts itself takes each opened post as a sign of what the reader likes.
    func learnCuratedPreference(from item: FeedItem) async {
        guard let curatedID = activePreset.curatedFeedID,
              let source = registry.source(forURL: item.sourceURL) else {
            return
        }
        // Persist the updated recipe WITHOUT triggering a feed refresh.
        // updateCuratedFeed calls scheduleSourceEnablementRefresh which would
        // reload the feed while the user is reading — violating the rule that
        // opening content must never interfere with the feed.
        try? await curatedFeedStore.learn(id: curatedID, opening: source, title: item.title)
    }

    /// Bulk mark-as-read — single UPDATE with WHERE id IN (...) instead of
    /// N individual writes. Same pattern as shakeToRefresh.
    func markAllAsRead(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            readItemIDs.insert(id)
            consumedItemIDs.insert(id)
        }
        reservoir.readItemIDs = consumedItemIDs
        // Update stamped items in-place — do NOT bump visibleItemsGeneration.
        let idSet = Set(ids)
        for idx in visibleItems.indices where idSet.contains(visibleItems[idx].id) {
            display.mutateVisibleItem(at: idx) { $0.isRead = true }
        }
        let now = Int(Date().timeIntervalSince1970)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        Task {
            try await db.write { db in
                try db.execute(sql: """
                    UPDATE feed_item SET is_read = 1,
                        consumed_at = COALESCE(consumed_at, \(now))
                    WHERE id IN (\(placeholders))
                """, arguments: StatementArguments(ids))
            }
        }
    }

    func markAsUnread(_ itemID: String) {
        readItemIDs.remove(itemID)
        reservoir.readItemIDs = consumedItemIDs
        // Update stamped item in-place — symmetric with markAsRead/markAllAsRead.
        // Do NOT bump visibleItemsGeneration: read-state must not invalidate
        // caches. The view re-renders this card from the item struct change
        // without needing a generation bump.
        if let idx = visibleItems.firstIndex(where: { $0.id == itemID }) {
            display.mutateVisibleItem(at: idx) { $0.isRead = false }
        }
        Task {
            try await db.write { db in
                // `consumed_at` intentionally remains: unread changes the
                // visual read state but never requeues an already seen card.
                try db.execute(sql: "UPDATE feed_item SET is_read = 0 WHERE id = ?", arguments: [itemID])
            }
        }
    }

    struct ReadingStats: Equatable { var read = 0; var topCategory: String? }

    func readingStats() async -> ReadingStats {
        (try? await db.read { db in
            ReadingStats(
                read: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feed_item WHERE is_read = 1") ?? 0,
                topCategory: try String.fetchOne(db, sql: """
                    SELECT category FROM feed_item WHERE is_read = 1
                    GROUP BY category ORDER BY COUNT(*) DESC, category LIMIT 1
                    """)
            )
        }) ?? ReadingStats()
    }

    func clearReadHistory() async {
        readItemIDs.removeAll()
        clickedItemIDs.removeAll()
        clickedSourceURLs.removeAll()
        reservoir.readItemIDs = consumedItemIDs
        if activePreset.isLastClicked {
            reservoir.clear()
            setVisibleItems([], settlesPhase: false)
        }
        do {
            try await db.write { db in
                try db.execute(sql: "UPDATE feed_item SET is_read = 0, opened_at = NULL, clicked_at = NULL")
            }
        } catch {
            Log.db.error("Failed to clear the read history: \(error.localizedDescription)")
        }
    }

    func clearAllBookmarks() async {
        await bookmarkStore.clearAllBookmarks()
        await reloadBookmarks()
    }

    // MARK: - Source health

    func toggleSource(_ sourceURL: String) {
        let wasEnabled = registry.isSourceEnabled(sourceURL)
        registry.toggleSource(sourceURL)
        if activePreset.isSmartFeed {
            scheduleSourceEnablementRefresh()
            return
        }
        if !wasEnabled {
            // Enabling a single feed — fetch it immediately
            if !LegacyAcquisitionGate.isClosed, let source = registry.sources.first(where: { $0.url == sourceURL }) {
                // Same pattern as setRegionEnabled: hold a reference so a
                // rapid toggle can cancel the in-flight enable, and guard on
                // filterGeneration so stale fetches never publish results
                // after a filter/preset change.
                let generation = filterGeneration
                sourceToggleTask?.cancel()
                sourceToggleTask = Task { [weak self] in
                    guard let self else { return }
                    let result = await fetcher.fetchAll([source], maxConcurrent: 1)
                    let actualNew = await persistFetchedItems(result.items)
                    guard !Task.isCancelled, !actualNew.isEmpty else { return }
                    // Prepend to visible feed
                    var combined = actualNew
                    combined.append(contentsOf: reservoir.visibleItems)
                    // Inputs collected here, so this is the composition to carry.
                    // The filter generation alone cannot prove the composition:
                    // a preset change bumps presetGeneration and the epoch without
                    // touching it, and `applyUpdate(.replace())` validates nothing
                    // itself.
                    let ctx = display.activePresentationContext
                    let interleaved = await reservoir.computeSeed(
                        items: combined, presetMultipliers: presetMultipliers
                    )
                    guard !Task.isCancelled,
                          generation == filterGeneration,
                          ctx.epoch == self.presentationEpoch else { return }
                    reservoir.commitSeed(interleaved, presetMultipliers: presetMultipliers)
                    applyUpdate(.replace(applyFilters(reservoir.visibleItems)))
                    reservoirCount = reservoir.reservoirCount
                }
            }
        } else {
            // Disabling — remove only this feed's items, not its whole region.
            sourceToggleTask?.cancel()
            reservoir.removeSource(sourceURL)
            applyUpdate(.replace(applyFilters(reservoir.visibleItems)))
            reservoirCount = reservoir.reservoirCount
        }
    }

    func isCategoryEnabled(_ category: String) -> Bool {
        registry.status(of: SourceRegistry.categoryKey(category)) != .off
    }

    func toggleCategory(_ category: String) {
        setCategoryEnabled(category, enabled: registry.status(of: SourceRegistry.categoryKey(category)) == .off)
    }

    func setCategoryEnabled(_ category: String, enabled: Bool) {
        registry.setCategoryEnabled(category, enabled: enabled)
        scheduleSourceEnablementRefresh()
    }

    /// Resets all source toggles to default (enabled). Used by "Reset All Data".
    func resetAllSourceToggles() {
        registry.resetAllToggles()
        scheduleSourceEnablementRefresh()
    }

    // MARK: - Preset management

    /// Change the active feed preset. Rebuilds the scoring multiplier dictionary
    /// and triggers a feed reload so the new ordering takes effect.
    /// For collection presets, eagerly fetches all member content (same as
    /// "Open Collection Feed") and seeds the main feed with results.
    private func resetSmartFeedProgress() {
        for (key, task) in smartFeedRefreshesInFlight where key.preset != nil { task.cancel() }
        hasReachedTheEnd = false
        tailTopUpTask?.cancel()
        tailTopUpAttempts = 0
        smartFeedFilterReport = nil
        isRefreshingSmartFeed = false
        smartFeedArrivalKinds = [:]
        smartFeedArrivals = FeedArrivals()
        lastSmartFeedTailRefreshAt = nil
    }

    func setPreset(_ preset: PresetSelector) {
        guard preset != activePreset else { return }
        leaveBookmarkBox()
        // Its stories take a moment to be read, and until then the screen must not say there are none.
        if preset.isSmartFeed {
            display.setLoadingState(.refreshing)
        } else if activePreset.isSmartFeed {
            display.setLoadingState(.idle)
        }
        activePreset = preset
        Settings.activePreset = preset
        // Another one when the feed could not be read.
        let preset = activePreset
        speakTheRecipesLanguages()
        // Update presentation mode for the new preset
        switch preset {
        case .collection(let id, _): currentMode = .collection(id)
        case .smartFeed(let id, _): currentMode = .smartFeed(id)
        case .lastClicked: currentMode = .lastClicked
        default: currentMode = .main
        }
        activeSmartFeedItemIDs = []
        activeSmartFeedFilteredItemIDs = []
        activeSmartFeedIsCollectionScoped = false
        resetSmartFeedProgress()
        if preset.isSmartFeed, !visibleItems.isEmpty {
            setVisibleItems([], settlesPhase: false, isUserInitiated: true)
        }
        presetGeneration &+= 1
        let (oldContext, newContext) = display.advanceEpoch(
            mode: currentMode,
            filterGeneration: filterGeneration,
            presetGeneration: presetGeneration
        )
        if usePreparedPipeline {
            Task { [weak self] in
                guard let self else { return }
                await self.runwayController.stop(context: oldContext)
                await self.runwayController.start(context: newContext)
            }
        }
        let capturedGeneration = presetGeneration

        // Cancel every task that can publish or clear content under the old
        // preset. Cancellation alone is not sufficient (a task may have already
        // passed its last suspension point), so every downstream site also
        // validates preset + generation before mutating shared state.
        presetRebuildTask?.cancel()
        sourceEnablementRefreshTask?.cancel()
        progressiveFetchTask?.cancel()
        coverageMiningTask?.cancel()
        backgroundRefreshTask?.cancel()
        filterDebounceTask?.cancel()
        startSmartFeedMaintenance(initialDelay: preset.isSmartFeed ? 5 : 30)

        presetRebuildTask = Task { [weak self] in
            guard let self else { return }
            await self.rebuildPresetMultipliers(for: preset)
            guard !LegacyAcquisitionGate.isClosed else {
                // The runtime's session draws every other selection: only the stored ones are read here.
                guard !Task.isCancelled, self.activePreset == preset else { return }
                self.restartActiveSearchIfNeeded()
                await self.loadStoredSelection()
                return
            }
            guard !Task.isCancelled, self.activePreset == preset,
                  self.presetGeneration == capturedGeneration else { return }
            self.restartActiveSearchIfNeeded()

            if let smartFeedID = preset.smartFeedID {
                await self.openSmartFeed(id: smartFeedID)
            } else if preset.isLastClicked {
                await self.loadLastClickedFeed()
            } else if case .collection(let collectionID, _) = preset {
                await self.loadCollectionPresetFeed(
                    collectionID: collectionID,
                    expectedPreset: preset,
                    expectedGeneration: capturedGeneration
                )
            } else {
                self.scheduleSourceEnablementRefresh(
                    expectedPreset: preset,
                    generation: capturedGeneration
                )
            }
        }
    }

    /// Fire-and-forget variant that captures the current preset and generation.
    /// Used only when the caller has already validated externally or the
    /// generation guard is not needed.
    private func loadCollectionPresetFeed(
        collectionID: Int64
    ) async {
        await loadCollectionPresetFeed(
            collectionID: collectionID,
            expectedPreset: activePreset,
            expectedGeneration: presetGeneration
        )
    }

    /// Display retained collection content immediately, then refresh every
    /// member and reseed the same reservoir with the merged result.
    /// Always validates that the preset and generation have not changed,
    /// so stale tasks cannot mutate shared state.
    private func loadCollectionPresetFeed(
        collectionID: Int64,
        expectedPreset: PresetSelector,
        expectedGeneration: Int64
    ) async {
        do {
            // Validate before mutating shared state — cancellation alone is not
            // sufficient because the task may have passed its last suspension.
            guard activePreset == expectedPreset && presetGeneration == expectedGeneration
            else { return }

            display.setLoadingState(.refreshing)
            defer {
                if activePreset == expectedPreset && presetGeneration == expectedGeneration {
                    display.setLoadingState(.idle)
                    display.setIsPreparingInitialRunway(false)
                    // Settle the phase on every exit path — without this,
                    // a collection preset that fails or returns nothing
                    // leaves the phase at .preparing forever (infinite
                    // "Loading your feed...").
                    if display.visibleItems.isEmpty {
                        display.setFeedDisplayPhase(.empty(contextID: presentationEpoch))
                    } else {
                        display.setFeedDisplayPhase(.ready(contextID: presentationEpoch))
                    }
                }
            }

            try await hydrateCollectionPresetFromCache(collectionID: collectionID)
            guard !Task.isCancelled else { return }

            let result = try await loadSourceCollectionContent(collectionID: collectionID)
            guard !Task.isCancelled,
                  case .collection(let currentID, _) = activePreset,
                  currentID == collectionID else { return }
            // Re-validate generation before publishing; a newer preset may have
            // been selected while the network fetch was in flight.
            guard activePreset == expectedPreset && presetGeneration == expectedGeneration
            else { return }
            await publishCollectionPresetItems(result.items, collectionID: collectionID)
            lastRefreshDate = .now
        } catch {
            Log.feed.error("collection preset load failed: \(error)")
        }
    }

    /// Read only the collection's retained rows. This is the fast startup path:
    /// no catalog-wide candidate scan and no network dependency before first paint.
    private func hydrateCollectionPresetFromCache(collectionID: Int64) async throws {
        let members = try await sourceCollectionStore.members(collectionID: collectionID)
        let items = await cachedSourceItems(
            sourceURLs: members.map(\.sourceURL),
            limit: 1_000
        )
        guard !Task.isCancelled else { return }
        await publishCollectionPresetItems(items, collectionID: collectionID)
    }

    /// Collection items still use the normal filters and Reservoir interleave;
    /// membership merely replaces global source enablement as the allowlist.
    private func publishCollectionPresetItems(_ items: [FeedItem], collectionID: Int64) async {
        // Identity for this operation is the collection plus the filter
        // generation the items were filtered with — deliberately NOT the epoch:
        // applying a preset is re-entrant (a round trip back to the same
        // collection bumps the epoch, and a discarded editorial flush can bump it
        // again while this operation is still the right one). A *filter* change
        // mid-await is what would make these items stale, and
        // `applyUpdate(.replace())` validates nothing itself.
        guard case .collection(let currentID, _) = activePreset,
              currentID == collectionID else { return }
        let filterGenerationAtStart = filterGeneration
        let filteredItems = applyFilters(items, includeConsumed: false)
        let interleaved = await reservoir.computeSeed(
            items: filteredItems, presetMultipliers: presetMultipliers
        )
        guard !Task.isCancelled,
              filterGenerationAtStart == filterGeneration,
              case .collection(let latestID, _) = activePreset,
              latestID == collectionID else {
            Log.feed.info("""
                [PresetTrace] collection seed dropped: cancelled=\(Task.isCancelled) \
                filterGen \(filterGenerationAtStart)→\(self.filterGeneration) \
                collection \(collectionID)→\(String(describing: self.activePreset))
                """)
            return
        }
        reservoir.commitSeed(interleaved, presetMultipliers: presetMultipliers)
        applyUpdate(.replace(reservoir.visibleItems))
        reservoirCount = reservoir.reservoirCount
    }

    /// What the reader opened, newest first. Visibility-only impressions never write `clicked_at`.
    private func openedRecords(limit: Int) async -> [FeedItemRecord] {
        (try? await db.read { db in
            try FeedItemRecord.fetchAll(db, sql: """
                SELECT * FROM feed_item
                WHERE clicked_at IS NOT NULL
                ORDER BY clicked_at DESC, id
                LIMIT ?
                """, arguments: [limit])
        }) ?? []
    }

    func openedItems(limit: Int) async -> [FeedItem] { await openedRecords(limit: limit).map { $0.toFeedItem() } }

    func items(ids: [String]) async -> [FeedItem] {
        (try? await db.read { db in
            try FeedItemRecord.filter(ids.contains(Column("id"))).fetchAll(db).map { $0.toFeedItem() }
        }) ?? []
    }

    /// Fixed history feed ordered by actual content taps, newest first.
    private func loadLastClickedFeed() async {
        let records = await openedRecords(limit: 1_000)
        guard activePreset.isLastClicked else { return }
        // The feed's runtime records its opens in the database alone.
        clickedItemIDs.formUnion(records.map(\.id))
        clickedSourceURLs.formUnion(records.map { OPMLParser.normalizeURL($0.sourceURL) })
        currentMode = .lastClicked
        reservoir.clear()
        reservoirCount = 0
        setVisibleItems(applyFilters(records.map { $0.toFeedItem() }))
        display.setLoadingState(.idle)
    }

    /// Reads the page of a selection made of stored posts, which no feed runtime composes.
    private func loadStoredSelection() async {
        let epoch = presentationEpoch
        if let smartFeedID = activePreset.smartFeedID {
            await openSmartFeed(id: smartFeedID)
        } else if activePreset.isLastClicked {
            await loadLastClickedFeed()
        } else {
            return
        }
        guard epoch == presentationEpoch else { return }
        display.setIsPreparingInitialRunway(false)
        display.setLoadingState(.idle)
        display.setFeedDisplayPhase(
            visibleItems.isEmpty ? .empty(contextID: presentationEpoch) : .ready(contextID: presentationEpoch)
        )
    }

    /// Moves when the sources a preset stands for do, without the preset itself changing.
    private(set) var presetSourcesRevision = 0

    /// The sources a preset narrows the feed to, or `nil` when it narrows nothing.
    func presetSources(of preset: PresetSelector, recipe: FeedRecipe?) async throws -> PresetSources? {
        switch preset {
        case .collection(let id, _):
            let members = try await sourceCollectionStore.members(collectionID: id)
            return .members(members.map { registry.source(forURL: $0.sourceURL) ?? sourceReference(for: $0).feedSource })
        case .curatedFeed:
            return recipe.map(PresetSources.recipe)
        case .editorial(.everything), .everything, .lastClicked, .smartFeed:
            return nil
        case .editorial:
            return .preferred(by: preset)
        }
    }

    /// Rebuild the `presetMultipliers` dictionary from the current preset
    /// and enabled sources. Called on preset change and source registry reload.
    /// - Parameter expectedPreset: The preset this rebuild was dispatched for.
    ///   If `activePreset` no longer matches, the result is discarded to prevent
    ///   a stale write from a cancelled/overwritten task.
    func rebuildPresetMultipliers(for expectedPreset: PresetSelector? = nil) async {
        let targetPreset = expectedPreset ?? activePreset
        switch targetPreset {
        case .collection(let collectionID, _):
            // Resolve collection member URLs — this is an EXCLUSIVE allowlist,
            // not a scoring boost. Only these sources are fetched and shown.
            let members = (try? await sourceCollectionStore.members(collectionID: collectionID)) ?? []
            if Task.isCancelled || activePreset != targetPreset { return }

            // If the collection was deleted, fall back to Everything.
            if members.isEmpty {
                let allCollections = (try? await sourceCollectionStore.allCollections()) ?? []
                if !allCollections.contains(where: { $0.id == collectionID }) {
                    activePreset = .everything
                    Settings.activePreset = .everything
                    activeCollectionMemberURLs = []
                    presetMultipliers = [:]
                    presetSourceFilter = nil
                    return
                }
            }

            // Build the normalized URL allowlist from both member records and
            // matching registry sources. Normalized because all comparisons
            // (applyFilters, source pool, coverage) normalize at lookup time.
            let normalizedMembers = Set(members.map { OPMLParser.normalizeURL($0.sourceURL) })
            let registryMatches = registry.enabledSources
                .filter { normalizedMembers.contains($0.id) }
                .map { $0.id }
            presetSourceFilter = normalizedMembers.union(registryMatches)
            activeCollectionMemberURLs = []  // unused for collections; kept for compatibility
            // Collections use exclusive filtering, not scoring — no multipliers needed
            presetMultipliers = [:]
        case .curatedFeed(let curatedFeedID, _):
            var isGone = false
            do {
                isGone = try await !curatedFeedStore.hasFeed(id: curatedFeedID)
            } catch {
                Log.db.error("Curated feed \(curatedFeedID) could not be looked up and stays open: \(error)")
            }
            guard !isGone else {
                if activePreset == targetPreset {
                    activePreset = .everything
                    Settings.activePreset = .everything
                    presetMultipliers = [:]
                    presetSourceFilter = nil
                }
                return
            }
            if Task.isCancelled || activePreset != targetPreset { return }
            activeCollectionMemberURLs = []
            presetSourceFilter = nil
            // Its preferences act in the lanes of the recipe, and not a second time here.
            presetMultipliers = [:]
        default:
            if Task.isCancelled { return }
            activeCollectionMemberURLs = []
            presetSourceFilter = nil
            guard !LegacyAcquisitionGate.isClosed else { return }
            presetMultipliers = PresetScorer.buildMultipliers(
                preset: targetPreset,
                sources: registry.enabledSources,
                collectionMemberURLs: []
            )
        }
    }

    /// The language filter opens with the languages of the feed, and is the reader's to change from there.
    private func speakTheRecipesLanguages() {
        guard let activeRecipe else { return }
        activeLanguages = Set(activeRecipe.allLanguages)
        turnOnCountriesOfChosenLanguages()
        hasUserClearedLanguageFilter = false
        persistFilters()
    }

    func setTopicRegionsEnabled(_ enabled: Bool) {
        registry.setTopicRegionsEnabled(enabled)
        scheduleSourceEnablementRefresh()
    }

    func scheduleSourceEnablementRefresh(
        expectedPreset: PresetSelector? = nil,
        generation: Int64 = 0
    ) {
        sourceEnablementRefreshTask?.cancel()
        if activePreset.isSmartFeed {
            resetSmartFeedProgress()
            _ = display.advanceEpoch(mode: currentMode, filterGeneration: filterGeneration, presetGeneration: presetGeneration)
            sourceEnablementRefreshTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.loadStoredSelection()
            }
            return
        }
        guard !LegacyAcquisitionGate.isClosed else {
            sourceEnablementRefreshTask = Task { [weak self] in await self?.loadStoredSelection() }
            return
        }
        sourceEnablementRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            // If a newer preset was selected while this task was sleeping,
            // discard — the flush would clear correctly-hydrated content.
            if generation != 0,
               activePreset != expectedPreset || presetGeneration != generation {
                return
            }
            if let smartFeedID = activePreset.smartFeedID {
                await openSmartFeed(id: smartFeedID)
                return
            }
            guard !runtimeComposesPage else { return }
            // If a collection preset is active, route through the collection-aware
            // path instead of flushing. A generic flush + reloadFromSQLite would
            // miss external-source items and read items.
            if presetSourceFilter != nil,
               case .collection(let cid, _) = activePreset {
                display.setLoadingState(.refreshing)
                // Hydrate from cache for immediate display. Network refresh is
                // optional — only for persistent stores to keep the feed current.
                do {
                    try await hydrateCollectionPresetFromCache(collectionID: cid)
                } catch {
                    Log.feed.error("collection source-enablement refresh hydrate failed: \(error)")
                }
                if usesPersistentStorage {
                    Task { [weak self] in
                        guard let self else { return }
                        await self.loadCollectionPresetFeed(
                            collectionID: cid,
                            expectedPreset: activePreset,
                            expectedGeneration: presetGeneration
                        )
                    }
                }
                return
            }
            display.setLoadingState(.refreshing)
            self.applyUpdate(.flush())
        }
    }

    /// Consecutive failures for a source URL.
    func consecutiveFailures(for sourceURL: String) -> Int {
        scheduler.consecutiveFailures[sourceURL] ?? 0
    }

    // MARK: - Private: fetch

    /// Persist freshly fetched items to SQLite and register them in the
    /// in-memory dedup set, atomically and consistently. Shared by every fetch
    /// path so none can diverge:
    /// - Deduplicates within the batch AND against already-loaded IDs, so two
    ///   feeds returning the same item in one batch can't collide on insert.
    /// - Writes in a single transaction, tolerating individual row failures, so
    ///   one bad/duplicate row can't roll back the whole batch.
    /// - Registers `loadedIDs` only after the write is attempted, so memory
    ///   reflects what was actually stored (no desync on write failure).
    ///
    /// Returns the deduplicated new items for the reservoir / prefetch / search.

    /// Merge incoming items with existing ones by ID.
    /// When an Atom entry has the same id but newer updated date, replace the old.
    nonisolated static func mergeItems(_ incoming: [FeedItem], into existing: [FeedItem]) -> [FeedItem] {
        var merged = Dictionary(grouping: existing + incoming, by: \.id)
            .compactMapValues { items in
                items.max { a, b in
                    let dateA = a.updatedAt ?? a.publishedAt
                    let dateB = b.updatedAt ?? b.publishedAt
                    return (dateA ?? .distantPast) < (dateB ?? .distantPast)
                }
            }
        return Array(merged.values)
    }

    @discardableResult
    func persistFetchedItems(_ items: [FeedItem], regionOverride: String? = nil) async -> [FeedItem] {
        // `loadedIDs` is what this session loaded into memory, not what the database holds: after a relaunch,
        // an item whose Atom entry the source refetched again is persisted but unknown to the set, and
        // inserting it a second time collides on the primary key — the insert loop skips it and the revision
        // (and the artwork repair) is dropped. Ask the DB once for the ids the set does not know, so existence
        // in the DB, not in memory, decides insert vs update.
        var seen = Set<String>()
        var unknown: [FeedItem] = []
        var updateCandidates: [FeedItem] = []
        for item in items {
            guard seen.insert(item.id).inserted else { continue }
            if loadedIDs.contains(item.id) {
                updateCandidates.append(item)
            } else {
                unknown.append(item)
            }
        }
        let persistedIDs: Set<String>
        if unknown.isEmpty {
            persistedIDs = []
        } else {
            let unknownIDs = unknown.map(\.id)
            let records = (try? await db.read { db in
                try FeedItemRecord.fetchAll(db, keys: unknownIDs)
            }) ?? []
            persistedIDs = Set(records.map(\.id))
        }
        var actualNew: [FeedItem] = []
        for item in unknown {
            if persistedIDs.contains(item.id) {
                updateCandidates.append(item)
            } else {
                actualNew.append(item)
            }
        }
        // Existing IDs are normally skipped, but a newer parser may recover
        // artwork that an older build missed. Repair only empty image fields so
        // read state, bookmarks, and other persisted metadata stay untouched.
        let imageRepairs = items.compactMap { item -> (id: String, imageURL: String)? in
            guard loadedIDs.contains(item.id) || persistedIDs.contains(item.id),
                  let imageURL = item.bestImageURL else { return nil }
            return (item.id, imageURL)
        }

        // For items already in the DB, use mergeItems to determine if the
        // incoming version is newer (Atom entry update-by-ID). Only persist
        // updates when the incoming item has a newer updatedAt/publishedAt.
        var itemsToUpdate: [FeedItem] = []
        if !updateCandidates.isEmpty {
            let candidates = updateCandidates  // let copy for Sendable closure
            do {
                // Compared where they are read: a search does this for thousands of sources.
                let compared = try await db.read { db in
                    let existingItems = try FeedItemRecord.fetchAll(db, keys: candidates.map(\.id)).map { $0.toFeedItem() }
                    let existingByID = Dictionary(uniqueKeysWithValues: existingItems.map { ($0.id, $0) })
                    var newer: [FeedItem] = [], absent: [FeedItem] = []
                    for mergedItem in Self.mergeItems(candidates, into: existingItems) {
                        // Not actually in DB despite being in loadedIDs — treat as new
                        guard let existing = existingByID[mergedItem.id] else { absent.append(mergedItem); continue }
                        // Whole seconds: the DB stores Int(epoch), so sub-second differences are truncation
                        // artifacts, not real content updates (e.g. Atom entry refresh).
                        let mergedDate = mergedItem.updatedAt ?? mergedItem.publishedAt
                        let existingDate = existing.updatedAt ?? existing.publishedAt
                        if Int(mergedDate.timeIntervalSince1970) > Int(existingDate.timeIntervalSince1970) {
                            newer.append(mergedItem)
                        }
                    }
                    return (newer: newer, absent: absent)
                }
                itemsToUpdate = compared.newer
                actualNew += compared.absent
            } catch {
                Log.db.warning("persistFetchedItems: merge error: \(error.localizedDescription)")
                actualNew.append(contentsOf: updateCandidates)
            }
        }

        guard !actualNew.isEmpty || !itemsToUpdate.isEmpty else {
            guard !imageRepairs.isEmpty else { return [] }
            do {
                try await db.write { db in
                    for repair in imageRepairs {
                        try db.execute(
                            sql: "UPDATE feed_item SET image_url = ? WHERE id = ? AND image_url IS NULL",
                            arguments: [repair.imageURL, repair.id]
                        )
                    }
                }
            } catch {
                Log.db.warning("persistFetchedItems: image repair failed: \(error.localizedDescription)")
            }
            return []
        }

        // Combine new items and updates for enrichment
        let allItems = actualNew + itemsToUpdate
        let newCount = actualNew.count

        // Collect regions + explicit source languages on the main actor
        // (dictionary lookups are O(1) and cheap). Language detection via
        // NLLanguageRecognizer runs in a detached task to avoid blocking UI.
        let regions: [String] = allItems.map { regionOverride ?? registry.regionFor(sourceURL: $0.sourceURL) }
        let detectionInputs: [LanguageDetectionInput] = allItems.map { item in
            let itemLang = Self.normalizedLanguageCode(item.language)
            let sourceLang = Self.normalizedLanguageCode(registry.languageFor(sourceURL: item.sourceURL))
            // Item-level language is authoritative; source-level (OPML) can
            // be overridden by detection when content text disagrees.
            return LanguageDetectionInput(
                title: item.title,
                excerpt: item.excerpt,
                explicitLanguage: itemLang ?? sourceLang
            )
        }
        // Each item with its region, its language, the normalized address of its source and how many days ago it is
        // from, so that what is in memory matches exactly what is written to SQLite.
        let enriched: [FeedItem] = await Task.detached(priority: .utility) {
            let languages = Self.detectLanguages(detectionInputs)
            guard languages.count == allItems.count else { return [] }
            let todayStart = Calendar.current.startOfDay(for: Date())
            return allItems.indices.map { i in
                let itemStart = Calendar.current.startOfDay(for: allItems[i].publishedAt)
                return allItems[i]
                    .replacingMetadata(region: regions[i], language: languages[i])
                    .withNormalizedSourceURL
                    .withSectionDayOffset(Int(todayStart.timeIntervalSince(itemStart) / 86400))
            }
        }.value
        guard enriched.count == allItems.count else {
            Log.db.error("persistFetchedItems: count mismatch — items=\(allItems.count) enriched=\(enriched.count)")
            return []
        }
        let newEnriched = Array(enriched.prefix(newCount))
        let updateEnriched = Array(enriched.suffix(itemsToUpdate.count))

        do {
            // Single batch write. New items are inserted; items that were
            // already in the DB but have a newer updatedAt/publishedAt
            // (Atom entry update-by-ID) are updated via mergeItems.
            let succeeded: [FeedItem] = try await db.write { db -> [FeedItem] in
                for repair in imageRepairs {
                    try db.execute(
                        sql: "UPDATE feed_item SET image_url = ? WHERE id = ? AND image_url IS NULL",
                        arguments: [repair.imageURL, repair.id]
                    )
                }
                var ok: [FeedItem] = []
                // Phase 1: INSERT truly new items
                for item in newEnriched {
                    do {
                        let record = FeedItemRecord(from: item, region: item.region, language: item.language)
                        try record.insert(db)
                        ok.append(item)
                    } catch {
                        // Skip individual row failures. Items are deduplicated in
                        // memory (loadedIDs + batch-internal dedup + mergeItems), so
                        // the only expected failure is a PRIMARY KEY collision from
                        // a concurrent write. One bad row does not roll back the batch.
                        Log.db.warning("persistFetchedItems: skip \(item.id): \(error)")
                    }
                }
                // Phase 2: UPDATE items whose Atom entries were refreshed
                for item in updateEnriched {
                    do {
                        var record = FeedItemRecord(from: item, region: item.region, language: item.language)
                        // The initializer above starts from a fresh FeedItem, and
                        // GRDB's update writes every column — so an Atom entry refresh
                        // would un-read the item and drop its click/consume stamps.
                        // Carry the stored reader state across the refresh.
                        if let stored = try FeedItemRecord.fetchOne(db, key: item.id) {
                            if stored.url != item.url || stored.title != item.title {
                                try ImageResolutionRecord
                                    .filter(ImageResolutionRecord.Columns.itemID == item.id)
                                    .filter(
                                        ImageResolutionRecord.Columns.failureClass
                                            == ImageResolutionSource.articleOpenGraph.rawValue
                                    )
                                    .deleteAll(db)
                            }
                            record.isRead = stored.isRead
                            record.openedAt = stored.openedAt
                            record.clickedAt = stored.clickedAt
                            record.consumedAt = stored.consumedAt
                        }
                        try record.update(db)
                        ok.append(item)
                    } catch {
                        Log.db.warning("persistFetchedItems: update failed for \(item.id): \(error)")
                    }
                }
                return ok
            }
            // Verdicts keyed on the item id alone are wrong for an id whose text changed: an Atom revision can
            // add or drop a keyword while the cache keeps the verdict computed from the old text — a blocked
            // item stays visible, or one that stopped containing the keyword stays hidden. Drop the entries for
            // everything this write touched; they are rebuilt on the next pass.
            let updatedIDs = Set(updateEnriched.map(\.id))
            for item in succeeded {
                loadedIDs.insert(item.id)
                contentFilterExcludeCache.removeValue(forKey: item.id)
            }
            loadedIDsCount = loadedIDs.count

            // Record content filter hits on first ingestion. Inserts only: an item updated by an Atom revision
            // was already counted when it was first ingested, so counting it again inflated the statistic the
            // comment above promises is "exactly once" (and an image-only repair never counted at all, which
            // is what made the number depend on the kind of repair).
            if ContentFilterStore.shared.isEnabled {
                let filters = ContentFilterStore.shared.activeFilters
                for item in succeeded where !updatedIDs.contains(item.id) {
                    _ = contentFilterExcludesAndRecord(item, filters: filters)
                }
            }

            // The podcast counters come from a full-table scan, so they are refreshed only when a batch could
            // have changed them — one coalesced scan per podcast-bearing batch, never per card.
            if succeeded.contains(where: { $0.isPodcast }) {
                refreshPodcastCounts()
            }

            // Smart Feeds subscribe at the ingestion boundary so every fetch
            // path participates, including imports and explicit source loads.
            await matchSmartFeeds(succeeded)
            // The funnel every persistence path passes through, so the counter cannot under-report:
            // sitting in one caller (`seedRegion`) made the surface show "3 of 12" while the bootstrap
            // had published 57 and the starter ingest had persisted hundreds — the `/100` mistake in a
            // third direction. `startupSeenItemIDs` deduplicates, so counting here is safe.
            // Once a screenful is counted there is nothing left to count, and without this the id set
            // would grow with every ingestion of the session (it runs far less often in its old caller).
            guard startupItemsReady < startupItemsTarget else { return succeeded }
            for item in actualNew where startupSeenItemIDs.insert(item.id).inserted {
                startupItemsReady = min(startupItemsTarget, startupItemsReady + 1)
            }
            return succeeded
        } catch {
            Log.db.error("persist error: \(error.localizedDescription)")
            return []
        }
    }

    private func fetchNextBatch() async {
        // When the user is searching, the feed surface is hidden behind the
        // search UI. Don't waste network fetches that won't be visible, but
        // also don't spin — yield briefly so the cold-start loop's deadline
        // can progress without burning a real attempt.
        guard !isSearching else {
            try? await Task.sleep(nanoseconds: 800_000_000)
            return
        }
        // Don't waste 7–10 seconds on doomed network timeouts when offline.
        // The cold-start loop checks this too, but fetchNextBatch is also
        // called from filter flushes and refresh paths — each must bail fast.
        guard !networkMonitor.isKnownOffline else {
            Log.feed.info("fetchNextBatch skipped: offline")
            return
        }
        let needsStarter = visibleItems.isEmpty && reservoir.reservoirCount == 0
        // The 100-source runway protects the first impression on a fresh app.
        // An empty result after a user changes filters is a different state: it
        // should fetch only compatible sources and publish their first batch.
        let needsInitialRunway = needsStarter && isPreparingInitialRunway
        let visibleSourceCount = Set(visibleItems.map(\.sourceURL)).count
        let needsFilteredRunway = !needsInitialRunway
            && activeContentType != .all
            && visibleSourceCount < Self.immediateFilteredSourceTarget
        refreshCachedTaxonomyFeedURLsIfNeeded()
        var sourcePool: [FeedSource]
        if activeContentType == .all {
            sourcePool = registry.enabledSources
        } else {
            // A top-level type is an explicit catalogue query, not a request
            // limited to the small default global-source subset.
            sourcePool = await coverageSources(
                for: activeContentType,
                languages: activeLanguages,
                region: nil,
                taxonomyURLs: nil
            )
        }
        // Collection presets: exclusive allowlist — only fetch member sources
        if let filter = presetSourceFilter {
            sourcePool = sourcePool.filter { filter.contains($0.id) }
        }
        let sourcesByRegion = await Task.detached(priority: .userInitiated) {
            Dictionary(grouping: sourcePool, by: \.region)
        }.value
        let contentTypeStr: String? = switch activeContentType {
        case .video: "video"; case .audio: "audio"; case .text: "text"
        case .forum: "forum"; default: nil
        }
        let batch = scheduler.nextBatch(
            reservoir: reservoir.reservoir,
            sourcesByRegion: sourcesByRegion,
            activeRegion: activeRegion,
            activeCategory: nil,
            activeContentType: contentTypeStr,
            prioritySourceURLs: activeNodeIDs.isEmpty ? [] : cachedTaxonomyFeedURLs,
            activeLanguages: activeLanguages,
            minimumBatchSize: needsInitialRunway
                ? Self.coldStartCatalogSourceCount
                : (needsFilteredRunway ? 120 : 24),
            presetMultipliers: presetMultipliers
        )
        guard !batch.isEmpty else {
            // The silent dead end the reader reports as "the feed ends and loads nothing": the scheduler
            // refused every candidate (min-interval cooldown / backoff / skip window) and nothing said so.
            Log.feed.info("[Fetch] batch empty pool=\(sourcePool.count) region=\(self.activeRegion ?? "-") type=\(String(describing: self.activeContentType)) runway=\(needsInitialRunway) filtered=\(needsFilteredRunway) visible=\(self.visibleItems.count) reservoir=\(self.reservoir.reservoirCount) — no source was eligible, so no request was issued")
            // Nothing eligible and nothing left in the reservoir: this composition is at its end, and the
            // surface may say so. An empty feed is not this case — an empty feed has its own surface.
            if self.reservoir.reservoirCount == 0, !self.visibleItems.isEmpty {
                self.hasReachedTheEnd = true
            }
            return
        }
        let coldStartTargetSourceCount = min(
            Self.coldStartMinimumSourceCount,
            Set(batch.map(\.url)).count
        )

        display.setLoadingState(needsInitialRunway ? .initial : .refreshing)
        defer {
            display.setLoadingState(isPreparingInitialRunway && visibleItems.isEmpty ? .initial : .idle)
        }

        // The `all`-filter path produced no log line at all (`[Latency]` fires only when
        // `needsFilteredBreadth`), which is why two attributions for its 0-card combo were guesses. Log
        // the branch and the timing for every fetch, filter or not.
        let branchStart = ContinuousClock().now
        defer {
            let ms = Int((ContinuousClock().now - branchStart).components.seconds * 1000
                + (ContinuousClock().now - branchStart).components.attoseconds / 1_000_000_000_000_000)
            Log.feed.info("[Latency] fetch branch=\(self.activeContentType == .all ? (needsInitialRunway ? "cold" : "general") : "filtered") type=\(String(describing: self.activeContentType)) runway=\(needsInitialRunway) filtered=\(needsFilteredRunway) branchMs=\(ms) items=\(self.visibleItems.count)")
        }
        let result: FeedFetchBatch
        if needsInitialRunway {
            result = await fetchColdStartRunway(from: batch)
            Log.feed.info("starterFetch completed: sources=\(result.fetchedSourceCount) items=\(result.items.count) attempted=\(result.sourceOutcomes.count)")
        } else if needsFilteredRunway {
            let neededSources = max(1, Self.immediateFilteredSourceTarget - visibleSourceCount)
            // What the reader needs is a *screen*, not twelve successful publishers. Demanding the
            // full source target made the wait as long as the slowest sources in the batch and left no
            // margin: the deadline was 8 s, exactly the budget the filter acceptance test asserts, so
            // reload + preparation + publication had to fit in whatever the fetch left. One successful
            // source that yields a screenful is the honest stopping condition.
            // Count items of the type being asked for, and keep a source floor: a screenful from one
            // channel is thin, and a screenful of the *wrong* type is an empty filtered page. This
            // branch is the one a type filter reaches (generation != 0), not `fetchColdStartRunway`.
            let relevantOnPage = activeContentType == .all
                ? visibleItems.count
                : visibleItems.filter { activeContentType.matches($0) }.count
            let neededItemsForScreen = max(Self.coldStartImmediateItemCount, Self.coldStartImmediateItemCount - relevantOnPage)
            // Not 6 for a typed filter. Demanding six successful publishers means a slow batch never
            // satisfies the source criterion, the 2.5 s deadline fires and cancels the requests still in
            // flight — measured: audio pass 1 returned 0 items at 3.846 s (deadline + drain) and the very
            // next round brought 20 in 3.450 s, i.e. two network rounds for a typed filter with no local
            // content. The item criterion drives the return; the source floor only keeps the page from
            // being one channel.
            let neededPageSources = 3
            result = await fetcher.fetchStarter(
                batch,
                maxConcurrent: min(30, batch.count),
                minimumSuccessfulSources: min(neededPageSources, batch.count),
                minimumItemCount: neededItemsForScreen,
                // Twice the measured round-trip, not less than it: at 2.5 s the deadline fired and
                // cancelled requests still in flight — audio pass 1 returned 0 items at 3.846 s (deadline
                // plus drain) while the very next round brought 20 in 3.450 s, so a typed filter with no
                // local content paid two network rounds. A bound shorter than the answers it waits for is
                // not a bound, it is a cancel.
                deadline: .seconds(4)
            )
        } else {
            // Reverted: this is the *breadth* path (fetch/refresh without an active type), and a bounded
            // `fetchStarter` here cancels the rest in flight — the same `cancelAll` that drains up to 48
            // requests. That traded breadth for speed exactly as the podcast combo punished, and the
            // matrix acceptance (≥1 card in 8 s) cannot tell a thin page from a full one. Keep the whole
            // `fetchAll`; if first paint must not wait for it, do not await it (below), never shrink it.
            result = await fetcher.fetchAll(batch, maxConcurrent: 15)
        }
        // Yield to let pending UI work through after network I/O returns
        await Task.yield()

        // Drain per-source response times so future batches are speed-sorted.
        let responseTimes = await fetcher.drainResponseTimes()
        for (url, ms) in responseTimes {
            scheduler.recordResponseTime(sourceURL: url, milliseconds: ms)
        }

        totalFetched += result.items.count
        if result.failedSourceCount == 0 { fetchErrorCount = 0 }
        else { fetchErrorCount += result.failedSourceCount }
        lastFetchSucceeded = result.failedSourceCount == 0
        emptyFeedCount += result.emptySourceCount

        // Record per-source health in batch — count items once, look up O(1)
        let sourceItemCounts = Dictionary(grouping: result.items, by: \.sourceURL)
            .mapValues(\.count)
        var healthEntries: [(url: String, itemCount: Int?)] = []
        for source in batch {
            guard let status = result.sourceOutcomes[source.url] else { continue }
            scheduler.recordFetch(sourceURL: source.url, outcome: status)
            let count = sourceItemCounts[source.url]
            healthEntries.append((source.url, count))
        }
        await saveSourceHealthBatch(healthEntries)

        let itemsToPersist: [FeedItem]
        if needsInitialRunway {
            coldStartPendingItems.append(contentsOf: result.items)
            let usefulSourceCount = Set(coldStartPendingItems.map(\.sourceURL)).count
            // Review P0.3: the publish trigger is a **complete page**, not a screenful. Publishing at twelve items is
            // what produced `Loading → partial → better` — a page that grows under a reader who already started
            // scrolling. The 100-source diversity target stays a *background* fill goal; the page-sized breadth gate is
            // what the user actually waits for, and until it is met the loading surface keeps reporting progress
            // (measured before this change: `starterIngest withheld: sources=63/100 items=990/100` — 990 fetched items
            // held back while the progress surface counted sources instead of content).
            let publishablePending = self.applyFilters(coldStartPendingItems)
            // A page's worth of publishable items is a page. The provider floor above is the *breadth* goal
            // that decides whether to keep fetching; insisting on it here is what withheld 39 publishable
            // items and kept the reader on the loading surface for another ~36 s of network rounds
            // (measured: `starterIngest withheld: sources=3/100 items=79 publishable=39 pageReady=0`).
            guard Self.coldStartRunwayIsUseful(
                publishablePending,
                targetSourceCount: coldStartTargetSourceCount
            ) || Self.coldStartPageIsReady(publishablePending)
              || publishablePending.count >= Self.coldStartPublicationItemFloor else {
                Log.feed.info(
                    "starterIngest withheld: sources=\(usefulSourceCount)/\(coldStartTargetSourceCount) items=\(self.coldStartPendingItems.count) publishable=\(publishablePending.count) pageReady=0"
                )
                return
            }
            itemsToPersist = coldStartPendingItems
            coldStartPendingItems = []
        } else {
            itemsToPersist = result.items
        }

        let ingestStartedAt = Date()
        let actualNew = await persistInSlices(itemsToPersist)
        if needsInitialRunway {
            Log.feed.info("starterIngest persisted: items=\(actualNew.count) elapsed=\(Date().timeIntervalSince(ingestStartedAt), format: .fixed(precision: 3))s")
        }
        guard !actualNew.isEmpty else { return }

        // Yield again after heavy DB work before processing results
        await Task.yield()


        // Diagnostic (opt-in via debug bar): surface non-English items so a
        // mis-languaged feed can be identified. See loop-focus-areas #5.
        if Settings.showDebugBar {
            logNonEnglishItems(actualNew)
        }

        // Warm-up image resolution/prefetch (no-ops when prepared pipeline is active).
        resolveArticleImagesInBackground(actualNew)

        // Append to the reservoir via the batched off-main interleave path.
        throttledReservoirAppend(actualNew)
        // A cold feed or a nearly depleted runway cannot wait for the normal
        // three-second coalescing interval. Commit this batch now so the first
        // page appears immediately and fast scrolling always has content ahead.
        if visibleItems.isEmpty || reservoir.reservoirCount < Reservoir.reservoirLowWatermark {
            await flushPendingReservoir()
        }
        if needsInitialRunway {
            display.setIsPreparingInitialRunway(false)
            startupRunwayReady = true
            Log.feed.info("starterIngest published: visible=\(self.visibleItems.count) reservoir=\(self.reservoir.reservoirCount) elapsed=\(Date().timeIntervalSince(ingestStartedAt), format: .fixed(precision: 3))s")
        }

        // Database retention is maintenance, not a prerequisite for showing
        // content. Run it after publication so it never extends first paint.
        let sourceURLs = Array(Set(actualNew.map(\.sourceURL)))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            await self?.capSourceItemsBatch(sourceURLs)
        }

        lastRefreshDate = .now

        // Check persistent searches
        await matchPersistentSearches(actualNew)
    }

    /// Debug diagnostic: logs items whose detected language isn't English,
    /// with source/region/url, so a mis-languaged feed can be spotted at
    /// runtime (loop-focus-areas #5). Gated behind the debug bar — no effect on
    /// the feed itself.
    private func logNonEnglishItems(_ items: [FeedItem]) {
        let recognizer = NLLanguageRecognizer()
        for item in items {
            let text = (item.title + " " + item.excerpt)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 12 else { continue }  // too short to detect reliably
            recognizer.reset()
            recognizer.processString(text)
            guard let lang = recognizer.dominantLanguage, lang != .english else { continue }
            let region = registry.regionFor(sourceURL: item.sourceURL)
            Log.feed.debug("[LangCheck] \(lang.rawValue) source=\"\(item.sourceTitle)\" region=\(region) url=\(item.url)")
        }
    }

    /// Urgent fetch for the current taxonomy selection. Runs immediately when
    /// the user changes filters so the taxonomy-curated feed populates quickly
    /// instead of waiting for the next progressive or background refresh cycle.
    private func fetchUrgentTaxonomyBatch(sourceURLs: Set<String>, generation: Int64) async {
        // Drop if a newer filter was applied while this task was queued
        guard generation == self.filterGeneration else {
            Log.feed.info("[TaxonomyTrace] urgentFetch gen=\(generation) dropping stale before start (current=\(self.filterGeneration))")
            return
        }

        // Resolve taxonomy URLs against ALL registered sources, not just
        // enabledSources. An explicit taxonomy selection acts as a temporary
        // catalogue query — category/region disables are bypassed, but
        // individual per-source opt-outs are respected.
        let lookup = registry.lookupSnapshot()
        let languages = activeLanguages
        let typeRawValue = activeContentType.rawValue
        let region = activeRegion
        let allMatching = await Task.detached(priority: .userInitiated) {
            sourceURLs.compactMap { lookup.sourcesByNormalizedURL[$0] }
        }.value
        let individuallyDisabled = await Task.detached(priority: .utility) {
            allMatching.filter {
                lookup.explicitlyDisabledURLs.contains($0.id)
            }
        }.value
        let eligible = await Task.detached(priority: .userInitiated) {
            allMatching.filter { source in
                let normalizedURL = source.id
                return !lookup.explicitlyDisabledURLs.contains(normalizedURL)
                    && Self.coverageSourceMatches(
                        source,
                        typeRawValue: typeRawValue,
                        languages: languages,
                        region: region
                    )
            }
        }.value
        let enabledSnapshot = registry.enabledSources
        let normallyEnabledCount = await Task.detached(priority: .utility) {
            let enabledURLs = Set(enabledSnapshot.map { $0.id })
            return eligible.reduce(into: 0) { count, source in
                if enabledURLs.contains(source.id) { count += 1 }
            }
        }.value

        // [TaxonomyTrace] — detailed diagnostic for the 4 Acoustics feeds
        Log.feed.info("""
            [TaxonomyTrace] urgentFetch gen=\(generation): \
            taxonomyURLs=\(sourceURLs.count) \
            allMatching=\(allMatching.count) \
            normallyEnabled=\(normallyEnabledCount) \
            eligible=\(eligible.count) \
            individuallyDisabled=\(individuallyDisabled.count)
            """)
        for src in allMatching.prefix(20) {
            Log.feed.info("[TaxonomyTrace] source: title=\"\(src.title)\" url=\(src.url) enabled=\(self.registry.isSourceEnabled(src.url)) explicitOff=\(self.registry.isSourceExplicitlyDisabled(src.url))")
        }

        // Always define both progress values together, before any early return,
        // so stale totals from a previous fetch can never leak into the UI.
        emptyStateFetchTotal = eligible.count
        emptyStateFetchedCount = 0
        guard !eligible.isEmpty else {
            Log.feed.warning("[TaxonomyTrace] urgentFetch gen=\(generation): \(sourceURLs.count) taxonomy URLs matched 0 eligible sources (allMatching=\(allMatching.count), individuallyDisabled=\(individuallyDisabled.count))")
            return
        }

        // Check again before expensive network work
        guard generation == self.filterGeneration else {
            Log.feed.info("[TaxonomyTrace] urgentFetch gen=\(generation) dropping stale before fetch (current=\(self.filterGeneration))")
            return
        }

        let result = await fetcher.fetchAll(eligible, maxConcurrent: 15)
        emptyStateFetchedCount = result.sourceOutcomes.count

        // Log per-source fetch results
        for (url, status) in result.sourceOutcomes {
            let itemCount = result.items.filter { OPMLParser.normalizeURL($0.sourceURL) == OPMLParser.normalizeURL(url) }.count
            Log.feed.info("[TaxonomyTrace] fetchResult url=\(url) status=\(String(describing: status)) items=\(itemCount)")
        }

        // Final generation check before mutating state
        guard generation == self.filterGeneration else {
            Log.feed.info("[TaxonomyTrace] urgentFetch gen=\(generation) dropping stale after fetch (current=\(self.filterGeneration))")
            return
        }

        let actualNew = await persistFetchedItems(result.items)
        let filteredCount = self.applyFilters(actualNew).count
        Log.feed.info("[TaxonomyTrace] urgentFetch gen=\(generation): fetched=\(result.items.count) persisted=\(actualNew.count) afterFilters=\(filteredCount)")

        // Bypass throttling: the user is waiting for taxonomy-filtered items.
        // Flush synchronously so items are committed to the reservoir BEFORE
        // the .refresh pipeline runs — the refresh must see the new items.
        pendingReservoirItems.append(contentsOf: actualNew)
        reservoirFlushTask?.cancel()
        await flushPendingReservoir()

        // Now that the flush is complete, refresh to move items into visible.
        // The refresh is serialized behind the pipeline task, and the flush
        // is already done, so items are guaranteed to be in the reservoir.
        if !actualNew.isEmpty {
            applyUpdate(.refresh(generation: generation))
        }

        Log.feed.info("[TaxonomyTrace] urgentFetch gen=\(generation) DONE visibleItems=\(self.visibleItems.count)")
    }

    // MARK: - Source coverage

    private struct CoveragePlan: Sendable {
        let target: Int
        let representedCount: Int
        let deficit: Int
        let candidates: [FeedSource]
    }

    /// The screen can publish after 20 providers, but collection continues until
    /// a filter has 100 providers that have actually produced persisted items.
    /// A successful HTTP response with zero usable items does not count.
    private func startCoverageMining(generation: Int64) {
        // Collection presets don't need catalog coverage — only member sources
        guard presetSourceFilter == nil else { return }
        coverageMiningTask?.cancel()
        let preferredType = activeContentType
        let languages = activeLanguages
        isCoverageMiningActive = true
        coverageMiningTask = Task(priority: .utility) { [weak self] in
            defer { self?.isCoverageMiningActive = false }
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, generation == self.filterGeneration else { return }

            while self.isUrgentFetching, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, generation == self.filterGeneration else { return }

            if preferredType != .all {
                let activeSources = await self.coverageSources(
                    for: preferredType,
                    languages: languages,
                    region: self.activeRegion,
                    taxonomyURLs: self.activeNodeIDs.isEmpty ? nil : self.cachedTaxonomyFeedURLs
                )
                // The active filter owns the runway. Keep taking bounded passes
                // until 100 useful providers are represented; switching filters
                // cancels this task immediately through the generation guard.
                for pass in 1...6 {
                    guard !Task.isCancelled, generation == self.filterGeneration else { return }
                    let started = await self.mineCoverage(
                        sources: activeSources,
                        label: "active-\(preferredType.rawValue)-p\(pass)",
                        deadline: .seconds(20),
                        publish: true
                    )
                    guard started else { break }
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }

            let topTypes: [FeedLoader.ContentType] = [.video, .audio, .forum, .text]
            for type in topTypes where type != preferredType {
                guard !Task.isCancelled, generation == self.filterGeneration else { return }
                let sources = await self.coverageSources(
                    for: type,
                    languages: languages,
                    region: nil,
                    taxonomyURLs: nil
                )
                _ = await self.mineCoverage(
                    sources: sources,
                    label: "top-\(type.rawValue)",
                    deadline: .seconds(12),
                    publish: false
                )
                try? await Task.sleep(for: .milliseconds(750))
            }

            // Make visible progress across the catalogue on every session. The
            // slow refresh continues rotating through the remaining categories.
            for _ in 0..<6 {
                guard !Task.isCancelled, generation == self.filterGeneration else { return }
                guard await self.mineNextTaxonomyCoverage(languages: languages) else { break }
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    private func coverageSources(
        for type: FeedLoader.ContentType,
        languages: Set<String>,
        region: String?,
        taxonomyURLs: Set<String>?
    ) async -> [FeedSource] {
        let typeRawValue = type.rawValue
        let sourceSnapshot: [FeedSource]
        if let taxonomyURLs {
            let lookup = registry.lookupSnapshot()
            sourceSnapshot = await Task.detached(priority: .utility) {
                taxonomyURLs.compactMap { url in
                    guard !lookup.explicitlyDisabledURLs.contains(url) else { return nil }
                    return lookup.sourcesByNormalizedURL[url]
                }
            }.value
        } else if type == .all {
            sourceSnapshot = registry.enabledSources
        } else {
            // Top-level media filters query the complete catalogue. Inherited
            // category/region disables are bypassed, while an explicit source
            // opt-out remains absolute.
            let lookup = registry.lookupSnapshot()
            sourceSnapshot = await Task.detached(priority: .utility) {
                lookup.sourcesByNormalizedURL.compactMap { url, source in
                    lookup.explicitlyDisabledURLs.contains(url) ? nil : source
                }
            }.value
        }
        let matches = await Task.detached(priority: .utility) {
            sourceSnapshot.filter { source in
                Self.coverageSourceMatches(
                    source,
                    typeRawValue: typeRawValue,
                    languages: languages,
                    region: region
                )
            }
        }.value
        // Collection presets: exclusive allowlist — only mine member sources
        if let filter = presetSourceFilter {
            return matches.filter { filter.contains($0.id) }
        }
        return matches
    }

    nonisolated static func coverageSourceMatches(
        _ source: FeedSource,
        typeRawValue: String,
        languages: Set<String>,
        region: String?
    ) -> Bool {
        if let region,
           source.region != region,
           !source.region.hasPrefix(region + "/") { return false }
        if !languages.isEmpty,
           let language = normalizedLanguageCode(source.language),
           !languages.contains(language) { return false }
        switch typeRawValue {
        case "Videos":
            return source.isYouTube || source.mediaKind == .video
        case "Podcasts":
            return source.mediaKind == .audio
        case "Forums":
            return source.mediaKind == .forum
        case "Articles":
            return !source.isYouTube && source.mediaKind == .text
        default:
            return true
        }
    }

    private func storedSourceURLs() async -> Set<String> {
        let urls = (try? await db.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT source_url FROM feed_item")
        }) ?? []
        return Set(urls.map(OPMLParser.normalizeURL))
    }

    /// Returns true when a network coverage pass was started.
    @discardableResult
    private func mineCoverage(
        sources: [FeedSource],
        label: String,
        deadline: Duration,
        publish: Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let stored = await storedSourceURLs()
        let plan = await Task.detached(priority: .utility) {
            Self.makeCoveragePlan(sources: sources, stored: stored)
        }.value
        guard plan.target > 0 else { return false }
        guard plan.deficit > 0 else {
            Log.feed.info("coverage \(label): ready \(plan.representedCount)/\(plan.target) useful sources")
            return false
        }
        let candidates = plan.candidates
        guard !candidates.isEmpty else { return false }

        // Sort coverage candidates by preset multiplier so quality sources
        // are mined into the database before lower-priority ones.
        let mults = presetMultipliers
        let orderedCandidates = candidates.sorted { lhs, rhs in
            (mults[lhs.url] ?? 1.0) > (mults[rhs.url] ?? 1.0)
        }

        Log.feed.info(
            "coverage \(label): mining \(plan.representedCount)/\(plan.target), candidates=\(orderedCandidates.count)"
        )
        let result = await fetcher.fetchStarter(
            orderedCandidates,
            maxConcurrent: min(36, orderedCandidates.count),
            minimumSuccessfulSources: min(plan.deficit, orderedCandidates.count),
            minimumItemCount: min(plan.deficit, orderedCandidates.count),
            deadline: deadline
        )
        guard !Task.isCancelled else { return true }

        let sourceItemCounts = await Task.detached(priority: .utility) {
            Dictionary(grouping: result.items, by: \.sourceURL).mapValues(\.count)
        }.value
        var healthEntries: [(url: String, itemCount: Int?)] = []
        for source in orderedCandidates {
            guard let status = result.sourceOutcomes[source.url] else { continue }
            scheduler.recordFetch(sourceURL: source.url, outcome: status)
            healthEntries.append((source.url, sourceItemCounts[source.url]))
        }
        await saveSourceHealthBatch(healthEntries)

        totalFetched += result.items.count
        fetchErrorCount += result.failedSourceCount
        emptyFeedCount += result.emptySourceCount
        let actualNew = await persistFetchedItems(result.items)
        if publish {
            let visibleNew = await presentationItems(from: actualNew)
            if !visibleNew.isEmpty {
                throttledReservoirAppend(visibleNew)
            }
        }
        if !actualNew.isEmpty {
            await capSourceItemsBatch(Array(Set(actualNew.map(\.sourceURL))))
            await matchPersistentSearches(actualNew)
        }

        let newlyUsefulCount = await Task.detached(priority: .utility) {
            Set(result.items.map { OPMLParser.normalizeURL($0.sourceURL) })
                .subtracting(stored).count
        }.value
        let usefulAfter = plan.representedCount + newlyUsefulCount
        Log.feed.info(
            "coverage \(label): \(min(usefulAfter, plan.target))/\(plan.target) useful sources after pass"
        )
        return true
    }

    nonisolated private static func makeCoveragePlan(
        sources: [FeedSource],
        stored: Set<String>
    ) -> CoveragePlan {
        var uniqueSources: [String: FeedSource] = [:]
        uniqueSources.reserveCapacity(sources.count)
        for source in sources {
            let key = source.id
            if uniqueSources[key] == nil { uniqueSources[key] = source }
        }
        let target = min(sourceCoverageTarget, uniqueSources.count)
        let represented = uniqueSources.keys.reduce(into: 0) { count, url in
            if stored.contains(url) { count += 1 }
        }
        let deficit = max(0, target - represented)
        let unfetched = uniqueSources.compactMap { url, source in
            stored.contains(url) ? nil : source
        }
        let limit = min(unfetched.count, max(120, deficit * 4))
        return CoveragePlan(
            target: target,
            representedCount: represented,
            deficit: deficit,
            candidates: Array(unfetched.shuffled().prefix(limit))
        )
    }

    private func presentationItems(from items: [FeedItem]) async -> [FeedItem] {
        guard !items.isEmpty else { return [] }
        var filtered: [FeedItem] = []
        filtered.reserveCapacity(items.count)
        for start in stride(from: 0, to: items.count, by: 80) {
            let end = min(start + 80, items.count)
            filtered.append(contentsOf: applyFilters(Array(items[start..<end])))
            await Task.yield()
        }
        return filtered
    }

    /// Rotates through leaf taxonomy categories. A category with fewer than 100
    /// catalogued feeds is complete when every available feed has produced items.
    private func mineNextTaxonomyCoverage(languages: Set<String>) async -> Bool {
        let groups = TaxonomyStore.shared.coverageGroups
        guard !groups.isEmpty else { return false }
        let lookup = registry.lookupSnapshot()
        let stored = await storedSourceURLs()
        let cursor = taxonomyCoverageCursor
        let next = await Task.detached(priority: .utility) { () -> (Int, String, [FeedSource])? in
            for offset in 0..<groups.count {
                let index = (cursor + offset) % groups.count
                let group = groups[index]
                let sources = group.feedURLs.compactMap { url -> FeedSource? in
                    guard !lookup.explicitlyDisabledURLs.contains(url),
                          let source = lookup.sourcesByNormalizedURL[url] else { return nil }
                    if !languages.isEmpty,
                       let language = Self.normalizedLanguageCode(source.language),
                       !languages.contains(language) { return nil }
                    return source
                }
                let uniqueURLs = Set(sources.map { OPMLParser.normalizeURL($0.url) })
                let target = min(Self.sourceCoverageTarget, uniqueURLs.count)
                guard target > 0, uniqueURLs.intersection(stored).count < target else { continue }
                return (index, group.id, sources)
            }
            return nil
        }.value
        guard let (index, nodeID, sources) = next else { return false }
        taxonomyCoverageCursor = (index + 1) % groups.count
        return await mineCoverage(
            sources: sources,
            label: "category-\(nodeID)",
            deadline: .seconds(10),
            publish: false
        )
    }

    /// Fetch a budgeted batch of remaining enabled sources in the background.
    /// Capped per session to avoid hammering 800+ sources at every launch;
    /// the rest trickle in via normal refresh cycles. Shuffled for fair
    /// distribution across text/video/audio types.
    private func progressiveFetch() async {
        guard !networkMonitor.isKnownOffline else {
            Log.feed.info("progressiveFetch skipped: offline")
            return
        }
        let allEnabled = progressiveFetchSources()
        let budget = allEnabled.count
        let chunkSize = 20
        var processed = 0
        Log.feed.info("progressiveFetch starting: \(budget) filtered/diverse sources")
        for chunkStart in stride(from: 0, to: budget, by: chunkSize) {
            let end = min(chunkStart + chunkSize, budget)
            let chunk = Array(allEnabled[chunkStart..<end])
            processed += chunk.count
            // Gentle 1s inter-chunk delay (skip first) to avoid rate-limiting
            // from YouTube and other aggressive CDNs when processing 800+ sources.
            if chunkStart > 0 { try? await Task.sleep(for: .seconds(1)) }
            // P3: the progressive fill leads only the endpoints no other producer is already refilling.
            let grant = claimSourceDemand(chunk.map(\.url), purpose: .progressiveFetch)
            let grantedURLs = Set(grant.led)
            let grantedChunk = chunk.filter {
                grantedURLs.contains($0.id)
            }
            guard !grantedChunk.isEmpty else { continue }
            // Admission precedes the fresh mark (#FS-06): `finish` records these endpoints as refilled, and a
            // demand arriving while this batch is still being written would be answered "fresh" from a
            // database that does not have the posts yet. The release is deferred so a cancellation between
            // the fetch and the write cannot leave the claim in flight forever.
            var admittedOutcomes: [String: FeedFetchOutcome] = [:]
            defer { finishSourceDemand(grant, outcomes: admittedOutcomes) }
            let result: FeedFetchBatch
            if chunkStart == 0 && reservoir.reservoirCount < Reservoir.reservoirLowWatermark {
                result = await fetcher.fetchStarter(grantedChunk, maxConcurrent: 10)
            } else {
                result = await fetcher.fetchAll(grantedChunk, maxConcurrent: 5)
            }
            guard !Task.isCancelled else { break }
            await Task.yield()  // Let UI work run between chunks
            totalFetched += result.items.count
            fetchErrorCount += result.failedSourceCount
            emptyFeedCount += result.emptySourceCount
            // Batch-save source health with real item counts
            let sourceItemCounts = Dictionary(grouping: result.items, by: \.sourceURL)
                .mapValues(\.count)
            var healthEntries: [(url: String, itemCount: Int?)] = []
            for source in grantedChunk {
                scheduler.recordFetch(sourceURL: source.url, outcome: result.sourceOutcomes[source.url] ?? .failed(URLError(.unknown)))
                let count = sourceItemCounts[source.url]
                healthEntries.append((source.url, count))
            }
            // Record per-source response times so future cold starts can
            // prioritize fast sources (learned ordering).
            let responseTimes = await fetcher.drainResponseTimes()
            for (url, ms) in responseTimes {
                scheduler.recordResponseTime(sourceURL: url, milliseconds: ms)
            }
            await saveSourceHealthBatch(healthEntries)
            let actualNew = await persistFetchedItems(result.items)
            admittedOutcomes = result.sourceOutcomes
            throttledReservoirAppend(actualNew)
            if reservoir.reservoirCount < Reservoir.progressiveFillTarget {
                await flushPendingReservoir()
            }
            // Cap items per source so no single feed dominates (>50 items)
            if !actualNew.isEmpty {
                let sourceURLs = Array(Set(actualNew.map(\.sourceURL)))
                await capSourceItemsBatch(sourceURLs)
            }
            await matchPersistentSearches(actualNew)
            if visibleItems.isEmpty {
                await flushPendingReservoir()
            }
            if reservoir.reservoirCount >= Reservoir.progressiveFillTarget {
                Log.feed.info("progressiveFetch runway ready: reservoir=\(self.reservoir.reservoirCount)")
                break
            }
        }
        Log.feed.info("progressiveFetch DONE — \(processed)/\(allEnabled.count) sources processed")
        lastRefreshDate = .now
        await capAllSources()
    }

    private func progressiveFetchSources() -> [FeedSource] {
        let activeLangs = activeLanguages
        let activeType = activeContentType
        let recentCutoff = Date().addingTimeInterval(-300)
        let sourceFilter = presetSourceFilter
        var candidates = registry.enabledSources.filter { source in
            sourceMatches(source, languages: activeLangs)
                && sourceMatches(source, contentType: activeType)
                && (scheduler.lastFetchedAt[source.url] ?? .distantPast) < recentCutoff
        }
        // Collection presets: exclusive allowlist
        if let filter = sourceFilter {
            candidates = candidates.filter { filter.contains($0.id) }
        }
        let budget = min(candidates.count, 200)  // per-session cap
        // Sort by historical speed: fast sources first so content appears sooner.
        // Falls back to preset-multiplier scoring for sources without timing data.
        let speedSorted = scheduler.sortedBySpeed(candidates)
        let multipliers = presetMultipliers
        let scored = speedSorted.map { source in
            let base = multipliers[source.url] ?? 1.0
            return (source: source, score: base * Double.random(in: 0.98...1.02))
        }
        return AdaptiveScheduler.diverseSources(from: scored, limit: budget)
    }

    private func sourceMatches(_ source: FeedSource, languages: Set<String>) -> Bool {
        guard !languages.isEmpty else { return true }
        let sourceLang = Self.normalizedLanguageCode(
            source.language.flatMap { $0.isEmpty ? nil : $0 }
        )
        guard let sourceLang else { return true }
        return languages.contains(sourceLang)
    }

    private func sourceMatches(_ source: FeedSource, contentType: FeedLoader.ContentType) -> Bool {
        switch contentType {
        case .all:
            return true
        case .text:
            return !source.isYouTube && source.mediaKind != .video
                && source.mediaKind != .audio && source.mediaKind != .forum
        case .video:
            return source.isYouTube || source.mediaKind == .video
        case .audio:
            return source.mediaKind == .audio
        case .forum:
            return source.mediaKind == .forum
        }
    }

    // MARK: - Persistent Smart Feed maintenance

    func setActivityState(_ state: FeedActivityState) {
        activityState = state
        switch state {
        case .active:
            startBackgroundRefresh()
            startSmartFeedMaintenance(initialDelay: 5)
        case .inactive:
            stopBackgroundRefresh()
            smartFeedMaintenanceTask?.cancel()
            smartFeedMaintenanceTask = nil
        case .background:
            stopBackgroundRefresh()
            smartFeedMaintenanceTask?.cancel()
            smartFeedMaintenanceTask = nil
        }
    }

    private func startSmartFeedMaintenance(initialDelay: TimeInterval) {
        guard usesPersistentStorage, hasStarted, activityState == .active else { return }
        smartFeedMaintenanceTask?.cancel()
        smartFeedMaintenanceTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .seconds(initialDelay))
            } catch {
                return
            }
            while !Task.isCancelled, self.activityState == .active {
                if self.canRunOpportunisticSmartFeedRefresh {
                    _ = await self.performNextSmartFeedRefresh(mode: .foreground)
                }
                let interval = SmartFeedRefreshPolicy.foregroundWakeInterval(
                    activeSmartFeedID: self.activePreset.smartFeedID
                )
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            }
        }
    }

    private var canRunOpportunisticSmartFeedRefresh: Bool {
        activityState == .active
            && networkMonitor.isConnected
            && loadingState == .idle
            && !isSearching
            && !isPreparingInitialRunway
            && !isUrgentFetching
            && !isEditingFilters
            && !isCoverageMiningActive
            && !isRegularBackgroundFetchActive
    }

    private func performNextSmartFeedRefresh(
        mode: SmartFeedRefreshMode,
        presentWhenActive: Bool = false,
        window: SmartBackgroundWindow? = nil
    ) async -> Bool? {
        let states: [SmartFeedRefreshState]
        do {
            states = try await smartFeedStore.refreshStates()
        } catch {
            Log.db.error("Smart Feed refresh queue failed: \(error.localizedDescription)")
            return false
        }
        let due = SmartFeedRefreshPolicy.orderedDueStates(
            states,
            activeSmartFeedID: activePreset.smartFeedID,
            mode: mode
        )
        guard let candidate = due.first(where: {
            state in !smartFeedRefreshesInFlight.keys.contains { $0.id == state.id }
                && window?.visited.contains(state.id) != true
        }) else { return nil }
        let isActive = candidate.id == activePreset.smartFeedID
        let budget = SmartFeedRefreshPolicy.budget(
            isActivePreset: isActive,
            mode: mode,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        Log.feed.info(
            "Smart Feed maintenance id=\(candidate.id) active=\(isActive) mode=\(String(describing: mode)) sources=\(budget.sourceLimit)"
        )
        guard !Task.isCancelled else { return nil }
        window?.visited.insert(candidate.id)
        return await refreshSmartFeed(
            id: candidate.id,
            sourceLimit: min(budget.sourceLimit, window?.remaining ?? budget.sourceLimit),
            maxConcurrent: min(budget.maxConcurrent, window?.demand.maxConcurrency ?? budget.maxConcurrent),
            presentWhenActive: presentWhenActive && isActive,
            merge: .appendNew,
            window: window
        )
    }

    func knowSources() async {
        guard usesPersistentStorage, registry.sources.isEmpty else { return }
        await registry.loadCatalogue(adding: storedAddedSources())
    }

    /// Prepares only the catalog structures required to evaluate saved Smart
    /// Feed definitions. Unlike normal startup, this does not start the main
    /// feed runway, image prefetching, catalog updates, or regular refresh.
    func prepareForBackgroundSmartFeedRefresh() async {
        guard usesPersistentStorage else { return }
        if registry.sources.isEmpty {
            await registry.loadCatalogue(adding: storedAddedSources())
            reservoir.sourceRegionMap = registry.regionMap
        }
        if TaxonomyStore.shared.flatIndex.isEmpty {
            await TaxonomyStore.shared.build(
                from: registry.sources,
                sharedCountrySourceURLs: registry.sharedCountrySourceURLs
            )
        }
        if !hasStarted { activePreset = Settings.activePreset }
    }

    @MainActor
    private final class SmartBackgroundWindow {
        let demand: BackgroundRefreshDemand
        var report = BackgroundRefreshDemandReport()
        var visited = Set<Int64>()
        var claimed = Set<String>()
        var remaining: Int { max(0, demand.sourceLimit - report.led) }
        init(_ demand: BackgroundRefreshDemand) { self.demand = demand }
    }

    // A single system grant covers the whole window, including a second saved
    // query. A nil result leaves the grant available to the general feed.
    func refreshDueSmartFeeds(_ demand: BackgroundRefreshDemand) async -> BackgroundRefreshDemandReport? {
        guard demand.isAllowed, demand.deadline > .zero, !Task.isCancelled else {
            var report = BackgroundRefreshDemandReport()
            report.cancelled = Task.isCancelled
            return report
        }
        let window = SmartBackgroundWindow(demand)
        let work = Task { @MainActor in
            guard let states = try? await smartFeedStore.refreshStates(),
                  !SmartFeedRefreshPolicy.orderedDueStates(states, activeSmartFeedID: activePreset.smartFeedID,
                                                           mode: .background).isEmpty else { return }
            await prepareForBackgroundSmartFeedRefresh()
            for _ in 0..<(demand.appliedSignals.isEmpty ? 2 : 1) {
                guard !Task.isCancelled, window.remaining > 0 else { break }
                let attempts = window.report.attempted
                guard let succeeded = await performNextSmartFeedRefresh(mode: .background, window: window) else { break }
                if succeeded {
                    window.report.smartFeedsRefreshed += 1
                } else if window.report.attempted > attempts {
                    window.report.smartFeedsFailed += 1
                }
            }
        }
        let timeout = Task {
            do { try await Task.sleep(for: demand.deadline) } catch { return }
            work.cancel()
        }
        defer { timeout.cancel() }
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        window.report.cancelled = Task.isCancelled || work.isCancelled
        if window.visited.isEmpty && !window.report.cancelled { return nil }
        return window.report
    }

    /// One bounded background refresh, on behalf of a `BGAppRefreshTask` (plan §14 PR-15).
    ///
    /// This is the demand the handler used to serve by building `loader ?? FeedLoader()` — a second
    /// `FeedStore`, `RSSFetcher`, OPML parse and taxonomy load for the same work the foreground was
    /// already doing (P9 in the acquisition map). The demand is served by *this* store, through the
    /// same fetcher, the same demand ledger and the same persistence the foreground uses.
    ///
    /// The due Smart Feed presets go first, because they are what the task identifier names; when none
    /// is due the budget is spent on a bounded refill of the enabled set. Both halves claim their
    /// endpoints on `SourceDemandLedger`, so an endpoint another producer already holds issues no
    /// request — which is the pair closing by a count rather than by a comment.
    ///
    /// The claim is released on every exit, including cancellation: endpoints this demand did not
    /// refill become eligible again, the ones it did refill stay fresh, and content it already
    /// committed stays committed.
    func runBackgroundRefreshDemand(_ demand: BackgroundRefreshDemand) async -> BackgroundRefreshDemandReport {
        var report = BackgroundRefreshDemandReport()
        guard demand.isAllowed else { return report }
        if let smart = await refreshDueSmartFeeds(demand) { return smart }
        // No `usesPersistentStorage` guard: the demand is driven by tests as well as by the system, and
        // an in-memory store serves it through the same ledger, fetcher and persistence. The one thing
        // that does need durable storage is the catalogue preparation below, which guards itself.
        await prepareForBackgroundSmartFeedRefresh()
        guard !registry.sources.isEmpty else { return report }
        guard !Task.isCancelled else {
            report.cancelled = true
            return report
        }

        await refillEnabledSet(for: demand, into: &report)
        return report
    }

    /// One bounded refill of the enabled set, claimed on the demand ledger and raced against the
    /// demand's own deadline.
    private func refillEnabledSet(
        for demand: BackgroundRefreshDemand,
        into report: inout BackgroundRefreshDemandReport
    ) async {
        let candidates = backgroundRefreshCandidates(limit: demand.sourceLimit)
        guard !candidates.isEmpty else { return }

        // No freshness window: a background refresh wants current bytes, and the ledger's `shared`
        // answer — not recency — is what keeps it from duplicating the foreground.
        let grant = claimSourceDemand(candidates.map(\.url), purpose: .backgroundDrip)
        report.led = grant.led.count
        report.shared = grant.shared.count
        report.servedFresh = grant.servedFresh.count
        guard !grant.led.isEmpty else { return }

        let grantedURLs = Set(grant.led)
        let granted = candidates.filter { grantedURLs.contains($0.id) }
        var outcomes: [String: FeedFetchOutcome] = [:]
        defer {
            // Always: an endpoint whose outcome is a failure is not recorded as fresh, so the next
            // demand retries it, and no claim is left behind by a cancelled run.
            finishSourceDemand(grant, outcomes: outcomes)
        }
        guard !Task.isCancelled else {
            report.cancelled = true
            return
        }

        isRegularBackgroundFetchActive = true
        let fetcher = self.fetcher
        let cap = max(1, demand.maxConcurrency)
        let deadline = demand.deadline
        // Two structured children, so the demand's own cancellation reaches both. The fetch's result is
        // always the answer: a deadline that elapses stops the fetch starting new work and then keeps
        // draining for what it already produced, and a cancellation does the same. Discarding that batch
        // would make "committed then cancelled" indistinguishable from "cancelled before commit".
        enum RefillEvent: Sendable {
            case batch(FeedFetchBatch)
            case deadline
            case cancelled
        }
        var batch: FeedFetchBatch?
        await withTaskGroup(of: RefillEvent.self) { group in
            group.addTask { .batch(await fetcher.fetchAll(granted, maxConcurrent: cap)) }
            group.addTask {
                do {
                    try await Task.sleep(for: deadline)
                    return .deadline
                } catch {
                    return .cancelled
                }
            }
            drain: while let event = await group.next() {
                switch event {
                case .batch(let value):
                    batch = value
                    // `withTaskGroup` awaits the children it is left with but does not cancel them, so
                    // the sleeper would otherwise hold the demand for its full ceiling.
                    group.cancelAll()
                    break drain
                case .deadline:
                    // The demand's own ceiling, not the system's window.
                    group.cancelAll()
                case .cancelled:
                    // The task went away; the fetch is cancelled with it and still reports what it has.
                    break
                }
            }
        }
        isRegularBackgroundFetchActive = false

        if let batch {
            outcomes = batch.sourceOutcomes
            report.attempted = batch.sourceOutcomes.count
            report.failed = batch.failedSourceCount
            for source in granted {
                let outcome = batch.sourceOutcomes[source.url] ?? .failed(URLError(.unknown))
                if !outcome.isFailed { report.committed += 1 }
                scheduler.recordFetch(sourceURL: source.url, outcome: outcome)
            }
            let responseTimes = await fetcher.drainResponseTimes()
            for (url, milliseconds) in responseTimes {
                scheduler.recordResponseTime(sourceURL: url, milliseconds: milliseconds)
            }
            report.newItems = await commitBackgroundItems(batch.items)
        }

        report.cancelled = Task.isCancelled
        if !report.cancelled { lastRefreshDate = .now }
    }

    /// The endpoints one background demand may spend its budget on: the enabled set, least recently
    /// fetched first, so a bounded slice spreads over the catalogue instead of repeating its head.
    private func backgroundRefreshCandidates(limit: Int) -> [FeedSource] {
        let enabled = registry.enabledSources
        guard enabled.count > limit else { return enabled }
        return Array(
            enabled
                .sorted {
                    (scheduler.lastFetchedAt[$0.url] ?? .distantPast)
                        < (scheduler.lastFetchedAt[$1.url] ?? .distantPast)
                }
                .prefix(limit)
        )
    }

    /// Persists what one demand fetched and runs the same downstream steps the drip runs, so a
    /// background commit reaches the reservoir exactly as a
    /// foreground one does. Returns how many items were new to the database.
    private func commitBackgroundItems(_ items: [FeedItem]) async -> Int {
        guard !items.isEmpty else { return 0 }
        let actualNew = await persistFetchedItems(items)
        let visibleNew = await presentationItems(from: actualNew)
        guard !visibleNew.isEmpty else { return actualNew.count }
        throttledReservoirAppend(visibleNew)
        await capSourceItemsBatch(Array(Set(actualNew.map(\.sourceURL))))
        return actualNew.count
    }

    /// Slow-drip background refresh — fetches a small batch of sources every
    /// few minutes to keep the database fed with fresh content.
    /// Complements progressiveFetch (bulk initial fill) with continuous renewal.
    func startBackgroundRefresh() {
        // While the runtime owns acquisition every fetch here is refused, and each refusal was recorded as a
        // failure of the source.
        guard !LegacyAcquisitionGate.isClosed else { return }
        // Collection presets use eager loading — skip the slow-drip refresh.
        // The last-clicked feed must also stay click-only: background fetches
        // would seed non-clicked content into it.
        guard activityState == .active,
              presetSourceFilter == nil,
              !activePreset.isSmartFeed,
              !activePreset.isLastClicked else { return }
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            let interval: TimeInterval = 150  // 2.5 minutes
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }
                guard self.loadingState == .idle, !self.isSearching else { continue }
                guard self.networkMonitor.isConnected else { continue }

                let coverageStep = self.backgroundCoverageCursor
                self.backgroundCoverageCursor &+= 1
                let didMineCoverage: Bool
                if coverageStep.isMultiple(of: 2), !self.isCoverageMiningActive {
                    let types: [FeedLoader.ContentType] = [.video, .audio, .forum, .text]
                    let type = types[(coverageStep / 2) % types.count]
                    // Coverage mining rotates a fixed type order from a session-local cursor that restarts at
                    // group 0 on every launch, so a given type's turn depends on how many passes the session
                    // has had. Logged so "no audio ever arrives" can be told apart from "audio's turn never
                    // came": the latter is ordering/persistence, not the network.
                    Log.feed.info("[Coverage] step=\(coverageStep) type=\(type.rawValue) taxonomyCursor=\(self.taxonomyCoverageCursor)")
                    let sources = await self.coverageSources(
                        for: type,
                        languages: self.activeLanguages,
                        region: nil,
                        taxonomyURLs: nil
                    )
                    didMineCoverage = await self.mineCoverage(
                        sources: sources,
                        label: "refresh-\(type.rawValue)",
                        deadline: .seconds(10),
                        publish: type == self.activeContentType
                    )
                } else if !self.isCoverageMiningActive {
                    didMineCoverage = await self.mineNextTaxonomyCoverage(
                        languages: self.activeLanguages
                    )
                } else {
                    didMineCoverage = false
                }
                if didMineCoverage { continue }

                let batchSize = 5
                let sourceSnapshot = self.registry.enabledSources
                let batch = await Task.detached(priority: .utility) {
                    Array(sourceSnapshot.shuffled().prefix(batchSize))
                }.value
                guard !batch.isEmpty else { continue }
                // P3/P4: the drip joins a refill another producer already holds instead of duplicating it.
                let grant = self.claimSourceDemand(batch.map(\.url), purpose: .backgroundDrip)
                let grantedURLs = Set(grant.led)
                let grantedBatch = batch.filter {
                    grantedURLs.contains(OPMLParser.normalizeURL($0.url))
                }
                guard !grantedBatch.isEmpty else { continue }
                self.isRegularBackgroundFetchActive = true
                let result = await self.fetcher.fetchAll(grantedBatch, maxConcurrent: 2)
                self.isRegularBackgroundFetchActive = false
                self.finishSourceDemand(grant, outcomes: result.sourceOutcomes)
                guard !Task.isCancelled else { break }
                // Drain response times for future speed-sorted batches.
                let bgResponseTimes = await self.fetcher.drainResponseTimes()
                for (url, ms) in bgResponseTimes {
                    self.scheduler.recordResponseTime(sourceURL: url, milliseconds: ms)
                }
                let actualNew = await self.persistFetchedItems(result.items)
                let visibleNew = await self.presentationItems(from: actualNew)
                if !visibleNew.isEmpty {
                    self.throttledReservoirAppend(visibleNew)
                    // Cap per source to prevent domination
                    await self.capSourceItemsBatch(Array(Set(actualNew.map(\.sourceURL))))
                }
                // Record fetch health for each source this pass actually refilled
                for source in grantedBatch {
                    self.scheduler.recordFetch(sourceURL: source.url, outcome: result.sourceOutcomes[source.url] ?? .failed(URLError(.unknown)))
                }
                self.lastRefreshDate = .now
            }
        }
    }

    func stopBackgroundRefresh() {
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        isRegularBackgroundFetchActive = false
    }

    /// Cap ALL sources in the database at 50 items each. Runs once after
    /// progressiveFetch completes the initial bulk fetch. Uses a single
    /// query to find offenders so we don't scan 855 sources one-by-one.
    private func capAllSources() async {
        do {
            let offenders: [String] = try await db.read { db in
                try String.fetchAll(db, sql: """
                    SELECT source_url FROM feed_item
                    GROUP BY source_url HAVING COUNT(*) > 50
                """)
            }
            guard !offenders.isEmpty else { return }
            Log.db.info("capAllSources: capping \(offenders.count) sources (>50 items)")
            await capSourceItemsBatch(offenders)
        } catch {
            Log.db.error("capAllSources error: \(error.localizedDescription)")
        }
    }

    private func reloadFromSQLite(prepend: [FeedItem] = [], skipRead: Bool = false, generation: Int64 = 0) async {
        guard !isSearching else { return }
        refreshCachedTaxonomyFeedURLsIfNeeded()
        let region = activeRegion
        let contentType = activeContentType
        let languages = activeLanguages
        // Capture taxonomy feed URLs before entering the read closure (which may
        // run off the main actor). When taxonomy is active we load matching
        // items via batched IN clause with per-chunk and global caps.
        let taxonomyURLs: Set<String>? = activeNodeIDs.isEmpty ? nil : cachedTaxonomyFeedURLs
        // Always exclude read items — the feed should only show unseen content.
        // Read/opened items are tracked continuously and this information is
        // consumed by all feed-population paths (shake, filter, startup).
        let reloadPhaseStart = ContinuousClock().now
        let items: [FeedItemRecord] = (try? await db.read { db in
            var request = FeedItemRecord
                .filter(Column("fetched_at") > Self.thirtyDayCutoffEpoch)
                .filter(Column("is_read") == 0)
                .filter(Column("consumed_at") == nil)
            if let r = region {
                // Exact match or descendant prefix (e.g. "countries/brazil/sao-paulo")
                // matches both the region itself and its sub-regions, matching the
                // in-memory filter behavior in applyFilters.
                request = request.filter(
                    sql: "region = ? OR region LIKE ?",
                    arguments: [r, "\(r)/%"]
                )
            }
            // Filter by content type at SQL level to avoid loading 200 items
            // only to discard 95% in-memory (e.g. "Podcasts" filter with few
            // podcast items in the DB).
            switch contentType {
            case .audio: request = request.filter(Column("audio_url") != nil)
            case .video: request = request.filter(Column("source_url").like("%youtube%"))
            case .text:  request = request.filter(Column("audio_url") == nil)
                            .filter(!Column("source_url").like("%youtube%"))
                            .filter(!Column("source_url").like("%reddit%"))
            case .forum: request = request.filter(Column("source_url").like("%reddit%"))
            case .all: break
            }

            // Language filter — shared rule with applyFilters.
            // Unknown-language rows do not pass while a language filter is active.
            if !languages.isEmpty {
                let langArray = Array(languages)
                if langArray.count <= 999 {
                    let langPlaceholders = langArray.map { _ in "?" }.joined(separator: ",")
                    request = request.filter(
                        sql: "language IN (\(langPlaceholders))",
                        arguments: StatementArguments(langArray)
                    )
                } else {
                    // Fallback: batch in chunks of 999 (unlikely with real language counts)
                    let batchSize = 999
                    var orParts: [String] = []
                    var allArgs: [String] = []
                    for chunkStart in stride(from: 0, to: langArray.count, by: batchSize) {
                        let chunk = Array(langArray[chunkStart..<min(chunkStart + batchSize, langArray.count)])
                        orParts.append("language IN (\(chunk.map { _ in "?" }.joined(separator: ",")))")
                        allArgs.append(contentsOf: chunk)
                    }
                    request = request.filter(
                        sql: "(\(orParts.joined(separator: " OR ")))",
                        arguments: StatementArguments(allArgs)
                    )
                }
            }

            // Taxonomy filter — batched IN clause to stay within SQLite's
            // 999-parameter limit. When taxonomy is active, load matching items
            // items so the user sees the full curated feed rather than just
            // the 200 most recent items (which may not overlap at all with
            // the selected taxonomy nodes).
            if let urls = taxonomyURLs, !urls.isEmpty {
                let urlArray = Array(urls)
                let batchSize = 999
                let perChunkLimit = 400
                var allItems: [FeedItemRecord] = []
                for chunkStart in stride(from: 0, to: urlArray.count, by: batchSize) {
                    let chunk = Array(urlArray[chunkStart..<min(chunkStart + batchSize, urlArray.count)])
                    // Generate ALL URL variants that could appear in SQLite:
                    // - normalized URL (no trailing slash, no www, https)
                    // - normalized + trailing slash
                    // - www. variant (items stored with original OPML URL
                    //   may have www. that normalizeURL stripped)
                    // - www. variant + trailing slash
                    // - http:// variants for legacy rows stored before
                    //   normalizeURL began forcing https (v1-v5 era)
                    let chunkBoth = chunk.flatMap { url -> [String] in
                        var variants = [url, "\(url)/"]
                        // http:// variants — legacy rows may use http scheme
                        if let comps = URLComponents(string: url),
                           comps.scheme == "https" {
                            var httpComps = comps
                            httpComps.scheme = "http"
                            if let httpURL = httpComps.string {
                                variants.append(httpURL)
                                variants.append("\(httpURL)/")
                            }
                        }
                        // Add www.-prefixed variants if the normalized URL lacks www.
                        if let comps = URLComponents(string: url),
                           let host = comps.host, !host.hasPrefix("www.") {
                            var wwwComps = comps
                            wwwComps.host = "www.\(host)"
                            if let wwwURL = wwwComps.string {
                                variants.append(wwwURL)
                                variants.append("\(wwwURL)/")
                                // Also add http://www... for legacy rows
                                wwwComps.scheme = "http"
                                if let httpWWWURL = wwwComps.string {
                                    variants.append(httpWWWURL)
                                    variants.append("\(httpWWWURL)/")
                                }
                            }
                        }
                        return variants
                    }
                    let placeholders = chunkBoth.map { _ in "?" }.joined(separator: ",")
                    let chunkRequest = request.filter(
                        sql: "source_url IN (\(placeholders))",
                        arguments: StatementArguments(chunkBoth)
                    )
                    let batchItems = try chunkRequest
                        .order(Column("published_at").desc)
                        .limit(perChunkLimit)
                        .fetchAll(db)
                    allItems.append(contentsOf: batchItems)
                }
                // Sort merged batches by published_at desc so the most recent
                // items appear first regardless of which batch they came from.
                allItems.sort { $0.publishedAt > $1.publishedAt }
                // Global cap prevents memory runaway from very broad taxonomy nodes.
                let topN = min(allItems.count, 600)
                return Array(allItems.prefix(topN))
            }

            if contentType == .all {
                // A timestamp-only window can be entirely consumed by prolific
                // article sources. Read bounded media slices independently so
                // a mixed, language-only feed can still surface its videos and
                // podcasts while preserving a large pool of recent articles.
                let illustratedTextItems = try request
                    .filter(Column("audio_url") == nil)
                    .filter(!Column("source_url").like("%youtube%"))
                    .filter(!Column("source_url").like("%reddit%"))
                    .filter(Column("image_url") != nil && Column("image_url") != "")
                    .order(Column("published_at").desc)
                    .limit(Self.illustratedTextCandidateReadLimit)
                    .fetchAll(db)
                let textItems = try request
                    .filter(Column("audio_url") == nil)
                    .filter(!Column("source_url").like("%youtube%"))
                    .filter(!Column("source_url").like("%reddit%"))
                    .filter(Column("image_url") == nil || Column("image_url") == "")
                    .order(Column("published_at").desc)
                    .limit(Self.textCandidateReadLimit - Self.illustratedTextCandidateReadLimit)
                    .fetchAll(db)
                let videoItems = try request
                    .filter(Column("source_url").like("%youtube%"))
                    .order(Column("published_at").desc)
                    .limit(Self.mediaCandidateReadLimit)
                    .fetchAll(db)
                let audioItems = try request
                    .filter(Column("audio_url") != nil)
                    .order(Column("published_at").desc)
                    .limit(Self.mediaCandidateReadLimit)
                    .fetchAll(db)
                let forumItems = try request
                    .filter(Column("source_url").like("%reddit%"))
                    .order(Column("published_at").desc)
                    .limit(Self.forumCandidateReadLimit)
                    .fetchAll(db)
                return illustratedTextItems + textItems + videoItems + audioItems + forumItems
            }

            return try request
                .order(Column("published_at").desc)
                .limit(Self.candidateReadLimit)
                .fetchAll(db)
        }) ?? []
        let dbPhaseMs = Self.elapsedMs(since: reloadPhaseStart)
        var feedItems = items.map { $0.toFeedItem() }
        let mapPhaseMs = Self.elapsedMs(since: reloadPhaseStart) - dbPhaseMs
        // Prepend seed items at the top so newly enabled region appears first
        if !prepend.isEmpty {
            feedItems = prepend + feedItems
        }
        // Drop stale reload BEFORE mutating loadedIDs — a newer filter may have
        // triggered a more recent pipeline that already seeded fresher data.
        // Only check when generation is explicitly tracked (non-zero).
        if generation != 0, generation != self.filterGeneration {
            Log.feed.info("[TaxonomyTrace] reloadFromSQLite gen=\(generation) dropping stale seed (current=\(self.filterGeneration))")
            return
        }
        // Register all loaded IDs to prevent re-fetch duplicates.
        // Must happen AFTER the stale-generation guard so IDs are only
        // registered when the items are actually used.
        for item in feedItems { loadedIDs.insert(item.id) }
        loadedIDsCount = loadedIDs.count
        // Capture the composition this reload belongs to BEFORE the first
        // suspension, and never re-read it afterwards: a filter change while the
        // filter pass, the seed or the coordinator work is in flight must not hand
        // stale items the new composition's identity. Same guard style as
        // `setVisibleItems`.
        let ctx = display.activePresentationContext
        let filterGenerationAtStart = filterGeneration
        let presetGenerationAtStart = presetGeneration
        // Pre-filter before seeding so the reservoir never holds items that
        // would be filtered out. This prevents the reservoir from becoming a
        // trove of disabled-source items that leak through on .append/.trim
        // (even after Task 1-2 fixes, this avoids wasted memory and ensures
        // consistent reservoirCount).
        //
        // Both steps are pure, and on a full store they walk up to 5,000 candidates
        // through predicates that normalise text and strip HTML — which, done after
        // the SELECT returned, monopolised the main actor (review finding 7). They
        // now run in the off-main pass, whose cache merge-back is gated on the filter
        // generation.
        let beforeFilterMs = Self.elapsedMs(since: reloadPhaseStart)
        let filteredItems = await applyFiltersAsync(feedItems)
        let filterPhaseMs = Self.elapsedMs(since: reloadPhaseStart) - beforeFilterMs
        let balancedItems = await Task.detached(priority: .userInitiated) {
            Self.balancedCandidatePool(filteredItems)
        }.value
        let balancePhaseMs = Self.elapsedMs(since: reloadPhaseStart) - beforeFilterMs - filterPhaseMs
        Log.feed.info("[TaxonomyTrace] reloadFromSQLite gen=\(generation) loaded=\(feedItems.count) filtered=\(filteredItems.count) balanced=\(balancedItems.count) taxonomyURLs=\(taxonomyURLs?.count ?? 0)")
        let interleaved = await reservoir.computeSeed(
            items: balancedItems, presetMultipliers: presetMultipliers
        )
        Log.feed.info("[Reload] phases dbMs=\(dbPhaseMs) mapMs=\(mapPhaseMs) filterMs=\(filterPhaseMs) balanceMs=\(balancePhaseMs) interleaveMs=\(Self.elapsedMs(since: reloadPhaseStart) - beforeFilterMs - filterPhaseMs - balancePhaseMs) totalMs=\(Self.elapsedMs(since: reloadPhaseStart)) items=\(feedItems.count) filtered=\(filteredItems.count) balanced=\(balancedItems.count)")
        // The inputs are the filters and the preset this reload read and filtered
        // with — checked as such rather than by epoch, which also counts changes
        // that leave those inputs valid (e.g. re-applying the same composition).
        guard !Task.isCancelled,
              filterGenerationAtStart == filterGeneration,
              presetGenerationAtStart == presetGeneration else {
            Log.feed.info("[TaxonomyTrace] reloadFromSQLite gen=\(generation) dropping stale seed after interleave")
            return
        }
        reservoir.commitSeed(interleaved, presetMultipliers: presetMultipliers)
        // Install the full editorial sequence into the coordinator in ONE
        // awaited operation. Previously setVisibleItems spawned an async Task
        // that set activeContext, and a subsequent appendEditorialSequence
        // raced against it — the append was often rejected because the
        // coordinator's activeContext hadn't been set yet.
        if usePreparedPipeline {
            // Review P0.5: the editorial order handed to the coordinator is the sequencer's output, and the invariant is
            // asserted right here — at the boundary where a composition becomes the page the reader will get. The
            // Reservoir supplies candidates and its breadth intent; it does not get to publish a run of one provider.
            let editorialItems = EditorialSequencer.sequence(
                reservoir.visibleItems + reservoir.upcomingItems(reservoir.reservoirCount)
            )
            assert(
                EditorialSequencer.isDiversityRespected(editorialItems),
                "published order violates provider diversity: \(EditorialSequencer.consecutiveRunIssues(in: editorialItems))"
            )
            await preparationCoordinator.replaceEditorialSequence(
                editorialItems, context: ctx
            )
            // The coordinator validates the context itself (`context ==
            // activeContext`), and it is called with the captured `ctx` — so a
            // composition change is rejected there, without this store-level guard
            // discarding work whose inputs are still valid.
            guard !Task.isCancelled else { return }
            await preparationCoordinator.fillRunway(
                targetRenderReady: runwayPolicy.initialPublishedCount,
                context: ctx
            )
            guard !Task.isCancelled else { return }
            await runwayController.start(context: ctx)
            await runwayController.evaluate()
            await promotePreparedCards(
                context: ctx,
                isAppend: false,
                maxCount: runwayPolicy.initialPublishedCount
            )
        } else {
            // Legacy pipeline: seed() already moved items to the visible
            // window. Set visibleItems directly from the reservoir's visible
            // items rather than relying on the moveToVisible loop (which
            // only runs when reservoir.reservoirCount > 0 — missing the case
            // where all seeded items fit in the first page).
            //
            // Kept synchronous on purpose: publishing under `await` would put a
            // suspension between the filter and the publish, and this branch carries
            // no generation guard of its own — a filter change landing in that window
            // would publish a superseded composition. This path is the low-volume one,
            // so the main-actor saving would not pay for that risk.
            let upcoming = applyFilters(reservoir.visibleItems)
            if !upcoming.isEmpty {
                setVisibleItems(upcoming)
                cardQueue.enqueue(upcoming)
                await cardQueue.waitForReady(count: min(Reservoir.pageSize, upcoming.count))
                let presMap = Dictionary(uniqueKeysWithValues: cardQueue.presentations.map { ($0.id, $0) })
                let filtered = applyFilters(upcoming)
                display.setVisibleCards(filtered.compactMap { presMap[$0.id] })
                // Enqueue failed resolutions for background retry
                enqueueFailedCardsForRetry(presMap: presMap, filtered: filtered)
            }
        }
        reservoirCount = reservoir.reservoirCount
        Log.feed.info("[TaxonomyTrace] reloadFromSQLite gen=\(generation) done visibleItems=\(self.visibleItems.count) reservoirCount=\(self.reservoirCount)")
    }

    /// Build a broad startup pool without letting the newest prolific feeds
    /// consume every slot. The first pass admits only a small number per
    /// provider; a second pass fills unused capacity so narrow filters still
    /// retain all available content.
    // Persistence caps each feed at 50 rows. Reading 5,000 candidates therefore
    // reaches at least 100 feeds even when prolific, fresh aggregator queries
    // occupy the entire leading edge of a language or category selection.
    nonisolated static let candidateReadLimit = 5_000
    nonisolated static let textCandidateReadLimit = 4_000
    nonisolated static let illustratedTextCandidateReadLimit = 300
    nonisolated static let mediaCandidateReadLimit = 500
    nonisolated static let forumCandidateReadLimit = 100

    nonisolated static func balancedCandidatePool(
        _ items: [FeedItem],
        limit: Int = 500,
        initialPerSource: Int = 8
    ) -> [FeedItem] {
        guard limit > 0, !items.isEmpty else { return [] }

        var uniqueItems: [FeedItem] = []
        var seenIDs = Set<String>()
        for item in items where seenIDs.insert(item.id).inserted {
            uniqueItems.append(item)
        }

        var selected: [FeedItem] = []
        var overflowByProvider: [String: [FeedItem]] = [:]
        var providerOrder: [String] = []
        var providerCounts: [String: Int] = [:]
        var selectedIDs = Set<String>()
        selected.reserveCapacity(min(limit, items.count))

        func registerProvider(for item: FeedItem) -> String {
            let provider = Reservoir.providerKey(item)
            if providerCounts[provider] == nil {
                providerOrder.append(provider)
            }
            return provider
        }

        // Reserve a bounded first pass for each non-text medium. The usual
        // source round-robin still applies, so one podcast or channel cannot
        // spend the reservation by itself.
        let perMediumReservation = max(1, limit / 5)
        for predicate in [
            { (item: FeedItem) in item.isPodcast },
            { (item: FeedItem) in item.isYouTube },
            { (item: FeedItem) in item.isForum },
        ] {
            var admitted = 0
            for item in uniqueItems where admitted < perMediumReservation {
                guard predicate(item) else { continue }
                let provider = registerProvider(for: item)
                guard providerCounts[provider, default: 0] < initialPerSource,
                      selected.count < limit else { continue }
                selected.append(item)
                selectedIDs.insert(item.id)
                providerCounts[provider, default: 0] += 1
                admitted += 1
            }
        }

        for item in uniqueItems where !selectedIDs.contains(item.id) {
            let provider = registerProvider(for: item)
            if providerCounts[provider, default: 0] < initialPerSource,
               selected.count < limit {
                selected.append(item)
                selectedIDs.insert(item.id)
                providerCounts[provider, default: 0] += 1
            } else {
                overflowByProvider[provider, default: []].append(item)
            }
        }

        // Source URLs originate in remote feeds and can repeat in malformed or
        // partially merged data. Build the index incrementally so a repeated
        // provider never turns a recoverable refresh into a duplicate-key trap.
        var overflowIndices: [String: Int] = [:]
        overflowIndices.reserveCapacity(providerOrder.count)
        for provider in providerOrder {
            overflowIndices[provider] = 0
        }
        while selected.count < limit {
            var appended = false
            for provider in providerOrder where selected.count < limit {
                let index = overflowIndices[provider, default: 0]
                guard let overflow = overflowByProvider[provider], index < overflow.count else { continue }
                selected.append(overflow[index])
                overflowIndices[provider] = index + 1
                appended = true
            }
            if !appended { break }
        }
        return selected
    }

    private func loadReadState() async {
        do {
            let state: (read: [String], consumed: [String], clicked: [String], sources: [String]) = try await db.read { db in
                let read = try String.fetchAll(db, sql: """
                    SELECT id FROM feed_item WHERE is_read = 1
                    ORDER BY COALESCE(clicked_at, opened_at, fetched_at) DESC
                """)
                let consumed = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM feed_item WHERE consumed_at IS NOT NULL"
                )
                let clicked = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM feed_item WHERE clicked_at IS NOT NULL"
                )
                let sources = try String.fetchAll(
                    db,
                    sql: "SELECT DISTINCT source_url FROM feed_item WHERE clicked_at IS NOT NULL"
                )
                return (read, consumed, clicked, sources)
            }
            readItemIDs = Set(state.read)
            consumedItemIDs = Set(state.consumed)
            clickedItemIDs = Set(state.clicked)
            clickedSourceURLs = Set(state.sources.map(OPMLParser.normalizeURL))
        } catch {
            Log.db.error("loadReadState error: \(error.localizedDescription)")
        }
    }

    // MARK: - Region toggle

    func toggleRegion(_ region: String) {
        setRegionEnabled(
            region,
            enabled: registry.status(of: SourceRegistry.regionKey(region)) != .on
        )
    }

    func setRegionEnabled(_ region: String, enabled: Bool) {
        // Match exact region + sub-regions (e.g. "countries/brazil/sao-paulo")
        let sourceURLs = registry.sourceURLs(inRegionTree: region)
        registry.setRegionEnabled(region, enabled: enabled)
        if activePreset.isSmartFeed {
            scheduleSourceEnablementRefresh()
            return
        }
        if enabled {
            // Enabling: seed fresh content then reload.
            // Keep current content on screen (optimistic) — don't clear until
            // new content is ready, preventing empty-screen flashes.
            regionToggleTask?.cancel()
            guard !LegacyAcquisitionGate.isClosed else { return }
            scheduler.prioritize(sourceURLs: sourceURLs)
            regionToggleTask = Task { [weak self] in
                guard let self else { return }
                let seedItems = await self.seedRegion(region)
                guard !Task.isCancelled else { return }
                if !seedItems.isEmpty {
                    let name: String
                    if region == "global" {
                        name = "Global".shown
                    } else if region.hasPrefix("topic/") {
                        // Derive a human-readable name from the topic path
                        let topicPath = String(region.dropFirst(6))  // strip "topic/"
                        name = topicPath
                            .replacingOccurrences(of: "_", with: " ")
                            .capitalized
                    } else {
                        name = CountryStore.countryName(for: region.replacingOccurrences(of: "countries/", with: ""))
                    }
                    // Inform user about filter mismatch
                    let visibleCount = self.applyFilters(seedItems).count
                    if visibleCount == 0 && !seedItems.isEmpty {
                        self.lastToggleMessage = String(localized: "No articles found for \(name)")
                    } else {
                        self.lastToggleMessage = "\(name): " + String(localized: "\(seedItems.count) new")
                    }
                }
                guard !Task.isCancelled else { return }
                await self.reloadFromSQLite(prepend: seedItems)
            }
        } else {
            // Disabling: remove from scheduler (incl. sub-regions), purge from reservoir
            regionToggleTask?.cancel()
            scheduler.remove(sourceURLs: sourceURLs)
            reservoir.removeRegion(region)
            applyUpdate(.replace(applyFilters(reservoir.visibleItems)))
            reservoirCount = reservoir.reservoirCount
        }
    }

    func toggleAllCountries() {
        setAllCountriesEnabled(!registry.isAnyCountryEnabled)
    }

    func setAllCountriesEnabled(_ enabled: Bool) {
        registry.setAllCountriesEnabled(enabled)
        if activePreset.isSmartFeed {
            scheduleSourceEnablementRefresh()
            return
        }
        if !enabled {
            // Disabling all countries — purge their items from the reservoir
            // and all visible items. Unlike individual toggleRegion, this
            // affects every country at once, so a full flush is appropriate.
            let countryRegions = Set(registry.sources
                .filter { $0.isCountryFeed }
                .map(\.region))
            reservoir.removeRegions(countryRegions)
            applyUpdate(.replace(applyFilters(reservoir.visibleItems)))
        } else {
            // Enabling all countries — flush and reload from SQLite so
            // country content appears immediately.
            scheduleSourceEnablementRefresh()
        }
        reservoirCount = reservoir.reservoirCount
    }

    /// Fetch a seed batch from a newly enabled region. Returns items to prepend.
    private func seedRegion(_ region: String) async -> [FeedItem] {
        let regionSources = registry.enabledSources
            .filter { $0.region == region }
            .prefix(10)
        guard !regionSources.isEmpty else { return [] }
        let batch = Array(regionSources)
        let result = await fetcher.fetchAll(batch, maxConcurrent: 10)
        // Record fetch health first — reachability is independent of whether the
        // items turn out to be new.
        for source in batch {
            scheduler.recordFetch(sourceURL: source.url, outcome: result.sourceOutcomes[source.url] ?? .failed(URLError(.unknown)))
            await saveSourceHealth(for: source.url)
        }
        let actualNew = await persistFetchedItems(result.items, regionOverride: region)
        guard !actualNew.isEmpty else { return [] }
        await matchPersistentSearches(actualNew)
        // What actually gates publication: an item counts only once it is *persisted*, not once it is
        // fetched. `persistFetchedItems` is all-or-nothing, so counting the fetcher's items would let
        // the surface promise a ready screen while storage was still pending — the `/100` mistake in
        // the opposite direction.
        return actualNew
    }

    // MARK: - Persistent search

    private func matchPersistentSearches(_ items: [FeedItem]) async {
        await bookmarkStore.matchPersistentSearches(items, regionResolver: { [self] in registry.regionFor(sourceURL: $0) })
    }

    // MARK: - Curated feeds

    func allCuratedFeeds() async throws -> [CuratedFeed] {
        try await curatedFeedStore.allCuratedFeeds()
    }

    func curatedFeed(id: Int64) async throws -> CuratedFeed? {
        try await curatedFeedStore.curatedFeed(id: id)
    }

    func unreadableCuratedFeeds() async throws -> [UnreadableFeed] {
        try await curatedFeedStore.unreadableFeeds()
    }

    @discardableResult
    func createCuratedFeed(
        _ recipe: FeedRecipe, adjustsFromOpens: Bool = false, history: OpenHistory = OpenHistory()
    ) async throws -> CuratedFeed {
        let id = try await curatedFeedStore.create(recipe, adjustsFromOpens: adjustsFromOpens, history: history)
        guard let feed = try await curatedFeedStore.curatedFeed(id: id) else {
            throw CuratedFeedError.invalidDefinition
        }
        return feed
    }

    func updateCuratedFeed(
        id: Int64, from loaded: FeedRecipe, to edited: FeedRecipe, adjustsFromOpens: Bool
    ) async throws -> CuratedFeed {
        try await curatedFeedStore.update(id: id, from: loaded, to: edited, adjustsFromOpens: adjustsFromOpens)
        guard let feed = try await curatedFeedStore.curatedFeed(id: id) else {
            throw CuratedFeedError.missingFeed
        }
        if activePreset.curatedFeedID == id {
            let refreshedPreset = PresetSelector.curatedFeed(
                curatedFeedID: id,
                curatedFeedName: feed.name
            )
            activePreset = refreshedPreset
            Settings.activePreset = refreshedPreset
            // A new name changes nothing of the page, not even by what the feed learned since it opened.
            if edited.digest != loaded.digest {
                let spoken = activeRecipe?.allLanguages
                activeRecipe = feed.recipe
                // Nor is another share a reason to undo what the reader filters by.
                if feed.recipe.allLanguages != spoken { speakTheRecipesLanguages() }
            }
            scheduleSourceEnablementRefresh()
        }
        return feed
    }

    func deleteCuratedFeed(id: Int64) async throws {
        try await curatedFeedStore.delete(id: id)
        if activePreset.curatedFeedID == id {
            setPreset(.opening)
        }
    }

    // MARK: - Recipes to share

    func exportedRecipe(curatedFeedID: Int64) async throws -> FeedRecipe {
        guard let feed = try await curatedFeedStore.curatedFeed(id: curatedFeedID) else {
            throw CuratedFeedError.missingFeed
        }
        return feed.recipe
    }

    /// How many addresses in the recipe are not the catalogue's. One that only leads to a source of it, written in
    /// another way, may carry a private key in what is different.
    func addedAddresses(in recipe: FeedRecipe) -> Int {
        RecipeExport.addresses(in: recipe).count { address in
            guard let source = registry.source(forURL: address) else { return true }
            return source.isReadersOwn || source.url != address
        }
    }

    func exportedRecipe(
        smartFeedID: Int64
    ) async throws -> (recipe: FeedRecipe, leftOut: [RecipeConversion.LeftOut]) {
        guard let smart = try await smartFeedStore.smartFeed(id: smartFeedID),
              let vocabulary = OPMLParser.recipeVocabulary else { throw CuratedFeedError.missingFeed }
        var addresses: [String] = []
        if let collectionID = smart.definition.sourceCollectionID {
            addresses = try await sourceCollectionStore.members(collectionID: collectionID).map(\.sourceURL)
        }
        let taxonomy = TaxonomyStore.shared
        let places = SmartFeedPlaces(nodes: smart.definition.taxonomyNodeIDs, vocabulary: vocabulary) { node in
            taxonomy.feedURLs(inSubtreesOf: [node]).compactMap { registry.source(forURL: $0)?.topic }
        }
        return places.recipe(from: smart, collection: addresses, vocabulary: vocabulary) { node in
            taxonomy.node(id: node)?.name ?? node
        }
    }

    /// A broad, cache-backed set of real stories for onboarding comparisons.
    /// The normal startup pipeline remains the only network writer; onboarding
    /// simply consumes its retained results and can retry as that pool grows.
    func curatedOnboardingItems(languages: Set<String>) async -> [FeedItem] {
        let requested = Set(languages.compactMap {
            CuratedPreferenceEngine.baseLanguage($0)
        })
        var cached: [FeedItem] = (try? await db.read { db in
            try FeedItemRecord.fetchAll(db, sql: """
                SELECT *
                FROM feed_item
                ORDER BY published_at DESC, fetched_at DESC
                LIMIT 1200
                """).map { $0.toFeedItem() }
        }) ?? []

        // The onboarding screen is the first editorial promise the app makes.
        // If the ordinary cache does not yet contain a useful breadth for a
        // selected language, fetch only its deterministic showcase runway.
        // A short throttle prevents the UI's retry loop from re-fetching a
        // temporarily empty source.
        var showcaseToFetch: [FeedSource] = []
        let represented = Set((visibleItems + cached).map {
            OPMLParser.normalizeURL($0.sourceURL)
        })
        for language in requested.sorted() {
            let lastFetch = curatedOnboardingLastFetchAt[language] ?? .distantPast
            guard Date().timeIntervalSince(lastFetch) >= 30 else { continue }
            let showcase = await Self.activeStarterSources(
                language: language,
                limit: 32
            )
            let existingCount = showcase.reduce(into: 0) { count, source in
                if represented.contains(source.id) {
                    count += 1
                }
            }
            guard existingCount < min(12, showcase.count) else { continue }
            curatedOnboardingLastFetchAt[language] = .now
            showcaseToFetch.append(contentsOf: showcase.filter {
                !represented.contains($0.id)
            }.prefix(24))
        }

        if !showcaseToFetch.isEmpty {
            var seenSourceURLs = Set<String>()
            let uniqueSources = showcaseToFetch.filter {
                seenSourceURLs.insert($0.id).inserted
            }
            let balancedSources = CuratedPreferenceEngine.showcaseSources(
                from: uniqueSources,
                limit: min(24, uniqueSources.count)
            )

            // Text, video, and forum feeds can become comparison cards as
            // soon as their feed document arrives. Podcast feeds additionally
            // validate enclosures, which is important for playback but should
            // never hold the first onboarding choice hostage. The ordinary
            // startup pipeline continues loading audio in parallel.
            let quickSources = balancedSources.filter { $0.mediaKind != .audio }
            let fallbackAudio = balancedSources.filter { $0.mediaKind == .audio }
            var responsiveSources = Array(quickSources.prefix(18))
            if responsiveSources.count < 8 {
                responsiveSources.append(
                    contentsOf: fallbackAudio.prefix(8 - responsiveSources.count)
                )
            }

            // P1: the showcase joins the bootstrap instead of re-fetching endpoints it is already refilling,
            // and an endpoint the Main Feed refilled in the last 15 minutes is answered from local retention.
            let grant = claimSourceDemand(
                responsiveSources.map(\.url),
                purpose: .onboardingShowcase,
                freshnessWindowMs: 900_000
            )
            let grantedURLs = Set(grant.led)
            let grantedSources = responsiveSources.filter {
                grantedURLs.contains(OPMLParser.normalizeURL($0.url))
            }
            if !grantedSources.isEmpty {
                let result = await LegacyAcquisitionGate.$readerAsked.withValue(true) {
                    await fetcher.fetchStarter(
                        grantedSources,
                        maxConcurrent: min(18, responsiveSources.count),
                        minimumSuccessfulSources: min(8, responsiveSources.count),
                        minimumItemCount: min(12, responsiveSources.count),
                        deadline: .seconds(7)
                    )
                }
                for source in grantedSources {
                    scheduler.recordFetch(
                        sourceURL: source.url,
                        outcome: result.sourceOutcomes[source.url] ?? .failed(URLError(.unknown))
                    )
                }
                let actualNew = await persistFetchedItems(result.items)
                // Admission precedes the fresh mark (#FS-06): the showcase's endpoints must not read as
                // refilled while their items are still being written.
                finishSourceDemand(grant, outcomes: result.sourceOutcomes)
                if !actualNew.isEmpty {
                    cached.insert(contentsOf: actualNew, at: 0)
                    let visibleNew = await presentationItems(from: actualNew)
                    if !visibleNew.isEmpty {
                        throttledReservoirAppend(visibleNew)
                    }
                }
            }
        }

        var seen = Set<String>()
        let pool = (visibleItems + cached).filter { item in
            guard seen.insert(item.id).inserted else { return false }
            guard !requested.isEmpty else { return true }
            guard let language = CuratedPreferenceEngine.baseLanguage(item.language) else {
                return false
            }
            return requested.contains(language)
        }

        // Prefetch images for the entire pool so comparison cards don't
        // render with placeholder gradients. This runs async — the pool
        // is returned immediately while downloads race ahead.
        if !pool.isEmpty {
            let urls = pool.compactMap { $0.bestImageURL ?? $0.imageURL }
            if !urls.isEmpty {
                Task { await prefetcher.prefetch(urls: urls, priorityURLs: urls) }
            }
        }

        return pool
    }

    // MARK: - Smart feeds

    func allSmartFeeds() async throws -> [SmartFeed] {
        try await smartFeedStore.allSmartFeeds()
    }

    func makeSmartFeedDefinition(
        query: String,
        includeSources: Bool,
        includeContents: Bool
    ) -> SmartFeedDefinition {
        makeSmartFeedDefinition(
            expression: SearchExpression(legacyQuery: query),
            includeSources: includeSources,
            includeContents: includeContents
        )
    }

    func makeSmartFeedDefinition(
        expression: SearchExpression,
        includeSources: Bool,
        includeContents: Bool
    ) -> SmartFeedDefinition {
        SmartFeedDefinition(
            query: expression.displayQuery,
            requiredSearchTerms: expression.requiredTerms,
            excludedSearchTerms: expression.excludedTerms,
            includeSources: includeSources,
            includeContents: includeContents,
            region: activeRegion,
            taxonomyNodeIDs: Array(activeNodeIDs),
            languages: Array(activeLanguages),
            contentType: activeContentType.rawValue,
            sourceCollectionID: activePreset.collectionID,
            excludedKeywords: ContentFilterStore.shared.activeFilters
                .flatMap { $0.keywords }
                .filter {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
        )
    }

    @discardableResult
    func createSmartFeed(
        name: String,
        query: String,
        includeSources: Bool,
        includeContents: Bool
    ) async throws -> SmartFeed {
        try await createSmartFeed(
            name: name,
            expression: SearchExpression(legacyQuery: query),
            includeSources: includeSources,
            includeContents: includeContents
        )
    }

    @discardableResult
    func createSmartFeed(
        name: String,
        expression: SearchExpression,
        includeSources: Bool,
        includeContents: Bool
    ) async throws -> SmartFeed {
        let definition = makeSmartFeedDefinition(
            expression: expression,
            includeSources: includeSources,
            includeContents: includeContents
        )
        let (id, created) = try await smartFeedStore.save(name: name, definition: definition, reuse: true)
        do {
            try await rebuildSmartFeedCache(id: id)
            guard let smartFeed = try await smartFeedStore.smartFeed(id: id) else {
                throw SmartFeedError.invalidDefinition
            }
            startSmartFeedMaintenance(initialDelay: 5)
            return smartFeed
        } catch {
            if created { try? await smartFeedStore.deleteSmartFeed(id: id) }
            throw error
        }
    }

    func deleteSmartFeed(id: Int64) async throws {
        try await smartFeedStore.deleteSmartFeed(id: id)
        if activePreset.smartFeedID == id {
            setPreset(.opening)
        }
        startSmartFeedMaintenance(initialDelay: 30)
    }

    private func rebuildSmartFeedCache(id: Int64, matchingURLs: Set<String>? = nil) async throws {
        guard let smartFeed = try await smartFeedStore.smartFeed(id: id) else { return }
        let allowedURLs = try await smartFeedAllowedSourceURLs(smartFeed.definition)
        if smartFeed.definition.includeContents {
            await copyFeedStories(matching: smartFeed.definition.searchExpression)
        }
        let records = try await smartFeedCandidateRecords(
            definition: smartFeed.definition,
            allowedSourceURLs: allowedURLs,
            matchingURLs: matchingURLs
        )
        let matches = records.compactMap { record -> String? in
            let item = record.toFeedItem()
            return smartFeedMatches(
                item,
                definition: smartFeed.definition,
                allowedSourceURLs: allowedURLs
            ) ? item.id : nil
        }
        try await smartFeedStore.cache(itemIDs: matches, for: id)
    }

    /// A followed term is filled from this store, and the feed keeps its stories in its own: the matching ones
    /// are brought over.
    private func copyFeedStories(matching expression: SearchExpression) async {
        guard expression.canSearch else { return }
        let stories = await searchEngine.feedStories(matching: expression)
        let links = stories.map(\.url).filter { !$0.isEmpty }
        guard !links.isEmpty else { return }
        let known = (try? await db.read { db in
            try Set(String.fetchAll(db, sql: """
                SELECT url FROM feed_item WHERE url IN (\(links.map { _ in "?" }.joined(separator: ",")))
                """, arguments: StatementArguments(links)))
        }) ?? []
        await persistFetchedItems(stories.filter { !known.contains($0.url) })
    }

    private func matchSmartFeeds(_ items: [FeedItem]) async {
        guard !items.isEmpty else { return }
        let smartFeeds: [SmartFeed]
        do {
            smartFeeds = try await smartFeedStore.allSmartFeeds()
        } catch {
            Log.db.error("Could not load Smart Feeds: \(error.localizedDescription)")
            return
        }
        guard !smartFeeds.isEmpty else { return }

        for smartFeed in smartFeeds {
            do {
                let allowedURLs = try await smartFeedAllowedSourceURLs(smartFeed.definition)
                let matchedIDs = items.compactMap { item in
                    smartFeedMatches(
                        item,
                        definition: smartFeed.definition,
                        allowedSourceURLs: allowedURLs
                    ) ? item.id : nil
                }
                try await smartFeedStore.cache(itemIDs: matchedIDs, for: smartFeed.id)
            } catch {
                Log.db.error(
                    "Smart Feed '\(smartFeed.name)' match failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func smartFeedAllowedSourceURLs(
        _ definition: SmartFeedDefinition
    ) async throws -> Set<String>? {
        var allowed: Set<String>?
        if !definition.taxonomyNodeIDs.isEmpty {
            allowed = TaxonomyStore.shared.feedURLs(
                inSubtreesOf: Set(definition.taxonomyNodeIDs)
            )
        }
        if let collectionID = definition.sourceCollectionID {
            let members = try await sourceCollectionStore.members(collectionID: collectionID)
            let collectionURLs = Set(members.map {
                OPMLParser.normalizeURL($0.sourceURL)
            })
            if let existing = allowed {
                allowed = existing.intersection(collectionURLs)
            } else {
                allowed = collectionURLs
            }
        }
        return allowed
    }

    private func smartFeedMatches(
        _ item: FeedItem,
        definition: SmartFeedDefinition,
        allowedSourceURLs: Set<String>?
    ) -> Bool {
        let sourceURL = OPMLParser.normalizeURL(item.sourceURL)
        if let allowedSourceURLs, !allowedSourceURLs.contains(sourceURL) {
            return false
        }
        // A temporary switch affects visibility and fetching, not cached membership.
        if definition.sourceCollectionID == nil, removedSourceURLs.contains(sourceURL) { return false }
        if let region = definition.region,
           item.region != region,
           !item.region.hasPrefix(region + "/") {
            return false
        }
        let contentType = FeedLoader.ContentType(rawValue: definition.contentType) ?? .all
        guard contentType.matches(item) else { return false }
        if definition.excludedKeywords.contains(where: {
            item.searchableText.contains(Self.normalizedSmartFeedText($0))
        }) {
            return false
        }

        let expression = definition.searchExpression
        guard expression.canSearch else { return false }
        let positiveExpression = SearchExpression(
            requiredTerms: expression.requiredTerms,
            excludedTerms: []
        )
        let contentText = Self.normalizedSmartFeedText(
            [item.title, item.excerpt]
                .joined(separator: " ")
        )
        let contentMatch = definition.includeContents
            && positiveExpression.matchesWords(contentText)

        let sourceText: String
        let source = registry.source(forURL: item.sourceURL)
        if let source {
            sourceText = Self.smartFeedText(of: source)
        } else {
            sourceText = Self.normalizedSmartFeedText(
                [item.sourceTitle, item.sourceURL, item.category].joined(separator: " ")
            )
        }
        // Among the sources alone, all the search lists are followed. Otherwise the posts speak for themselves, and
        // only a source about the term brings the ones that do not name it.
        let sourceMatch = definition.includeSources && (definition.includeContents
            ? positiveExpression.isSubject(ofSourceNamed: source?.title ?? item.sourceTitle, tags: source?.tags)
            : positiveExpression.matchesWords(sourceText) || positiveExpression.isJoined(in: source?.title ?? item.sourceTitle))
        let searchedText = [
            definition.includeContents ? contentText : "",
            definition.includeSources ? sourceText : "",
        ].joined(separator: " ")
        if expression.excludesWords(in: searchedText) { return false }
        return contentMatch || sourceMatch
    }

    private func smartFeedCandidateRecords(
        definition: SmartFeedDefinition,
        allowedSourceURLs: Set<String>?,
        matchingURLs: Set<String>?
    ) async throws -> [FeedItemRecord] {
        let cutoff = Int(
            Date().addingTimeInterval(-SmartFeedStore.retentionInterval)
                .timeIntervalSince1970
        )
        var recordsByID: [String: FeedItemRecord] = [:]

        if definition.includeContents {
            let match = Self.smartFeedFTSQuery(definition.searchExpression)
            let records = try await db.read { db in
                try FeedItemRecord.fetchAll(db, sql: """
                    SELECT fi.*
                    FROM feed_item fi
                    JOIN feed_item_fts ON feed_item_fts.rowid = fi.rowid
                    WHERE fi.fetched_at >= ?
                      AND feed_item_fts MATCH ?
                    """, arguments: [cutoff, match])
            }
            for record in records { recordsByID[record.id] = record }
        }

        if definition.includeSources {
            let matchingSourceURLs: Set<String>
            if let matchingURLs {
                matchingSourceURLs = matchingURLs
            } else {
                matchingSourceURLs = await smartFeedMatchingSourceURLs(
                    definition: definition, allowedSourceURLs: allowedSourceURLs
                )
            }
            if !matchingSourceURLs.isEmpty {
                let sourceRecords = try await db.read { db in
                    var result: [FeedItemRecord] = []
                    let urls = Array(matchingSourceURLs)
                    for start in stride(from: 0, to: urls.count, by: 400) {
                        let chunk = Array(urls[start..<min(start + 400, urls.count)])
                        let placeholders = Array(
                            repeating: "?",
                            count: chunk.count
                        ).joined(separator: ",")
                        result.append(contentsOf: try FeedItemRecord.fetchAll(db, sql: """
                            SELECT * FROM feed_item
                            WHERE fetched_at >= ?
                              AND source_url IN (\(placeholders))
                            """, arguments: StatementArguments([cutoff] + chunk)))
                    }
                    return result
                }
                for record in sourceRecords { recordsByID[record.id] = record }
            }
        }
        return Array(recordsByID.values)
    }

    private func smartFeedMatchingSourceURLs(
        definition: SmartFeedDefinition,
        allowedSourceURLs: Set<String>?
    ) async -> Set<String> {
        guard definition.searchExpression.canSearch else { return [] }
        if let id = definition.sourceCollectionID {
            guard let members = try? await sourceCollectionStore.members(collectionID: id) else { return [] }
            let sources = members.map { registry.source(forURL: $0.sourceURL) ?? sourceReference(for: $0).feedSource }
            return await Self.sourceURLs(matching: definition, allowed: allowedSourceURLs,
                                         sources: sources, normalizedURLs: sources.map(\.id), switchedOff: [])
        }
        // Cache only the durable match. Source switches and temporary filters
        // are applied to that set at the point of use.
        let revision = registry.sourceRevision
        if let cached = smartSourceSelections[definition], cached.revision == revision,
           cached.allowed == allowedSourceURLs { return cached.urls }
        let catalogue = registry.eligibilityInputs()
        let urls = await Self.sourceURLs(
            matching: definition, allowed: allowedSourceURLs, sources: catalogue.sources,
            normalizedURLs: catalogue.normalizedURLs, switchedOff: []
        )
        if revision == registry.sourceRevision, !Task.isCancelled {
            if smartSourceSelections.count >= 64 { smartSourceSelections.removeAll(keepingCapacity: true) }
            smartSourceSelections[definition] = SmartSourceSelection(revision: revision, allowed: allowedSourceURLs, urls: urls)
        }
        return urls
    }

    /// Away from the main actor: it reads the texts of the whole catalogue.
    @concurrent
    private nonisolated static func sourceURLs(
        matching definition: SmartFeedDefinition,
        allowed: Set<String>?,
        sources: [FeedSource],
        normalizedURLs: [String],
        switchedOff: Set<String>
    ) async -> Set<String> {
        let expression = definition.searchExpression
        let type = FeedLoader.ContentType(rawValue: definition.contentType) ?? .all
        var matching = Set<String>()
        for (index, source) in sources.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { return [] }
            if let region = definition.region, source.region != region, !source.region.hasPrefix(region + "/") { continue }
            switch type {
            case .all: break
            case .text: guard source.mediaKind == .text else { continue }
            case .video: guard source.mediaKind == .video || source.isYouTube else { continue }
            case .audio: guard source.mediaKind == .audio else { continue }
            case .forum: guard source.mediaKind == .forum else { continue }
            }
            let text = smartFeedText(of: source)
            guard expression.matchesWords(text) || (expression.isJoined(in: source.title) && !expression.excludesWords(in: text)) else { continue }
            let url = index < normalizedURLs.count ? normalizedURLs[index] : OPMLParser.normalizeURL(source.url)
            if allowed?.contains(url) != false, !switchedOff.contains(url) { matching.insert(url) }
        }
        return matching
    }

    nonisolated private static func smartFeedText(of source: FeedSource) -> String {
        normalizedSmartFeedText([
            source.title,
            source.url,
            source.category,
            source.sourceDescription ?? "",
            source.subjects.joined(separator: " "),
            source.nature ?? "",
            source.activity ?? "",
        ].joined(separator: " "))
    }

    nonisolated private static func smartFeedFTSQuery(
        _ expression: SearchExpression
    ) -> String {
        let terms = expression.requiredTerms
            .map { term in
                "\"\(term.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
        let excludedTerms = expression.excludedTerms.map { term in
            "NOT \"\(term.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        let query = terms.isEmpty
            ? "\"\""
            : (terms + excludedTerms).joined(separator: " ")
        return "{title excerpt} : (\(query))"
    }

    nonisolated private static func normalizedSmartFeedText(_ text: String) -> String {
        text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
    }

    /// Its stories are known and their pictures are not ready yet: the page is about to be drawn, not empty.
    var isPreparingSmartFeedPage: Bool {
        activePreset.isSmartFeed && visibleItems.isEmpty && !activeSmartFeedFilteredItemIDs.isEmpty
    }

    /// The Smart Feed waiting surface is the same animated arrival page as the
    /// main feed while it has nothing to show and is still searching/preparing.
    var isSmartFeedLoading: Bool {
        guard activePreset.isSmartFeed, visibleItems.isEmpty else { return false }
        if isRefreshingSmartFeed || loadingState == .refreshing || loadingState == .initial
            || isPreparingSmartFeedPage { return true }
        if case .preparing = display.feedDisplayPhase { return true }
        return false
    }

    /// A term followed before anything about it was downloaded asks for it now, and says so meanwhile.
    private func openSmartFeed(id: Int64) async {
        let epoch = presentationEpoch
        let canAsk = searchesOnline && !networkMonitor.isKnownOffline
        await loadSmartFeedFeed(id: id, asksWhenEmpty: canAsk)
        if !Task.isCancelled, epoch == presentationEpoch, canAsk, activePreset.smartFeedID == id, activeSmartFeedFilteredItemIDs.isEmpty {
            await refreshSmartFeed(id: id)
        }
    }

    private func loadSmartFeedFeed(id: Int64, asksWhenEmpty: Bool = false) async {
        let epoch = presentationEpoch
        guard activePreset.smartFeedID == id else { return }
        do {
            guard let smartFeed = try await smartFeedStore.smartFeed(id: id) else {
                guard epoch == presentationEpoch else { return }
                activePreset = .everything
                Settings.activePreset = .everything
                activeSmartFeedItemIDs = []
                activeSmartFeedFilteredItemIDs = []
                activeSmartFeedIsCollectionScoped = false
                isRefreshingSmartFeed = false
                smartFeedArrivals = FeedArrivals()
                smartFeedArrivalKinds = [:]
                smartFeedFilterReport = nil
                scheduleSourceEnablementRefresh()
                return
            }
            var items = try await smartFeedStore.cachedItems(smartFeedID: id)
            // What an earlier rule let in goes out.
            let allowedURLs = try await smartFeedAllowedSourceURLs(smartFeed.definition)
            let strangers = Set(items.filter {
                !smartFeedMatches($0, definition: smartFeed.definition, allowedSourceURLs: allowedURLs)
            }.map(\.id))
            if !strangers.isEmpty {
                try await smartFeedStore.remove(itemIDs: strangers, from: id)
                items.removeAll { strangers.contains($0.id) }
            }
            guard case .smartFeed(let activeID, _) = activePreset,
                  !Task.isCancelled, activeID == id, epoch == presentationEpoch else { return }
            activeSmartFeedItemIDs = Set(items.map(\.id))
            activeSmartFeedIsCollectionScoped = smartFeed.definition.sourceCollectionID != nil
            // The Smart Feed is the saved term; the active filters narrow it too.
            let filteredItems = applyFilters(items)
            activeSmartFeedFilteredItemIDs = Set(filteredItems.map(\.id))
            currentMode = .smartFeed(id)
            pendingReservoirItems = []
            reservoirFlushTask?.cancel()
            reservoir.clear()
            reservoirCount = 0
            setVisibleItems(filteredItems, isUserInitiated: true)
            hasReachedTheEnd = false
            display.setIsPreparingInitialRunway(false)
            display.setLoadingState(asksWhenEmpty && filteredItems.isEmpty ? .refreshing : .idle)
            display.setFeedDisplayPhase(
                filteredItems.isEmpty
                    ? .empty(contextID: presentationEpoch)
                    : .ready(contextID: presentationEpoch)
            )
            Log.feed.info(
                "Smart Feed '\(smartFeed.name)' loaded \(items.count) cached items (\(filteredItems.count) after filters)"
            )
        } catch {
            guard epoch == presentationEpoch else { return }
            display.setLoadingState(.idle)
            Log.db.error("Smart Feed load failed: \(error.localizedDescription)")
        }
    }

    private enum SmartFeedRefreshMerge { case replace, appendNew }

    @discardableResult
    private func refreshSmartFeed(
        id: Int64,
        sourceLimit: Int = 80,
        maxConcurrent: Int = 12,
        presentWhenActive: Bool = true,
        merge: SmartFeedRefreshMerge = .replace,
        window: SmartBackgroundWindow? = nil
    ) async -> Bool {
        let active = window == nil && activePreset.smartFeedID == id
        let key = SmartRefreshKey(id: id, preset: active ? presetGeneration : nil,
                                  filters: active ? filterGeneration : nil, enablement: registry.enablementRevision)
        if let existing = smartFeedRefreshesInFlight[key] { return await existing.value }
        let task = Task {
            await performSmartRefresh(key, sourceLimit: sourceLimit, maxConcurrent: maxConcurrent,
                                      presentWhenActive: presentWhenActive, merge: merge, window: window)
        }
        smartFeedRefreshesInFlight[key] = task
        defer { smartFeedRefreshesInFlight[key] = nil }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func smartSourceFilters(
        _ definition: SmartFeedDefinition, isActive: Bool
    ) -> [(id: String, label: String, matches: (FeedSource) -> Bool)] {
        refreshCachedTaxonomyFeedURLsIfNeeded()
        let activeRegionSnapshot = isActive ? activeRegion : nil
        let activeLanguagesSnapshot = isActive ? activeLanguages : []
        let activeTypeSnapshot = isActive ? activeContentType : .all
        let activeTaxonomyURLs = isActive ? cachedTaxonomyFeedURLs : []
        var activeFilters: [(id: String, label: String, matches: (FeedSource) -> Bool)] = []
        if let region = activeRegionSnapshot {
            let label = region.hasPrefix("countries/")
                ? CountryStore.countryName(for: String(region.dropFirst("countries/".count)))
                : region
            activeFilters.append((
                id: "region",
                label: label,
                matches: { source in
                    source.region == region || source.region.hasPrefix(region + "/")
                }
            ))
        }
        if !activeLanguagesSnapshot.isEmpty {
            let label = activeLanguagesSnapshot.sorted().map { code in
                Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code
            }.joined(separator: ", ")
            activeFilters.append((
                id: "language",
                label: label,
                matches: { source in
                    guard let language = Self.normalizedLanguageCode(source.language), language != "und" else { return true }
                    return activeLanguagesSnapshot.contains(language)
                }
            ))
        }
        if activeTypeSnapshot != .all {
            activeFilters.append((
                id: "contentType",
                label: activeTypeSnapshot.rawValue.shown,
                matches: { source in
                    switch activeTypeSnapshot {
                    case .all: return true
                    case .text: return source.mediaKind == .text
                    case .video: return source.mediaKind == .video || source.isYouTube
                    case .audio: return source.mediaKind == .audio
                    case .forum: return source.mediaKind == .forum
                    }
                }
            ))
        }
        if !activeTaxonomyURLs.isEmpty {
            let names = TaxonomyStore.shared.selectedNodeNames
            activeFilters.append((
                id: "topics",
                label: names.isEmpty ? "Topics".shown : names.prefix(3).joined(separator: ", "),
                matches: { source in activeTaxonomyURLs.contains(source.id) }
            ))
        }
        if definition.sourceCollectionID == nil {
            let inputs = registry.eligibilityInputs()
            activeFilters.append((
                id: "sources",
                label: "Sources".shown,
                matches: { source in
                    SourceRegistry.isEnabled(source: source, ownKey: "url:" + source.id, inCatalogue: true,
                                             disabled: inputs.disabled, enabledOverrides: inputs.enabledOverrides)
                }
            ))
        }
        return activeFilters
    }

    private struct SmartPublisherSelection {
        let matches: Set<String>
        let eligible: [FeedSource]
        let steps: [SmartFeedFilterStep]
    }

    // Preview, collection export and network planning all start with the same IDs.
    private func smartPublishers(
        _ definition: SmartFeedDefinition, allowed: Set<String>?, isActive: Bool
    ) async throws -> SmartPublisherSelection {
        let urls = await smartFeedMatchingSourceURLs(definition: definition, allowedSourceURLs: allowed)
        try Task.checkCancellation()
        var remaining: [FeedSource]
        if let collection = definition.sourceCollectionID {
            let members = try await sourceCollectionStore.members(collectionID: collection)
            remaining = members.map { registry.source(forURL: $0.sourceURL) ?? sourceReference(for: $0).feedSource }
                .filter { urls.contains($0.id) }
        } else {
            let byURL = registry.lookupSnapshot().sourcesByNormalizedURL
            remaining = urls.sorted().compactMap { byURL[$0] }
        }
        var steps: [SmartFeedFilterStep] = []
        for filter in smartSourceFilters(definition, isActive: isActive) {
            let filtered = remaining.filter(filter.matches)
            if filter.id != "sources" || filtered.count != remaining.count {
                steps.append(SmartFeedFilterStep(id: filter.id, label: filter.label, remaining: filtered.count))
            }
            remaining = filtered
        }
        return SmartPublisherSelection(matches: urls, eligible: remaining, steps: steps)
    }

    func smartSourcePreview(_ definition: SmartFeedDefinition) async throws -> SmartFeedFilterReport {
        let allowed = try await smartFeedAllowedSourceURLs(definition)
        let selection = try await smartPublishers(definition, allowed: allowed, isActive: true)
        return SmartFeedFilterReport(term: definition.query, termSources: selection.matches.count,
                                     steps: selection.steps, remainingSources: selection.eligible.count,
                                     contentSources: nil)
    }

    // Source subscriptions include matching publishers even before their first
    // post arrives. For article searches only contributing publishers qualify.
    func smartCollectionSources(id: Int64) async throws -> [SourceReference] {
        let epoch = presentationEpoch
        guard let feed = try await smartFeedStore.smartFeed(id: id) else { return [] }
        let definition = feed.definition
        let sources: [SourceReference]
        if definition.includeContents {
            guard epoch == presentationEpoch, activePreset.smartFeedID == id else { return [] }
            let items = try await smartFeedStore.cachedItems(smartFeedID: id)
            guard epoch == presentationEpoch, activePreset.smartFeedID == id else { return [] }
            sources = applyFilters(items).map { sourceReference(for: $0) }
        } else {
            let allowed = try await smartFeedAllowedSourceURLs(definition)
            let selection = try await smartPublishers(definition, allowed: allowed, isActive: true)
            sources = selection.eligible.map { SourceReference(source: $0) }
        }
        guard epoch == presentationEpoch, activePreset.smartFeedID == id else { return [] }
        var seen = Set<String>()
        return sources.filter { seen.insert(OPMLParser.normalizeURL($0.feedURL)).inserted }
    }

    private func performSmartRefresh(
        _ key: SmartRefreshKey, sourceLimit: Int, maxConcurrent: Int,
        presentWhenActive: Bool, merge: SmartFeedRefreshMerge, window: SmartBackgroundWindow?
    ) async -> Bool {
        let id = key.id
        var isActive: Bool {
            activePreset.smartFeedID == id && key.preset == presetGeneration && key.filters == filterGeneration
                && key.enablement == registry.enablementRevision
        }
        guard !Task.isCancelled, key.preset == nil || isActive else { return false }
        let shouldPresent = presentWhenActive && isActive
        if shouldPresent { display.setLoadingState(.refreshing) }
        if isActive {
            smartFeedArrivalWatch &+= 1
            smartFeedArrivals = FeedArrivals()
            smartFeedArrivalKinds = [:]
            smartFeedFilterReport = nil
            isRefreshingSmartFeed = true
            hasReachedTheEnd = false
        }
        defer {
            if (shouldPresent || visibleItems.isEmpty) && isActive { display.setLoadingState(.idle) }
            if isActive { isRefreshingSmartFeed = false }
        }

        guard let smartFeed = try? await smartFeedStore.smartFeed(id: id) else {
            if isActive {
                await loadSmartFeedFeed(id: id)
            }
            return false
        }
        try? await smartFeedStore.markRefreshStarted(smartFeedID: id)

        do {
            let allowedURLs = try await smartFeedAllowedSourceURLs(smartFeed.definition)
            let definition = smartFeed.definition
            let contentType = FeedLoader.ContentType(rawValue: definition.contentType) ?? .all
            // The refresh asks only sources that answer the saved term and the
            // reader's current filters; Countries/source toggles are included
            // unless the Smart Feed belongs to a source collection.
            guard key.preset == nil || isActive else { return false }
            let activeLanguagesSnapshot = isActive ? activeLanguages : Set(definition.languages)
            let activeFilters = smartSourceFilters(definition, isActive: isActive)
            let activeScope: (FeedSource) -> Bool = { source in
                activeFilters.allSatisfy { $0.matches(source) }
            }
            let sourcePool: [FeedSource]
            if !definition.includeContents {
                sourcePool = []
            } else if let collectionID = definition.sourceCollectionID {
                let members = try await sourceCollectionStore.members(
                    collectionID: collectionID
                )
                sourcePool = members.map { member in
                    registry.source(forURL: member.sourceURL)
                        ?? sourceReference(for: member).feedSource
                }
            } else {
                sourcePool = registry.enabledSources
            }
            var candidates = (definition.includeContents ? sourcePool : []).filter { source in
                let normalizedURL = source.id
                if let allowedURLs, !allowedURLs.contains(normalizedURL) { return false }
                guard activeScope(source) else { return false }
                if let region = definition.region,
                   source.region != region,
                   !source.region.hasPrefix(region + "/") { return false }
                switch contentType {
                case .all: return true
                case .text: return source.mediaKind == .text
                case .video: return source.mediaKind == .video || source.isYouTube
                case .audio: return source.mediaKind == .audio
                case .forum: return source.mediaKind == .forum
                }
            }
            let activeContentPoolCount = candidates.count
            var matchedURLs: Set<String>?
            var named: [FeedSource] = []
            var termSourceCount = 0
            var namedSteps: [SmartFeedFilterStep] = []
            if definition.includeSources {
                let selection = try await smartPublishers(definition, allowed: allowedURLs, isActive: isActive)
                matchedURLs = selection.matches
                termSourceCount = selection.matches.count
                namedSteps = selection.steps
                let remaining = selection.eligible
                let expression = definition.searchExpression
                named = remaining.map { source in
                    let rank = expression.isSubject(ofSourceNamed: source.title, tags: source.tags) ? 0
                        : (expression.matchesWords(source.title) ? 1 : 2)
                    let language = Self.normalizedLanguageCode(source.language)
                    let preferred = activeLanguagesSnapshot.isEmpty || language.map(activeLanguagesSnapshot.contains) == true
                    let fetched = scheduler.lastFetchedAt[source.url] ?? .distantPast
                    return (source, rank + (preferred ? 0 : 3), fetched)
                }.sorted {
                    ($0.1, $0.2, $0.0.id) < ($1.1, $1.2, $1.0.id)
                }.map { $0.0 }
            }
            if isActive {
                smartFeedFilterReport = SmartFeedFilterReport(
                    term: definition.searchExpression.displayQuery,
                    termSources: termSourceCount,
                    steps: namedSteps,
                    remainingSources: named.count,
                    contentSources: definition.includeContents ? activeContentPoolCount : nil,
                    followsSources: definition.includeSources
                )
            }
            // The sources about the term itself go first, and are on screen before the rest is asked. Those that do
            // not fit wait their turn with the others.
            let lead = Array(named.prefix(definition.includeContents ? max(1, sourceLimit / 4) : sourceLimit))
            let leadURLs = Set(lead.map(\.id))
            candidates.removeAll { leadURLs.contains($0.id) }
            let affinityURLs = try await smartFeedStore.prioritizedSourceURLs(
                smartFeedID: id
            )
            let affinityRank = Dictionary(
                uniqueKeysWithValues: affinityURLs.enumerated().map {
                    (OPMLParser.normalizeURL($0.element), $0.offset)
                }
            )
            let learned = candidates
                .filter { affinityRank[$0.id] != nil }
                .sorted {
                    affinityRank[$0.id, default: .max]
                        < affinityRank[$1.id, default: .max]
                }
            let unranked = candidates.filter { affinityRank[$0.id] == nil }
            let unexplored: [FeedSource]
            if definition.includeContents && !definition.includeSources {
                let matches = await Self.sourceURLs(matching: definition, allowed: allowedURLs,
                                                    sources: unranked, normalizedURLs: unranked.map(\.id), switchedOff: [])
                let topical = unranked.filter { matches.contains($0.id) }.sorted {
                    (scheduler.lastFetchedAt[$0.url] ?? .distantPast) < (scheduler.lastFetchedAt[$1.url] ?? .distantPast)
                }
                unexplored = Self.searchOrder(listed: [], onSubject: topical, gaveResults: [],
                                              eligible: unranked, languages: activeLanguagesSnapshot,
                                              lastFetched: scheduler.lastFetchedAt)
            } else {
                unexplored = unranked.sorted {
                    (scheduler.lastFetchedAt[$0.url] ?? .distantPast) < (scheduler.lastFetchedAt[$1.url] ?? .distantPast)
                }
            }
            // Learned sources lead each refresh, while reserving capacity for
            // discovery so a Smart Feed can adapt when the topic moves.
            let limit = max(0, sourceLimit - lead.count)
            let learnedBudget = limit * 3 / 4
            var batch = Array(learned.prefix(learnedBudget))
            batch.append(contentsOf: unexplored.prefix(max(0, limit - batch.count)))
            if batch.count < limit {
                let learnedAlreadyIncluded = min(learnedBudget, learned.count)
                batch.append(contentsOf: learned.dropFirst(learnedAlreadyIncluded)
                    .prefix(limit - batch.count))
            }
            guard key.preset == nil || isActive else { return false }
            // Keep a small probe budget for publishers without a declared language.
            // The article itself still has to pass the reader's language filter.
            var seen = Set<String>()
            var probes = 0
            let probeLimit = min(3, max(1, sourceLimit / 8))
            let groups = [Array(lead.prefix(4)), Array(lead.dropFirst(4)), batch].map { group in
                group.filter { source in
                    guard seen.insert(source.id).inserted else { return false }
                    if !activeLanguagesSnapshot.isEmpty {
                        let language = Self.normalizedLanguageCode(source.language)
                        if language == nil || language == "und" {
                            guard probes < probeLimit else { return false }
                            probes += 1
                        }
                    }
                    return true
                }
            }.filter { !$0.isEmpty }
            if isActive {
                var kinds: [MediaKind: Int] = [:]
                for source in groups.flatMap({ $0 }) {
                    let kind: MediaKind = source.mediaKind == .forum ? .text : source.mediaKind
                    kinds[kind, default: 0] += 1
                }
                smartFeedArrivalKinds = kinds
                smartFeedFilterReport?.planned = groups.reduce(0) { $0 + $1.count }
                smartFeedFilterReport?.unknownLanguage = probes
                if groups.isEmpty, smartFeedFilterReport?.hasNothingToSearch == true {
                    // Let the measured funnel appear before settling on "nothing".
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            var refreshSucceeded = false
            var attempted = false
            for group in groups {
                guard !Task.isCancelled, key.preset == nil || isActive,
                      key.enablement == registry.enablementRevision else { return false }
                let requested = group.filter { window?.claimed.contains($0.id) != true }
                let grant = claimSourceDemand(requested.map(\.url), purpose: .smartFeed)
                let led = Set(grant.led)
                window?.claimed.formUnion(led)
                window?.report.led += led.count
                window?.report.shared += grant.shared.count
                let batch = requested.filter { led.contains(OPMLParser.normalizeURL($0.url)) }
                var outcomes: [String: FeedFetchOutcome] = [:]
                defer { finishSourceDemand(grant, outcomes: outcomes) }
                if isActive {
                    smartFeedFilterReport?.shared += grant.shared.count
                    smartFeedFilterReport?.requested += batch.count
                }
                if batch.isEmpty {
                    if window == nil, let shared = grant.shared.first { await waitForRefill(of: shared) }
                    continue
                }
                let result = await RSSFetcher.$sharesAnswers.withValue(false) {
                    await LegacyAcquisitionGate.$readerAsked.withValue(true) {
                        await fetcher.fetchAll(batch, maxConcurrent: min(max(1, maxConcurrent), batch.count))
                    }
                }
                let answers = result.sourceOutcomes.values.filter { !$0.isFailed }.count
                let failures = batch.count - answers
                attempted = true
                if isActive {
                    smartFeedFilterReport?.answered += answers
                    smartFeedFilterReport?.failed += failures
                }
                window?.report.attempted += result.sourceOutcomes.count
                window?.report.failed += result.sourceOutcomes.count - answers
                guard !Task.isCancelled else { return false }
                refreshSucceeded = refreshSucceeded || answers > 0
                for source in batch {
                    scheduler.recordFetch(sourceURL: source.url, outcome: result.sourceOutcomes[source.url] ?? .failed(URLError(.unknown)))
                }
                let actualNew = await persistFetchedItems(result.items)
                outcomes = result.sourceOutcomes
                window?.report.committed += answers
                window?.report.newItems += actualNew.count
                guard !Task.isCancelled, key.preset == nil || isActive else { return false }
                if !actualNew.isEmpty {
                    await matchPersistentSearches(actualNew)
                    await capSourceItemsBatch(Array(Set(actualNew.map(\.sourceURL))))
                }
                if isActive {
                    if !actualNew.isEmpty {
                        let matchedNew = actualNew.filter {
                            smartFeedMatches($0, definition: definition, allowedSourceURLs: allowedURLs)
                        }
                        if !matchedNew.isEmpty {
                            activeSmartFeedItemIDs.formUnion(matchedNew.map(\.id))
                            let shownNew = applyFilters(matchedNew)
                            if !shownNew.isEmpty {
                                smartFeedFilterReport?.accepted += shownNew.count
                                let grouped = Dictionary(grouping: shownNew, by: \.sourceTitle)
                                for (sourceTitle, items) in grouped {
                                    let fingerprint = items.map(\.id).sorted().joined(separator: "\n")
                                    smartFeedArrivals.add(FeedArrival(
                                        watch: smartFeedArrivalWatch,
                                        source: sourceTitle,
                                        fingerprint: fingerprint,
                                        items: items.count
                                    ))
                                }
                            }
                        }
                    }
                    if visibleItems.isEmpty {
                        await loadSmartFeedFeed(id: id, asksWhenEmpty: shouldPresent)
                    }
                }
            }
            guard !Task.isCancelled, key.preset == nil || isActive else { return false }
            try await rebuildSmartFeedCache(id: id, matchingURLs: matchedURLs)
            guard !Task.isCancelled, key.preset == nil || isActive else { return false }
            // An empty selection or a shared request isn't a transport failure.
            if attempted {
                try? await smartFeedStore.markRefreshFinished(smartFeedID: id, succeeded: refreshSucceeded)
            }
            if isActive {
                if merge == .appendNew || (!shouldPresent && !visibleItems.isEmpty) {
                    await appendNewSmartFeedItems(id: id)
                } else {
                    await loadSmartFeedFeed(id: id)
                }
            }
            return refreshSucceeded
        } catch {
            guard !Task.isCancelled, key.preset == nil || isActive else { return false }
            try? await smartFeedStore.markRefreshFinished(
                smartFeedID: id,
                succeeded: false
            )
            Log.feed.error("Smart Feed refresh failed: \(error.localizedDescription)")
            if isActive && merge == .replace {
                await loadSmartFeedFeed(id: id)
            }
            return false
        }
    }

    /// Tail refresh: keep what the reader is reading and append the newly
    /// matching items instead of replacing the page from the top.
    private func appendNewSmartFeedItems(id: Int64) async {
        let preset = presetGeneration
        let filters = filterGeneration
        guard let smartFeed = try? await smartFeedStore.smartFeed(id: id) else { return }
        let cached = (try? await smartFeedStore.cachedItems(smartFeedID: id)) ?? []
        guard activePreset.smartFeedID == id, preset == presetGeneration, filters == filterGeneration else { return }
        activeSmartFeedItemIDs = Set(cached.map(\.id))
        activeSmartFeedIsCollectionScoped = smartFeed.definition.sourceCollectionID != nil
        let filtered = applyFilters(cached)
        let newItems = filtered.filter { !activeSmartFeedFilteredItemIDs.contains($0.id) }
        guard !newItems.isEmpty else { return }
        activeSmartFeedFilteredItemIDs.formUnion(newItems.map(\.id))
        hasReachedTheEnd = false
        if usePreparedPipeline {
            setVisibleItems(newItems, isAppend: true)
            await cardPreparationTask?.value
        } else {
            setVisibleItems(visibleItems + newItems, isUserInitiated: true)
        }
    }

    // MARK: - Source view and personal source collections

    func sourceReference(for item: FeedItem) -> SourceReference {
        if let source = registry.source(forURL: item.sourceURL) {
            return SourceReference(source: source)
        }
        let kind: MediaKind = item.isYouTube ? .video : (item.isPodcast ? .audio : (item.isForum ? .forum : .text))
        return SourceReference(
            title: item.sourceTitle,
            feedURL: item.sourceURL,
            category: item.category,
            region: item.region,
            mediaKind: kind,
            language: item.language
        )
    }

    func sourceReference(for member: SourceCollectionMember) -> SourceReference {
        if let source = registry.source(forURL: member.sourceURL) {
            return SourceReference(source: source)
        }
        return SourceReference(
            title: member.title,
            feedURL: member.sourceURL,
            mediaKind: member.mediaKind
        )
    }

    /// All locally retained posts for a source, without date, read-state,
    /// enablement, or normal-feed filters.
    func sourceContentFromCache(_ source: SourceReference) async -> [FeedItem] {
        await cachedSourceItems(sourceURLs: [source.feedURL], limit: nil)
    }

    /// A source refilled this recently is shown from what is stored when the reader opens it.
    private static let openedSourceFreshnessMs: Int64 = 300_000

    /// Explicit source intent overrides default dormancy for this request only.
    /// It does not subscribe/enable the source. The endpoint's complete current
    /// payload is persisted and merged with any older local history.
    func loadSourceContent(_ source: SourceReference) async -> SourceContentResult {
        await recordExplicitSourceAccess(source.feedURL)
        let resolved = registry.source(forURL: source.feedURL) ?? source.feedSource
        // P6: an endpoint the Main Feed refilled inside this surface's window is answered from local
        // retention instead of being fetched a second time.
        await waitForRefill(of: resolved.url)
        let grant = claimSourceDemand(
            [resolved.url],
            purpose: .sourceDetail,
            freshnessWindowMs: Self.openedSourceFreshnessMs
        )
        guard !grant.led.isEmpty else {
            // servedFresh or shared: no request is made here. `FeedFetchStatus` has no notModified case —
            // a 304 maps to `.success` in `FeedFetchResult.status` — so `.success` with 0 new items is the
            // honest "unchanged, not refetched" answer for this surface.
            let items = await sourceContentFromCache(source)
            return SourceContentResult(items: items, fetchStatus: .success, fetchedItemCount: 0)
        }
        let fetchResult = await LegacyAcquisitionGate.$readerAsked.withValue(true) {
            await fetcher.fetch(resolved)
        }
        if !fetchResult.items.isEmpty {
            _ = await persistFetchedItems(fetchResult.items)
        }
        // Admission precedes the fresh mark (#FS-06): a second demand arriving while this batch is being
        // written must not be answered "fresh" from a database that does not have the posts yet.
        finishSourceDemand(grant, outcomes: [resolved.url: fetchResult.outcome])
        let items = await sourceContentFromCache(source)
        return SourceContentResult(
            items: items,
            fetchStatus: fetchResult.status,
            fetchedItemCount: fetchResult.items.count
        )
    }

    func allSourceCollections() async throws -> [SourceCollection] {
        try await sourceCollectionStore.allCollections()
    }

    @discardableResult
    func createSourceCollection(name: String, sources: [SourceReference] = []) async throws -> Int64 {
        try await sourceCollectionStore.createCollection(name: name, sources: sources)
    }

    func renameSourceCollection(id: Int64, name: String) async throws {
        try await sourceCollectionStore.renameCollection(id: id, name: name)
    }

    func deleteSourceCollection(id: Int64) async throws {
        try await sourceCollectionStore.deleteCollection(id: id)
    }

    func reorderSourceCollections(ids: [Int64]) async throws {
        try await sourceCollectionStore.reorderCollections(ids: ids)
    }

    func sourceCollectionMembers(collectionID: Int64) async throws -> [SourceCollectionMember] {
        try await sourceCollectionStore.members(collectionID: collectionID)
    }

    func addSource(_ source: SourceReference, toCollectionID id: Int64) async throws {
        try await sourceCollectionStore.add(source, to: id)
        collectionChanged(id)
    }

    @discardableResult
    func addSourceURLs(_ sourceURLs: [String], toCollectionID id: Int64) async throws -> Int {
        var seen = Set<String>()
        var references: [SourceReference] = []
        for sourceURL in sourceURLs {
            let normalized = OPMLParser.normalizeURL(sourceURL)
            guard seen.insert(normalized).inserted else { continue }
            guard let source = registry.source(forURL: normalized) else {
                Log.import_.info("Skipping URL not found in registry: \(sourceURL)")
                continue
            }
            references.append(SourceReference(source: source))
        }
        try await sourceCollectionStore.add(references, to: id)
        collectionChanged(id)
        return references.count
    }

    @discardableResult
    func migrateImportedSourceCollections() async throws -> Int {
        let importedSources = registry.addedSources
        return try await sourceCollectionStore.migrateImportedCategoriesToCollections(importedSources)
    }

    func removeSource(_ sourceURL: String, fromCollectionID id: Int64) async throws {
        try await sourceCollectionStore.remove(sourceURL: sourceURL, from: id)
        collectionChanged(id)
    }

    private func collectionChanged(_ id: Int64) {
        if activePreset.collectionID == id { presetSourcesRevision &+= 1 }
    }

    func reorderSourceCollectionMembers(collectionID: Int64, sourceURLs: [String]) async throws {
        try await sourceCollectionStore.reorderMembers(collectionID: collectionID, sourceURLs: sourceURLs)
    }

    func sourceCollectionIDs(containing sourceURL: String) async throws -> Set<Int64> {
        try await sourceCollectionStore.collectionIDs(containing: sourceURL)
    }

    /// A collection is a reusable live filter over source identities. Opening
    /// it refreshes every member, then merges current endpoint payloads with
    /// locally retained history. Unlike a single-source inspection it does not
    /// grant every member extended retention, preventing large playlists from
    /// silently pinning an unbounded database.
    func loadSourceCollectionContent(collectionID: Int64) async throws -> SourceCollectionContentResult {
        let members = try await sourceCollectionStore.members(collectionID: collectionID)
        let sources = members.map { member in
            registry.source(forURL: member.sourceURL) ?? sourceReference(for: member).feedSource
        }
        guard !sources.isEmpty else {
            return SourceCollectionContentResult(items: [], sourceCount: 0, failedSourceCount: 0, emptySourceCount: 0)
        }
        // P7: members another producer is already refilling are joined, and a member refilled inside this
        // surface's window is answered from local retention. `cachedSourceItems` still runs over every member,
        // so a member this pass did not refill contributes its locally retained items exactly as before.
        let grant = claimSourceDemand(
            sources.map(\.url),
            purpose: .collectionDetail,
            freshnessWindowMs: Self.openedSourceFreshnessMs
        )
        let grantedURLs = Set(grant.led)
        let grantedSources = sources.filter {
            grantedURLs.contains(OPMLParser.normalizeURL($0.url))
        }
        var batch = FeedFetchBatch(
            items: [], fetchedSourceCount: 0, failedSourceCount: 0,
            emptySourceCount: 0, notModifiedCount: 0, throttledCount: 0,
            sourceOutcomes: [:]
        )
        if !grantedSources.isEmpty {
            batch = await LegacyAcquisitionGate.$readerAsked.withValue(true) {
                await fetcher.fetchAll(grantedSources, maxConcurrent: min(8, sources.count))
            }
        }
        if !batch.items.isEmpty {
            _ = await persistFetchedItems(batch.items)
        }
        if !grantedSources.isEmpty {
            // Admission precedes the fresh mark (#FS-06) — same contract as the single-source path.
            finishSourceDemand(grant, outcomes: batch.sourceOutcomes)
        }
        let items = await cachedSourceItems(sourceURLs: members.map(\.sourceURL), limit: 1_000)
        return SourceCollectionContentResult(
            items: items,
            sourceCount: sources.count,
            failedSourceCount: batch.failedSourceCount,
            emptySourceCount: batch.emptySourceCount
        )
    }

    func recordExplicitSourceAccess(_ sourceURL: String) async {
        do {
            try await db.write { db in
                try db.execute(sql: """
                    INSERT INTO source_history_access (source_url, last_accessed_at)
                    VALUES (?, ?)
                    ON CONFLICT(source_url) DO UPDATE SET
                        last_accessed_at = excluded.last_accessed_at
                    """, arguments: [
                        OPMLParser.normalizeURL(sourceURL),
                        Int(Date().timeIntervalSince1970),
                    ])
            }
        } catch {
            Log.db.warning("Could not retain explicit source history: \(error.localizedDescription)")
        }
    }

    private func cachedSourceItems(sourceURLs: [String], limit: Int?) async -> [FeedItem] {
        let normalized = Array(Set(sourceURLs.map(OPMLParser.normalizeURL)))
        guard !normalized.isEmpty else { return [] }
        let records: [FeedItemRecord] = (try? await db.read { db in
            var result: [FeedItemRecord] = []
            for start in stride(from: 0, to: normalized.count, by: 400) {
                let chunk = Array(normalized[start..<min(start + 400, normalized.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                result.append(contentsOf: try FeedItemRecord.fetchAll(db, sql: """
                    SELECT * FROM feed_item
                    WHERE source_url IN (\(placeholders))
                    ORDER BY published_at DESC
                    """, arguments: StatementArguments(chunk)))
            }
            return result.sorted { $0.publishedAt > $1.publishedAt }
        }) ?? []
        // Async variant — the synchronous GRDB read blocks the main actor
        // (FeedStore is @MainActor). bookmarkStore shares userRepo's DB.
        let bookmarked = await bookmarkStore.allBookmarkedItemIDsAsync()
        let posts = Self.onePerPost(records, saved: bookmarked)
        return (limit.map { Array(posts.prefix($0)) } ?? posts).map { record in
            record.toFeedItem().stamped(
                readItemIDs: record.isRead ? [record.id] : [],
                bookmarkItemIDs: bookmarked.contains(record.id) ? [record.id] : []
            )
        }
    }

    /// A card the reader acted on is stored under its own id, and the source's payload brings the same post
    /// under another. The saved copy is the one shown, else the one the source wrote, which has a category;
    /// read in either is read. The address alone does not tell a post: a source may link them all to its front page.
    private static func onePerPost(_ records: [FeedItemRecord], saved: Set<String>) -> [FeedItemRecord] {
        func rank(_ record: FeedItemRecord) -> Int {
            (saved.contains(record.id) ? 2 : 0) + (record.category.isEmpty ? 0 : 1)
        }
        var places: [[String]: Int] = [:]
        var posts: [FeedItemRecord] = []
        for record in records {
            let key = [record.sourceURL, record.url, record.title]
            guard !record.url.isEmpty, let place = places[key] else {
                places[key] = posts.count
                posts.append(record)
                continue
            }
            let isRead = posts[place].isRead || record.isRead
            if rank(record) > rank(posts[place]) { posts[place] = record }
            posts[place].isRead = isRead
        }
        return posts
    }

    // MARK: - Maintenance

    /// About 400 MB. A search that goes through the whole catalogue reads several times as much.
    nonisolated static let storedPostLimit = 200_000

    /// What leaves the store. Never what is saved, belongs to a followed term or comes from a source opened in the
    /// last 30 days. The rest leaves 30 days after its download, or 90 when the reader has shown interest in its
    /// source (`sourceInterest`). Past `limit`, the sources of least interest go first, their oldest posts before.
    func performLightExpurgo(keepingAtMost limit: Int = FeedStore.storedPostLimit) async {
        guard !isLettingPostsGo else { return }
        isLettingPostsGo = true
        defer { isLettingPostsGo = false }
        func daysAgo(_ days: Double) -> Int { Int(Date().addingTimeInterval(-days * 86_400).timeIntervalSince1970) }
        let month = daysAgo(30), season = daysAgo(90)
        let smartFeedCutoff = Int(Date().addingTimeInterval(-SmartFeedStore.retentionInterval).timeIntervalSince1970)
        let canLeave = """
            fi.id NOT IN (SELECT item_id FROM bookmark_item)
            AND fi.id NOT IN (SELECT id FROM temp.saved_post)
            AND fi.id NOT IN (SELECT item_id FROM smart_feed_item)
            AND NOT EXISTS (
                SELECT 1 FROM source_history_access sha
                WHERE sha.source_url = fi.source_url AND sha.last_accessed_at >= \(month)
            )
            """
        do {
            let saved = await bookmarkStore.allBookmarkedItemIDsAsync()
            let interest = try await sourceInterest()
            let leaving = try await db.write { db in
                try db.execute(sql: "DELETE FROM smart_feed_item WHERE matched_at < ?", arguments: [smartFeedCutoff])
                try db.execute(sql: """
                    DROP TABLE IF EXISTS temp.saved_post;
                    DROP TABLE IF EXISTS temp.source_interest;
                    DROP TABLE IF EXISTS temp.leaving_post;
                    CREATE TEMP TABLE saved_post (id TEXT PRIMARY KEY);
                    CREATE TEMP TABLE source_interest (source_url TEXT PRIMARY KEY, weight REAL NOT NULL);
                    CREATE TEMP TABLE leaving_post (place INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL);
                    """)
                for id in saved { try db.execute(sql: "INSERT INTO saved_post VALUES (?)", arguments: [id]) }
                for (url, weight) in interest {
                    try db.execute(sql: "INSERT INTO source_interest VALUES (?, ?)", arguments: [url, weight])
                }
                try db.execute(sql: """
                    INSERT INTO leaving_post (id)
                    SELECT fi.id FROM feed_item fi LEFT JOIN source_interest si ON si.source_url = fi.source_url
                    WHERE fi.fetched_at < CASE WHEN si.weight IS NULL THEN \(month) ELSE \(season) END AND \(canLeave)
                    """)
                func count(_ table: String) throws -> Int {
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
                }
                let excess = try count("feed_item") - count("leaving_post") - limit
                if excess > 0 {
                    try db.execute(sql: """
                        INSERT INTO leaving_post (id)
                        SELECT fi.id FROM feed_item fi LEFT JOIN source_interest si ON si.source_url = fi.source_url
                        WHERE fi.id NOT IN (SELECT id FROM leaving_post) AND \(canLeave)
                        ORDER BY COALESCE(si.weight, 0), fi.published_at LIMIT \(excess)
                        """)
                }
                return try count("leaving_post")
            }
            // A few at a time: whoever is reading waits for each of these, and not for all of them.
            for start in stride(from: 0, to: leaving, by: 500) where !Task.isCancelled {
                try await db.write { db in
                    try db.execute(sql: """
                        DELETE FROM feed_item AS fi WHERE \(canLeave) AND fi.id IN (
                            SELECT id FROM leaving_post WHERE place > \(start) AND place <= \(start + 500)
                        )
                        """)
                }
            }
            try await db.write { db in
                try db.execute(sql: "DROP TABLE saved_post; DROP TABLE source_interest; DROP TABLE leaving_post")
            }
        } catch {
            Log.db.warning("Expurgo error: \(error.localizedDescription)")
        }
        // Expurgo removes rows, so the podcast counters (a table scan) are stale after it runs.
        refreshPodcastCounts()
    }

    /// How much the reader cares for each source with stored posts: the filters they use and it answers to, their
    /// collections, and the sources whose posts they opened. The ones nothing speaks for are not here.
    private func sourceInterest() async throws -> [String: Double] {
        let now = Date()
        let filters = Settings.usedFilters.map { filter in
            (filter, filter.weight(at: now),
             filter.nodeIDs.isEmpty ? nil : TaxonomyStore.shared.feedURLs(inSubtreesOf: filter.nodeIDs))
        }
        var interest: [String: Double] = [:]
        for collection in try await sourceCollectionStore.allCollections() {
            for member in try await sourceCollectionStore.members(collectionID: collection.id) {
                interest[OPMLParser.normalizeURL(member.sourceURL)] = 30
            }
        }
        let (stored, opened) = try await db.read { db in
            (try Set(String.fetchAll(db, sql: "SELECT DISTINCT source_url FROM feed_item")),
             try String.fetchAll(db, sql: "SELECT DISTINCT source_url FROM feed_item WHERE clicked_at IS NOT NULL"))
        }
        for url in opened { interest[url, default: 0] += 5 }
        return await Self.addingFilterUse(
            filters, to: interest, stored: stored, catalogue: registry.lookupSnapshot().sourcesByNormalizedURL
        )
    }

    /// Away from the main actor: it can be every source of the catalogue against twenty filters.
    @concurrent
    private nonisolated static func addingFilterUse(
        _ filters: [(filter: UsedFilter, weight: Double, topicURLs: Set<String>?)],
        to interest: [String: Double],
        stored: Set<String>,
        catalogue: [String: FeedSource]
    ) async -> [String: Double] {
        var interest = interest
        for url in stored {
            guard let source = catalogue[OPMLParser.normalizeURL(url)] else { continue }
            let language = normalizedLanguageCode(source.language)
            for (filter, weight, topicURLs) in filters {
                if let region = filter.region, source.region != region, !source.region.hasPrefix(region + "/") { continue }
                if !filter.languages.isEmpty, language.map(filter.languages.contains) != true { continue }
                if topicURLs?.contains(url) == false { continue }
                switch FeedLoader.ContentType(rawValue: filter.contentType) ?? .all {
                case .all: break
                case .text: guard source.mediaKind == .text, !source.isYouTube else { continue }
                case .video: guard source.mediaKind == .video || source.isYouTube else { continue }
                case .audio: guard source.mediaKind == .audio else { continue }
                case .forum: guard source.mediaKind == .forum else { continue }
                }
                interest[url, default: 0] += weight
            }
        }
        return interest
    }

    /// Batch cap: enforce 50-item-per-source limit for multiple sources in a
    /// single transaction. Replaces the previous 3×N round-trip approach with
    /// one read + one write, dramatically reducing SQLite churn on startup.
    func capSourceItemsBatch(_ sourceURLs: [String]) async {
        let normalizedURLs = Array(Set(sourceURLs.map(OPMLParser.normalizeURL)))
        guard !normalizedURLs.isEmpty else { return }
        do {
            let removedIDs: [String] = try await db.write { db in
                // Find all sources that exceed the cap and collect IDs to delete
                let placeholders = normalizedURLs.map { _ in "?" }.joined(separator: ",")
                let retentionCutoff = Int(Date().addingTimeInterval(-2_592_000).timeIntervalSince1970)
                let smartFeedCutoff = Int(
                    Date().addingTimeInterval(-SmartFeedStore.retentionInterval)
                        .timeIntervalSince1970
                )
                let args = StatementArguments(normalizedURLs)

                // Identify items to delete: for each overflowing source, keep
                // the 50 newest by published_at, delete the rest (excluding
                // bookmarks). Consumed/clicked rows remain eligible for normal
                // retention, which is why Last clicked promises items that are
                // still present in the database rather than an unbounded archive.
                let idsToDelete = try String.fetchAll(db, sql: """
                    DELETE FROM feed_item WHERE id IN (
                        SELECT fi.id FROM feed_item fi
                        LEFT JOIN bookmark_item bi ON bi.item_id = fi.id
                        WHERE fi.source_url IN (\(placeholders))
                          AND bi.item_id IS NULL
                          AND NOT EXISTS (
                              SELECT 1 FROM smart_feed_item sfi
                              WHERE sfi.item_id = fi.id
                                AND sfi.matched_at >= \(smartFeedCutoff)
                          )
                          AND NOT EXISTS (
                              SELECT 1 FROM source_history_access sha
                              WHERE sha.source_url = fi.source_url
                                AND sha.last_accessed_at >= \(retentionCutoff)
                          )
                          AND fi.id NOT IN (
                              SELECT id FROM feed_item fi2
                              WHERE fi2.source_url = fi.source_url
                              ORDER BY fi2.published_at DESC
                              LIMIT 50
                          )
                    ) RETURNING id
                """, arguments: args)
                return idsToDelete
            }
            // Sync loadedIDs
            if !removedIDs.isEmpty {
                for id in removedIDs { loadedIDs.remove(id) }
                loadedIDsCount = loadedIDs.count
            }
        } catch {
            Log.db.error("capSourceItemsBatch error: \(error.localizedDescription)")
        }
    }

    /// Heavy maintenance — VACUUM + REINDEX. Run once per week in background.
    func performHeavyMaintenance() async {
        let lastKey = "lastHeavyMaintenance"
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: lastKey)
        guard now - last > 604800 else { return } // 7 days

        do {
            await performLightExpurgo()
            try await db.write { db in
                try db.execute(sql: "DELETE FROM source_history_access WHERE last_accessed_at < ?",
                               arguments: [Int(Date().addingTimeInterval(-2592000).timeIntervalSince1970)])
            }
            // It rewrites the whole file, and only gives something back when much of it is empty.
            let emptyShare = try await db.read { db in
                Double(try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0)
                    / Double(max(1, try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 1))
            }
            if emptyShare > 0.25 { try await db.vacuum() }
            UserDefaults.standard.set(now, forKey: lastKey)
            Log.db.info("Heavy maintenance complete")
        } catch {
            Log.db.error("Maintenance error: \(error.localizedDescription)")
        }
    }

    // MARK: - Bookmark CRUD

    func allBookmarkLists() async throws -> [BookmarkList] {
        try await bookmarkStore.allBookmarkLists()
    }

    func createBookmarkList(name: String, searchQuery: String? = nil,
                            region: String? = nil, category: String? = nil) async throws -> Int64 {
        try await bookmarkStore.createBookmarkList(name: name, searchQuery: searchQuery, region: region, category: category)
    }

    func toggleBookmark(itemID: String, listID: Int64? = nil) async throws {
        try await bookmarkStore.toggleBookmark(itemID: itemID, in: listID, savingTo: preferredBookmarkListID)
        await reloadBookmarks()
    }

    func reloadBookmarks() async {
        // The projection is "saved in *any* list" and the toggle touched one: another list can still hold the
        // item, and inverting the verdict of the single list that was toggled cleared the indicator while the
        // storage still had the bookmark (the next reload then restored it). Re-read the aggregate instead.
        bookmarkedItemIDs = await bookmarkStore.allBookmarkedItemIDsAsync()
        restampBookmarkProjection()
    }

    /// Re-stamps `isBookmarked` on the visible page from the aggregate set. Both the item's flag and the card
    /// indicator read this projection, so an operation on the store (a toggle in one list, a list delete, a
    /// clear-all) has to update the page and not only the set.
    private func restampBookmarkProjection() {
        for idx in visibleItems.indices {
            let wanted = bookmarkedItemIDs.contains(visibleItems[idx].id)
            guard visibleItems[idx].isBookmarked != wanted else { continue }
            display.mutateVisibleItem(at: idx) { $0.isBookmarked = wanted }
        }
    }

    func isBookmarked(itemID: String, listID: Int64? = nil) async throws -> Bool {
        try await bookmarkStore.isBookmarked(itemID: itemID, listID: listID)
    }

    func bookmarkedItems(listID: Int64? = nil) async throws -> [FeedItem] {
        try await bookmarkStore.bookmarkedItems(listID: listID)
    }

    func renameBookmarkList(_ id: Int64, name: String) async throws {
        try await bookmarkStore.renameBookmarkList(id, name: name)
    }

    func reorderBookmarkList(_ id: Int64, sortOrder: Int) async throws {
        try await bookmarkStore.reorderBookmarkList(id, sortOrder: sortOrder)
    }

    func deleteBookmarkList(_ id: Int64) async throws {
        try await bookmarkStore.deleteBookmarkList(id)
        // Deleting a list removes every membership it held: the aggregate and the visible page have to follow
        // the store instead of keeping items that are no longer saved anywhere showing as saved.
        bookmarkedItemIDs = await bookmarkStore.allBookmarkedItemIDsAsync()
        restampBookmarkProjection()
    }

    /// Toggle search_active on a persistent search bookmark list.
    /// When activated, retroactively adds matching existing items to the list.
    func toggleSearchActive(listID: Int64) async throws {
        try await bookmarkStore.toggleSearchActive(listID: listID)
    }

    // MARK: - Persistent Search (Active)

    func activeSearches() async throws -> [ActiveSearch] {
        try await bookmarkStore.activeSearches()
    }

    /// Build composite feed from multiple active searches with tiered scoring.
    func compositeSearchFeed() async throws -> [FeedItem] {
        try await bookmarkStore.compositeSearchFeed(regionResolver: { [self] in registry.regionFor(sourceURL: $0) })
    }

    // MARK: - Private helpers

    private func defaultListID() -> Int64 {
        bookmarkStore.defaultListID()
    }

    // MARK: - Emergency

    func emergencyTrim() {
        guard !activePreset.isSmartFeed else { return }
        reservoir.emergencyTrim()
        setVisibleItems(applyFilters(reservoir.visibleItems))
        reservoirCount = reservoir.reservoirCount
    }

    /// User refresh: persist threshold-visible cards, then reload/fetch a page
    /// that excludes every durably consumed item.
    func shakeToRefresh() {
        // A box is a fixed list, with nothing to ask for.
        guard !isBookmarkFeed else { return }
        if let smartFeedID = activePreset.smartFeedID {
            Task { await refreshSmartFeed(id: smartFeedID) }
            return
        }
        if activePreset.isLastClicked {
            Task { await loadLastClickedFeed() }
            return
        }
        // Re-persist only cards that actually crossed the visibility threshold.
        // Prefetched cards below the fold have not been seen and remain eligible.
        let ids = reservoir.visibleItems
            .map(\.id)
            .filter { consumedItemIDs.contains($0) }
        reservoir.readItemIDs = consumedItemIDs
        Task {
            if !ids.isEmpty {
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                try await db.write { db in
                    try db.execute(sql: """
                        UPDATE feed_item
                        SET consumed_at = COALESCE(consumed_at, ?)
                        WHERE id IN (\(placeholders))
                    """, arguments: StatementArguments([Int(Date().timeIntervalSince1970)] + ids))
                }
            }
            // Clear everything, then force-fetch NEW content. The SQLite reload
            // skips consumed items so only unseen content appears.
            // Mark preparing state BEFORE flushing so the UI shows loading,
            // not "No articles found" during the brief window before
            // the pipeline publishes its first results.
            display.setLoadingState(.refreshing)
            _ = display.advanceEpoch(
                mode: currentMode,
                filterGeneration: filterGeneration,
                presetGeneration: presetGeneration
            )
            display.setFeedDisplayPhase(.preparing(contextID: presentationEpoch, reason: .manualRefresh))

            lastRefreshDate = nil
            applyUpdate(.flush(forceFetch: true, skipRead: true))
        }
    }

    // MARK: - Migration

    static func migrate(_ db: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "feed_item") { t in
                t.primaryKey("id", .text)
                t.column("source_url", .text).notNull()
                t.column("source_title", .text).notNull()
                t.column("region", .text).notNull()
                t.column("category", .text).notNull()
                t.column("title", .text).notNull()
                t.column("excerpt", .text).notNull()
                t.column("url", .text).notNull()
                t.column("image_url", .text)
                t.column("audio_url", .text)
                t.column("duration", .double)
                t.column("published_at", .integer).notNull()
                t.column("fetched_at", .integer).notNull()
                t.column("is_read", .integer).notNull().defaults(to: 0)
                t.column("opened_at", .integer)
            }
            try db.create(index: "idx_item_region_date",
                          on: "feed_item", columns: ["region", "published_at"])
            try db.create(index: "idx_item_fetched",
                          on: "feed_item", columns: ["fetched_at"])
            try db.create(index: "idx_item_read",
                          on: "feed_item", columns: ["is_read"],
                          condition: "is_read = 1")

            try db.create(table: "bookmark_list") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("sort_order", .integer).notNull().defaults(to: 0)
                t.column("created_at", .integer).notNull()
                t.column("is_default", .integer).notNull().defaults(to: 0)
                t.column("search_query", .text)
                t.column("search_region", .text)
                t.column("search_category", .text)
                t.column("search_active", .integer).notNull().defaults(to: 0)
            }

            try db.create(table: "bookmark_item") { t in
                t.column("list_id", .integer).notNull()
                    .references("bookmark_list", onDelete: .cascade)
                t.column("item_id", .text).notNull()
                    .references("feed_item", onDelete: .cascade)
                t.column("added_at", .integer).notNull()
                t.column("sort_order", .integer).notNull().defaults(to: 0)
                t.primaryKey(["list_id", "item_id"])
            }
            try db.create(index: "idx_bookmark_item_list",
                          on: "bookmark_item", columns: ["list_id", "sort_order"])
            try db.create(index: "idx_bookmark_item_item",
                          on: "bookmark_item", columns: ["item_id"])

            try db.create(virtualTable: "feed_item_fts", using: FTS5()) { t in
                t.synchronize(withTable: "feed_item")
                t.column("title")
                t.column("excerpt")
                t.column("source_title")
                t.column("category")
            }

            // Default "Favorites" list
            try db.execute(sql: """
                INSERT INTO bookmark_list (name, sort_order, created_at, is_default)
                VALUES ('Favorites', 0, \(Int(Date().timeIntervalSince1970)), 1)
            """)
        }
        // v2: earlier builds stored feed_item dates using GRDB's default TEXT
        // encoding ("yyyy-MM-dd HH:mm:ss.SSS") even though the columns are
        // INTEGER. That made integer-epoch comparisons (expurgo)
        // always-true/always-false. Convert any lingering TEXT timestamps to
        // epoch seconds in place — we can't drop the cache because bookmark_item
        // cascades from feed_item and dropping rows would delete users' saves.
        migrator.registerMigration("v2_epoch_dates") { db in
            for col in ["published_at", "fetched_at", "opened_at"] {
                try db.execute(sql: """
                    UPDATE feed_item
                    SET \(col) = CAST(strftime('%s', \(col)) AS INTEGER)
                    WHERE typeof(\(col)) = 'text'
                """)
            }
        }
        migrator.registerMigration("v3_source_health") { db in
            try db.create(table: "source_health") { t in
                t.column("url", .text).primaryKey()
                t.column("last_fetch_at", .integer).notNull()
                t.column("consecutive_failures", .integer).notNull().defaults(to: 0)
                t.column("last_status", .text)
                t.column("last_item_count", .integer)
            }
        }
        migrator.registerMigration("v4_indexes") { db in
            try db.create(index: "idx_item_source_pub",
                          on: "feed_item", columns: ["source_url", "published_at"])
            try db.create(index: "idx_item_category_fetched",
                          on: "feed_item", columns: ["category", "fetched_at"])
        }
        migrator.registerMigration("v5_source_toggle") { db in
            try db.create(table: "source_toggle") { t in
                t.column("key", .text).primaryKey()
                t.column("state", .integer).notNull()  // 0=disabled, 1=enabled_override
            }
            // Migrate existing UserDefaults data
            if let disabled = UserDefaults.standard.array(forKey: "toggleDisabled") as? [String] {
                for key in disabled {
                    try db.execute(sql: "INSERT OR IGNORE INTO source_toggle (key, state) VALUES (?, 0)", arguments: [key])
                }
            }
            if let overrides = UserDefaults.standard.array(forKey: "toggleEnabledOverrides") as? [String] {
                for key in overrides {
                    try db.execute(sql: "INSERT OR REPLACE INTO source_toggle (key, state) VALUES (?, 1)", arguments: [key])
                }
            }
        }
        // v6: Convert any TEXT dates in bookmark columns to INTEGER epoch seconds,
        // matching the v2 migration for feed_item columns. Older builds (commit
        // 8cc2551 era) could write TEXT values via GRDB's default Date encoding.
        migrator.registerMigration("v6_bookmark_epoch_dates") { db in
            try db.execute(sql: """
                UPDATE bookmark_list
                SET created_at = CAST(strftime('%s', created_at) AS INTEGER)
                WHERE typeof(created_at) = 'text'
            """)
            try db.execute(sql: """
                UPDATE bookmark_item
                SET added_at = CAST(strftime('%s', added_at) AS INTEGER)
                WHERE typeof(added_at) = 'text'
            """)
        }
        migrator.registerMigration("v7_language") { db in
            try db.alter(table: "feed_item") { t in
                t.add(column: "language", .text)
            }
            try db.create(index: "idx_item_language", on: "feed_item", columns: ["language"])
        }
        // Older RSSFetcher builds copied the OPML source language into every
        // item. That made FeedStore treat inherited metadata as authoritative,
        // so clearly non-English content could remain tagged "en". Clear the
        // obvious script mismatches; nil languages are excluded by an active
        // language filter and will be detected correctly when fetched again.
        migrator.registerMigration("v8_clear_mislabeled_english_items") { db in
            let scriptRanges = [
                "А-Яа-яЁёІіЇїЄєҐґ", // Cyrillic
                "؀-ۿ",             // Arabic
                "֐-׿",             // Hebrew
                "Ͱ-Ͽ",             // Greek
                "一-龿",            // Han
                "ぁ-ゟ",             // Hiragana
                "゠-ヿ",             // Katakana
                "가-힣",            // Hangul
                "ऀ-ॿ",             // Devanagari
                "ก-๿",             // Thai
                "က-႟",             // Myanmar
                "԰-֏",             // Armenian
                "ሀ-፼",             // Ethiopic
            ]
            let scriptClauses = scriptRanges.map { range in
                "(title || ' ' || excerpt) GLOB '*[\(range)]*[\(range)]*'"
            }.joined(separator: " OR ")
            try db.execute(sql: """
                UPDATE feed_item
                SET language = NULL
                WHERE language = 'en'
                  AND (\(scriptClauses))
            """)
        }
        // Remove values that older media extraction treated as images even
        // though ImageIO cannot render them. A later fetch can repair these
        // rows through persistFetchedItems without disturbing user state.
        migrator.registerMigration("v9_clear_invalid_image_urls") { db in
            try db.execute(sql: """
                UPDATE feed_item
                SET image_url = NULL
                WHERE image_url IS NOT NULL
                  AND (
                    lower(image_url) LIKE 'data:image/svg%'
                    OR lower(image_url) LIKE '%.svg%'
                    OR lower(image_url) LIKE '%.mp3%'
                    OR lower(image_url) LIKE '%.m4a%'
                    OR lower(image_url) LIKE '%youtube.com/embed/%'
                    OR lower(image_url) LIKE '%/tracker/%'
                    OR lower(image_url) LIKE '%count.gif%'
                    OR lower(image_url) LIKE '%track-rss-story%'
                  )
            """)
        }
        migrator.registerMigration("v10_fix_azerbaijani_language") { db in
            try db.execute(sql: """
                UPDATE feed_item
                SET language = 'az'
                WHERE language = 'en'
                  AND (title || ' ' || excerpt) GLOB '*[Əə]*'
            """)
        }
        migrator.registerMigration("v11_fix_distinctive_script_languages") { db in
            let scripts: [(language: String, ranges: [String])] = [
                ("bn", ["ঀ-৿"]),
                ("hy", ["԰-֏"]),
                ("ka", ["Ⴀ-ჿ"]),
                ("th", ["ก-๿"]),
                ("ko", ["가-힣"]),
                ("he", ["֐-׿"]),
                ("el", ["Ͱ-Ͽ"]),
                ("ja", ["ぁ-ゟ", "゠-ヿ"]),
                ("zh", ["㐀-䶿", "一-鿿"]),
            ]
            for script in scripts {
                let clauses = script.ranges.map { range in
                    "(title || ' ' || excerpt) GLOB '*[\(range)]*[\(range)]*'"
                }.joined(separator: " OR ")
                try db.execute(sql: """
                    UPDATE feed_item
                    SET language = ?
                    WHERE (language IS NULL OR language = 'en')
                      AND (\(clauses))
                """, arguments: [script.language])
            }
        }
        // v11 treated any two Han characters as Chinese. Re-evaluate those
        // rows from the full title and excerpt so English text quoting a name
        // such as "金萱", and Japanese text using kanji, leave the ZH feed.
        migrator.registerMigration("v12_reclassify_han_language") { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, title, excerpt FROM feed_item WHERE language = 'zh'"
            )
            let inputs = rows.map { row in
                LanguageDetectionInput(
                    title: row["title"],
                    excerpt: row["excerpt"],
                    explicitLanguage: nil
                )
            }
            let resolved = Self.detectLanguages(inputs)
            for (row, language) in zip(rows, resolved) {
                guard let language, language != "zh" else { continue }
                let id: String = row["id"]
                try db.execute(
                    sql: "UPDATE feed_item SET language = ? WHERE id = ?",
                    arguments: [language, id]
                )
            }
        }
        // Google News search feeds are collection endpoints, not publishers.
        // Older rows discarded the item-level <source>, but Google also appends
        // the publisher to article titles, so recover it for display/fairness.
        migrator.registerMigration("v13_recover_google_news_publishers") { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, title
                    FROM feed_item
                    WHERE source_url LIKE '%news.google.com%'
                      AND source_title LIKE 'Candidate:%'
                """
            )
            for row in rows {
                let title: String = row["title"]
                guard let publisher = Self.googleNewsPublisher(fromArticleTitle: title) else { continue }
                let id: String = row["id"]
                try db.execute(
                    sql: "UPDATE feed_item SET source_title = ? WHERE id = ?",
                    arguments: [publisher, id]
                )
            }
        }
        migrator.registerMigration("v14_clear_google_news_channel_artwork") { db in
            try db.execute(sql: """
                UPDATE feed_item
                SET image_url = NULL
                WHERE source_url LIKE '%news.google.com%'
                  AND image_url = 'https://lh3.googleusercontent.com/-DR60l-K8vnyi99NZovm9HlXyZwQ85GMDxiwJWzoasZYCUrPuUM_P_4Rb7ei03j-0nRs0c4F=w256'
            """)
        }
        migrator.registerMigration("v15_remove_candidate_display_names") { db in
            try db.execute(sql: """
                UPDATE feed_item
                SET source_title = 'Google News'
                WHERE source_url LIKE '%news.google.com%'
                  AND source_title LIKE 'Candidate:%'
            """)
        }
        // Earlier builds turned escaped CDATA titles into the literal
        // placeholder "Untitled". Remove only unsaved cache rows; bookmarks
        // remain intact and the corrected parser will refill fresh cards.
        migrator.registerMigration("v16_remove_unsaved_placeholder_titles") { db in
            try db.execute(sql: """
                DELETE FROM feed_item
                WHERE lower(trim(title)) = 'untitled'
                  AND id NOT IN (SELECT item_id FROM bookmark_item)
            """)
        }
        // YouTube channel metadata can claim English even when the item title
        // is clearly Khmer. Reclassify cached rows so an English-only filter
        // cannot surface them before the channel is fetched again.
        migrator.registerMigration("v17_fix_khmer_language") { db in
            try db.execute(sql: """
                UPDATE feed_item
                SET language = 'km'
                WHERE language = 'en'
                  AND (title || ' ' || excerpt) GLOB '*[ក-៙]*[ក-៙]*'
            """)
        }
        migrator.registerMigration("v18_source_history_access") { db in
            try db.create(table: "source_history_access") { t in
                t.primaryKey("source_url", .text)
                t.column("last_accessed_at", .integer).notNull()
            }
            try db.create(index: "idx_source_history_access_date",
                          on: "source_history_access", columns: ["last_accessed_at"])
        }
        migrator.registerMigration("v19_clicked_history") { db in
            try db.alter(table: "feed_item") { table in
                table.add(column: "clicked_at", .integer)
                table.add(column: "consumed_at", .integer)
            }
            // Every row previously marked read had already been consumed under
            // the old model. Preserve that invariant while starting the new,
            // precise click history empty.
            try db.execute(sql: """
                UPDATE feed_item
                SET consumed_at = COALESCE(opened_at, fetched_at)
                WHERE is_read = 1
                """)
            try db.create(
                index: "idx_feed_item_clicked_at",
                on: "feed_item",
                columns: ["clicked_at"],
                condition: "clicked_at IS NOT NULL"
            )
            try db.create(
                index: "idx_feed_item_consumed_at",
                on: "feed_item",
                columns: ["consumed_at"],
                condition: "consumed_at IS NOT NULL"
            )
        }
        migrator.registerMigration("v20_smart_feed_cache") { db in
            try db.create(table: "smart_feed_item") { t in
                t.column("smart_feed_id", .integer).notNull()
                t.column("item_id", .text).notNull()
                    .references("feed_item", onDelete: .cascade)
                t.column("matched_at", .integer).notNull()
                t.primaryKey(["smart_feed_id", "item_id"])
            }
            try db.create(
                index: "idx_smart_feed_item_feed_date",
                on: "smart_feed_item",
                columns: ["smart_feed_id", "matched_at"]
            )
            try db.create(
                index: "idx_smart_feed_item_item",
                on: "smart_feed_item",
                columns: ["item_id"]
            )
        }
        migrator.registerMigration("v21_smart_feed_source_affinity") { db in
            try db.create(table: "smart_feed_source") { t in
                t.column("smart_feed_id", .integer).notNull()
                t.column("source_url", .text).notNull()
                t.column("hit_count", .integer).notNull().defaults(to: 0)
                t.column("last_matched_at", .integer).notNull()
                t.primaryKey(["smart_feed_id", "source_url"])
            }
            try db.create(
                index: "idx_smart_feed_source_priority",
                on: "smart_feed_source",
                columns: ["smart_feed_id", "hit_count", "last_matched_at"]
            )
        }
        // v22: Add HTTP validator columns to source_health for adaptive scheduling
        migrator.registerMigration("v22_source_health_v2") { db in
            let columns: [(String, String)] = [
                ("etag", "TEXT"),
                ("last_modified", "TEXT"),
                ("cache_control_max_age", "REAL"),
                ("cache_control_no_cache", "INTEGER DEFAULT 0"),
                ("cache_control_no_store", "INTEGER DEFAULT 0"),
                ("cache_control_must_revalidate", "INTEGER DEFAULT 0"),
                ("expires", "INTEGER"),
                ("canonical_url", "TEXT"),
                ("last_outcome", "TEXT"),
                ("retry_after", "INTEGER"),
                ("ttl", "INTEGER"),
                ("skip_hours", "TEXT"),
                ("skip_days", "TEXT"),
                ("capabilities", "TEXT"),
                ("last_build_date", "INTEGER"),
                ("publication_interval", "REAL DEFAULT 3600"),
                ("publication_interval_confidence", "REAL DEFAULT 0.0"),
            ]
            for (name, type) in columns {
                try db.execute(sql: "ALTER TABLE source_health ADD COLUMN \(name) \(type)")
            }
        }
        // v23: Add metadata columns to feed_item and rebuild FTS index
        migrator.registerMigration("v23_feed_item_metadata") { db in
            let columns: [(String, String)] = [
                ("updated_at", "INTEGER"),
                ("authors", "TEXT"),
                ("item_categories", "TEXT"),
                ("rights", "TEXT"),
                ("attribution_title", "TEXT"),
                ("attribution_url", "TEXT"),
                ("attribution_feed_url", "TEXT"),
                ("enclosures", "TEXT"),
                ("language_from_feed", "TEXT"),
                ("alternate_links", "TEXT"),
            ]
            for (name, type) in columns {
                try db.execute(sql: "ALTER TABLE feed_item ADD COLUMN \(name) \(type)")
            }

            // Rebuild FTS index to include new searchable columns
            try db.execute(sql: "DROP TABLE IF EXISTS feed_item_fts")
            try db.execute(sql: """
                CREATE VIRTUAL TABLE feed_item_fts USING fts5(
                    title, excerpt, source_title, category,
                    authors, item_categories, rights,
                    content='feed_item', content_rowid='rowid'
                )
            """)
            // Backfill existing rows. An external-content FTS5 table starts
            // empty — the CREATE does not index pre-existing data. Without
            // this INSERT, all items inserted before v23 are permanently
            // missing from search results and smart-feed matching.
            try db.execute(sql: """
                INSERT INTO feed_item_fts(rowid, title, excerpt, source_title, category,
                    authors, item_categories, rights)
                SELECT rowid, title, excerpt, source_title, category,
                    authors, item_categories, rights
                FROM feed_item
            """)
        }

        // v24: Image resolution retry queue.
        // Separates retry state from feed_item so the queue can be queried
        // efficiently (indexed scan) and cleaned up via CASCADE on item expiry.
        migrator.registerMigration("v24_image_retry_queue") { db in
            try db.create(table: "image_retry_queue") { t in
                t.column("item_id", .text).notNull()
                    .primaryKey()
                    .references("feed_item", onDelete: .cascade)
                t.column("state", .text).notNull().defaults(to: "pending")
                t.column("retry_count", .integer).notNull().defaults(to: 0)
                t.column("next_retry_at", .integer)       // epoch seconds
                t.column("last_error", .text)
                t.column("created_at", .integer).notNull()
                t.column("updated_at", .integer).notNull()
            }
            try db.create(
                index: "idx_image_retry_state_next",
                on: "image_retry_queue",
                columns: ["state", "next_retry_at"]
            )
        }

        migrator.registerMigration("v25_image_resolution") { db in
            try db.create(table: "image_resolution") { t in
                t.column("item_id", .text)
                    .primaryKey()
                    .references("feed_item", column: "id", onDelete: .cascade)
                t.column("candidate_fingerprint", .text).notNull()
                t.column("state", .text).notNull().defaults(to: "unknown")
                t.column("cache_key", .text)
                t.column("resolved_url", .text)
                t.column("pixel_width", .integer)
                t.column("pixel_height", .integer)
                t.column("byte_count", .integer)
                t.column("attempt_count", .integer).notNull().defaults(to: 0)
                t.column("last_attempt_at", .integer)
                t.column("next_retry_at", .integer)
                t.column("failure_class", .text)
                t.column("failure_code", .integer)
                t.column("updated_at", .integer).notNull()
            }
            try db.create(
                index: "image_resolution_state_retry",
                on: "image_resolution",
                columns: ["state", "next_retry_at"]
            )
            // Clean up legacy empty-string image_url sentinels.
            // An empty string was written as a permanent "no image" marker,
            // but it could also represent a transient failure. Reset to NULL
            // so the new resolution pipeline can re-evaluate.
            try db.execute(sql: """
                UPDATE feed_item SET image_url = NULL WHERE image_url = ''
                """)
        }

        try migrator.migrate(db)
    }
}

struct SourceContentResult: Equatable, Sendable {
    let items: [FeedItem]
    let fetchStatus: FeedFetchStatus
    let fetchedItemCount: Int
}

struct SourceCollectionContentResult: Equatable, Sendable {
    let items: [FeedItem]
    let sourceCount: Int
    let failedSourceCount: Int
    let emptySourceCount: Int
}

// MARK: - Source Health Record

struct SourceHealthRecord: Codable, PersistableRecord, FetchableRecord {
    var url: String
    var lastFetchAt: Int
    var consecutiveFailures: Int
    var lastStatus: String?
    var lastItemCount: Int?
    var etag: String?
    var lastModified: String?
    var cacheControlMaxAge: Double?
    var cacheControlNoCache: Bool
    var cacheControlNoStore: Bool
    var cacheControlMustRevalidate: Bool
    var expires: Int?
    var canonicalURL: String?
    var lastOutcome: String?
    var retryAfter: Int?
    var ttl: Int?
    var skipHours: String?
    var skipDays: String?
    var capabilities: String?
    var lastBuildDate: Int?
    var publicationInterval: Double?
    var publicationIntervalConfidence: Double?

    enum CodingKeys: String, CodingKey {
        case url
        case lastFetchAt = "last_fetch_at"
        case consecutiveFailures = "consecutive_failures"
        case lastStatus = "last_status"
        case lastItemCount = "last_item_count"
        case etag
        case lastModified = "last_modified"
        case cacheControlMaxAge = "cache_control_max_age"
        case cacheControlNoCache = "cache_control_no_cache"
        case cacheControlNoStore = "cache_control_no_store"
        case cacheControlMustRevalidate = "cache_control_must_revalidate"
        case expires
        case canonicalURL = "canonical_url"
        case lastOutcome = "last_outcome"
        case retryAfter = "retry_after"
        case ttl
        case skipHours = "skip_hours"
        case skipDays = "skip_days"
        case capabilities
        case lastBuildDate = "last_build_date"
        case publicationInterval = "publication_interval"
        case publicationIntervalConfidence = "publication_interval_confidence"
    }

    static let databaseTableName = "source_health"

    static func loadAll(_ db: Database) throws -> [SourceHealthRecord] {
        try fetchAll(db)
    }
}

// MARK: - FeedItem GRDB Record

/// Thin persistence record — maps FeedItem to SQLite columns.
/// Separate from FeedItem to avoid polluting the domain model with GRDB details.
struct FeedItemRecord: Codable, PersistableRecord, FetchableRecord {
    var id: String
    var sourceURL: String
    var sourceTitle: String
    var region: String
    var category: String
    var title: String
    var excerpt: String
    var url: String
    var imageURL: String?
    var audioURL: String?
    var duration: TimeInterval?
    var publishedAt: Int   // epoch seconds
    var fetchedAt: Int     // epoch seconds
    var isRead: Bool
    var openedAt: Int?     // epoch seconds
    var clickedAt: Int?    // epoch seconds; actual content tap only
    var consumedAt: Int?   // epoch seconds; at least 50% visible or explicitly read
    var language: String?
    var updatedAt: Int?    // epoch seconds
    var authors: String?          // JSON array of FeedItemAuthor
    var itemCategories: String?   // JSON array of FeedItemCategory
    var rights: String?
    var attributionTitle: String?
    var attributionURL: String?
    var attributionFeedURL: String?
    var enclosures: String?       // JSON array of FeedEnclosure
    var languageFromFeed: String?
    var alternateLinks: String?   // JSON array of FeedAlternateLink

    static var databaseTableName: String { "feed_item" }

    // GRDB Associations

    enum CodingKeys: String, CodingKey {
        case id
        case sourceURL = "source_url"
        case sourceTitle = "source_title"
        case region
        case category
        case title
        case excerpt
        case url
        case imageURL = "image_url"
        case audioURL = "audio_url"
        case duration
        case publishedAt = "published_at"
        case fetchedAt = "fetched_at"
        case isRead = "is_read"
        case openedAt = "opened_at"
        case clickedAt = "clicked_at"
        case consumedAt = "consumed_at"
        case language
        case updatedAt = "updated_at"
        case authors
        case itemCategories = "item_categories"
        case rights
        case attributionTitle = "attribution_title"
        case attributionURL = "attribution_url"
        case attributionFeedURL = "attribution_feed_url"
        case enclosures
        case languageFromFeed = "language_from_feed"
        case alternateLinks = "alternate_links"
    }

    /// Column by column: the generic decoder took most of the time of every list read.
    init(row: Row) {
        id = row["id"]
        sourceURL = row["source_url"]
        sourceTitle = row["source_title"]
        region = row["region"]
        category = row["category"]
        title = row["title"]
        excerpt = row["excerpt"]
        url = row["url"]
        imageURL = row["image_url"]
        audioURL = row["audio_url"]
        duration = row["duration"]
        publishedAt = row["published_at"]
        fetchedAt = row["fetched_at"]
        isRead = row["is_read"]
        openedAt = row["opened_at"]
        clickedAt = row["clicked_at"]
        consumedAt = row["consumed_at"]
        language = row["language"]
        updatedAt = row["updated_at"]
        authors = row["authors"]
        itemCategories = row["item_categories"]
        rights = row["rights"]
        attributionTitle = row["attribution_title"]
        attributionURL = row["attribution_url"]
        attributionFeedURL = row["attribution_feed_url"]
        enclosures = row["enclosures"]
        languageFromFeed = row["language_from_feed"]
        alternateLinks = row["alternate_links"]
    }

    init(from item: FeedItem, region: String, language: String? = nil) {
        self.id = item.id
        self.sourceURL = item.sourceURL
        self.sourceTitle = item.sourceTitle
        self.region = region
        self.category = item.category
        self.title = item.title
        self.excerpt = item.excerpt
        self.url = item.url
        // Preserve sentinel ("" = confirmed no image) while falling back to
        // YouTube thumbnail for items that genuinely have no image URL yet.
        self.imageURL = item.imageURL ?? item.bestImageURL
        self.audioURL = item.audioURL
        self.duration = item.duration
        self.publishedAt = Int(item.publishedAt.timeIntervalSince1970)
        self.fetchedAt = Int(Date().timeIntervalSince1970)
        self.isRead = false
        self.openedAt = nil
        self.clickedAt = nil
        self.consumedAt = nil
        self.language = language
        // New metadata fields
        self.updatedAt = item.updatedAt.map { Int($0.timeIntervalSince1970) }
        self.authors = item.authors.flatMap { try? FeedStore.encodeJSON($0) }
        self.itemCategories = item.itemCategories.flatMap { try? FeedStore.encodeJSON($0) }
        self.rights = item.rights
        self.attributionTitle = item.attribution?.title
        self.attributionURL = item.attribution?.url
        self.attributionFeedURL = item.attribution?.feedURL
        self.enclosures = item.enclosures.flatMap { try? FeedStore.encodeJSON($0) }
        self.languageFromFeed = item.languageFromFeed
        self.alternateLinks = item.alternateLinks.flatMap { try? FeedStore.encodeJSON($0) }
    }

    func toFeedItem() -> FeedItem {
        let cleanedSourceTitle = FeedTextSanitizer.sanitizedHTMLText(sourceTitle)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTitle = FeedTextSanitizer.sanitizedHTMLText(title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedExcerpt = FeedTextSanitizer.singleSpaced(FeedTextSanitizer.sanitizedHTMLText(excerpt))

        let parsedAttribution: FeedItemAttribution? = {
            if attributionTitle != nil || attributionURL != nil || attributionFeedURL != nil {
                return FeedItemAttribution(title: attributionTitle, url: attributionURL, feedURL: attributionFeedURL)
            }
            return nil
        }()

        return FeedItem(
            id: id,
            sourceTitle: cleanedSourceTitle.isEmpty ? sourceTitle : cleanedSourceTitle,
            sourceURL: sourceURL,
            category: category,
            title: cleanedTitle.isEmpty ? title : cleanedTitle,
            excerpt: cleanedExcerpt,
            url: url,
            imageURL: imageURL,
            publishedAt: Date(timeIntervalSince1970: TimeInterval(publishedAt)),
            audioURL: audioURL,
            duration: duration,
            region: region,
            language: language,
            updatedAt: updatedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            authors: authors.flatMap { try? FeedStore.decodeJSON($0) },
            itemCategories: itemCategories.flatMap { try? FeedStore.decodeJSON($0) },
            rights: rights,
            attribution: parsedAttribution,
            enclosures: enclosures.flatMap { try? FeedStore.decodeJSON($0) },
            languageFromFeed: languageFromFeed,
            alternateLinks: alternateLinks.flatMap { try? FeedStore.decodeJSON($0) }
        )
    }
}

// MARK: - Image Retry Queue Record

/// A row in the `image_retry_queue` table. Tracks retry state for items
/// whose image resolution failed during initial pipeline processing.
struct ImageRetryQueueRecord: Codable, PersistableRecord, FetchableRecord {
    /// Explicit, pelo mesmo motivo do `ImageResolutionRecord`: o default do GRDB
    /// seria `imageRetryQueueRecord`, não a tabela criada pela migração.
    static var databaseTableName: String { "image_retry_queue" }

    var itemID: String
    var state: String        // "pending" | "in_progress" | "failed"
    var retryCount: Int
    var nextRetryAt: Int?    // epoch seconds
    var lastError: String?
    var createdAt: Int
    var updatedAt: Int

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case state
        case retryCount = "retry_count"
        case nextRetryAt = "next_retry_at"
        case lastError = "last_error"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

// MARK: - Bookmark Models

struct BookmarkListRecord: Codable, FetchableRecord, PersistableRecord {
    var id: Int64?
    var name: String
    var sortOrder: Int
    var createdAt: Int  // epoch seconds (matches SQL storage)
    var isDefault: Bool
    var searchQuery: String?
    var searchRegion: String?
    var searchCategory: String?
    var searchActive: Bool

    static var databaseTableName: String { "bookmark_list" }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case sortOrder = "sort_order"
        case createdAt = "created_at"
        case isDefault = "is_default"
        case searchQuery = "search_query"
        case searchRegion = "search_region"
        case searchCategory = "search_category"
        case searchActive = "search_active"
    }
}

struct BookmarkItemRecord: Codable, FetchableRecord, PersistableRecord {
    var listId: Int64
    var itemId: String
    var addedAt: Int  // epoch seconds
    var sortOrder: Int

    static var databaseTableName: String { "bookmark_item" }

    enum CodingKeys: String, CodingKey {
        case listId = "list_id"
        case itemId = "item_id"
        case addedAt = "added_at"
        case sortOrder = "sort_order"
    }
}

// MARK: - Image Resolution Queue Delegate

extension FeedStore: ImageResolutionQueueDelegate {

    /// After the pipeline publishes visible cards, collect items that resolved
    /// to `.placeholder` but still have image potential and enqueue them for
    /// background retry with exponential backoff.
    func enqueueFailedCardsForRetry(
        presMap: [String: FeedCardPresentation],
        filtered: [FeedItem]
    ) {
        let retryEligible = filtered.compactMap { item -> String? in
            guard let pres = presMap[item.id],
                  case .placeholder = pres.media,
                  item.hasPotentialImage else { return nil }
            return item.id
        }
        guard !retryEligible.isEmpty else { return }

        Task { [weak self] in
            await self?.imageResolutionQueue.enqueueBatch(itemIDs: retryEligible)
        }
    }

    /// A background retry resolved an image for an item that may already be on
    /// screen.
    ///
    /// The published card is deliberately left alone. Its presentation is frozen
    /// at publication, so this only records the late resolution; the image is in
    /// `ImageCache` and the next composition publishes the card with it already
    /// in place. Rewriting the published card here would activate the hero slot
    /// and grow the card under a reader who is mid-scroll — the very shift the
    /// freeze exists to prevent (see `CardPreparationCoordinator`'s deferred
    /// retry, which takes the same decision). Pinned by
    /// `FeedStoreTests.test_lateImageResolutionDoesNotMutatePublishedCard`.
    func imageResolutionQueue(didResolveImageFor itemID: String) {
        Log.feed.info("""
            Image resolved late for \(itemID.prefix(12)); kept for the next composition \
            (published cards keep their presentation)
            """)
    }

    /// Called when all retries are exhausted. The item stays text-only.
    func imageResolutionQueue(didExhaustRetriesFor itemID: String) {
        Log.feed.info("Image retries exhausted for item \(itemID.prefix(12))...")
    }
}
