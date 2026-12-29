import FeedDomain
import SwiftUI
import UIKit

struct FeedScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(FeedLoader.self) private var loader
    /// The launch's runtime: which mode is running, and the observations/intents this screen may
    /// produce (PR-13). The mode is fixed at launch, so nothing here re-decides it.
    @Environment(MainFeedRuntime.self) private var runtime
    @State private var articleItem: FeedItem?
    /// The last item the viewport observation saw, in the page's own order. It is what the persisted
    /// scroll position is written from (the card identity of ADR-001 is carried by the legacy id until
    /// the runtime allocates one — PR-14).
    @State private var lastVisibleItemID: String?
    /// Uncommitted text in the field. It does not trigger a search until Return
    /// or the add button turns it into a tag.
    @State private var searchText = ""
    @State private var searchTerms: [SearchTerm] = []
    /// The terms on screen were also sent to the sources.
    @State private var searchIsOnline = false
    @State private var isSearching = false
    @State private var selectedSource: SourceReference?
    @State private var sourceToCollect: SourceReference?
    @FocusState private var searchFocused: Bool
    @State private var showsEverySource = false
    @State private var showSettings = false
    @State private var showSources = false
    @State private var showFilters = false
    @State private var showBookmarks = false
    @State private var showAddFeed = false
    @State private var addFeedCollectionID: Int64?
    @State private var addFeedCollectionName: String?
    @State private var showCollections = false
    @State private var showExport = false
    @State private var showCollectionExport = false
    @State private var showCollectionImporter = false
    @State private var showCreateCollectionPrompt = false
    @State private var createCollectionName = ""
    @State private var pendingCollectionSources: [SourceReference] = []
    @State private var showCreateSmartFeedPrompt = false
    @State private var createSmartFeedName = ""
    @State private var savingSmartFeed = false
    @State private var sourcePreview: SmartFeedFilterReport?
    @State private var showDeleteSmartFeedConfirmation = false
    @State private var showCuratedOnboarding = false
    @State private var showCuratedInspector = false
    @State private var showDeleteCuratedFeedConfirmation = false
    /// The recipe about to leave, while the reader is told what it does not carry.
    @State private var recipeToExport: RecipeToExport?
    @State private var showCatalogExplore = false
    @State private var showToast = false
    @State private var toastMessage = ""
    @State private var toastIcon = "checkmark"
    @State private var headerHeight: CGFloat = 48
    @State private var filterLensHeight: CGFloat = 38
    /// The room the page leaves for the filter bar above its first card.
    @State private var filterLensInset: CGFloat = 0
    @State private var searchControlsHeight: CGFloat = 92
    @State private var filterLensExpanded = true
    @State private var lastScrollOffset: CGFloat = 0
    @State private var filterLensCollapseTask: Task<Void, Never>?
    @State private var engine = CircadianEngine.shared
    @AppStorage("showDebugBar") private var showDebugBar = false
    private var debugBarEnabled: Bool {
        #if DEBUG
        showDebugBar
        #else
        false
        #endif
    }
    @AppStorage("nightMode") private var nightMode = false
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    @AppStorage("lastScrollItemID") private var lastScrollItemID = ""
    @AppStorage("filterLensDismissedSignature") private var filterLensDismissedSignature = ""
    @AppStorage("searchIncludesSources") private var searchIncludesSources = true
    @AppStorage("searchIncludesContents") private var searchIncludesContents = true
    @State private var scrollTargetID: String? = nil
    @State private var onScreen = StoriesOnScreen()
    /// True once the user has actually scrolled the feed. Gates the one-shot
    /// cold-start position restore so it can never yank a user who already
    /// started reading. (Feed is sacred: it doesn't move on its own.)
    @State private var userHasScrolled = false
    @State private var didRestoreScroll = false
    @State private var didRecordFirstScreen = false
    @State private var didRecordFirstUsefulContent = false
    @State private var player = AudioPlayerManager.shared

    /// The empty surface for a selection the runtime does not own, from the legacy page's own state:
    /// preset and taxonomy filters, whether a filtered composition is in flight, and what the page has
    /// actually fetched so far. It is only read by `legacyFeedContent`; the surface the session owns
    /// states its empty variant itself (`MainFeedSessionSurface.empty`), because the snapshot carries no
    /// filters and the runtime's own acquisition counters are not part of it.
    private var emptyMode: FeedEmptyMode {
        let activeTopic = (loader.activePreset.isSmartFeed || loader.activePreset.isCuratedFeed)
            ? loader.activePreset.displayName
            : loader.selectedNodeNames.joined(separator: ", ")
        if loader.sources.isEmpty || (!loader.isGlobalFeedsEnabled && !loader.isAnyCountryEnabled) {
            return .noSourcesEnabled
        }
        if loader.activePreset.isLastClicked, loader.items.isEmpty { return .nothingOpened }
        if loader.hasActiveFilters && loader.items.isEmpty && (loader.loadingState == .refreshing || loader.isUrgentFetching || loader.isPreparingSmartFeedPage) {
            return .fetching(
                topic: activeTopic,
                fetched: loader.emptyStateFetchedCount,
                total: loader.selectedNodeIDs.reduce(0) { $0 + (TaxonomyStore.shared.node(id: $1)?.feedCount ?? 0) }
            )
        }
        if loader.hasActiveFilters, loader.items.isEmpty, loader.isPreparingFilteredComposition {
            // The composition for this filter is still being fetched and prepared: show the in-progress
            // surface, not an absence. Measured: a type filter with no local content of that type has
            // nothing for several seconds (audio: first pass 0 items, next pass 20), and "no results"
            // there is the user's "empty screens appearing for no reason". A finished empty answer still
            // settles, because the flag clears when the generation's flush completes.
            return .fetching(
                topic: activeTopic,
                fetched: loader.emptyStateFetchedCount,
                total: loader.selectedNodeIDs.reduce(0) { $0 + (TaxonomyStore.shared.node(id: $1)?.feedCount ?? 0) }
            )
        }
        if loader.hasActiveFilters && loader.items.isEmpty && loader.loadingState == .idle {
            return .noResults(topic: activeTopic)
        }
        return .generic
    }

    /// The number of cards the page the reader is on is drawing, in that page's own terms: the session's
    /// published cards for the surface the session owns, the legacy page's items everywhere else.
    ///
    /// It is the subject of the "first useful content" metric.
    private var surfaceContentCount: Int {
        guard runtime.sessionSurface != nil else { return loader.items.count }
        return runtime.presentation.ordinalCount
    }

    private var surfaceHasContent: Bool {
        guard let surface = runtime.sessionSurface else { return !loader.items.isEmpty }
        return surface == .content
    }

    var body: some View {
        screenWithSheets
    }

    private var screenContent: some View {
        ZStack(alignment: .top) {
            // The feed goes on loading behind the welcome, and VoiceOver must not wander into what cannot be seen.
            feedLayers.accessibilityHidden(!hasSeenOnboarding)
            OnboardingTipsView()
        }
    }

    private var feedLayers: some View {
        ZStack(alignment: .top) {
            // Full-bleed feed content with circadian page tint. The 2s period
            // crossfade is scoped to this background only — attaching it higher
            // (screenWithSheets) animated every animatable property in the whole
            // hierarchy. Skipped entirely under Reduce Motion.
            engine.pageBackground
                .ignoresSafeArea()
                .animation(reduceMotion ? nil : .easeInOut(duration: 2.0), value: engine.period)

            if loader.persistenceUnavailable {
                // The store could not be opened: say so once, and do not draw a feed that
                // would look like the reader's data is gone. Nothing is actionable here
                // except relaunching, so no controls are offered.
                ContentUnavailableView(
                    "Your feed data couldn’t be opened",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text("Feedmine couldn’t open its local database. Your saved data has not been deleted. Close and reopen the app. Changes are disabled until the database opens normally.")
                )
                .accessibilityIdentifier("persistent-store-unavailable")
            } else if isSearching {
                unifiedSearchPanel
            } else if let session = runtime.sessionSurface {
                sessionFeedContent(session)
            } else {
                legacyFeedContent
            }

            // Floating compact header, with nothing to do behind the welcome
            if hasSeenOnboarding {
                VStack(spacing: 0) {
                    compactHeader
                    if isSearching { searchBar.transition(.move(edge: .top).combined(with: .opacity)) }
                    Spacer()
                }
            }

            // Shake detector. On the surface the session owns, the refresh is the session's: the legacy
            // store's own refresh is refused by `LegacyAcquisitionGate` in that mode, so the gesture
            // would otherwise do nothing at all.
            ShakeDetector {
                if runtime.sessionSurface != nil {
                    Task { await runtime.refresh() }
                } else {
                    loader.shakeToRefresh()
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)

            // Mini player bar — full-width bottom bar, always on top
            VStack {
                Spacer()
                MiniPlayerBar()
                    .background(.ultraThinMaterial)
            }

            toastOverlay
        }
    }

    /// The feed's content for a selection this launch's runtime owns (plan §17, DoD2).
    ///
    /// Everything the surface says about itself — whether there is a page, whether it is empty, which
    /// empty surface to show — is the session boundary's own statement, and the rows are the session's
    /// snapshots. Nothing here reads the legacy loader: it keeps running in this mode (hydration,
    /// filters, taxonomy, the cached page) but it is not this surface's source of truth, and the page it
    /// holds for this selection is the cached one.
    @ViewBuilder
    private func sessionFeedContent(_ surface: MainFeedSessionSurface) -> some View {
        switch surface {
        case .preparing:
            // The loading chrome on this surface is the runtime's own statement. The legacy startup
            // runway's counters are not read here at all — in this mode the legacy engine's requests are
            // refused by the gate, so those counters are not this launch's acquisition.
            InitialFeedLoadingView(
                session: runtime.sessionLoadingStatement,
                arrivals: runtime.arrivals,
                kinds: runtime.catalogueKinds
            )
        case .content:
            // A refresh in flight does not empty this surface: the session keeps its last snapshot until
            // the next one lands, so the page the reader is on stays until there is a new one.
            feedScrollView(legacyPageFallback: false)
        case .empty(let mode):
            // The empty surface on this selection is the runtime's own statement — the variant the
            // session states plus its acquisition where the legacy wording owed a source count. The
            // legacy loader's counters are not read here at all: in this mode its page is the cached
            // one and its fetches are refused by the gate.
            FeedEmptyStateView(
                mode: mode,
                onRefresh: { await runtime.refresh() },
                session: runtime.sessionEmptyStatement
            )
        }
    }

    /// The feed's content for a selection the runtime does not own: Last clicked, Smart Bookmarks, and the
    /// whole feed when the runtime's database cannot open. It is the old store's own page.
    @ViewBuilder
    private var legacyFeedContent: some View {
        if loader.isSmartFeedLoading {
            InitialFeedLoadingView(
                arrivals: loader.smartFeedArrivals,
                kinds: loader.smartFeedArrivalKinds,
                showsArrivals: true,
                titleOverride: loader.isRefreshingSmartFeed
                    ? String(localized: "Searching for \(loader.activePreset.displayName)…")
                    : nil,
                filterReport: loader.smartFeedFilterReport
            )
        } else {
            switch loader.feedDisplayPhase {
            case .preparing where !loader.items.isEmpty:
                // The store keeps the displayed page while a rebuild runs, and setFilter /
                // manualRefresh both enter `.preparing`. Swapping to the loading screen here
                // would blank a feed the user is already reading; the page stays until the new
                // composition lands.
                feedScrollView(legacyPageFallback: !loader.items.isEmpty)
            case .preparing:
                InitialFeedLoadingView()
            case .ready where loader.items.isEmpty:
                FeedEmptyStateView(mode: emptyMode, contextNote: smartFeedEmptyNote)
            case .ready:
                feedScrollView(legacyPageFallback: !loader.items.isEmpty)
            case .empty where loader.items.isEmpty:
                FeedEmptyStateView(mode: emptyMode, contextNote: smartFeedEmptyNote)
            case .empty:
                feedScrollView(legacyPageFallback: !loader.items.isEmpty)
            case .failed:
                FeedEmptyStateView(mode: .generic)
            }
        }
    }

    private var smartFeedEmptyNote: String? {
        guard loader.activePreset.isSmartFeed, let report = loader.smartFeedFilterReport else { return nil }
        if report.requested > 0 && report.failed == report.requested {
            return String(localized: "No source responded. Try again.") + "\n" + report.chain
        }
        return report.chain
    }

    private var lifecycleObservedScreen: some View {
        screenContent
        .task {
            await startScreen()
        }
        .onAppear { recordFirstScreenMetric() }
        #if INSTRUMENTATION
        .task { await walkReaderJourney() }
        #endif
        .onChange(of: surfaceHasContent) { _, has in
            if has { recordFirstUsefulContentMetric(count: surfaceContentCount) }
        }
        .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
        .onReceive(NotificationCenter.default.publisher(for: .onboardingDidSaveCuratedFeed)) { notification in
            let name = notification.userInfo?["feedName"] as? String ?? String(localized: "Your mix")
            toastMessage = String(localized: "\(name) is ready")
            toastIcon = "slider.horizontal.3"
            withAnimation { showToast = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            handleWillEnterForeground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            loader.emergencyTrim()
        }
    }

    private var searchObservedScreen: some View {
        lifecycleObservedScreen
        .onChange(of: searchTerms) { _, _ in showsEverySource = false }
        .onChange(of: searchIncludesSources) { _, value in
            loader.searchIncludesSources = value
            guard isSearching else { return }
            if !searchTerms.isEmpty {
                loader.submitSearchTerms(searchTerms, online: searchIsOnline)
            }
        }
        .onChange(of: searchIncludesContents) { _, value in
            loader.searchIncludesContents = value
            guard isSearching else { return }
            if !searchTerms.isEmpty {
                loader.submitSearchTerms(searchTerms, online: searchIsOnline)
            }
        }
        .onChange(of: loader.submittedSearchTerms) { _, terms in
            if searchTerms != terms {
                searchTerms = terms
            }
        }
        .onChange(of: filterLensSignature) { _, _ in
            handleFilterLensContentChange()
        }
        .onChange(of: searchFocused) { _, focused in
            if !focused && searchText.isEmpty && searchTerms.isEmpty {
                isSearching = false
            }
        }
    }

    private var observedScreen: some View {
        searchObservedScreen
        .onChange(of: loader.readItemIDs.count) { _, _ in updateBadge() }
        .onChange(of: loader.lastToggleMessage) { _, msg in
            if let msg {
                toastMessage = msg; toastIcon = "antenna.radiowaves.left.and.right"
                withAnimation { showToast = true }
                loader.clearToggleMessage()
            }
        }
        .onChange(of: AssistantRequests.shared.story, initial: true) { _, story in
            guard let story else { return }
            AssistantRequests.shared.story = nil
            articleItem = story
        }
        .onChange(of: AssistantRequests.shared.search, initial: true) { _, term in
            guard let term else { return }
            AssistantRequests.shared.search = nil
            applySearchScopeToLoader()
            isSearching = true
            searchText = term
            commitSearchDraft()
        }
        .onReceive(NotificationCenter.default.publisher(for: .feedImportCompleted)) { notification in
            if let msg = notification.userInfo?["message"] as? String {
                toastMessage = msg; toastIcon = "plus.circle.fill"
                withAnimation { showToast = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSourceView)) { notification in
            guard let feedURL = notification.userInfo?["feedURL"] as? String,
                  !feedURL.isEmpty else { return }
            // Pass the endpoint exactly as the deep link carried it. `SourceReference` keeps it as the
            // fetch URL (signed/authorization query parameters included) and derives the deduplicated
            // identity in `id`; normalising *before* building the reference removed the signature, so an
            // imported source opened from `feedmine://source?url=…` refreshed an endpoint without its
            // credentials.
            selectedSource = SourceReference(
                title: "Source".shown,
                feedURL: feedURL,
                category: "",
                region: "global",
                mediaKind: .text
            )
        }
        .onChange(of: player.lastPlaybackError) { _, error in
            if let error {
                toastMessage = error; toastIcon = "exclamationmark.triangle"
                withAnimation { showToast = true }
                player.clearPlaybackError()
            }
        }
        .onChange(of: loader.networkMonitor.isConnected) { _, connected in
            // Refresh when the network recovers from a known-disconnected
            // state. Gating on wasDisconnected (not just connected) prevents
            // the startup false→true transition from triggering a redundant
            // concurrent fetch on every normal online launch.
            if connected, loader.networkMonitor.wasDisconnected {
                Task { await runtime.readerReturned() }
            }
        }
    }

    private var screenWithSheets: some View {
        observedScreen
        .sheet(item: $articleItem) { item in
            // The other half of the ignored-tap diagnostic (see `FeedItemView`'s tap log): if `card tap` is logged and
            // this is not, the app received the tap and the reader did not present; if both are logged, the reader opened
            // and a test's presentation probe is what failed.
            ArticleReaderView(item: item)
                .onAppear { Log.ui.info("reader presented id=\(item.id)") }
                .onDisappear { Log.ui.info("reader dismissed id=\(item.id)") }
        }
        .sheet(item: $selectedSource) { SourceFeedView(source: $0) }
        .sheet(item: $sourceToCollect) { AddSourceToCollectionSheet(source: $0) }
        .sheet(isPresented: $showSettings) { SettingsSheetView() }
        .sheet(isPresented: $showSources) { SourceManagementView() }
        .sheet(isPresented: $showFilters) { FilterSheetView() }
        .sheet(isPresented: $showBookmarks) { BookmarkBoxesView() }
        .sheet(isPresented: $showAddFeed) {
            AddFeedView(
                targetCollectionID: addFeedCollectionID,
                targetCollectionName: addFeedCollectionName
            )
        }
        .sheet(isPresented: $showCollections) { CollectionManagementView() }
        .sheet(isPresented: $showExport) { ExportView() }
        .modifier(RecipeSheet())
        .fullScreenCover(isPresented: $showCuratedOnboarding) {
            CuratedOnboardingView(
                isFirstRun: false,
                onCancel: { showCuratedOnboarding = false },
                onSaved: { feed in
                    showCuratedOnboarding = false
                    toastMessage = String(localized: "\(feed.name) is ready")
                    toastIcon = "slider.horizontal.3"
                    withAnimation { showToast = true }
                }
            )
        }
        .sheet(isPresented: $showCuratedInspector) {
            if let curatedFeedID = loader.activePreset.curatedFeedID {
                CuratedFeedInspectorView(curatedFeedID: curatedFeedID)
            }
        }
        .sheet(isPresented: $showCollectionExport) {
            if let collectionID = loader.activePreset.collectionID {
                CollectionOPMLExportView(
                    collectionID: collectionID,
                    collectionName: loader.activePreset.displayName
                )
            }
        }
        .sheet(isPresented: $showCatalogExplore) {
            if let databaseURL = FeedEngineCatalogDiagnostics.activeDatabaseURL(),
               let repository = try? SQLiteCatalogRepository(databaseURL: databaseURL, readOnly: true) {
                CatalogExploreView(engine: repository)
            } else {
                ContentUnavailableView(
                    "Catalog unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text("The local catalog could not be opened.")
                )
            }
        }
        .tint(engine.ink)
        .overlay { if nightMode { nightOverlay } }
        .fileImporter(
            isPresented: $showCollectionImporter,
            allowedContentTypes: [.xml, .init(filenameExtension: "opml")!]
        ) { result in
            handleCollectionImport(result)
        }
        .alert("Create collection from filters", isPresented: $showCreateCollectionPrompt) {
            TextField("Collection name", text: $createCollectionName)
            Button("Create") { Task { await createCollectionFromContext() } }
                .disabled(createCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Matching sources that will be added: \(pendingCollectionSources.count)")
        }
        .alert("Save as Smart Bookmark", isPresented: $showCreateSmartFeedPrompt) {
            TextField("Smart Bookmark name", text: $createSmartFeedName)
            Button("Save") { Task { await createSmartFeedFromSearch() } }
                .disabled(createSmartFeedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(smartFeedScopeDescription)
        }
        .alert("Delete Smart Bookmark?", isPresented: $showDeleteSmartFeedConfirmation) {
            Button("Delete", role: .destructive) {
                Task { await deleteActiveSmartFeed() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved search and its cache. It does not delete sources or articles from Feedmine.")
        }
        .alert("Delete Curated Feed?", isPresented: $showDeleteCuratedFeedConfirmation) {
            Button("Delete", role: .destructive) {
                Task { await deleteActiveCuratedFeed() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes its preference profile. Sources and articles stay in Feedmine.")
        }
        .alert(
            "About this recipe",
            isPresented: Binding(get: { recipeToExport != nil }, set: { if !$0 { recipeToExport = nil } }),
            presenting: recipeToExport
        ) { export in
            Button(export.isCopy ? "Copy recipe" : "Export recipe") {
                // The alert has to be gone: nothing can be presented over one that is leaving.
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    hand(export)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { export in
            Text(verbatim: export.notes.joined(separator: "\n"))
        }
        .onDisappear {
            filterLensCollapseTask?.cancel()
        }
    }

    private var hasFilterLensContent: Bool {
        loader.activeFilterCount > 0
    }

    private var isFilterLensDismissedForCurrentSelection: Bool {
        hasFilterLensContent
            && !filterLensSignature.isEmpty
            && filterLensDismissedSignature == filterLensSignature
    }

    private var isFilterLensVisible: Bool {
        !isSearching && hasFilterLensContent && filterLensExpanded && !isFilterLensDismissedForCurrentSelection
    }

    private var feedTopPadding: CGFloat {
        max(48, headerHeight)
            + (isSearching ? searchControlsHeight : filterLensInset)
    }

    /// How far down the page still counts as its top, where the bar always shows in the room kept for it.
    private static let topOfPage: CGFloat = 24

    /// The bar comes and goes with the scroll's direction, over the cards. Its room at the top does not: it lasts
    /// as long as there are filters to show, because giving or taking it moves every card under the reader's finger.
    private func fitFilterLens() {
        guard lastScrollOffset <= Self.topOfPage else { return }
        let hasRoom = !isSearching && hasFilterLensContent && !isFilterLensDismissedForCurrentSelection
        let inset = hasRoom ? filterLensHeight : 0
        guard inset != filterLensInset else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9)) {
            filterLensInset = inset
        }
    }

    private var filterLensSignature: String {
        guard hasFilterLensContent else { return "" }
        // Every input the lens draws from belongs in this signature: `onChange(of: filterLensSignature)`
        // compares it to decide whether the lens must be re-presented, so a signature that omits an
        // input keeps the bar hidden for a selection the reader has not dismissed. Computing it inline
        // also keeps the render getter free of `@State` mutations.
        var parts: [String] = []
        parts.append(loader.activePreset.displayName)
        parts.append(loader.selectedRegion ?? "")
        parts.append(loader.selectedContentType.rawValue)
        parts.append(loader.selectedNodeIDs.sorted().joined(separator: ","))
        parts.append(loader.selectedLanguages.sorted().joined(separator: ","))
        parts.append(loader.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        return parts.joined(separator: "|")
    }

    // MARK: - Compact Header

    private var compactHeader: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 0)
                CompactErrorBanner()
                HStack(spacing: 8) {
                    if debugBarEnabled {
                        CompactDebugInfo()
                    } else {
                        FeedStatusChip()
                    }

                    Spacer()

                    HStack(spacing: 4) {
                        Button {
                            if isSearching {
                                closeSearch()
                            } else {
                                applySearchScopeToLoader()
                                withAnimation(.easeInOut(duration: 0.3)) { isSearching = true }
                                searchFocused = true
                            }
                        } label: {
                            Image(systemName: isSearching ? "magnifyingglass.circle.fill" : "magnifyingglass")
                                .headerButtonStyle(accent: engine.ink)
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .accessibilityLabel("Search")
                        .accessibilityIdentifier("search-button")
                        Button {
                            let impact = UIImpactFeedbackGenerator(style: .light)
                            impact.impactOccurred()
                            showBookmarks = true
                        } label: {
                            Image(systemName: loader.selectedBookmarkListID != nil ? "bookmark.fill" : "bookmark")
                                .headerButtonStyle(accent: engine.ink)
                        }
                        .accessibilityLabel("Bookmark Boxes")
                        .accessibilityIdentifier("bookmark-boxes-button")
                        .overlay(alignment: .topTrailing) {
                            if loader.selectedBookmarkListID != nil {
                                Circle().fill(engine.accent).frame(width: 6, height: 6)
                            }
                        }
                        filterButton
                        if debugBarEnabled {
                            Button {
                                showCatalogExplore = true
                            } label: {
                                Image(systemName: "books.vertical")
                                    .headerButtonStyle(accent: engine.ink)
                            }
                            .accessibilityLabel("Explore Catalog")
                        }
                        Menu {
                            Button {
                                showCuratedOnboarding = true
                            } label: {
                                Label("Create Curated Feed", systemImage: "wand.and.stars")
                            }
                            RecipeActions()
                            if loader.activePreset.isCuratedFeed {
                                Button {
                                    showCuratedInspector = true
                                } label: {
                                    Label("Open Curated Feed hood", systemImage: "slider.horizontal.3")
                                }
                                recipeButtons
                                Button(role: .destructive) {
                                    showDeleteCuratedFeedConfirmation = true
                                } label: {
                                    Label("Delete Curated Feed", systemImage: "trash")
                                }
                            }
                            Divider()
                            if shouldOfferCreateSmartFeed {
                                Button { prepareSmartFeedFromSearch() } label: {
                                    Label(
                                        "Save as Smart Bookmark",
                                        systemImage: "sparkles.rectangle.stack"
                                    )
                                }
                            }
                            if shouldOfferCreateCollection {
                                Button { Task { await prepareCollectionFromContext() } } label: {
                                    Label("Collect these sources", systemImage: "folder.badge.plus")
                                }
                            }
                            if let collectionID = loader.activePreset.collectionID {
                                Button { showCollectionExport = true } label: {
                                    Label("Export collection", systemImage: "square.and.arrow.up")
                                }
                                Button { showCollectionImporter = true } label: {
                                    Label("Import to collection", systemImage: "square.and.arrow.down")
                                }
                                Button {
                                    addFeedCollectionID = collectionID
                                    addFeedCollectionName = loader.activePreset.displayName
                                    showAddFeed = true
                                } label: {
                                    Label("Add feed to collection", systemImage: "link.badge.plus")
                                }
                                Divider()
                            }
                            if loader.activePreset.isSmartFeed {
                                recipeButtons
                                Button(role: .destructive) {
                                    showDeleteSmartFeedConfirmation = true
                                } label: {
                                    Label("Delete Smart Bookmark", systemImage: "trash")
                                }
                                Divider()
                            }
                            Button {
                                addFeedCollectionID = nil
                                addFeedCollectionName = nil
                                showAddFeed = true
                            } label: {
                                Label("Add Feed", systemImage: "plus.circle")
                            }
                            Button { showExport = true } label: {
                                Label("Export", systemImage: "square.and.arrow.up")
                            }
                            Button { showCollections = true } label: {
                                Label("Source Collections", systemImage: "rectangle.stack.fill")
                            }
                            Button { showSources = true } label: {
                                Label("Sources", systemImage: "antenna.radiowaves.left.and.right")
                            }
                            Button { showSettings = true } label: {
                                Label("Settings", systemImage: "gearshape")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .headerButtonStyle(accent: engine.ink)
                        }
                        .accessibilityLabel("More")
                        .accessibilityIdentifier("more-menu")
                    }
                }
                // A bar of fixed height, like the system's own: larger, its words break and its symbols are cut.
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                // Opaque: a dark photo passing behind a translucent bar made its text unreadable.
                .background(engine.pageBackground)
                .overlay(alignment: .bottom) {
                    Divider().opacity(0.3)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
            // The filter bar slides in from behind. In front, it crossed the buttons on its way down and took the
            // taps meant for them: about one in four on Filters just after the cards arrived.
            .zIndex(1)

            if isFilterLensVisible {
                FilterLensBar {
                    dismissFilterLensForCurrentSelection()
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { filterLensHeight = $0; fitFilterLens() }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onChange(of: isFilterLensVisible, initial: true) { fitFilterLens() }
    }

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.quiet)
                TextField("Search sources, podcasts and stories", text: $searchText)
                    .focused($searchFocused)
                    .accessibilityIdentifier("unified-search-field")
                    // Names of sources in any language: the keyboard turned "Astronomia" into "Astronomic".
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .textFieldStyle(.plain)
                    .submitLabel(.search)
                    .onSubmit { commitSearchDraft() }
                Button("Cancel") {
                    closeSearch()
                }
                .font(.caption).foregroundStyle(engine.ink)
            }

            HStack(spacing: 18) {
                searchScopeButton(
                    title: "Sources".shown,
                    isOn: $searchIncludesSources,
                    accessibilityID: "search-sources-toggle"
                )
                searchScopeButton(
                    title: "Articles".shown,
                    isOn: $searchIncludesContents,
                    accessibilityID: "search-contents-toggle"
                )
                Spacer()
            }
            .font(.caption.weight(.medium))

            if !searchTerms.isEmpty {
                SearchProgressLine(accent: engine.ink, onFollow: { Task { await followSearch() } })
                    .disabled(savingSmartFeed)
                let request = searchIncludesSources && !searchIncludesContents
                    ? loader.smartPreviewRequest(terms: searchTerms) : nil
                Text(smartFeedScopeDescription)
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("smart-feed-scope")
                    .task(id: request) {
                        sourcePreview = nil
                        guard let request, request.definition.searchExpression.canSearch else { return }
                        do {
                            try await Task.sleep(for: .milliseconds(350))
                            let preview = try await loader.smartSourcePreview(request)
                            try Task.checkCancellation()
                            sourcePreview = preview
                        } catch { /* A changed draft replaces this preview. */ }
                    }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 8)
        .onAppear {
            if !searchIncludesSources && !searchIncludesContents { searchIncludesContents = true }
            searchFocused = searchTerms.isEmpty
        }
        .task(id: searchText) { await searchWhileTyping() }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { searchControlsHeight = $0 }
    }

    private var smartFeedScopeDescription: String {
        if !searchIncludesContents {
            if let preview = sourcePreview, preview.term == SearchExpression(terms: searchTerms).displayQuery {
                let summary = String(localized: "Follow all posts from \(preview.remainingSources) of \(preview.termSources) matching sources.")
                if let step = preview.blockingStep { return summary + " " + String(localized: "Limited by \(step.label).") }
                return summary
            }
            return String(localized: "Follow every post from matching sources.")
        }
        if !searchIncludesSources { return String(localized: "Follow only articles matching your search.") }
        return String(localized: "Follow matching articles and all posts from sources dedicated to this topic.")
    }

    private func searchScopeButton(
        title: String,
        isOn: Binding<Bool>,
        accessibilityID: String
    ) -> some View {
        Button {
            guard !isOn.wrappedValue || (searchIncludesSources && searchIncludesContents) else { return }
            isOn.wrappedValue.toggle()
        } label: {
            Label(
                title,
                systemImage: isOn.wrappedValue ? "checkmark.square.fill" : "square"
            )
            .foregroundStyle(isOn.wrappedValue ? engine.ink : Color.quiet)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
        .accessibilityValue(isOn.wrappedValue ? "selected" : "not selected")
    }

    private static let foldedSources = 5

    private var unifiedSearchPanel: some View {
        let results = loader.unifiedSearchResults
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if searchTerms.isEmpty {
                    SearchGuide(accent: engine.ink)
                }

                if !results.sources.isEmpty {
                    searchSectionHeader("Sources", count: results.sources.count, icon: "antenna.radiowaves.left.and.right")
                    // What was found in the texts comes after the sources: a long list would bury it.
                    let isFolded = !showsEverySource && searchIncludesContents
                        && results.sources.count > Self.foldedSources
                    ForEach(isFolded ? Array(results.sources.prefix(Self.foldedSources)) : results.sources) { source in
                        Button {
                            searchFocused = false
                            selectedSource = source.sourceReference
                        } label: {
                            SourceSearchRow(
                                source: source,
                                posts: loader.searchSourcePosts[OPMLParser.normalizeURL(source.feedURL)]
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("source-result-\(source.id)")
                        .contextMenu {
                            Button {
                                searchFocused = false
                                selectedSource = source.sourceReference
                            } label: {
                                Label("View Source", systemImage: "rectangle.stack")
                            }
                            Button { sourceToCollect = source.sourceReference } label: {
                                Label("Add Source to Collection", systemImage: "rectangle.stack.badge.plus")
                            }
                        }
                    }
                    if isFolded {
                        Button("Show all \(results.sources.count)") { showsEverySource = true }
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .accessibilityIdentifier("search-show-every-source")
                    }
                }

                if !results.savedItems.isEmpty {
                    searchSectionHeader("Saved", count: results.savedItems.count, icon: "bookmark.fill")
                    ForEach(results.savedItems) { item in
                        searchContentRow(item, saved: true)
                    }
                }

                if !results.localItems.isEmpty {
                    searchSectionHeader("Stories", count: results.localItems.count, icon: "newspaper")
                    ForEach(results.localItems) { item in
                        searchContentRow(item, saved: false)
                            .transition(.opacity)
                    }
                }

                if !searchTerms.isEmpty, searchIncludesContents || results.isEmpty,
                   results.savedItems.isEmpty, results.localItems.isEmpty {
                    if loader.isSearchOffline {
                        ContentUnavailableView("No internet connection", systemImage: "wifi.slash", description: Text(
                            "Only what is on this device was searched."
                        ))
                    } else if loader.searchScanCompleted {
                        ContentUnavailableView("No stories about this right now", systemImage: "newspaper", description: Text(
                            "Follow a term and new stories about it will gather in a feed of their own."
                        ))
                    } else {
                        SearchWaitingRows(reduceMotion: reduceMotion)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: results.localItems.count)
            .padding(.horizontal, 14)
            .padding(.bottom, 90)
        }
        .scrollDismissesKeyboard(.interactively)
        .padding(.top, headerHeight + searchControlsHeight)
        .accessibilityIdentifier("unified-search-results")
    }

    private func searchSectionHeader(_ title: LocalizedStringKey, count: Int, icon: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
            Text(title).fontWeight(.semibold)
            Spacer()
            Text("\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.quiet)
        }
        .font(.subheadline)
        .foregroundStyle(engine.ink)
        .padding(.top, 8)
    }

    private func searchContentRow(_ item: FeedItem, saved: Bool) -> some View {
        Button {
            searchFocused = false
            loader.markAsClicked(item)
            Task {
                if let offer = item.chosenOutside, await item.open(offer, orElseHere: true) { return }
                articleItem = item
            }
        } label: {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: saved ? "bookmark.fill" : (item.isRead ? "clock.fill" : "doc.text"))
                    .foregroundStyle(saved ? engine.ink : Color.quiet)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text(item.sourceTitle)
                        .font(.caption)
                        .foregroundStyle(.quiet)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.quiet)
            }
            .padding(12)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var filterButton: some View {
        let activeCount = loader.activeFilterCount
        return Button {
            let impact = UIImpactFeedbackGenerator(style: .light)
            impact.impactOccurred()
            showFilters = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "line.3.horizontal.decrease")
                    .headerButtonStyle(accent: engine.ink)
                if activeCount > 0 {
                    Text("\(activeCount)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(engine.fill))
                        .offset(x: 2, y: -2)
                }
            }
        }
        .accessibilityLabel("Filters")
        .accessibilityIdentifier("filter-button")
        .accessibilityValue("\(activeCount)")
    }

    // MARK: - Feed Scroll

    /// The scrollable feed: the runtime's presentation, already ordered, one row contract for every
    /// source of truth.
    ///
    /// - Parameter legacyPageFallback: whether the legacy page may justify the "this category has
    ///   articles, they may have been trimmed" guidance (`!loader.items.isEmpty`, unchanged). It is the
    ///   legacy branch's rule, and only its: a surface drawn from session snapshots passes `false`,
    ///   because in that mode the legacy page is not a second page to fall back to. This is the site the
    ///   DoD item names — the screen could draw from two sources — and it is now a value its own
    ///   surface state supplies.
    private func feedScrollView(legacyPageFallback: Bool) -> some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    FeedList(
                        topPadding: feedTopPadding,
                        legacyPageFallback: legacyPageFallback,
                        actions: PageActions(
                            onOpen: { item in
                                guard !searchFocused else {
                                    searchFocused = false
                                    return
                                }
                                articleItem = item
                            },
                            onCopy: { presentToast("Link copied", icon: "doc.on.doc") },
                            onPlaybackFailed: { presentToast("Audio unavailable", icon: "exclamationmark.triangle") },
                            onViewSource: { selectedSource = loader.sourceReference(for: $0) },
                            onAddSourceToCollection: { sourceToCollect = loader.sourceReference(for: $0) },
                            onStoryShown: { story, isShown in
                                onScreen.note(story, isShown: isShown)
                                handleViewportChanged(onScreen.ids(pageOfStory: runtime.presentation.pageOfStory))
                            }
                        )
                    )
                    .equatable()
                }
                .refreshable {
                    if runtime.sessionSurface != nil {
                        await runtime.refresh()
                    } else {
                        await loader.pullToRefresh()
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                // The viewport observation (PR-13). It replaces the per-card `onAppear` that used to
                // call `loadMoreIfNeeded`: a callback on appearance cannot tell a fling from a settle,
                // and the demand signal it produced was "a card exists" rather than "the viewport is
                // here". This reports identities only, does no work, and the runtime decides what the
                // position costs.
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.5) { visibleIDs in
                    onScreen.rows = visibleIDs
                    handleViewportChanged(onScreen.ids(pageOfStory: runtime.presentation.pageOfStory))
                }
                .onScrollGeometryChange(for: CGFloat.self, of: { geo in
                    geo.contentOffset.y
                }, action: { _, newOffset in
                    handleScrollOffset(newOffset)
                })
            }
            .onChange(of: scrollTargetID) { _, targetID in
                guard let targetID else { return }
                // Short delay so LazyVStack has time to lay out the target
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(runtime.presentation.pageOfStory[targetID] ?? targetID, anchor: .top)
                    }
                }
                scrollTargetID = nil
            }
        }
    }

    private func presentToast(_ message: LocalizedStringResource, icon: String) {
        toastMessage = String(localized: message)
        toastIcon = icon
        withAnimation { showToast = true }
    }

    // MARK: - Floating Buttons

    // MARK: - Overlays

    private var toastOverlay: some View {
        VStack {
            Spacer()
            if showToast {
                HStack(spacing: 8) {
                    Image(systemName: toastIcon).font(.subheadline)
                    Text(toastMessage).font(.subheadline).fontWeight(.medium)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.black.opacity(0.8), in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                .padding(.bottom, 100)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: toastMessage) {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { showToast = false }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: showToast)
            }
        }
    }

    private var nightOverlay: some View {
        Color.black.opacity(0.35).ignoresSafeArea().allowsHitTesting(false)
    }

    // MARK: - Helpers

    private func startScreen() async {
        // The runtime follows this loader's published page from here: acquisition lifetime is tied to
        // the screen (PR-13), and the mode decided at launch is what it follows it with.
        runtime.attach(loader: loader)
        applySearchScopeToLoader()
        searchTerms = loader.submittedSearchTerms
        searchText = SearchExpression(terms: searchTerms).displayQuery
        await loader.start()
        // `FeedLoader.start()` already awaited `refreshBookmarkState()`; the second call here was the
        // duplicate demand P10 in the acquisition map: two full bookmark hydrations on every cold
        // start, the second one 10 lines after the first.
        updateBadge()
        engine.refresh()
        // Restore scroll position once on cold start, but never if the user
        // already started reading.
        if !didRestoreScroll && !userHasScrolled
            && !lastScrollItemID.isEmpty && !loader.items.isEmpty {
            scrollTargetID = lastScrollItemID
        }
        didRestoreScroll = true
        #if DEBUG
        await SmartFeedBackgroundScheduler.shared.runForHealthReportIfAsked()
        await SmartFeedBackgroundScheduler.shared.askForDeliveryIfAsked()
        #endif
    }

    private var shouldOfferCreateCollection: Bool {
        hasCommittedSearch || loader.activePreset.isSmartFeed || loader.activeFilterCount >= 2
    }

    private var shouldOfferCreateSmartFeed: Bool {
        isSearching
            && hasCommittedSearch
            && (searchIncludesSources || searchIncludesContents)
    }


    private var currentContextSources: [SourceReference] {
        var candidates: [SourceReference] = []
        if isSearching && hasCommittedSearch {
            let results = loader.unifiedSearchResults
            candidates.append(contentsOf: results.sources.map(\.sourceReference))
            candidates.append(contentsOf: (results.savedItems + results.localItems).map {
                loader.sourceReference(for: $0)
            })
        } else if !loader.activePreset.isSmartFeed && loader.activePreset.collectionID == nil {
            candidates.append(contentsOf: loader.activeSources.map {
                SourceReference(source: $0)
            })
        } else {
            candidates.append(contentsOf: loader.filteredItems.map {
                loader.sourceReference(for: $0)
            })
        }

        var seen = Set<String>()
        return candidates.filter {
            seen.insert(OPMLParser.normalizeURL($0.feedURL)).inserted
        }
    }

    private func prepareCollectionFromContext() async {
        if let id = loader.activePreset.smartFeedID, !isSearching {
            do {
                let sources = try await loader.smartCollectionSources(id: id)
                guard loader.activePreset.smartFeedID == id, !isSearching else { return }
                pendingCollectionSources = sources
            } catch {
                toastMessage = error.localizedDescription
                toastIcon = "exclamationmark.triangle"
                withAnimation { showToast = true }
                return
            }
        } else {
            pendingCollectionSources = currentContextSources
        }
        guard !pendingCollectionSources.isEmpty else {
            toastMessage = String(localized: "No matching sources to collect")
            toastIcon = "folder.badge.questionmark"
            withAnimation { showToast = true }
            return
        }
        let query = SearchExpression(terms: searchTerms).displayQuery
        createCollectionName = loader.activePreset.isSmartFeed && !isSearching
            ? loader.activePreset.displayName
            : (query.isEmpty ? String(localized: "Filtered feeds") : query)
        showCreateCollectionPrompt = true
    }

    private func createCollectionFromContext() async {
        do {
            let name = createCollectionName.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await loader.createSourceCollection(name: name, sources: pendingCollectionSources)
            toastMessage = String(localized: "Sources added to \(name): \(pendingCollectionSources.count)")
            toastIcon = "folder.badge.plus"
            pendingCollectionSources = []
            withAnimation { showToast = true }
        } catch {
            toastMessage = String(localized: "Could not create collection")
            toastIcon = "exclamationmark.triangle"
            withAnimation { showToast = true }
        }
    }

    private func prepareSmartFeedFromSearch() {
        let expression = SearchExpression(terms: searchTerms)
        guard expression.canSearch, searchIncludesSources || searchIncludesContents else {
            return
        }
        createSmartFeedName = expression.displayQuery
        showCreateSmartFeedPrompt = true
    }

    /// A term already followed is opened, not followed twice.
    private func followSearch() async {
        // What the field says: on a busy device the search running may still be a few letters behind.
        let written = SearchExpression.words(of: searchText)
        if SearchExpression(terms: written).canSearch { searchTerms = written }
        let query = SearchExpression(terms: searchTerms).displayQuery
        createSmartFeedName = query
        await createSmartFeedFromSearch()
    }

    private func createSmartFeedFromSearch() async {
        let name = createSmartFeedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let expression = SearchExpression(terms: searchTerms)
        guard !savingSmartFeed, !name.isEmpty, expression.canSearch,
              searchIncludesSources || searchIncludesContents else { return }
        savingSmartFeed = true
        defer { savingSmartFeed = false }
        do {
            let smartFeed = try await loader.createSmartFeed(
                name: name,
                terms: searchTerms,
                includeSources: searchIncludesSources,
                includeContents: searchIncludesContents
            )
            loader.setActivePreset(.smartFeed(
                smartFeedID: smartFeed.id,
                smartFeedName: smartFeed.name
            ))
            closeSearch()
            toastMessage = String(localized: "Saved as a Smart Bookmark: \(smartFeed.name)")
            toastIcon = "sparkles.rectangle.stack.fill"
            withAnimation { showToast = true }
        } catch {
            toastMessage = error.localizedDescription
            toastIcon = "exclamationmark.triangle"
            withAnimation { showToast = true }
        }
    }

    private func deleteActiveSmartFeed() async {
        guard let id = loader.activePreset.smartFeedID else { return }
        do {
            try await loader.deleteSmartFeed(id: id)
            toastMessage = String(localized: "Smart Bookmark deleted")
            toastIcon = "trash"
        } catch {
            toastMessage = String(localized: "Could not delete Smart Bookmark")
            toastIcon = "exclamationmark.triangle"
        }
        withAnimation { showToast = true }
    }

    private func deleteActiveCuratedFeed() async {
        guard let id = loader.activePreset.curatedFeedID else { return }
        do {
            try await loader.deleteCuratedFeed(id: id)
            toastMessage = String(localized: "Curated Feed deleted")
            toastIcon = "trash"
        } catch {
            toastMessage = String(localized: "Could not delete Curated Feed")
            toastIcon = "exclamationmark.triangle"
        }
        withAnimation { showToast = true }
    }

    @ViewBuilder
    private var recipeButtons: some View {
        Button { Task { await exportRecipe(copying: false) } } label: {
            Label("Export recipe", systemImage: "square.and.arrow.up")
        }
        Button { Task { await exportRecipe(copying: true) } } label: {
            Label("Copy recipe", systemImage: "doc.on.doc")
        }
    }

    private func exportRecipe(copying: Bool) async {
        do {
            let recipe: FeedRecipe, leftOut: [RecipeConversion.LeftOut]
            if let id = loader.activePreset.curatedFeedID {
                (recipe, leftOut) = (try await loader.exportedRecipe(curatedFeedID: id), [])
            } else if let id = loader.activePreset.smartFeedID {
                (recipe, leftOut) = try await loader.exportedRecipe(smartFeedID: id)
            } else {
                return
            }
            let notes = RecipeExport.notes(leftOut: leftOut, added: loader.addedAddresses(in: recipe))
            let export = RecipeToExport(recipe: recipe, notes: notes, isCopy: copying)
            if export.notes.isEmpty { hand(export) } else { recipeToExport = export }
        } catch {
            sayTheRecipeDidNotLeave()
        }
    }

    private func hand(_ export: RecipeToExport) {
        if export.isCopy {
            UIPasteboard.general.string = export.recipe.text
            toastMessage = String(localized: "Recipe copied")
            toastIcon = "doc.on.doc"
            withAnimation { showToast = true }
        } else if let file = try? RecipeExport.file(export.recipe) {
            ShareSheet.present([file])
        } else {
            sayTheRecipeDidNotLeave()
        }
    }

    private func sayTheRecipeDidNotLeave() {
        toastMessage = String(localized: "Could not export this feed")
        toastIcon = "exclamationmark.triangle"
        withAnimation { showToast = true }
    }

    private func handleCollectionImport(_ result: Result<URL, Error>) {
        guard let collectionID = loader.activePreset.collectionID else { return }
        switch result {
        case .failure:
            toastMessage = String(localized: "Could not open OPML")
            toastIcon = "exclamationmark.triangle"
            withAnimation { showToast = true }
        case .success(let url):
            Task {
                let didAccess = url.startAccessingSecurityScopedResource()
                defer {
                    if didAccess { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let data = try Data(contentsOf: url)
                    let imported = await loader.importOPML(
                        data: data,
                        fileName: url.deletingPathExtension().lastPathComponent,
                        validate: false
                    )
                    let sourceURLs = imported.items.compactMap { item -> String? in
                        switch item.status {
                        case .imported, .duplicate: return item.url
                        case .invalid, .unreachable: return nil
                        }
                    }
                    let count = try await loader.addSourceURLs(
                        sourceURLs,
                        toCollectionID: collectionID
                    )
                    toastMessage = String(localized: "Sources added to \(loader.activePreset.displayName): \(count)")
                    toastIcon = "square.and.arrow.down"
                } catch {
                    toastMessage = String(localized: "Could not import OPML")
                    toastIcon = "exclamationmark.triangle"
                }
                withAnimation { showToast = true }
            }
        }
    }

    private func closeSearch() {
        searchText = ""
        searchTerms = []
        searchIsOnline = false
        searchFocused = false
        loader.clearSubmittedSearch()
        withAnimation(.easeInOut(duration: 0.25)) { isSearching = false }
    }

    private var hasCommittedSearch: Bool {
        SearchExpression(terms: searchTerms).canSearch
    }

    private func commitSearchDraft() {
        let terms = SearchExpression.words(of: searchText)
        guard SearchExpression(terms: terms).canSearch else { return }
        submitSearch(terms, online: true, isTyping: false)
        searchFocused = false
        UISelectionFeedbackGenerator().selectionChanged()
    }

    /// What is on the device answers as the reader writes; a second of rest sends the search to the sources.
    private func searchWhileTyping() async {
        let terms = SearchExpression.words(of: searchText)
        if terms.isEmpty {
            if !searchTerms.isEmpty { submitSearch([], online: false, isTyping: true) }
            return
        }
        guard searchText.trimmingCharacters(in: .whitespaces).count > 1 else { return }
        if terms != searchTerms {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, terms != searchTerms else { return }
            submitSearch(terms, online: false, isTyping: true)
        }
        guard !searchIsOnline else { return }
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, !searchIsOnline else { return }
        submitSearch(terms, online: true, isTyping: true)
    }

    private func submitSearch(_ terms: [SearchTerm], online: Bool, isTyping: Bool) {
        searchTerms = terms
        searchIsOnline = online
        loader.searchIncludesSources = searchIncludesSources
        loader.searchIncludesContents = searchIncludesContents
        loader.submitSearchTerms(terms, online: online, isTyping: isTyping)
    }

    /// The viewport observation behind the feed's replenishment (PR-13).
    ///
    /// It records where the reader is and hands the identities to the runtime; it does not fetch,
    /// decode or select. `visibleIDs` is every row the scroll surface currently has on screen, which is
    /// the same signal the session's window wants (`viewportChanged`), and the runtime turns it into
    /// ordinals plus the anchor it currently holds.
    private func handleViewportChanged(_ visibleIDs: [String]) {
        if FeedHealth.shared.isListening { FeedHealth.shared.viewportChanged(visibleIDs) }
        guard !visibleIDs.isEmpty else { return }
        if runtime.sessionSurface != nil {
            runtime.viewportChanged(visibleItemIDs: visibleIDs)
            var last: (id: String, ordinal: Int)?
            for id in visibleIDs {
                guard let ordinal = runtime.presentation.ordinalByItemID[id] else { continue }
                if last == nil || ordinal > last!.ordinal { last = (id, ordinal) }
            }
            guard let last else { return }
            lastVisibleItemID = last.id
            loader.noteViewport(lastVisibleOrdinal: last.ordinal)
            return
        }
        // The legacy page's own order is `loader.items`; its rows may be
        // presented by the runtime's bridge, but the ordinals are the store's.
        let items = loader.items
        let visible = Set(visibleIDs)
        let lastIndex = items.lastIndex { visible.contains($0.id) }
        guard let lastIndex else {
            runtime.viewportChanged(visibleItemIDs: visibleIDs)
            return
        }
        lastVisibleItemID = items[lastIndex].id
        loader.noteViewport(lastVisibleOrdinal: lastIndex)
        if runtime.ownsAcquisition {
            Task {
                await loader.loadMoreIfNeeded(
                    viewportLastVisibleOrdinal: lastIndex,
                    publishedOrdinalCount: items.count
                )
            }
        } else {
            runtime.viewportChanged(visibleItemIDs: visibleIDs)
        }
    }

    /// Scroll offset (points) beyond which the scroll-to-top button appears.
    private func handleScrollOffset(_ newOffset: CGFloat) {
        if FeedHealth.shared.isListening { FeedHealth.shared.scrolled(to: newOffset) }
        if newOffset > 40, !userHasScrolled { userHasScrolled = true }
        let delta = newOffset - lastScrollOffset
        lastScrollOffset = newOffset
        fitFilterLens()

        // The cheap questions first: this runs at every frame, and most of them change nothing.
        let isAtTop = newOffset <= Self.topOfPage
        let hides = delta > 8 && !isAtTop && filterLensExpanded
        let shows = (delta < -8 || isAtTop) && !filterLensExpanded
        guard hides || shows, hasFilterLensContent, !isSearching, !isFilterLensDismissedForCurrentSelection else { return }
        if hides { collapseFilterLens() } else { revealFilterLens() }
    }

    private func revealFilterLens(scheduleAutoCollapse: Bool = false) {
        guard hasFilterLensContent, !isFilterLensDismissedForCurrentSelection else { return }
        filterLensCollapseTask?.cancel()

        if !filterLensExpanded {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                filterLensExpanded = true
            }
        }

        if scheduleAutoCollapse {
            scheduleFilterLensCollapse()
        }
    }

    private func handleFilterLensContentChange() {
        defer { fitFilterLens() }
        guard hasFilterLensContent else {
            filterLensCollapseTask?.cancel()
            filterLensExpanded = true
            filterLensDismissedSignature = ""
            return
        }

        if isFilterLensDismissedForCurrentSelection {
            filterLensCollapseTask?.cancel()
            filterLensExpanded = false
        } else {
            revealFilterLens(scheduleAutoCollapse: true)
        }
    }

    private func dismissFilterLensForCurrentSelection() {
        guard hasFilterLensContent, !filterLensSignature.isEmpty else { return }
        filterLensCollapseTask?.cancel()
        filterLensDismissedSignature = filterLensSignature
        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
            filterLensExpanded = false
        }
    }

    private func collapseFilterLens() {
        filterLensCollapseTask?.cancel()
        guard hasFilterLensContent, filterLensExpanded else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
            filterLensExpanded = false
        }
    }

    private func scheduleFilterLensCollapse() {
        filterLensCollapseTask?.cancel()
        filterLensCollapseTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            // At the top it has room of its own, and hiding it would leave a hole or move the cards.
            guard !Task.isCancelled, hasFilterLensContent, !isSearching, lastScrollOffset > Self.topOfPage else { return }
            if filterLensExpanded {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                    filterLensExpanded = false
                }
            }
        }
    }

    private func updateBadge() {
        let unread = loader.items.count - loader.readItemIDs.count
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(max(0, unread)) }
    }

    #if INSTRUMENTATION
    /// A launch with `-recipe`, and the text of one after it, makes a feed of it once and leaves it open.
    private func openRecipeOfTheLaunch() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-recipe"), arguments.indices.contains(index + 1),
              let vocabulary = OPMLParser.recipeVocabulary else { return }
        do {
            let recipe = try RecipeReader.read(Data(arguments[index + 1].utf8), vocabulary: vocabulary)
            try await Task.sleep(for: .seconds(5))
            let made = try await loader.loadCuratedFeeds().first { $0.recipe.digest == recipe.digest }
            let feed: CuratedFeed
            if let made { feed = made } else { feed = try await loader.createCuratedFeed(recipe) }
            loader.setActivePreset(.curatedFeed(curatedFeedID: feed.id, curatedFeedName: feed.name))
        } catch {
            FeedMetrics.stopwatch("recipe refused \((error as? RecipeProblems)?.text ?? "\(error)")")
        }
    }

    /// A launch with `-journey` uses the app as a reader does, for `FeedMetrics.stopwatch` to time, and closes it.
    private func walkReaderJourney() async {
        await openRecipeOfTheLaunch()
        guard ProcessInfo.processInfo.arguments.contains("-journey") else { return }
        let rest = { (seconds: Double) in try? await Task.sleep(for: .seconds(seconds)) }
        let languages = loader.selectedLanguages, kind = loader.selectedContentType
        await rest(10)
        let searchesOnly = ProcessInfo.processInfo.arguments.contains("-journeySearch")
        for _ in 0..<(searchesOnly ? 0 : 2) {
            for type in [FeedLoader.ContentType.video, .audio, .text, .all] {
                FeedMetrics.stopwatch("step \(type.rawValue)")
                loader.applyFilterDraft(type: type, languages: languages)
                await rest(8)
            }
            FeedMetrics.stopwatch("step refresh")
            await runtime.refresh()
            await rest(5)
        }
        isSearching = true
        await rest(1)
        for word in ["music", "climate", "football"] {
            FeedMetrics.stopwatch("step search \(word)")
            submitSearch(SearchExpression.words(of: word), online: false, isTyping: true)
            await rest(3)
            for source in loader.unifiedSearchResults.sources.filter({ $0.mediaKind != .video }).prefix(3) {
                FeedMetrics.stopwatch("step source")
                selectedSource = source.sourceReference
                await rest(7)
                selectedSource = nil
                await rest(1.5)
            }
        }
        closeSearch()
        loader.applyFilterDraft(type: kind, languages: languages)
        await rest(3)
        FeedMetrics.stopwatch("journey end")
        await rest(0.5)
        exit(0)
    }
    #endif

    private func recordFirstScreenMetric() {
        guard !didRecordFirstScreen else { return }
        didRecordFirstScreen = true
        FeedMetrics.event("UI.firstScreenRendered")
        FeedMetrics.memory("firstScreenRendered")
    }

    private func recordFirstUsefulContentMetric(count: Int) {
        guard count > 0, !didRecordFirstUsefulContent else { return }
        didRecordFirstUsefulContent = true
        FeedMetrics.event("UI.firstUsefulContent", "count=\(count)")
        FeedMetrics.stopwatch("launch end")
        FeedMetrics.memory("firstUsefulContent")
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            loader.setActivityState(.active)
            loader.readerCameBack()
            runtime.sceneChanged(isActive: true)
            engine.refresh()
            // Do NOT restore scroll on foreground: SwiftUI already preserves
            // the position across background, so re-scrolling here only makes
            // the feed jump under the user. (Feed is sacred.)
        case .inactive:
            loader.setActivityState(.inactive)
        case .background:
            loader.setActivityState(.background)
            loader.readerLeft()
            runtime.sceneChanged(isActive: false)
            SmartFeedBackgroundScheduler.shared.schedule()
            AudioPlayerManager.shared.savePosition()
            // The persisted position is the card the viewport last saw, not an index into a page that
            // may have been rebuilt since (PR-13).
            if let lastVisibleItemID { lastScrollItemID = lastVisibleItemID }
        @unknown default:
            break
        }
    }

    /// The reader's search switches, stated to the loader in one place.
    ///
    /// Three scopes, three statements: source search is the catalogue query, contents search is the
    /// canonical FTS, and the live-endpoint sweep is the explicit online demand that follows the
    /// Contents switch. Before PR-14 the sweep was a side effect of `includeContents` inside
    /// `FeedStore.search`, so a reader who asked for local content also started an online walk.
    private func applySearchScopeToLoader() {
        loader.searchIncludesSources = searchIncludesSources
        loader.searchIncludesContents = searchIncludesContents
    }

    private func handleWillEnterForeground() {
        Task {
            engine.refresh()
            await runtime.readerReturned()
        }
    }
}

private struct RecipeToExport {
    let recipe: FeedRecipe
    let notes: [String]
    let isCopy: Bool
}

private struct CollectionOPMLExportView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.dismiss) private var dismiss
    let collectionID: Int64
    let collectionName: String
    @State private var fileURL: URL?
    @State private var sourceCount = 0
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Collection", value: collectionName)
                    LabeledContent("Sources", value: "\(sourceCount)")
                }

                Section {
                    if let fileURL {
                        ShareLink(item: fileURL) {
                            Label("Export OPML", systemImage: "square.and.arrow.up")
                        }
                    } else if let errorMessage {
                        ContentUnavailableView(
                            "Export unavailable",
                            systemImage: "exclamationmark.triangle",
                            description: Text(errorMessage)
                        )
                    } else {
                        HStack {
                            ProgressView()
                            Text("Preparing OPML…")
                        }
                    }
                } footer: {
                    Text("The OPML contains exactly the sources in this collection.")
                        .foregroundStyle(.quiet)
                }
            }
            .navigationTitle("Export collection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await prepareExport() }
        .sheetHeights([.medium])
        .presentationBackground(Color(uiColor: .systemBackground))
    }

    private func prepareExport() async {
        do {
            let members = try await loader.sourceCollectionMembers(collectionID: collectionID)
            let sources = members.map { loader.sourceReference(for: $0).feedSource }
            sourceCount = sources.count
            let data = ExportEngine.opml(sources: sources, title: collectionName)
            let safeName = collectionName
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(safeName).opml")
            try data.write(to: url, options: .atomic)
            fileURL = url
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Compact Subviews

struct CompactDebugInfo: View {
    @Environment(FeedLoader.self) private var loader
    private var unread: Int { loader.items.count - loader.readItemIDs.count }
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(loader.loadingState == .idle ? Color.green : Color.blue).frame(width: 6, height: 6)
            Text("\(loader.filteredItems.count)")
                .font(.caption).fontWeight(.semibold).contentTransition(.numericText())
            if unread > 0 {
                Text("\(unread) new")
                    .font(.caption2).fontWeight(.bold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(.blue))
            }
            if loader.podcastItemCount > 0 {
                Text("🎧\(loader.podcastItemCount)").font(.caption2).foregroundStyle(.purple)
            }
            if loader.fetchErrorCount > 0 {
                Text("·\(loader.fetchErrorCount) err").font(.caption2).foregroundStyle(.orange)
            }
        }
    }
}

// MARK: - Compact header chip

/// The legacy chip's own inputs: every `FeedLoader` property the header chip read before the surface a
/// launch's runtime owns existed.
///
/// They are values, materialized once by `CompactFeedDisplay.forSurface`, so the layout below reads no
/// loader at all and the session's lane cannot reach one of them.
struct CompactFeedLegacyFacts: Equatable {
    /// Whether the legacy startup runway is still building the first page (`isPreparingInitialRunway`).
    let isPreparingRunway: Bool
    /// How many of its own source fetches the legacy engine has completed (`startupFetchedSourceCount`).
    let fetchedSourceCount: Int
    /// The runway's denominator: `startupTotalSourceCount` floored by the catalogue the registry has
    /// counted — the chip's own fold (`max(startupTotalSourceCount, sourceCount)`), kept verbatim.
    let totalSourceCount: Int
    /// Articles the legacy ingest has ready for the first screen (`startupItemsReady`) against the count
    /// that makes one (`startupItemsTarget`).
    let itemsReady: Int
    let itemsTarget: Int
    /// The legacy catalogue: its enabled sources against all of them (`activeSourceCount`/`sourceCount`).
    let activeSourceCount: Int
    let sourceCount: Int
    /// Whether the legacy runway finished its wave (`startupRunwayReady`), which raises the chip's
    /// completion cue.
    let runwayReady: Bool
}

/// What the header chip draws, in the two shapes it has always drawn.
enum CompactFeedContent: Equatable {
    /// The startup-figures element: the counter where the runway prints `fetched/total`, the first-screen
    /// clause beside it and the completion cue. Both lanes draw this shape — only the legacy lane's
    /// figures are the runway's.
    case figures(counter: String, articles: String?, isComplete: Bool, label: String)
    /// The bare catalogue line (`·enabled/total sources`): the legacy chip's shape once its runway is
    /// done and the registry has counted the catalogue.
    case catalogueLine(String)

    /// The figure this content states, for the chip's own diagnostic line.
    var diagnosticValue: String {
        switch self {
        case .figures(let counter, _, _, _): return counter
        case .catalogueLine(let text): return text
        }
    }
}

/// What the header chip states, and which owner it states it from.
///
/// A launch's session owns exactly one selection, and the chip is drawn for the whole screen rather than
/// for one of its content branches: on that selection it states the runtime's own statement in **every**
/// state of the surface the session owns — preparing, content and empty. Everywhere else it is the legacy
/// chip, verbatim: the legacy startup runway's counters, which a launch whose runtime acquires for never
/// advances, because `LegacyAcquisitionGate` refuses that engine's requests
/// (`docs/runtime-v2/baseline.md` §8.26) — measured on the chip as `· 71,234/77,443 sources` while the
/// runtime watched the window of the launch's catalogue it was acquiring from
/// (`loading-progress-report.md` §6 item 1; the window moves as demand persists).
///
/// The lane is a value so the choice is assertable without a rendering, and it is the structural half of
/// "the legacy runway's counters are not read there": the session's case carries none of them, so the
/// layout has nothing of the runway to interpolate. It is the third surface with this shape, after
/// `FeedLoadingDisplay` and `FeedEmptyDisplay`.
enum CompactFeedDisplay: Equatable {
    /// The runtime's own statement — the value the loading chrome and the empty surface state too, so one
    /// launch cannot be described two ways.
    case session(MainFeedLoadingStatement)
    /// The legacy startup runway, verbatim: the counters this chip read before this slice.
    case legacy(CompactFeedLegacyFacts)

    /// The lane for one screen.
    ///
    /// `session` is non-nil exactly on the surface a launch's runtime owns
    /// (`MainFeedRuntime.sessionChipStatement`), and then the loader is not read at all: the guard below
    /// is the whole of the separation. It is `@MainActor` — rather than the whole value type, which is
    /// pure — because the legacy lane reads the loader, and its only call site is a view body.
    @MainActor
    static func forSurface(
        session: MainFeedLoadingStatement?,
        loader: FeedLoader
    ) -> CompactFeedDisplay {
        guard let session else {
            return .legacy(
                CompactFeedLegacyFacts(
                    isPreparingRunway: loader.isPreparingInitialRunway,
                    fetchedSourceCount: loader.startupFetchedSourceCount,
                    totalSourceCount: max(loader.startupTotalSourceCount, loader.sourceCount),
                    itemsReady: loader.startupItemsReady,
                    itemsTarget: loader.startupItemsTarget,
                    activeSourceCount: loader.activeSourceCount,
                    sourceCount: loader.sourceCount,
                    runwayReady: loader.startupRunwayReady
                )
            )
        }
        return .session(session)
    }

    /// Which lane drew this chip: `session` or `legacy`. It is what makes the choice a production
    /// observable rather than a test-only one (the chip's own log line).
    var source: String {
        switch self {
        case .session: return "session"
        case .legacy: return "legacy"
        }
    }

    /// The legacy runway's readiness, the value the chip's completion cue watches. Nil on the session's
    /// lane: the runtime's statement carries counts, not a completion, so its lane watches nothing rather
    /// than borrowing the runway's cue.
    var runwayReady: Bool? {
        guard case .legacy(let facts) = self else { return nil }
        return facts.runwayReady
    }

    /// What this lane draws, given the view's own transient cue (`readyPulse`).
    ///
    /// Nil when the lane states no figure at all: the legacy chip before its runway or its catalogue has
    /// anything to say, and the session's lane when the session has nothing to acquire from — the page's
    /// own empty surface states "No sources enabled", and the legacy chip is silent in that condition too.
    func content(readyPulse: Bool) -> CompactFeedContent? {
        switch self {
        case .session(let statement):
            // `readyPulse` is not read on this lane: the cue marks the runway's wave, and the runtime
            // states no completion of its own to raise it for.
            // Beside four buttons there is room for one figure; the sentence stays for VoiceOver.
            guard case .acquiring(let sources, _) = statement else { return nil }
            return .figures(
                counter: "· " + String(localized: "\(sources.formatted()) sources"),
                articles: nil,
                isComplete: false,
                label: FeedLoadingDisplay.session(statement).detail
            )
        case .legacy(let facts):
            if facts.isPreparingRunway || readyPulse {
                return .figures(
                    // One figure while the feed is being prepared. The source counts that used to sit beside
                    // it are catalogue bookkeeping: they were truncated on the chip anyway (measured:
                    // `· 2/77… · 0 of 1…`) and they say nothing about when the reader's screen fills. The
                    // sentence they carried is kept in the accessibility label, where there is room for it.
                    counter: "· \(facts.itemsReady)/\(facts.itemsTarget) articles",
                    articles: nil,
                    isComplete: readyPulse,
                    label: "\(facts.itemsReady) of \(facts.itemsTarget) articles ready for the first screen, \(facts.fetchedSourceCount) of \(facts.totalSourceCount) sources verified"
                )
            }
            // The local first page is published before the catalogue is loaded, so the runway flag
            // clears while the total is still unknown. "0/0 sources" is a claim the app cannot make yet;
            // stay silent until the registry has actually counted them.
            guard facts.sourceCount > 0 else { return nil }
            return .catalogueLine("·\(facts.activeSourceCount)/\(facts.sourceCount) sources")
        }
    }

    /// The figure this lane states right now, for the chip's own diagnostic line.
    var diagnosticValue: String {
        content(readyPulse: false)?.diagnosticValue ?? "none"
    }
}

struct CompactFeedStatus: View {
    @Environment(FeedLoader.self) private var loader
    @State private var engine = CircadianEngine.shared
    @State private var showReadyPulse = false
    @AppStorage("showDebugBar") private var showDebugBar = false
    private var debugBarEnabled: Bool {
        #if DEBUG
        showDebugBar
        #else
        false
        #endif
    }

    /// The runtime's own statement, on the one surface a launch's runtime owns (plan §17, DoD2). Nil
    /// everywhere else — `CompactFeedStatus()` is the legacy chip — and then this chip reads the loader's
    /// startup runway exactly as it did before this entry point existed: `CompactFeedDisplay.forSurface`
    /// is where the two lanes split.
    var session: MainFeedLoadingStatement? = nil

    /// What this chip draws. It is the only thing the body reads, so the legacy counters are read on
    /// exactly one lane and the session's lane cannot read them at all.
    private var display: CompactFeedDisplay {
        CompactFeedDisplay.forSurface(session: session, loader: loader)
    }

    var body: some View {
        HStack(spacing: 4) {
            Image("Symbol-Gradient")
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 16)
            Text("Feedmine").font(.caption).fontWeight(.bold).lineLimit(1).fixedSize()
            if let content = display.content(readyPulse: showReadyPulse) {
                switch content {
                case .figures(let counter, let articles, let isComplete, let label):
                    HStack(spacing: 3) {
                        Text(counter)
                        // What actually gates the first screen, stated as such. The source count above is
                        // the catalogue-scope figure (the chip's own denominator); this is the content one,
                        // so the two never have to be the same number or agree by coincidence.
                        if let articles {
                            Text(articles)
                                .contentTransition(.numericText())
                        }
                        if isComplete {
                            Image(systemName: "checkmark.circle.fill")
                                .symbolEffect(.pulse, value: showReadyPulse)
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isComplete ? Color.green : Color.quiet)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityLabel(label)
                case .catalogueLine(let text):
                    Text(text)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.quiet)
                }
            }
        }
        .onAppear {
            Log.ui.info("surface[header-chip] appear source=\(display.source) value=\(display.diagnosticValue)")
        }
        // The chip appears once and its figure then changes in place — the runway's counters on the legacy
        // lane, the session's statement on the surface the runtime owns — so the line above states only the
        // first one. This is the rest of them, beside `surface[initial-loading]`'s own, so "which lane, and
        // what does it say" is readable after the fact.
        .onChange(of: display) { _, next in
            Log.ui.info("surface[header-chip] statement source=\(next.source) value=\(next.diagnosticValue)")
        }
        // Secret gesture: triple-tap the feed status to toggle debug bar.
        // Not exposed in Settings — intentional, for development use only.
        .onTapGesture(count: 3) {
            #if DEBUG
            let impact = UIImpactFeedbackGenerator(style: .medium)
            impact.impactOccurred()
            withAnimation(.easeInOut(duration: 0.3)) {
                showDebugBar.toggle()
            }
            #endif
        }
        .task(id: display.runwayReady) {
            guard display.runwayReady == true else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                showReadyPulse = true
            }
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                showReadyPulse = false
            }
        }
    }
}

struct CompactErrorBanner: View {
    @Environment(FeedLoader.self) private var loader
    var body: some View {
        if loader.fetchErrorCount > 0 && !loader.networkMonitor.isConnected {
            HStack {
                Image(systemName: "wifi.slash").font(.caption2)
                Text("Offline").font(.caption2)
            }
            .foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 4)
            .background(Color.red.opacity(0.85))
        }
    }
}

/// Where the search stands, in one line of constant height: nothing under it moves when it changes.
private struct SearchProgressLine: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let accent: Color
    let onFollow: () -> Void

    private var found: Int {
        loader.unifiedSearchResults.savedItems.count + loader.unifiedSearchResults.localItems.count
    }
    private var checked: Int { loader.searchScannedSourceCount }
    private var total: Int { loader.searchTotalSourceCount }
    private var answered: Int { checked - loader.searchFailedSourceCount }

    private var canGoOn: Bool {
        loader.searchIncludesContents && (loader.isSearchScanning || loader.searchCanContinue)
    }

    private func capsule(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .fontWeight(.semibold)
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(accent.opacity(0.12), in: Capsule())
    }

    private var status: String {
        if loader.isSearchScanning, loader.searchIncludesContents, total > 0 {
            return String(localized: "Checking \(checked) of \(total) sources")
        }
        if loader.isSearchOffline { return String(localized: "No internet connection") }
        if loader.searchScanCompleted {
            if total > 0, answered == 0 { return String(localized: "No source answered") }
            if loader.searchIncludesContents { return String(localized: "\(answered) sources checked") }
            return ""
        }
        return String(localized: "Searching…")
    }

    private var detail: String? {
        if loader.isSearchScanning, let name = loader.searchLatestSource { return name }
        guard loader.searchIncludesContents, found > 0 else { return nil }
        return String(localized: "Stories found: \(found)")
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if loader.searchScanCompleted, answered > 0 {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Text(status).fontWeight(.medium).monospacedDigit()
                }
                ProgressView(value: Double(checked), total: Double(max(total, 1)))
                    .tint(accent)
                    .opacity(loader.isSearchScanning ? 1 : 0)
                    .accessibilityHidden(true)
                Text(detail ?? " ")
                    .foregroundStyle(.quiet)
                    .contentTransition(reduceMotion ? .identity : .opacity)
            }
            .lineLimit(1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: checked)
            // Both places are always taken, so that the list below never moves.
            VStack(alignment: .trailing, spacing: 6) {
                Button(action: onFollow) { capsule("Follow this term", systemImage: "plus") }
                    .accessibilityIdentifier("search-follow")
                Button { loader.isSearchScanning ? loader.stopSearch() : loader.continueSearch() } label: {
                    capsule(
                        loader.isSearchScanning ? "Stop" : "Keep searching",
                        systemImage: loader.isSearchScanning ? "stop.fill" : "arrow.forward"
                    )
                }
                .opacity(canGoOn ? 1 : 0)
                .disabled(!canGoOn)
                .accessibilityHidden(!canGoOn)
                .accessibilityIdentifier("search-continue")
            }
            .buttonStyle(.plain)
            .foregroundStyle(accent)
            .fixedSize()
        }
        .font(.caption)
        .onChange(of: loader.isSearchScanning) { _, scanning in
            if scanning { announce(String(localized: "Searching…")) }
            if loader.searchScanCompleted {
                announce([status, String(localized: "Stories found: \(found)")].joined(separator: ". "))
            }
        }
        .onChange(of: found > 0) { _, any in
            if any, loader.isSearchScanning { announce(String(localized: "Stories found: \(found)")) }
        }
    }

    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }
}

/// What a search can do, while nothing is written yet.
private struct SearchGuide: View {
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            line("antenna.radiowaves.left.and.right", "Find sources and podcasts by name, even ones you have never opened.")
            line("newspaper", "Find stories already on this device, and ask the sources for new ones.")
            line("plus.circle", "Follow a term and new stories about it will gather in a feed of their own.")
            line("quote.opening", "Use quotes for an exact phrase, and -word to leave a word out.")
        }
        .font(.subheadline)
        .padding(.horizontal, 8)
        .padding(.top, 20)
    }

    private func line(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(accent).frame(width: 26)
            Text(text).foregroundStyle(.quiet)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The places the first stories will take.
private struct SearchWaitingRows: View {
    let reduceMotion: Bool
    @State private var isDim = false

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<3, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)).frame(height: 64)
            }
        }
        .opacity(isDim ? 0.45 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(), value: isDim)
        .onAppear { isDim = !reduceMotion }
        .accessibilityHidden(true)
    }
}

private struct SourceSearchRow: View {
    let source: SourceSearchResult
    let posts: SearchSourcePosts?

    private var mediaIcon: String {
        switch source.mediaKind {
        case .text: return "doc.text"
        case .video: return "play.rectangle.fill"
        case .audio: return "headphones"
        case .forum: return "bubble.left.and.bubble.right.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: mediaIcon)
                .foregroundStyle(source.defaultEnabled ? Color.accentColor : Color.quiet)
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(source.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if !source.defaultEnabled {
                        Text("DORMANT")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.13), in: Capsule())
                            .foregroundStyle(.quiet)
                    }
                }
                if let description = source.sourceDescription, !description.isEmpty {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.quiet)
                        .lineLimit(2)
                }
                HStack(spacing: 5) {
                    if let host = source.displayHost {
                        Text(host).lineLimit(1)
                    }
                    // In the tags' place, so the card keeps its height.
                    switch posts {
                    case .loading:
                        ProgressView().controlSize(.mini)
                        Text("Downloading posts…").lineLimit(1)
                    case .ready(let count) where count > 0:
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Posts ready: \(count)").lineLimit(1)
                    default:
                        ForEach(source.tags.prefix(3), id: \.self) { tag in
                            Text(tag)
                                .lineLimit(1)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.09), in: Capsule())
                        }
                    }
                }
                .font(.caption2)
                .foregroundStyle(.quiet)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.quiet)
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Initial Feed Loading

/// What the loading surface draws, and which owner it draws it from.
///
/// A launch has exactly one owner of this surface: the runtime's own statement on the surface its
/// session owns (`MainFeedLoadingStatement`, plan §17 DoD2), the legacy startup runway's counters
/// everywhere else — every other mode, and every selection this launch's session was not built for. The
/// lane is a value so the choice is assertable without a rendering, and it is the structural half of "the
/// legacy counters are not read there": the session's lane carries no fetched count, no target and no
/// percentage, so the layout has nothing of the runway to interpolate.
enum FeedLoadingDisplay: Equatable {
    /// The runtime's own statement. It has no fraction in it and the surface prints none: the runtime has
    /// no measurement for how much of the feed is loaded (plan §16).
    case session(MainFeedLoadingStatement)
    /// The legacy startup runway, verbatim: the counters this surface read before this slice.
    case runway(
        fetched: Int,
        target: Int,
        isReady: Bool,
        recentlyFetchedSourceNames: [String],
        hasPreviouslyLoadedContent: Bool
    )

    /// The lane for one launch.
    ///
    /// `session` is non-nil exactly on the surface a launch's runtime owns while its session has not
    /// published (`MainFeedRuntime.sessionLoadingStatement`), and then the loader is not read at all: the
    /// guard below is the whole of the separation. It is `@MainActor` — rather than the whole value type,
    /// which is pure — because the legacy lane reads the loader, and every call site is a view body.
    @MainActor
    static func forSurface(
        session: MainFeedLoadingStatement?,
        loader: FeedLoader
    ) -> FeedLoadingDisplay {
        guard let session else {
            return .runway(
                // The fraction the reader watches is the one that ends when their screen fills: articles
                // ready for the first page, out of the page's own target. It used to be sources verified
                // against the runway's 100 — a number that sat at 2/100 and 2% for the whole wait and
                // completed long after the feed was on screen (measured: 3/100 with the page already
                // published). Sources still have their own line, the rotating ticker below.
                fetched: loader.startupItemsReady,
                target: max(loader.startupItemsTarget, 1),
                isReady: loader.startupRunwayReady,
                recentlyFetchedSourceNames: loader.startupRecentSourceNames,
                hasPreviouslyLoadedContent: loader.hasPreviouslyLoadedContent
            )
        }
        return .session(session)
    }

    /// Whether the wave renders as complete. The legacy runway states its own `startupRunwayReady`; the
    /// session's surface exists only while no edition has been published, so it states that it is not
    /// ready rather than borrowing a readiness it does not have.
    var isReady: Bool {
        switch self {
        case .runway(_, _, let isReady, _, _): return isReady
        case .session: return false
        }
    }

    /// Whether this lane has a fraction to draw a bar with: the legacy runway does, the session's
    /// statement does not, and no bar is drawn without one (an empty bar is a 0% claim).
    var hasProgressBar: Bool {
        if case .runway = self { return true }
        return false
    }

    /// The fraction the bar fills with, in the runway's own terms. Zero on the session's lane, which
    /// draws no bar (`hasProgressBar`).
    var progressFraction: Double {
        guard case .runway(let fetched, let target, _, _, _) = self, target > 0 else { return 0 }
        return min(1, Double(fetched) / Double(target))
    }

    /// The runway's own percentage. Nil on the session's lane: there is no measurement behind one.
    var percentage: String? {
        guard hasProgressBar else { return nil }
        return "\(Int((progressFraction * 100).rounded()))%"
    }

    /// The number the title and the counter line interpolate with `.numericText()`: the runway's fetched
    /// count, or how many sources the session's acquisition owner took on.
    var displayedCount: Int {
        switch self {
        case .runway(let fetched, _, _, _, _): return fetched
        case .session(.acquiring(let sources, _)): return sources
        case .session: return 0
        }
    }

    /// The title. The runway's three cases are the ones this surface had before the slice, in the same
    /// order; the session's cases state the session's own answer.
    var title: String {
        switch self {
        case .runway(let fetched, _, _, _, let hasPreviouslyLoadedContent):
            // No count in the title: the number the reader watches sits beside the bar, and it counts the
            // articles their screen is made of. "Loading 2 sources..." named the app's bookkeeping instead
            // of the reader's wait.
            if fetched > 0 || hasPreviouslyLoadedContent { return String(localized: "Loading your feed...") }
            return String(localized: "Preparing your feed...")
        case .session(.readingCatalogue):
            return String(localized: "Preparing your feed...")
        case .session(.acquiring(let sources, _)):
            // What the feed is made from. How many sources are asked at a time is the app's own business:
            // "Acquiring 8 sources" told a reader with thousands of them that there were eight.
            return sources == 1
                ? String(localized: "Filling your feed from one source")
                : String(localized: "Filling your feed from \(sources.formatted()) sources")
        case .session(.noCatalogue):
            return String(localized: "No sources enabled")
        }
    }

    /// The line where the runway prints `fetched/target`: on the session's lane, the statement's own
    /// facts — never a fraction the runtime cannot know.
    var detail: String {
        switch self {
        case .runway(let fetched, let target, _, _, _):
            // Articles, and named: "2/100" asked the reader to know what was being counted, and the answer
            // used to be sources the app was verifying. This line completes when the page lands.
            return String(localized: "\(fetched) of \(target) articles")
        case .session(.readingCatalogue):
            return String(localized: "Waiting for the source catalogue")
        case .session(.acquiring(let sources, _)):
            return sources == 1
                ? String(localized: "One source in your feed")
                : String(localized: "\(sources.formatted()) sources in your feed")
        case .session(.noCatalogue):
            return String(localized: "Nothing to acquire from")
        }
    }

    /// The source names rotated under "Loading articles": the runway's own recently fetched sources, and
    /// none on the session's lane, whose statement carries counts and not titles.
    var rotatingSourceTitles: [String] {
        guard case .runway(_, _, _, let names, _) = self else { return [] }
        return names
    }

    /// The value the surface states where the runway states `fetched/target`.
    var accessibilityValue: String {
        switch self {
        case .runway(let fetched, let target, _, _, _):
            return String(localized: "\(fetched) of \(target) articles ready")
        case .session:
            return detail
        }
    }

    /// Which lane drew this surface, for the surface's own log line: `session` or `runway`. It is what
    /// makes the choice a production observable rather than a test-only one.
    var source: String {
        switch self {
        case .session: return "session"
        case .runway: return "runway"
        }
    }
}

struct InitialFeedLoadingView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var engine = CircadianEngine.shared
    @State private var displayedSourceName = ""
    @State private var nextSourceNameIndex = 0

    /// The runtime's own statement, on the one surface a launch's runtime owns while its session has not
    /// published (plan §17, DoD2). Nil everywhere else — `InitialFeedLoadingView()` is the legacy lane —
    /// and then this view is the legacy surface it was before the slice: `FeedLoadingDisplay.forSurface`
    /// is where the two lanes split.
    var session: MainFeedLoadingStatement? = nil
    var arrivals = FeedArrivals()
    var kinds: [MediaKind: Int] = [:]
    /// Legacy surfaces that measure their own arrivals (Smart Feeds) use the
    /// same arrival board as the runtime's waiting screen instead of a spinner.
    var showsArrivals = false
    var titleOverride: String? = nil
    var filterReport: SmartFeedFilterReport? = nil

    /// What this surface draws. It is the only thing the body reads, so the legacy counters are read on
    /// exactly one lane and the session's lane cannot read them at all.
    private var display: FeedLoadingDisplay {
        FeedLoadingDisplay.forSurface(session: session, loader: loader)
    }

    private var displayTitle: String { titleOverride ?? display.title }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Spacer(minLength: max(88, proxy.size.height * 0.13))

                StartupSignalView(
                    accent: engine.ink,
                    isReady: display.isReady,
                    reduceMotion: reduceMotion
                )
                .frame(width: 152, height: 72)
                .drawingGroup()  // Offload wave rendering to GPU/Metal, keeps main thread free

                Text(displayTitle)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .contentTransition(.numericText())
                    .animation(.smooth, value: display.displayedCount)
                    .padding(.top, 22)

                if let filterReport {
                    SmartFeedFilterReportView(report: filterReport)
                        .padding(.top, 16)
                }

                if session != nil || showsArrivals {
                    FeedArrivalsView(arrivals: arrivals, kinds: kinds, accent: engine.ink, reduceMotion: reduceMotion)
                        .padding(.top, 20)
                } else {
                    Text(String(localized: "We are keeping you entertained while the content arrives."))
                        .font(.subheadline)
                        .foregroundStyle(.quiet)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 330)
                        .padding(.top, 8)

                    VStack(spacing: 8) {
                        // The bar is the runway's own instrument: it fills with `fetched/target`. The
                        // session's lane has no such fraction, so it draws no bar rather than an empty one.
                        if display.hasProgressBar {
                            GeometryReader { bar in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.secondary.opacity(0.14))
                                    Capsule()
                                        .fill(display.isReady ? Color.green : engine.accent)
                                        .frame(width: max(4, bar.size.width * display.progressFraction))
                                }
                            }
                            .frame(height: 5)
                            .animation(.smooth(duration: 0.3), value: display.progressFraction)
                        }

                        HStack {
                            Text(verbatim: display.detail)
                                .contentTransition(.numericText())
                                .animation(.smooth, value: display.displayedCount)
                            Spacer()
                            if let percentage = display.percentage {
                                Text(verbatim: percentage)
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.quiet)
                    }
                    .frame(maxWidth: 290)
                    .padding(.top, 28)

                    VStack(spacing: 7) {
                        Text(String(localized: "Loading articles"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.quiet)

                        ZStack {
                            Text(displayedSourceName.isEmpty ? display.title : displayedSourceName)
                                .id(displayedSourceName)
                                .transition(.opacity)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(engine.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300, minHeight: 42)
                    }
                    .padding(.top, 34)
                }

                Spacer(minLength: 44)
            }
            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            .padding(.horizontal, 24)
        }
        .drawingGroup()  // Offload entire loading view to GPU/Metal — zero main-thread rendering
        .disabled(true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("initial-feed-loading")
        .accessibilityLabel(displayTitle)
        .accessibilityValue(
            arrivals.items > 0
                ? String(localized: "\(arrivals.items.formatted()) stories and episodes so far")
                : display.accessibilityValue
        )
        // The doctrine's headline case ("close and reopen … no loading screen") is not measurable from the test side:
        // `XCUIApplication.launch()` returns only when the app is idle, which on a warm relaunch is ~2.2 s in, so the
        // test can only sample from there onward and the earlier window is unobserved. These lines timestamp the
        // surface in the *app's* log — where `page[restore]` and `publishCards firstPaint` already live — so the whole
        // window is covered by instruments the harness cannot block.
        .onAppear {
            Log.ui.info(
                "surface[initial-loading] appear source=\(display.source) label=\(displayTitle) value=\(display.accessibilityValue)"
            )
        }
        .onDisappear { Log.ui.info("surface[initial-loading] disappear") }
        // The surface appears once and the statement then changes in place, so the line above states
        // only the first one. This is the rest of them, in the app's own log beside `page-source=`: it is
        // where "which lane, and what does it say" is readable after the fact.
        .onChange(of: display) { _, next in
            Log.ui.info(
                "surface[initial-loading] statement source=\(next.source) label=\(displayTitle) value=\(next.accessibilityValue)"
            )
        }
        .task {
            while !Task.isCancelled {
                // The rotation is the runway's own chrome (the sources it just fetched). The session's
                // lane states counts and not titles, so it rotates nothing and the title stands.
                let names = display.rotatingSourceTitles
                if nextSourceNameIndex < names.count {
                    let backlog = names.count - nextSourceNameIndex
                    let step = max(1, backlog / 8)
                    let index = min(names.count - 1, nextSourceNameIndex + step - 1)
                    withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
                        displayedSourceName = names[index]
                    }
                    nextSourceNameIndex = index + 1
                }
                // One name at a time, readable: the rotation ran at 250 ms and the still showed three
                // names overlaid — a crossfade per 250 ms reads as a flicker, not as a ticker.
                try? await Task.sleep(for: .milliseconds(900))
            }
        }
    }
}

/// The Smart Feed's own funnel: what the saved term matches and what each
/// active filter leaves, so the bottleneck is visible while it searches.
private struct SmartFeedFilterReportView: View {
    let report: SmartFeedFilterReport

    var body: some View {
        VStack(spacing: 6) {
            if report.followsSources {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .frame(width: 16)
                    Text(verbatim: report.term)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(verbatim: "\(report.termSources)")
                        .monospacedDigit()
                }
                ForEach(report.steps) { step in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease")
                            .frame(width: 16)
                            .opacity(0)
                        Text(step.label)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(verbatim: "\(step.remaining)")
                            .monospacedDigit()
                            .foregroundStyle(step.remaining == 0 ? Color.red : Color.primary)
                    }
                }
            }
            if let contentSources = report.contentSources {
                HStack(spacing: 8) {
                    Label("Eligible for article search", systemImage: "doc.text.magnifyingglass")
                    Spacer(minLength: 8)
                    Text(verbatim: "\(contentSources)")
                        .monospacedDigit()
                }
            }
            Divider().opacity(0.4)
            if report.planned > 0 {
                Text(report.progress)
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: 300)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("smart-feed-filter-report")
    }
}

/// The wait, as it goes: how much has arrived and who has just answered, over what the catalogue holds.
private struct FeedArrivalsView: View {
    let arrivals: FeedArrivals
    let kinds: [MediaKind: Int]
    let accent: Color
    let reduceMotion: Bool

    var body: some View {
        VStack(spacing: 26) {
            HStack(alignment: .top, spacing: 8) {
                kind("newspaper", (kinds[.text] ?? 0) + (kinds[.forum] ?? 0), String(localized: "publications"))
                kind("headphones", kinds[.audio] ?? 0, String(localized: "podcasts"))
                kind("play.rectangle", kinds[.video] ?? 0, String(localized: "video channels"))
            }
            // Room kept for the row, so the title does not jump when it comes.
            .frame(minHeight: 62)

            VStack(spacing: 2) {
                Text(arrivals.items.formatted())
                    .font(.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
                    .contentTransition(.numericText(value: Double(arrivals.items)))
                Text(String(localized: "stories and episodes so far"))
                    .font(.subheadline)
                    .foregroundStyle(.quiet)
            }
            .opacity(arrivals.items > 0 ? 1 : 0)

            VStack(spacing: 10) {
                ForEach(arrivals.latest) { source in
                    HStack(spacing: 8) {
                        Text(source.title).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(verbatim: "+\(source.items.formatted())")
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .foregroundStyle(accent)
                    }
                    .font(.subheadline)
                    .opacity(source.id == arrivals.latest.first?.id ? 1 : 0.6)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: 300, minHeight: 130, alignment: .top)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.85), value: arrivals)
        .animation(reduceMotion ? nil : .smooth, value: kinds)
    }

    @ViewBuilder
    private func kind(_ symbol: String, _ count: Int, _ name: String) -> some View {
        if count > 0 {
            VStack(spacing: 3) {
                Image(systemName: symbol).foregroundStyle(accent).frame(height: 22)
                Text(count.formatted())
                    .font(.headline.monospacedDigit())
                    .contentTransition(.numericText())
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.quiet)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct StartupSignalView: View {
    let accent: Color
    let isReady: Bool
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 6) {
                ForEach(0..<13, id: \.self) { index in
                    let wave = reduceMotion
                        ? 0.45
                        : (sin(time * 4.2 + Double(index) * 0.72) + 1) / 2
                    Capsule()
                        .fill((isReady ? Color.green : accent).opacity(0.35 + wave * 0.65))
                        .frame(width: 5, height: 12 + wave * 42)
                }
            }
            .frame(width: 152, height: 72)
            .animation(.easeInOut(duration: 0.25), value: isReady)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Empty Filter
struct EmptyFilterView: View {
    let category: String
    var body: some View {
        ContentUnavailableView("No \(category) articles", systemImage: "rectangle.stack.fill", description: Text("This category has articles in the feed, but they may have been trimmed from the visible buffer. Try scrolling through All first.")).padding(.top, 80)
    }
}

/// The bottom of a feed that really did end.
///
/// The app used to stop in silence: nothing more to publish, nothing in the reservoir, no source eligible,
/// and the surface said nothing — which reads as a feed that broke, not as one that finished. This is the
/// whole of what it says, and the surface shows it only when the store is sure (`hasReachedTheEnd`).
struct EndOfFeedFooterView: View {
    let accent: Color

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .font(.title3)
                .foregroundStyle(accent.opacity(0.8))
            Text("You're all caught up")
                .font(.subheadline.weight(.medium))
            Text("Nothing left to show here right now. New articles arrive as the sources publish them.")
                .font(.caption)
                .foregroundStyle(.quiet)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 28)
        .padding(.bottom, 44)
        .padding(.horizontal, 32)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("end-of-feed")
    }
}

// MARK: - Header Button Style

extension View {
    func headerButtonStyle(accent: Color) -> some View {
        self.frame(width: 44, height: 44)
            .background(accent.opacity(0.1))
            .clipShape(Circle())
    }
}

/// The feed's cards, apart from the screen around them: a card passed changes the list, and used to redraw the
/// header, the sheets and every card on screen with it.
private struct FeedList: View, Equatable {
    let topPadding: CGFloat
    let legacyPageFallback: Bool
    let actions: PageActions

    @Environment(FeedLoader.self) private var loader
    @Environment(MainFeedRuntime.self) private var runtime
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var space = PageSpace()
    @State private var engine = CircadianEngine.shared

    /// The actions only write the screen's state, so an older copy of one does the same.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.topPadding == rhs.topPadding && lhs.legacyPageFallback == rhs.legacyPageFallback
    }

    var body: some View {
        let sections = runtime.presentation.sections
        LazyVStack(spacing: engine.cardGap) {
            Color.clear.frame(height: 0).id("top")
            // Bookmark box header
            if loader.selectedBookmarkListID != nil {
                HStack {
                    Image(systemName: "bookmark.fill")
                        .foregroundStyle(engine.ink)
                    Text(loader.selectedBookmarkListName ?? "Bookmarks".shown)
                        .font(.headline)
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            LookInviteView()
            ForEach(sections) { section in
                Section {
                    // Rows are the runtime's presentation, already ordered: the card carries identity, media and
                    // chrome. Nothing here inspects the item to decide any of them.
                    ForEach(section.pages) { page in
                        PageView(page: page, actions: actions)
                            .equatable()
                            .id(page.id)
                    }
                } header: {
                    if section.showsHeader {
                        sectionHeader(section.title)
                    }
                }
            }

            // Filters/search matched nothing, but the feed itself
            // has content — show guidance instead of a blank screen.
            if legacyPageFallback && sections.isEmpty {
                EmptyFilterView(category: loader.selectedNodeNames.joined(separator: ", "))
            }

            // A feed that ends in silence reads as a broken feed. When the page really is at
            // the end — nothing more to publish, nothing left in the reservoir, no source
            // eligible — say so, once, at the bottom.
            if runtime.showsEndOfFeed(legacyReachedEnd: loader.hasReachedTheEnd), !sections.isEmpty {
                EndOfFeedFooterView(accent: engine.ink)
            }
        }
        // Cards that arrive after the first page *enter* instead of appearing, and only while the page fits on
        // the screen: cards added far below move nothing the reader sees, and animating them costs frames of a
        // scroll.
        .animation(
            reduceMotion ? nil : .easeOut(duration: 0.28),
            value: min(8, sections.reduce(0) { $0 + $1.rows.count })
        )
        .padding(.top, topPadding)
        .scrollTargetLayout()
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { space.width = $0 }
        .onGeometryChange(for: CGFloat?.self, of: { $0.bounds(of: .scrollView)?.height }) { height in
            if let height { space.height = height }
        }
        .environment(space)
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack {
            Text(LocalizedStringKey(title))
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.quiet)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

/// One card of the feed. The same row draws the same card: only the ones that changed are drawn again.
struct FeedListRow: View, Equatable {
    let row: MainFeedRow
    let onOpen: (FeedItem) -> Void
    let onCopy: () -> Void
    let onPlaybackFailed: () -> Void
    let onViewSource: (FeedItem) -> Void
    let onAddSourceToCollection: (FeedItem) -> Void

    @Environment(MainFeedRuntime.self) private var runtime

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.row === rhs.row }

    var body: some View {
        FeedItemView(
            item: row.item,
            card: row.card,
            mediaSlot: row.mediaSlot,
            onOpen: { onOpen(row.item) },
            onCopy: onCopy,
            onPlaybackFailed: onPlaybackFailed,
            onViewSource: { onViewSource(row.item) },
            onAddSourceToCollection: { onAddSourceToCollection(row.item) }
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        // The callback fires as the row crosses the threshold, never on a render, and leaving says nothing: what is
        // recorded is that a card was shown. Who hears it is the runtime's decision, per page.
        .onScrollVisibilityChange(threshold: MainFeedRuntime.cardVisibilityThreshold) { visible in
            if visible { runtime.cardBecameVisible(itemID: row.item.id) }
        }
    }
}

/// The header's chip, by itself: the numbers it shows move all the time and nothing else on the screen reads them.
private struct FeedStatusChip: View {
    @Environment(MainFeedRuntime.self) private var runtime

    var body: some View {
        // The chip is drawn for the whole screen, so on the page the session owns it is the session's in every
        // state of that surface: preparing, content and empty.
        CompactFeedStatus(session: runtime.sessionChipStatement)
    }
}
