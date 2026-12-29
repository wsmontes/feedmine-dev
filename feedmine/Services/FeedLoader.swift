import FeedDomain
import FeedStorage
import Foundation
import Observation

// MARK: - Shared types (file scope for module access by FeedStore)

enum FeedLoadingState {
    case idle
    case initial
    case refreshing
    case loadingMore
}

/// The current phase of feed display. Decouples "what is on screen"
/// from loading state so the UI can distinguish between "empty because
/// we haven't finished preparing" and "empty because there's no content."
enum FeedDisplayPhase: Equatable {
    /// Feed composition is in progress — no content should be shown yet.
    case preparing(contextID: UInt64, reason: PreparationReason)

    /// Feed is fully ready with the published runway.
    case ready(contextID: UInt64)

    /// Preparation finished and confirmed zero results.
    case empty(contextID: UInt64)

    /// Preparation failed.
    case failed(contextID: UInt64, message: String)
}

enum PreparationReason: Equatable {
    case startup
    case filterChange
    case manualRefresh
    case source
    case collection
    case presetChange
}

enum DeferredToggleState: Equatable {
    case none
    case enabled
    case disabled
}

// MARK: - ViewModel

@MainActor
@Observable
final class FeedLoader {
    private let store: FeedStore
    var pickingRecipe = false
    var incomingRecipe: RecipeEntry?
    /// A file or recipe asking to open while the editor holds text that has not been saved.
    var pendingIncomingRecipe: RecipeEntry?
    var recipeEditorDirty = false
    @ObservationIgnored var recipeSupply: RuntimeDatabase?
    private var pendingRegionToggleStates: [String: DeferredToggleState] = [:]

    // MARK: - UI State (from store)

    /// Opens a recipe from outside the app. While the recipe editor has unsaved text, it waits for a yes.
    func requestIncomingRecipe(_ entry: RecipeEntry) {
        if incomingRecipe != nil, recipeEditorDirty {
            pendingIncomingRecipe = entry
        } else {
            incomingRecipe = entry
        }
    }

    func acceptPendingIncomingRecipe() {
        guard let pending = pendingIncomingRecipe else { return }
        pendingIncomingRecipe = nil
        recipeEditorDirty = false
        incomingRecipe = pending
    }

    func declinePendingIncomingRecipe() {
        pendingIncomingRecipe = nil
    }

    var items: [FeedItem] { store.visibleItems }
    /// Pre-resolved card presentations. The main feed should render from these
    /// when available — images are already resolved. Nil/empty for search and
    /// paths that skip the pipeline (views fall back to CachedAsyncImage).
    var cards: [FeedCardPresentation] { store.visibleCards }
    var loadingState: FeedLoadingState { store.loadingState }
    var feedDisplayPhase: FeedDisplayPhase { store.feedDisplayPhase }
    var totalFetched: Int { store.totalFetched }
    var fetchErrorCount: Int { store.fetchErrorCount }
    var sourceCount: Int { store.registry.sourceCount }
    /// Sources available under the current filter configuration
    /// (preset, region, language, content type, taxonomy).
    /// Active source count, cached per filter generation. Avoids recomputing
    /// the O(n) activeSources filter on every header render.
    @ObservationIgnored private var _cachedActiveSourceCount: Int?
    @ObservationIgnored private var _cachedActiveSourceCountGen: Int64?
    /// The registry size the cached count was computed from. The filter generation does not move when the
    /// OPML load finishes, so a count computed while the registry was still empty stayed `0` for the whole
    /// session — the header read `· 0/77443 sources` in launches that were fetching 240 of them.
    @ObservationIgnored private var _cachedActiveSourceCountRegistrySize: Int?

    var activeSourceCount: Int {
        if store.activePreset.isSmartFeed {
            if let report = store.smartFeedFilterReport, report.contentSources == nil { return report.remainingSources }
            return Set(store.visibleItems.map { OPMLParser.normalizeURL($0.sourceURL) }).count
        }
        if let presetCount = store.presetSourceFilter?.count {
            return presetCount
        }
        let gen = store.activeFilterGeneration
        let registrySize = store.registry.sources.count
        if let cached = _cachedActiveSourceCount,
           _cachedActiveSourceCountGen == gen,
           _cachedActiveSourceCountRegistrySize == registrySize {
            return cached
        }
        let count = activeSources.count
        _cachedActiveSourceCount = count
        _cachedActiveSourceCountGen = gen
        _cachedActiveSourceCountRegistrySize = registrySize
        return count
    }

    var activeSources: [FeedSource] {
        if store.activePreset.isSmartFeed {
            var seen = Set<String>()
            return store.visibleItems.compactMap { item in
                let ref = store.sourceReference(for: item)
                return seen.insert(ref.id).inserted ? ref.feedSource : nil
            }
        }
        if let filter = store.presetSourceFilter {
            return store.registry.sources.filter {
                filter.contains($0.id)
            }
        }
        let base = store.registry.enabledSources
        let hasRegion = store.activeRegion != nil
        let hasLanguages = !store.activeLanguages.isEmpty
        let hasContentType = store.activeContentType != .all
        let hasTaxonomy = !store.activeNodeIDs.isEmpty
        guard hasRegion || hasLanguages || hasContentType || hasTaxonomy else {
            return base
        }
        return base.filter { source in
            if hasRegion, let r = store.activeRegion {
                guard source.region == r || source.region.hasPrefix(r + "/") else { return false }
            }
            if hasLanguages {
                let lang = FeedStore.normalizedLanguageCode(source.language)
                guard lang.map({ store.activeLanguages.contains($0) }) ?? false else { return false }
            }
            if hasContentType {
                switch store.activeContentType {
                case .audio: guard source.mediaKind == .audio else { return false }
                case .video: guard source.mediaKind == .video else { return false }
                case .forum: guard source.mediaKind == .forum else { return false }
                case .text:  guard source.mediaKind == .text else { return false }
                case .all: break
                }
            }
            if hasTaxonomy {
                let urls = store.cachedTaxonomyFeedURLs
                guard urls.contains(source.id) else { return false }
            }
            return true
        }
    }
    var podcastSourceCount: Int { store.podcastSourceCount }
    var podcastItemCount: Int { store.podcastItemCount }
    var totalDiscarded: Int { store.totalDiscarded }
    var emptyFeedCount: Int { store.emptyFeedCount }
    var emptyStateFetchedCount: Int { store.emptyStateFetchedCount }
    var isPreparingSmartFeedPage: Bool { store.isPreparingSmartFeedPage }
    var isSmartFeedLoading: Bool { store.isSmartFeedLoading }
    var isRefreshingSmartFeed: Bool { store.isRefreshingSmartFeed }
    var smartFeedArrivals: FeedArrivals { store.smartFeedArrivals }
    var smartFeedArrivalKinds: [MediaKind: Int] { store.smartFeedArrivalKinds }
    var smartFeedFilterReport: SmartFeedFilterReport? { store.smartFeedFilterReport }
    var emptyStateFetchTotal: Int { store.emptyStateFetchTotal }
    var hasPreviouslyLoadedContent: Bool { store.hasPreviouslyLoadedContent }
    var isUrgentFetching: Bool { store.isUrgentFetching }
    var startupFetchedSourceCount: Int { store.startupFetchedSourceCount }
    var startupTargetSourceCount: Int { store.startupTargetSourceCount }
    var startupItemsReady: Int { store.startupItemsReady }
    var isPreparingFilteredComposition: Bool { store.isPreparingFilteredComposition }
    var startupItemsTarget: Int { store.startupItemsTarget }
    var startupTotalSourceCount: Int { store.startupTotalSourceCount }
    var startupRecentSourceNames: [String] { store.startupRecentSourceNames }
    var startupRunwayReady: Bool { store.startupRunwayReady }
    var isPreparingInitialRunway: Bool { store.isPreparingInitialRunway }
    var catalogDiagnosticsStatus = FeedEngineCatalogDiagnosticsStatus.idle
    private var catalogDiagnosticsTask: Task<Void, Never>?
    private var catalogUpdateTask: Task<Void, Never>?

    // MARK: - Date Sections

    struct DateSection: Identifiable {
        let id: String
        let title: String
        let items: [FeedItem]
        let showsHeader: Bool

        init(id: String? = nil, title: String, items: [FeedItem], showsHeader: Bool = true) {
            self.id = id ?? title
            self.title = title
            self.items = items
            self.showsHeader = showsHeader
        }
    }

    /// Cards-by-item lookup per section, rebuilt only when the cards change.
    ///
    /// A section deliberately does **not** carry its cards (review P0.4): sectioning and filtering depend on items and
    /// order, so a card change — a media swap, or `setVisibleCards` on the legacy queue — must not invalidate them. The
    /// lookup below reads the loader's live `cards` instead, and the cache is per section so a body pass that renders
    /// several sections stays O(1) per section during scroll.
    @ObservationIgnored private var _cardsByIDBySection: [String: [String: FeedCardPresentation]] = [:]
    @ObservationIgnored private var _cardsByIDGeneration: UInt64 = .max

    /// itemID → card lookup for the given section, built from the loader's **live** `cards`.
    ///
    /// Rebuilt only when the cards generation moves; a request served from cache costs one dictionary hit, which is what
    /// FeedScreen needs on every body pass during scroll.
    func cardsByID(for section: DateSection) -> [String: FeedCardPresentation] {
        let cardsGeneration = store.visibleCardsGeneration
        if _cardsByIDGeneration != cardsGeneration {
            _cardsByIDBySection.removeAll(keepingCapacity: true)
            _cardsByIDGeneration = cardsGeneration
        }
        if let cached = _cardsByIDBySection[section.id] { return cached }
        let sectionIDs = Set(section.items.map(\.id))
        let dict = Dictionary(
            cards.filter { sectionIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        _cardsByIDBySection[section.id] = dict
        return dict
    }

    // MARK: - Layout

    enum FeedLayout { case card, list }
    var layout: FeedLayout = .card

    // MARK: - Content Type Filter

    enum ContentType: String, CaseIterable, Identifiable {
        case all = "All"
        case text = "Articles"
        case video = "Videos"
        case audio = "Podcasts"
        case forum = "Forums"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .all: return "circle.grid.3x3.fill"
            case .text: return "doc.text.fill"
            case .video: return "play.rectangle.fill"
            case .audio: return "headphones"
            case .forum: return "bubble.left.and.bubble.right.fill"
            }
        }
        func matches(_ item: FeedItem) -> Bool {
            switch self {
            case .all: return true
            case .text: return !item.isYouTube && !item.isPodcast && !item.isForum
            case .video: return item.isYouTube
            case .audio: return item.isPodcast
            case .forum: return item.isForum
            }
        }
    }
    // Single source of truth: all filter state lives in FeedStore
    var isRestoringFilters: Bool { store.isRestoringFilters }
    func restoreFiltersForOpening() -> Bool { store.restoreFiltersForOpening() }
    var selectedContentType: ContentType { store.activeContentType }
    var selectedNodeIDs: Set<String> { store.activeNodeIDs }
    var selectedNodeNames: [String] { TaxonomyStore.shared.selectedNodeNames }
    var selectedLanguages: Set<String> { store.activeLanguages }
    var selectedRegion: String? { store.activeRegion }
    var hasLanguageSelection: Bool { !store.activeLanguages.isEmpty }
    var hasTaxonomySelection: Bool { !selectedNodeIDs.isEmpty }
    var hasRegionSelection: Bool { selectedRegion != nil }
    var hasActiveFilters: Bool {
        activePreset.isFilter
            || hasRegionSelection || hasTaxonomySelection
            || selectedContentType != .all || hasLanguageSelection
    }
    var activeFilterCount: Int {
        var count = 0
        if activePreset.isFilter { count += 1 }
        if hasRegionSelection { count += 1 }
        count += selectedNodeIDs.count
        count += selectedLanguages.count
        if selectedContentType != .all { count += 1 }
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { count += 1 }
        return count
    }

    // MARK: - Language Filter

    struct LanguageInfo: Identifiable {
        var id: String { code }
        let code: String       // ISO 639-1
        let name: String       // localized display name
        let flag: String       // emoji flag
        let feedCount: Int     // enabled sources matching this language
        let totalFeedCount: Int
    }

    @ObservationIgnored private var _cachedAvailableLanguages: [LanguageInfo] = []
    @ObservationIgnored private var _cachedAvailableLanguagesSourceRevision: UInt64?
    @ObservationIgnored private var _cachedAvailableLanguagesEnablementRevision: UInt64?
    @ObservationIgnored private var _cachedAvailableLanguagesLocaleIdentifier: String?

    // MARK: - Search

    var searchQuery: String = ""
    private(set) var submittedSearchTerms: [SearchTerm] = []
    var searchIncludesSources = true
    var searchIncludesContents = true
    /// The reader's explicit online-content demand. The local FTS query and the network sweep are
    /// separate decisions: this is what asks `FeedStore` for the sweep, at the reader's request.
    private(set) var searchDemandsOnlineContent = false
    /// The last word may be unfinished.
    @ObservationIgnored private var searchIsTyping = false
    var isSearching: Bool { store.isSearching }
    var isSearchLoading: Bool { store.isSearchLoading }
    var isSearchScanning: Bool { store.isSearchScanning }
    var searchScannedSourceCount: Int { store.searchScannedSourceCount }
    var searchTotalSourceCount: Int { store.searchTotalSourceCount }
    var searchLatestSource: String? { store.searchLatestSource }
    var searchSourcePosts: [String: SearchSourcePosts] { store.searchSourcePosts }
    var isSearchOffline: Bool { store.isSearchOffline }
    var searchFailedSourceCount: Int { store.searchFailedSourceCount }
    var searchScanCompleted: Bool { store.searchScanCompleted }
    var searchCanContinue: Bool { store.searchCanContinue }
    var unifiedSearchResults: UnifiedSearchResults { store.unifiedSearchResults }

    /// Installs the canonical content index the local content search reads, or removes it.
    ///
    /// Forwarded because `FeedStore` owns the search: the composition that authorizes the read path is
    /// the one that closes the legacy producers (plan §14 PR-14 clause two), and it reaches the store
    /// through the loader it already holds.
    func useCanonicalContentSearch(_ source: CanonicalContentSearch?) {
        store.useCanonicalContentSearch(source)
    }

    // MARK: - What the assistants read

    /// Which sources there are, and which the reader turned off, for whoever asks before a screen has read them.
    func knowSources() async { await store.knowSources() }

    func storedStories(matching expression: SearchExpression, feed: CanonicalContentSearch?) async -> [FeedItem] {
        // A process opened without a screen has no session to install the feed's index.
        if store.searchEngine.canonicalContentSearch == nil { useCanonicalContentSearch(feed) }
        let found = await store.searchEngine.unifiedSearch(expression, includeSources: false)
        return found.savedItems + found.localItems
    }

    func savedStories(limit: Int) async -> [FeedItem] { (try? await store.bookmarkStore.savedItems(limit: limit)) ?? [] }
    func openedStories(limit: Int) async -> [FeedItem] { await store.openedItems(limit: limit) }
    func stories(ids: [String]) async -> [FeedItem] { await store.items(ids: ids) }

    func reportAnswers(to handler: @escaping @Sendable (FeedAnswer) -> Void) {
        store.reportAnswers(to: handler)
    }

    // MARK: - Filtered Items (reads from FeedStore as single source)

    private var _cachedFiltered: [FeedItem] = []
    private var _cachedGeneration: UInt64?
    private var _cachedReadRevision: UInt64?
    private var _cachedSearchQuery: String?

    /// Test-only instrument: how many times `filteredItems` actually rebuilt.
    ///
    /// The invariant "a card/media change never invalidates filtering" is not observable from the returned value — a
    /// rebuild produces the same array — so the count is what a test can assert. Compiled out of release builds.
    #if DEBUG
    private(set) var filteredItemsRebuildCount = 0
    private(set) var dateSectionsRebuildCount = 0
    #endif

    /// Items matching the active search/filter state.
    ///
    /// **The key deliberately does not include the cards generation.** Which items are filtered depends on the source
    /// filters, the search query and the read/consumed stamps — never on a card's layout or media. Keying on cards made a
    /// pure presentation change (`setVisibleCards`, or any future media swap) invalidate filtering, which is the
    /// structural half of the scroll churn the release review describes: image completion → card change → generation
    /// change → re-filter/re-group while the reader is scrolling. `dateSections` still keys on both, because it embeds
    /// card presentations (see its own comment) — that embedding is what has to go next.
    var filteredItems: [FeedItem] {
        let generation = store.visibleItemsGeneration
        let readRevision = store.readStateRevision
        if _cachedGeneration == generation,
           _cachedReadRevision == readRevision,
           _cachedSearchQuery == searchQuery {
            return _cachedFiltered
        }
        _cachedGeneration = generation
        _cachedReadRevision = readRevision
        _cachedSearchQuery = searchQuery
        #if DEBUG
        filteredItemsRebuildCount &+= 1
        #endif
        var result = items
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            let q = query.lowercased()
            if !isSearching {
                result = result.filter {
                    $0.title.localizedCaseInsensitiveContains(q) ||
                    $0.excerpt.localizedCaseInsensitiveContains(q) ||
                    $0.sourceTitle.localizedCaseInsensitiveContains(q)
                }
            }
            result = result
                .map { (item: $0, score: searchScore($0, q)) }
                .sorted { $0.score > $1.score }
                .map(\.item)
        }
        _cachedFiltered = result
        return result
    }

    private var _cachedSections: [DateSection] = []
    private var _cachedDateSectionsGen: UInt64?
    private var _cachedDateSectionsReadRev: UInt64?
    private var _cachedDateSectionsQuery: String?

    /// Items grouped for display, ordered by the editorial sequence.
    ///
    /// **The cache key has no cards generation.** Sections are items, order and headers; a card change (media resolution,
    /// `setVisibleCards`) must not regroup or reorder them — that was the second half of the scroll churn in the release
    /// review, and the reason `DateSection` no longer carries cards at all (the view resolves them through
    /// `cardsByID(for:)`, which is cached on its own generation).
    var dateSections: [DateSection] {
        let items = filteredItems
        if _cachedDateSectionsGen == _cachedGeneration,
           _cachedDateSectionsReadRev == _cachedReadRevision,
           _cachedDateSectionsQuery == _cachedSearchQuery {
            return _cachedSections
        }
        _cachedDateSectionsGen = _cachedGeneration
        _cachedDateSectionsReadRev = _cachedReadRevision
        _cachedDateSectionsQuery = _cachedSearchQuery
        #if DEBUG
        dateSectionsRebuildCount &+= 1
        #endif

        // A filtered feed already has an intentional provider/category/media
        // order. Regrouping it by date would move all fresh aggregator cards
        // ahead of older independent publishers and undo that diversity.
        if hasActiveFilters || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _cachedSections = items.isEmpty
                ? []
                : [DateSection(id: "ordered-results", title: "", items: items, showsHeader: false)]
            return _cachedSections
        }
        // Use pre-computed sectionDayOffset when available (new items);
        // fall back to Calendar for older items loaded from SQLite.
        let calendar = Calendar.current; let now = Date()
        var grouped: [String: [FeedItem]] = [:]
        for item in items {
            let section: String
            let offset = item.sectionDayOffset
            if offset > 0 {
                // Pre-computed offset — fast path, no Calendar needed
                if offset == 1 { section = "Yesterday" }
                else if offset < 7 { section = "This Week" }
                else { section = "Earlier" }
            } else {
                // Legacy item or explicit today — use Calendar for accuracy
                if calendar.isDateInToday(item.publishedAt) { section = "Today" }
                else if calendar.isDateInYesterday(item.publishedAt) { section = "Yesterday" }
                else {
                    let days = calendar.dateComponents([.day], from: item.publishedAt, to: now).day ?? 0
                    section = days < 7 ? "This Week" : "Earlier"
                }
            }
            grouped[section, default: []].append(item)
        }
        _cachedSections = ["Today", "Yesterday", "This Week", "Earlier"].compactMap { t in
            grouped[t].map { groupItems in
                DateSection(title: t, items: groupItems)
            }
        }
        return _cachedSections
    }

    private func searchScore(_ item: FeedItem, _ q: String) -> Int {
        let t = item.title.lowercased(); let e = item.excerpt.lowercased()
        if t == q { return 100 }; if t.hasPrefix(q) { return 80 }
        if t.contains(q) { return 60 }; if e.contains(q) { return 30 }
        return 10
    }

    // MARK: - Countries / Sources

    var availableCountries: [Country] { store.registry.availableCountries }
    var availableCategories: [String] { store.registry.availableCategories }
    var availableLanguages: [LanguageInfo] {
        let counts = store.registry.languageCountSnapshot()
        let localeIdentifier = Locale.current.identifier
        if _cachedAvailableLanguagesSourceRevision == counts.sourceRevision,
           _cachedAvailableLanguagesEnablementRevision == counts.enablementRevision,
           _cachedAvailableLanguagesLocaleIdentifier == localeIdentifier {
            return _cachedAvailableLanguages
        }

        // Use enabled sources so counts reflect what the user can actually see.
        // Normalize to ISO 639-1 base codes so "pt-BR" and "pt" merge into one entry.
        let languages = counts.enabled.map { code, count in
            LanguageInfo(
                code: code,
                name: Locale.current.localizedString(forLanguageCode: code) ?? code,
                flag: Self.flagEmoji(for: code),
                feedCount: count,
                totalFeedCount: counts.total[code] ?? count
            )
        }.sorted { $0.feedCount > $1.feedCount }

        _cachedAvailableLanguages = languages
        _cachedAvailableLanguagesSourceRevision = counts.sourceRevision
        _cachedAvailableLanguagesEnablementRevision = counts.enablementRevision
        _cachedAvailableLanguagesLocaleIdentifier = localeIdentifier
        return languages
    }

    private static let flagEmojiMapping: [String: String] = [
        "pt": "BR", "en": "US", "es": "ES", "fr": "FR", "de": "DE",
        "it": "IT", "ja": "JP", "ko": "KR", "zh": "CN", "ru": "RU",
        "ar": "SA", "hi": "IN", "nl": "NL", "sv": "SE", "no": "NO",
        "da": "DK", "fi": "FI", "pl": "PL", "tr": "TR", "th": "TH",
        "vi": "VN", "id": "ID", "ms": "MY", "fil": "PH", "he": "IL",
        "el": "GR", "cs": "CZ", "ro": "RO", "hu": "HU", "uk": "UA",
        "ca": "ES", "eu": "ES", "gl": "ES",
        "sw": "TZ", "ur": "PK", "fa": "IR", "bn": "BD", "km": "KH",
        "my": "MM", "ne": "NP", "si": "LK", "af": "ZA", "ha": "NG",
        "yo": "NG", "zu": "ZA", "so": "SO", "st": "LS", "tl": "PH",
        "am": "ET", "az": "AZ", "bg": "BG", "bs": "BA", "hr": "HR",
        "et": "EE", "ka": "GE", "is": "IS", "lv": "LV", "lt": "LT",
        "mk": "MK", "mt": "MT", "sk": "SK", "sl": "SI", "sr": "RS",
        "sq": "AL", "hy": "AM", "mn": "MN", "lo": "LA", "kk": "KZ",
        "ky": "KG", "tg": "TJ", "uz": "UZ", "ps": "AF", "ku": "IQ",
        "be": "BY", "ga": "IE", "cy": "GB", "fy": "NL", "lb": "LU",
        "jv": "ID", "su": "ID", "xh": "ZA", "ny": "MW", "mg": "MG",
        "om": "ET", "rw": "RW", "sn": "ZW", "ig": "NG", "ml": "IN",
        "kn": "IN", "ta": "IN", "te": "IN", "mr": "IN", "gu": "IN",
        "pa": "IN", "or": "IN", "as": "IN", "sd": "PK", "bo": "CN",
        "ug": "CN", "yi": "IL", "gd": "GB", "eo": "EU", "la": "VA",
    ]

    private static let flagEmojiBase: UInt32 = 127397

    private static func flagEmoji(for languageCode: String) -> String {
        guard let country = flagEmojiMapping[languageCode] else { return "🌐" }
        return country.unicodeScalars.map { scalar in
            String(UnicodeScalar(flagEmojiBase + scalar.value) ?? "�")
        }.joined()
    }
    var enabledSources: [FeedSource] { store.registry.enabledSources }
    var sources: [FeedSource] { store.registry.sources }
    /// The registry the launch's search reads source metadata from for canonical hits — language,
    /// region, title and category — which is where the legacy reader takes the same fields from.
    var sourceRegistry: SourceRegistry { store.registry }
    /// Read by a view's body, so it comes from the registry's cache: asking each of the catalogue's 77,000 sources
    /// froze the empty screen.
    var disabledSourceCount: Int { store.registry.sourceCount - store.registry.enabledSources.count }

    // MARK: - OPML debug counters

    var opmlErrorCount: Int { store.registry.opmlErrorCount }
    var duplicateSourceCount: Int { store.registry.duplicateSourceCount }
    var opmlFileCount: Int { store.registry.opmlFileCount }

    // MARK: - Read / Bookmark

    var readItemIDs: Set<String> { store.readItemIDs }

    /// Every post in any of the reader's boxes.
    var bookmarkedIDs: Set<String> { store.bookmarkedItemIDs }

    /// Currently selected bookmark box — when set, the feed becomes a fixed
    /// list of that box's contents, ordered by save date. Dismiss to clear.
    var selectedBookmarkListID: Int64? {
        get { store.selectedBookmarkListID }
        set {
            // Each selection loads its box across two awaits. Bump a generation and
            // cancel the previous load, so a slow box A cannot publish its items
            // under a later selection B — or after the box was dismissed.
            bookmarkSelectionTask?.cancel()
            bookmarkSelectionGeneration &+= 1
            let generation = bookmarkSelectionGeneration
            store.selectedBookmarkListID = newValue
            if let listID = newValue {
                // Bookmark mode: load all items from the box
                bookmarkSelectionTask = Task { @MainActor in
                    do {
                        let lists = try await store.allBookmarkLists()
                        guard generation == bookmarkSelectionGeneration else { return }
                        let name = lists.first(where: { $0.id == listID })?.name
                        let items = try await store.bookmarkedItems(listID: listID)
                        guard generation == bookmarkSelectionGeneration,
                              store.selectedBookmarkListID == listID else { return }
                        selectedBookmarkListName = name
                        store.loadBookmarkFeed(items: items)
                    } catch {
                        guard generation == bookmarkSelectionGeneration else { return }
                        store.selectedBookmarkListID = nil
                        selectedBookmarkListName = nil
                    }
                }
            } else {
                bookmarkSelectionTask = nil
                selectedBookmarkListName = nil
                store.clearBookmarkFeed()
            }
        }
    }

    @ObservationIgnored private var bookmarkSelectionTask: Task<Void, Never>?
    @ObservationIgnored private var bookmarkSelectionGeneration: UInt64 = 0

    /// Name of the currently selected bookmark box, if any.
    private(set) var selectedBookmarkListName: String? = nil

    /// Reload bookmark state from FeedStore (call on appear and after toggle).
    func refreshBookmarkState() async {
        do {
            let lists = try await store.allBookmarkLists()
            bookmarkLists = lists
            await store.reloadBookmarks()
            // The open box shows what it holds now: it may have been opened while a card was still being saved.
            if let openBox = selectedBookmarkListID { selectedBookmarkListID = openBox }
        } catch {
            Log.feed.error("refreshBookmarkState error: \(error)")
        }
    }

    // MARK: - Resources

    var networkMonitor: NetworkMonitor { store.networkMonitor }
    var currentVisibleIndex: Int = 0

    /// Records where the viewport is, for the trimming pass. The value is the last ordinal the
    /// renderer can see, in the published page's own order (PR-13): the per-card `onAppear` that used
    /// to report this could not tell a fling from a settle.
    func noteViewport(lastVisibleOrdinal: Int) {
        currentVisibleIndex = lastVisibleOrdinal
    }
    var loadedIDsCount: Int { store.loadedIDsCount }

    // MARK: - Source health (stub)
    // MARK: - Init

    /// Non-nil if the default FeedStore failed to initialize.
    private(set) var initError: Error?

    /// True when the SQLite store could not be opened and this loader is running on the
    /// in-memory fallback. The fallback keeps the object constructible, not usable: the UI
    /// must fail closed, because anything written there is discarded at exit and the
    /// reader's saved state only *looks* missing.
    var persistenceUnavailable: Bool { initError != nil }

    /// Creates a FeedLoader. Pass a custom FeedStore for testing; uses SQLite-backed
    /// store by default. If store creation fails, captures the error for UI display.
    /// `storeFactory` is the seam that lets a test make the default construction throw.
    init(store: FeedStore? = nil, storeFactory: () throws -> FeedStore = { try FeedStore() }) {
        if let store {
            self.store = store
        } else {
            do {
                self.store = try storeFactory()
            } catch {
                self.initError = error
                Log.db.error("FeedStore init failed: \(error.localizedDescription). Using in-memory fallback.")
                // FeedStore.empty() creates an in-memory store as a last resort.
                // Uses try! — if even an in-memory store fails, SQLite is
                // fundamentally broken and the app cannot function.
                self.store = FeedStore.empty()
            }
        }
    }

    // MARK: - Actions (delegate to store)

    func start() async {
        // Fail closed. With the fallback store there is nothing real to start, and starting
        // the pipeline would publish an empty feed on top of data that still exists on disk.
        guard !persistenceUnavailable else {
            Log.db.error("FeedLoader.start() refused: persistence unavailable")
            return
        }
        await store.start()
        do {
            let migratedCount = try await store.migrateImportedSourceCollections()
            if migratedCount > 0 {
                Log.import_.info("Recovered \(migratedCount) imported sources into personal collections")
            }
        } catch {
            Log.import_.error("Failed to recover imported source collections: \(error)")
        }
        await refreshBookmarkLists()
        await refreshBookmarkState()
        await refreshActiveSearchState()
        #if DEBUG || INSTRUMENTATION
        scheduleCatalogDiagnosticsIfNeeded()
        #endif
        scheduleCatalogUpdateIfNeeded()
    }

    /// Local startup is never gated on GitHub. Once the local registry is
    /// usable, check for a newer revision in the background and hot-reload only
    /// after the complete staged snapshot has passed validation.
    private func scheduleCatalogUpdateIfNeeded() {
        guard catalogUpdateTask == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-UITest") }) else {
            return
        }

        // This is deliberately the lowest scheduling class: opening and using
        // the local catalog must always win over a remote catalog check.
        // The update service is an independent actor, so its network, staging,
        // checksum and compilation work never runs on the main actor.
        catalogUpdateTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            do {
                await catalogUpdateEnded(try await CatalogUpdateService.shared.updateIfAvailable())
            } catch {
                // The previous local snapshot stays active for every failure:
                // offline, bad manifest, checksum mismatch, or compile error.
                Log.feed.error("Catalog update kept local snapshot: \(error.localizedDescription)")
            }
            catalogUpdateTask = nil
        }
    }

    func catalogUpdateEnded(_ outcome: CatalogUpdateOutcome) async {
        switch outcome {
        case .current(let revision):
            FeedMetrics.event("CatalogUpdate.current", "revision=\(revision)")
        case .updated(let from, let to, let changed, let deleted):
            FeedMetrics.event(
                "CatalogUpdate.activated",
                "from=\(from) to=\(to) changed=\(changed) deleted=\(deleted)"
            )
            // Reloading empties the feed on screen. With the same sources, the next launch reads it soon enough.
            if from != to { await store.reloadActiveCatalogAfterUpdate() } else { store.reopenCatalogForSearch() }
        }
    }

    #if DEBUG || INSTRUMENTATION
    private func scheduleCatalogDiagnosticsIfNeeded() {
        guard catalogDiagnosticsTask == nil else { return }
        let sources = store.registry.sources

        catalogDiagnosticsStatus = .opening
        let diagnostics = FeedEngineCatalogDiagnostics()
        catalogDiagnosticsTask = Task(priority: .utility) {
            do {
                let status = try await diagnostics.openActiveCatalog()
                catalogDiagnosticsStatus = status
            } catch {
                guard !sources.isEmpty else {
                    FeedMetrics.event("CatalogDiagnostics.failed", error.localizedDescription)
                    catalogDiagnosticsStatus = .failed(error)
                    catalogDiagnosticsTask = nil
                    return
                }
                do {
                    catalogDiagnosticsStatus = .compiling(sourceCount: sources.count)
                    let status = try await diagnostics.compileLegacyCatalog(sources: sources)
                    catalogDiagnosticsStatus = status
                } catch {
                    FeedMetrics.event("CatalogDiagnostics.failed", error.localizedDescription)
                    catalogDiagnosticsStatus = .failed(error)
                }
            }
            catalogDiagnosticsTask = nil
        }
    }
    #endif
    /// Replenishment driven by the viewport instead of by a card appearing (PR-13).
    ///
    /// The view reports the last ordinal it can see and how many ordinals the page holds; neither the
    /// scroll callback nor this call performs selection, decode or a fetch of its own — the store
    /// decides whether the observation is close enough to the tail to schedule one.
    func loadMoreIfNeeded(viewportLastVisibleOrdinal: Int, publishedOrdinalCount: Int) async {
        await store.loadMoreIfNeeded(
            viewportLastVisibleOrdinal: viewportLastVisibleOrdinal,
            publishedOrdinalCount: publishedOrdinalCount
        )
    }
    /// P5: two independent triggers call this — returning to the foreground and recovering the network —
    /// and coming back on a recovered network fires both. While a run is in flight, a second caller awaits
    /// that run instead of starting another; only a run that actually performs the work counts.
    private var staleRefreshTask: Task<Void, Never>?
    private(set) var staleRefreshRunCount = 0

    func refreshIfStale() async {
        if let inFlight = staleRefreshTask {
            await inFlight.value
            return
        }
        // The run clears its own slot so a caller arriving after the last await starts a fresh run
        // rather than awaiting a finished task.
        let run = Task { @MainActor [weak self] in
            defer { self?.staleRefreshTask = nil }
            guard let self else { return }
            await self.store.refreshIfStale()
        }
        staleRefreshTask = run
        staleRefreshRunCount += 1
        await run.value
    }
    func refresh() async {
        await store.refreshNow()
    }

    func toggleNode(_ nodeID: String) {
        TaxonomyStore.shared.toggle(nodeID)
        let languages = resolvedLanguagesForFilter(store.activeLanguages)
        store.setFilter(region: store.activeRegion,
                        nodeIDs: TaxonomyStore.shared.selectedNodeIDs,
                        type: store.activeContentType,
                        languages: languages)
    }

    func toggleLanguage(_ code: String) {
        var langs = store.activeLanguages
        if langs.contains(code) {
            langs.remove(code)
        } else {
            langs.insert(code)
        }
        // Removing the last selected language is an explicit "all languages" choice.
        store.hasUserClearedLanguageFilter = langs.isEmpty
        store.setFilter(region: store.activeRegion,
                        nodeIDs: store.activeNodeIDs,
                        type: store.activeContentType,
                        languages: langs)
    }

    func clearRegionFilter() {
        let languages = resolvedLanguagesForFilter(store.activeLanguages)
        store.setFilter(region: nil,
                        nodeIDs: store.activeNodeIDs,
                        type: store.activeContentType,
                        languages: languages)
    }

    func selectContentType(_ type: ContentType) {
        let newValue = (store.activeContentType == type) ? .all : type
        let languages = resolvedLanguagesForFilter(store.activeLanguages)
        store.setFilter(region: store.activeRegion, nodeIDs: store.activeNodeIDs,
                        type: newValue,
                        languages: languages)
    }

    /// Return the user's effective language filter. When no explicit choice
    /// has been made and the user hasn't opted into "all languages," default
    /// to the device language so that content-type-only filters don't show
    /// videos/articles from every language.
    private func resolvedLanguagesForFilter(_ selected: Set<String>) -> Set<String> {
        if !selected.isEmpty { return selected }
        if store.hasUserClearedLanguageFilter { return [] }
        guard let deviceLang = FeedStore.normalizedLanguageCode(
            Locale.current.language.languageCode?.identifier
        ) else { return [] }
        return store.registry.availableLanguageCodes.contains(deviceLang) ? [deviceLang] : []
    }

    /// Remove only the temporary filter that excluded the last publisher.
    func removeSmartFeedFilter(_ step: SmartFeedFilterStep) {
        guard activePreset.isSmartFeed else { return }
        if step.id == "topics" { TaxonomyStore.shared.clearSelection() }
        store.setFilter(
            region: step.id == "region" ? nil : store.activeRegion,
            nodeIDs: step.id == "topics" ? [] : store.activeNodeIDs,
            type: step.id == "contentType" ? .all : store.activeContentType,
            languages: step.id == "language" ? [] : store.activeLanguages
        )
    }

    func clearAllFilters(preservingSearch: Bool = false) {
        if !preservingSearch {
            clearSubmittedSearch()
        }
        TaxonomyStore.shared.clearSelection()
        if activePreset.isFilter {
            store.setPreset(.opening)
        }
        store.clearAllFilters()
    }

    func clearReadHistory() async {
        clearRuntimeHistory?()
        await store.clearReadHistory()
        onReaderDataCleared?()
    }

    func readingStats() async -> FeedStore.ReadingStats { await store.readingStats() }

    private var hasExpiringFilters: Bool {
        hasRegionSelection || hasTaxonomySelection
            || selectedContentType != .all || hasLanguageSelection
    }

    /// Whether the only filter is the languages the open feed came with.
    private var showsTheFeedAsMade: Bool {
        guard let recipe = activeRecipe else { return false }
        return !hasRegionSelection && !hasTaxonomySelection && selectedContentType == .all
            && selectedLanguages == Set(recipe.allLanguages)
    }

    /// The reader's filters last as long as the reader is here and four hours more.
    func readerLeft(at now: Date = Date()) {
        if hasExpiringFilters { Settings.filterSetAt = now.timeIntervalSince1970 }
    }

    func readerCameBack(at now: Date = Date()) {
        guard hasExpiringFilters, !showsTheFeedAsMade, store.filtersExpired(at: now) else { return }
        TaxonomyStore.shared.clearSelection()
        store.clearAllFilters()
    }

    /// The history or the saved stories are gone: whoever keeps a copy outside the app takes it out too.
    @ObservationIgnored var onReaderDataCleared: (() -> Void)?

    /// Clears the history the launch's runtime keeps, installed by the runtime that owns the feed.
    @ObservationIgnored var clearRuntimeHistory: (() -> Void)?

    /// Brings the launch's runtime up to date with what is saved, installed by the runtime that owns the feed.
    @ObservationIgnored var markBookmarksInRuntime: (() async -> Void)?

    /// The page the launch's runtime has published, installed by that runtime. The store's own page stays
    /// empty in that mode, because the store acquires nothing.
    @ObservationIgnored var runtimePage: (() -> [MainFeedRow])?

    func clearAllBookmarks() async {
        await store.clearAllBookmarks()
        await markBookmarksInRuntime?()
        if let openBox = selectedBookmarkListID { selectedBookmarkListID = openBox }
        onReaderDataCleared?()
    }

    func resetAllSourceToggles() {
        store.resetAllSourceToggles()
    }

    /// Searches as the reader writes: what is on the device at once, and the sources when `online`.
    func submitSearchTerms(_ terms: [SearchTerm], online: Bool = true, isTyping: Bool = false) {
        submittedSearchTerms = terms
        searchDemandsOnlineContent = online
        searchIsTyping = isTyping
        searchQuery = SearchExpression(terms: terms).displayQuery
        refreshSubmittedSearch()
    }

    func refreshSubmittedSearch() {
        let expression = SearchExpression(terms: submittedSearchTerms)
        if expression.canSearch {
            store.search(
                expression,
                includeSources: searchIncludesSources,
                includeContents: searchIncludesContents,
                demandOnlineContent: searchDemandsOnlineContent,
                isTyping: searchIsTyping
            )
        } else {
            store.clearSearch()
        }
    }

    func clearSubmittedSearch() {
        submittedSearchTerms = []
        searchQuery = ""
        store.clearSearch()
    }

    func continueSearch() { store.continueSearch() }
    func stopSearch() { store.stopSearch() }

    func cancelSearchScan() {
        store.cancelSearchScan()
    }

    var lastToggleMessage: String? { store.lastToggleMessage }

    func toggleRegion(_ region: String) {
        store.toggleRegion(region)
    }
    func setRegionEnabled(_ region: String, enabled: Bool) {
        store.setRegionEnabled(region, enabled: enabled)
    }
    func regionToggleState(for region: String) -> DeferredToggleState {
        pendingRegionToggleStates[region] ?? .none
    }
    func requestRegionEnabled(_ region: String, enabled: Bool) {
        let requested: DeferredToggleState = enabled ? .enabled : .disabled
        pendingRegionToggleStates[region] = requested
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingRegionToggleStates[region] == requested else { return }
            self.store.setRegionEnabled(region, enabled: enabled)
            if self.pendingRegionToggleStates[region] == requested {
                self.pendingRegionToggleStates.removeValue(forKey: region)
            }
        }
    }

    func clearToggleMessage() {
        store.lastToggleMessage = nil
    }
    func beginFilterEditing() { store.beginFilterEditing() }
    func endFilterEditing() { store.endFilterEditing() }
    func applyFilterDraft(type: ContentType, languages: Set<String>) {
        store.hasUserClearedLanguageFilter = languages.isEmpty
        store.setFilter(
            region: store.activeRegion,
            nodeIDs: store.activeNodeIDs,
            type: type,
            languages: languages
        )
    }
    func toggleAllCountries() {
        store.toggleAllCountries()
    }
    func setAllCountriesEnabled(_ enabled: Bool) {
        store.setAllCountriesEnabled(enabled)
    }
    // MARK: - Feed Presets

    /// The active feed preset. Drives scoring multipliers across the fetch pipeline.
    var activePreset: PresetSelector {
        get { store.activePreset }
    }

    /// The recipe of the feed that is open.
    var activeRecipe: FeedRecipe? { store.activeRecipe }

    /// The preset as a plan names it: with its recipe, when it has one.
    var presetIdentity: String { store.presetIdentity }

    var presetSourcesRevision: Int { store.presetSourcesRevision }

    func presetSources(of preset: PresetSelector, recipe: FeedRecipe?) async throws -> PresetSources? {
        try await store.presetSources(of: preset, recipe: recipe)
    }

    /// Change the active preset and trigger a feed reload with new scoring.
    func setActivePreset(_ preset: PresetSelector) {
        store.setPreset(preset)
    }

    func loadCuratedFeeds() async throws -> [CuratedFeed] {
        try await store.allCuratedFeeds()
    }

    /// The feeds kept in the database that this version cannot open.
    func loadUnreadableFeeds() async throws -> [UnreadableFeed] {
        try await store.unreadableCuratedFeeds()
    }

    func exportedRecipe(curatedFeedID: Int64) async throws -> FeedRecipe {
        try await store.exportedRecipe(curatedFeedID: curatedFeedID)
    }

    func addedAddresses(in recipe: FeedRecipe) -> Int { store.addedAddresses(in: recipe) }

    /// With what the recipe has no way to say.
    func exportedRecipe(
        smartFeedID: Int64
    ) async throws -> (recipe: FeedRecipe, leftOut: [RecipeConversion.LeftOut]) {
        try await store.exportedRecipe(smartFeedID: smartFeedID)
    }

    /// Every feed the reader made, Smart Feeds too, for the backup, and the names of those that cannot go in it.
    func recipesForBackup() async throws -> (recipes: [FeedRecipe], missing: [String]) {
        var recipes = try await loadCuratedFeeds().map(\.recipe)
        var missing = try await loadUnreadableFeeds().map(\.name)
        for smart in try await loadSmartFeeds() {
            do {
                recipes.append(try await exportedRecipe(smartFeedID: smart.id).recipe)
            } catch {
                missing.append(smart.name)
            }
        }
        return (recipes, missing)
    }

    /// The cards on hand that best match a recipe, as the feed draws them.
    func previewRows(
        recipe: FeedRecipeDefinition?,
        evidence: CuratedProfileDefinition,
        limit: Int = 3
    ) async -> [MainFeedRow] {
        guard let runtimePage else {
            return await previewCuratedCards(recipe: recipe, evidence: evidence, limit: limit)
                .enumerated().map { ordinal, card in
                    let drawn = MainFeedCardBridge.value(
                        item: card.item, ordinal: ordinal, presentation: card, band: .card
                    )
                    return MainFeedRow(card: drawn.card, mediaSlot: drawn.mediaSlot, item: card.item)
                }
        }
        let page = runtimePage()
        let effective = FeedRecipeResolver.effectiveProfile(recipe: recipe, evidence: evidence)
        return Self.bestMatches(
            page,
            multipliers: await sourceMultipliers(for: page.map(\.item), profile: effective),
            limit: limit,
            item: \.item
        )
    }

    /// Only the sources of the cards on hand, and away from the main actor: reading one source's
    /// description costs most of a millisecond, and the catalogue holds tens of thousands.
    private func sourceMultipliers(
        for items: [FeedItem], profile: CuratedProfileDefinition
    ) async -> [String: Double] {
        let sources = Set(items.map(\.sourceURL)).compactMap { store.registry.source(forURL: $0) }
        return await Task.detached(priority: .userInitiated) {
            CuratedPreferenceEngine.sourceMultipliers(sources: sources, profile: profile)
        }.value
    }

    /// A recipe that weighs nothing takes the page as it comes; any other keeps what it raises.
    private static func bestMatches<Card>(
        _ cards: [Card], multipliers: [String: Double], limit: Int, item: (Card) -> FeedItem
    ) -> [Card] {
        guard !multipliers.isEmpty else { return Array(cards.prefix(limit)) }
        return cards
            .map { ($0, multipliers[item($0).sourceURL] ?? 1.0) }
            .filter { $0.1 > 1.0 }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    /// Returns fully prepared feed cards for the Composer preview zone.
    /// Uses the recipe+evidence merge, scores via sourceMultipliers,
    /// and resolves card presentations (image + layout) before returning.
    /// Cancellable — check Task.isCancelled between stages.
    func previewCuratedCards(
        recipe: FeedRecipeDefinition?,
        evidence: CuratedProfileDefinition,
        limit: Int = 3
    ) async -> [FeedCardPresentation] {
        let effective = FeedRecipeResolver.effectiveProfile(
            recipe: recipe,
            evidence: evidence
        )

        let candidates = Self.bestMatches(
            items,
            multipliers: await sourceMultipliers(for: items, profile: effective),
            limit: limit * 2,
            item: { $0 }
        )

        guard !candidates.isEmpty else { return [] }
        guard !Task.isCancelled else { return [] }

        // Resolve presentations in parallel
        return await withTaskGroup(
            of: (Int, FeedCardPresentation?).self
        ) { group in
            for (index, item) in candidates.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, nil) }
                    let presentation = await Self.resolvePresentation(for: item)
                    return (index, presentation)
                }
            }

            var results: [(Int, FeedCardPresentation)] = []
            for await (index, presentation) in group {
                if let presentation {
                    results.append((index, presentation))
                }
            }

            return results
                .sorted { $0.0 < $1.0 }
                .prefix(limit)
                .map { $0.1 }
        }
    }

    /// Resolve a single card presentation — mirrors CollectionManagementView pattern.
    private nonisolated static func resolvePresentation(
        for item: FeedItem
    ) async -> FeedCardPresentation {
        let imageURL = item.imageURL.flatMap(URL.init(string:))
        let articleURL = URL(string: item.url)

        let media: ResolvedCardMedia
        if let resolvedImage = await ImageLoader.resolveImage(
            url: imageURL,
            articleURL: articleURL
        ) {
            media = .image(resolvedImage)
        } else if imageURL != nil || articleURL != nil {
            media = .placeholder
        } else {
            media = .none
        }

        let layout: FeedCardLayout
        switch media {
        case .image: layout = .hero
        case .placeholder: layout = .hero
        case .none: layout = .textOnly
        }

        return FeedCardPresentation(
            item: item,
            media: media,
            layout: layout,
            isRead: false,
            isBookmarked: false
        )
    }

    func curatedFeed(id: Int64) async throws -> CuratedFeed? {
        try await store.curatedFeed(id: id)
    }

    /// A recipe that arrives from outside does not adjust itself until the reader asks for it.
    @discardableResult
    func createCuratedFeed(
        _ recipe: FeedRecipe, adjustsFromOpens: Bool = false, history: OpenHistory = OpenHistory()
    ) async throws -> CuratedFeed {
        try await store.createCuratedFeed(recipe, adjustsFromOpens: adjustsFromOpens, history: history)
    }

    @discardableResult
    func updateCuratedFeed(
        id: Int64, from loaded: FeedRecipe, to edited: FeedRecipe, adjustsFromOpens: Bool
    ) async throws -> CuratedFeed {
        try await store.updateCuratedFeed(id: id, from: loaded, to: edited, adjustsFromOpens: adjustsFromOpens)
    }

    func deleteCuratedFeed(id: Int64) async throws {
        try await store.deleteCuratedFeed(id: id)
    }

    struct SmartPreviewRequest: Hashable {
        let definition: SmartFeedDefinition
        let catalogue: UInt64
        let enablement: UInt64
    }

    func smartPreviewRequest(terms: [SearchTerm]) -> SmartPreviewRequest {
        let definition = store.makeSmartFeedDefinition(expression: SearchExpression(terms: terms),
                                                       includeSources: true, includeContents: false)
        return SmartPreviewRequest(definition: definition, catalogue: store.registry.sourceRevision,
                                   enablement: store.registry.enablementRevision)
    }

    func smartSourcePreview(_ request: SmartPreviewRequest) async throws -> SmartFeedFilterReport {
        try await store.smartSourcePreview(request.definition)
    }

    func smartCollectionSources(id: Int64) async throws -> [SourceReference] {
        try await store.smartCollectionSources(id: id)
    }

    func loadSmartFeeds() async throws -> [SmartFeed] {
        try await store.allSmartFeeds()
    }

    @discardableResult
    func createSmartFeed(
        name: String,
        query: String,
        includeSources: Bool,
        includeContents: Bool
    ) async throws -> SmartFeed {
        let smartFeed = try await store.createSmartFeed(
            name: name,
            query: query,
            includeSources: includeSources,
            includeContents: includeContents
        )
        SmartFeedBackgroundScheduler.shared.schedule()
        return smartFeed
    }

    @discardableResult
    func createSmartFeed(
        name: String,
        terms: [SearchTerm],
        includeSources: Bool,
        includeContents: Bool
    ) async throws -> SmartFeed {
        let smartFeed = try await store.createSmartFeed(
            name: name,
            expression: SearchExpression(terms: terms),
            includeSources: includeSources,
            includeContents: includeContents
        )
        SmartFeedBackgroundScheduler.shared.schedule()
        return smartFeed
    }

    func deleteSmartFeed(id: Int64) async throws {
        try await store.deleteSmartFeed(id: id)
    }

    func setActivityState(_ state: FeedActivityState) {
        store.setActivityState(state)
    }

    /// One bounded background demand, served by the engine that runs the feed in this process.
    func runBackgroundRefresh(_ demand: BackgroundRefreshDemand) async -> BackgroundRefreshDemandReport {
        if let owner = RuntimeAcquisitionProvider.owner {
            if let smart = await store.refreshDueSmartFeeds(demand) { return smart }
            return await owner.runBackgroundMaintenance(demand)
        }
        return await store.runBackgroundRefreshDemand(demand)
    }

    // MARK: - Legacy Global Feeds (kept for backward compat)

    func toggleSource(_ sourceURL: String) { store.toggleSource(sourceURL) }
    /// True if the region is not explicitly disabled. Partial (disabled but
    /// some sources overridden) still counts as disabled from the user's POV.
    func isRegionEnabled(_ region: String) -> Bool { store.registry.status(of: SourceRegistry.regionKey(region)) == .on }
    func isSourceEnabled(_ url: String) -> Bool { store.registry.isSourceEnabled(url) }

    func activeCount(for key: String) -> Int { store.registry.activeCount(for: key) }
    func toggleCategory(_ category: String) { store.toggleCategory(category) }
    func setCategoryEnabled(_ category: String, enabled: Bool) {
        store.setCategoryEnabled(category, enabled: enabled)
    }
    /// True if the category is not explicitly disabled.
    func isCategoryEnabled(_ category: String) -> Bool { store.registry.status(of: SourceRegistry.categoryKey(category)) == .on }
    var isAnyCountryEnabled: Bool { store.registry.isAnyCountryEnabled }
    /// True when at least one topic region (or legacy global) is enabled.
    /// A partial state (some on, some off) still returns true — the toggle
    /// will turn everything off.  Use `globalFeedsStatus` for the three-way
    /// ON / OFF / PARTIAL distinction in UI.
    var isGlobalFeedsEnabled: Bool {
        let topicRegions = store.registry.allTopicRegions
        if !topicRegions.isEmpty {
            return topicRegions.contains { store.registry.status(of: SourceRegistry.regionKey($0)) == .on }
        }
        return store.registry.status(of: SourceRegistry.regionKey("global")) == .on
    }

    func markAsSeen(_ itemID: String) { store.markAsSeen(itemID) }
    func markAsRead(_ itemID: String) { store.markAsRead(itemID) }
    func markAsClicked(_ itemID: String) { store.markAsClicked(itemID) }
    func markAsClicked(_ item: FeedItem) { store.markAsClicked(item) }
    func learn(fromOpening item: FeedItem) async { await store.learnCuratedPreference(from: item) }
    func markAsUnread(_ itemID: String) { store.markAsUnread(itemID) }
    func isRead(_ itemID: String) -> Bool { store.readItemIDs.contains(itemID) }

    // MARK: - Bookmark Lists

    /// The legacy store that owns `user.sqlite` and the content database a bookmark is read from.
    ///
    /// Exposed for the runtime's durable user-state port: a bookmark taken on a runtime card has to land
    /// in the same two databases the app's own bookmark surface reads, and those databases are this
    /// store's (`RuntimeCardUserActions`). Nothing else about the store becomes public here.
    var bookmarkStore: BookmarkStore { store.bookmarkStore }

    func loadBookmarkLists() async throws -> [BookmarkList] {
        try await store.allBookmarkLists()
    }

    func loadBookmarkedItems(listID: Int64) async throws -> [FeedItem] {
        try await store.bookmarkedItems(listID: listID)
    }

    func toggleBookmark(_ itemID: String, listID: Int64? = nil) {
        let openBox = selectedBookmarkListID
        Task {
            try? await store.toggleBookmark(itemID: itemID, listID: listID ?? openBox)
            await refreshBookmarkState()
        }
    }

    var preferredBookmarkListID: Int64? {
        get { store.preferredBookmarkListID }
        set { store.preferredBookmarkListID = newValue }
    }

    /// Cached bookmark lists for context menus — loaded at startup, refreshed on changes.
    var bookmarkLists: [BookmarkList] = []

    func refreshBookmarkLists() async {
        do { bookmarkLists = try await store.allBookmarkLists() }
        catch {}
    }

    @discardableResult
    func createBookmarkList(name: String) async throws -> Int64 {
        try await store.createBookmarkList(name: name)
    }

    func renameBookmarkList(_ id: Int64, name: String) async throws {
        try await store.renameBookmarkList(id, name: name)
    }

    func reorderBookmarkList(_ id: Int64, sortOrder: Int) async throws {
        try await store.reorderBookmarkList(id, sortOrder: sortOrder)
    }

    func deleteBookmarkList(_ id: Int64) async throws {
        try await store.deleteBookmarkList(id)
    }

    func toggleSearchActive(listID: Int64) async throws {
        try await store.toggleSearchActive(listID: listID)
        await refreshActiveSearchState()
    }

    /// Whether any persistent search is currently active.
    private(set) var hasActiveSearches = false

    /// Items from active saved searches
    /// so the two features don't compete for the same state.
    private(set) var activeSearchItems: [FeedItem] = []

    private func refreshActiveSearchState() async {
        do {
            let searches = try await store.activeSearches()
            hasActiveSearches = !searches.isEmpty
            if hasActiveSearches {
                activeSearchItems = try await store.compositeSearchFeed()
            } else {
                activeSearchItems = []
            }
        } catch {
            hasActiveSearches = false
            activeSearchItems = []
        }
    }

    func markAllAsRead() {
        store.markAllAsRead(items.map(\.id))
    }

    func shakeToRefresh() {
        clearSubmittedSearch()
        store.shakeToRefresh()
    }

    func pullToRefresh() async {
        clearSubmittedSearch()
        store.shakeToRefresh()
        // `shakeToRefresh` owns a guarded async flush/fetch pipeline. Keep the
        // system refresh indicator visible long enough for the first publish.
        try? await Task.sleep(for: .milliseconds(450))
    }

    func emergencyTrim() { store.emergencyTrim() }

    var reservoirCount: Int { store.reservoirCount }
    /// The page is at the end of what this composition has — the surface draws its footer for this.
    var hasReachedTheEnd: Bool { store.hasReachedTheEnd }
    var lastRefreshDate: Date? { store.lastRefreshDate }

    // MARK: - Source helpers

    func source(forURL url: String) -> FeedSource? { store.registry.source(forURL: url) }

    /// Where the reader can read about this item, or nil when neither it nor its source has a page.
    func page(for item: FeedItem) -> FeedItem.Page? {
        item.page(sourceSite: store.registry.source(forURL: item.sourceURL)?.siteURL)
    }

    func sourceReference(for item: FeedItem) -> SourceReference {
        store.sourceReference(for: item)
    }

    func sourceReference(for member: SourceCollectionMember) -> SourceReference {
        store.sourceReference(for: member)
    }

    func sourceContentFromCache(_ source: SourceReference) async -> [FeedItem] {
        await store.sourceContentFromCache(source)
    }

    func loadSourceContent(_ source: SourceReference) async -> SourceContentResult {
        await store.loadSourceContent(source)
    }

    func loadSourceCollections() async throws -> [SourceCollection] {
        try await store.allSourceCollections()
    }

    @discardableResult
    func createSourceCollection(name: String, sources: [SourceReference] = []) async throws -> Int64 {
        try await store.createSourceCollection(name: name, sources: sources)
    }

    func renameSourceCollection(id: Int64, name: String) async throws {
        try await store.renameSourceCollection(id: id, name: name)
    }

    func deleteSourceCollection(id: Int64) async throws {
        try await store.deleteSourceCollection(id: id)
    }

    func reorderSourceCollections(ids: [Int64]) async throws {
        try await store.reorderSourceCollections(ids: ids)
    }

    func sourceCollectionMembers(collectionID: Int64) async throws -> [SourceCollectionMember] {
        try await store.sourceCollectionMembers(collectionID: collectionID)
    }

    func addSource(_ source: SourceReference, toCollectionID id: Int64) async throws {
        try await store.addSource(source, toCollectionID: id)
    }

    @discardableResult
    func addSourceURLs(_ sourceURLs: [String], toCollectionID id: Int64) async throws -> Int {
        try await store.addSourceURLs(sourceURLs, toCollectionID: id)
    }

    func removeSource(_ sourceURL: String, fromCollectionID id: Int64) async throws {
        try await store.removeSource(sourceURL, fromCollectionID: id)
    }

    func reorderSourceCollectionMembers(collectionID: Int64, sourceURLs: [String]) async throws {
        try await store.reorderSourceCollectionMembers(collectionID: collectionID, sourceURLs: sourceURLs)
    }

    func sourceCollectionIDs(containing sourceURL: String) async throws -> Set<Int64> {
        try await store.sourceCollectionIDs(containing: sourceURL)
    }

    func loadSourceCollectionContent(collectionID: Int64) async throws -> SourceCollectionContentResult {
        try await store.loadSourceCollectionContent(collectionID: collectionID)
    }

    // MARK: - Import Pipeline

    var importPipeline = ImportPipeline()

    /// Sources join the reader's list in one way, whatever they came from.
    private func add(_ sources: [FeedSource]) async {
        guard !sources.isEmpty else { return }
        let back = removedSourceURLs.intersection(sources.map { OPMLParser.normalizeURL($0.url) })
        if !back.isEmpty { keepRemoved(removedSourceURLs.subtracting(back)) }
        store.registry.append(sources)
        persist(sources)
        await addedSourcesChanged()
        await fetchAndReloadAfterImport(sources)
    }

    private func addedSourcesChanged() async {
        await TaxonomyStore.shared.build(
            from: store.registry.sources,
            sharedCountrySourceURLs: store.registry.sharedCountrySourceURLs
        )
    }

    /// The sources the reader brought, which are the ones the reader can take away.
    var addedSources: [FeedSource] { store.registry.addedSources }

    /// Taken away by the reader: their cards leave the page on screen, and those stored do not come back at the
    /// next launch.
    var removedSourceURLs: Set<String> { store.removedSourceURLs }

    private func keepRemoved(_ urls: Set<String>) {
        store.removedSourceURLs = urls
        do {
            try store.userRepo.saveRemovedSourceURLs(urls)
        } catch {
            Log.import_.error("Failed to persist removed sources: \(error)")
        }
    }

    func removeAddedSource(_ sourceURL: String) async {
        let identity = OPMLParser.normalizeURL(sourceURL)
        guard addedSources.contains(where: { OPMLParser.normalizeURL($0.url) == identity }) else { return }
        do {
            try store.userRepo.removeImportedSource(sourceURL)
        } catch {
            Log.import_.error("Failed to remove an imported source: \(error)")
        }
        // Off is a mark kept by address: added again, the source must not come back turned off.
        if !store.registry.isSourceEnabled(sourceURL) { store.registry.toggleSource(sourceURL) }
        keepRemoved(removedSourceURLs.union([identity]))
        await store.registry.remove(normalizedURL: identity)
        await addedSourcesChanged()
    }

    /// Import feed URLs (paste, share sheet, etc.) with full validation.
    /// Returns ImportResult for UI feedback.
    func importFeeds(urls: [String], category: String = "Imported") async -> ImportResult {
        // P0-01: Identity for dedup uses normalizeURL; requestURL preserves
        // authorization/signed parameters for fetching. existingURLs tracks
        // canonical identities of sources already in the registry.
        let existingURLs = store.registry.knownURLs

        let (result, sources) = await importPipeline.ingest(
            urls: urls, category: category, existingURLs: existingURLs
        )
        await add(sources)
        return result
    }

    /// Import from OPML file data (file picker, AirDrop).
    func importOPML(data: Data, fileName: String, validate: Bool = false) async -> ImportResult {
        let existingURLs = store.registry.knownURLs
        let (result, sources) = await importPipeline.ingest(
            opmlData: data, fileName: fileName, existingURLs: existingURLs, validate: validate
        )
        await add(sources)
        return result
    }

    /// Imports the OPML file the reader picked or opened with the app, and says what came of it.
    func importFile(_ url: URL) async -> String {
        // A file outside the app is readable only while its access is open; one handed to the app needs none.
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? await ImportFileStore().read(url: url) else {
            return String(localized: "Could not import feed")
        }
        let result = await importOPML(data: data, fileName: url.deletingPathExtension().lastPathComponent)
        if result.importedCount > 0 { return String(localized: "\(result.importedCount) imported") }
        return result.duplicateCount > 0
            ? String(localized: "\(result.duplicateCount) already in Sources")
            : String(localized: "Could not import feed")
    }

    /// Import from a remote OPML URL.
    func importOPML(url: URL, validate: Bool = false) async -> ImportResult? {
        let existingURLs = store.registry.knownURLs
        guard let (result, sources) = await importPipeline.ingest(
            opmlURL: url, existingURLs: existingURLs, validate: validate
        ) else { return nil }
        await add(sources)
        return result
    }

    /// After importing new sources: fetch their content immediately and reload the feed.
    private func fetchAndReloadAfterImport(_ sources: [FeedSource]) async {
        // The runtime watches the registry these sources just joined, and asks them first.
        guard !LegacyAcquisitionGate.isClosed else { return }
        let batch = Array(sources.prefix(20))  // Cap first fetch to 20 sources
        // P5: imported endpoints are a demand like any other; the reload below still runs unconditionally.
        let grant = store.claimSourceDemand(batch.map(\.url), purpose: .importRefresh)
        let grantedURLs = Set(grant.led)
        let grantedBatch = batch.filter {
            grantedURLs.contains(OPMLParser.normalizeURL($0.url))
        }
        if !grantedBatch.isEmpty {
            let result = await store.fetcher.fetchAll(grantedBatch, maxConcurrent: 5)
            store.finishSourceDemand(grant, outcomes: result.sourceOutcomes)
            let actualNew = await store.persistFetchedItems(result.items)
            if !actualNew.isEmpty {
                store.throttledReservoirAppend(actualNew)
            }
        }
        // Force reload to show new content
        store.setFilter(
            region: store.activeRegion,
            nodeIDs: store.activeNodeIDs,
            type: store.activeContentType,
            languages: store.activeLanguages
        )
    }

    /// P0-04: Persist imported sources into user.sqlite instead of a fragile
    /// standalone JSON file. The SQLite store shares the transaction, migration,
    /// backup, and conflict rules used for all other user state.
    ///
    /// The legacy `imported_sources.json` is deliberately NOT deleted here.
    /// `migrateImportedSourcesFromJSONIfNeeded()` owns that file: it commits the
    /// rows and the completion marker in one transaction and removes the file
    /// only after that commit.
    private func persist(_ sources: [FeedSource]) {
        let added = Set(store.registry.addedSources.map(\.id))
        do {
            try store.userRepo.saveImportedSources(sources.filter { added.contains($0.id) })
        } catch {
            Log.import_.error("Failed to persist imported sources: \(error)")
        }
    }

    func regionFeeds(for regionPath: String) -> [FeedSource] {
        store.registry.sources
            .filter { $0.region == regionPath }
            .sorted { $0.category < $1.category || ($0.category == $1.category && $0.title < $1.title) }
    }

    func countryFeeds(for region: String) -> [FeedSource] {
        regionFeeds(for: region)
    }

    func subRegions(for countryRegion: String) -> [String] {
        let prefix = "\(countryRegion)/"
        return store.registry.sources
            .map(\.region)
            .filter { $0.hasPrefix(prefix) }
            .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            .sorted()
    }
}
