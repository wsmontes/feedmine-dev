import Foundation
import Observation
import FeedDomain
import FeedRuntime
import FeedStorage
import FeedUIBridge
import UIKit

/// Joins `FeedScreenStore` to the runtime that owns the consequences of an intent.
///
/// The store takes its handler at init and the runtime that owns the store builds it, so the two are
/// joined through one indirection instead of a reference cycle. The store stays a plain transport: it
/// reduces nothing and performs nothing (plan §11).
@MainActor
final class MainFeedIntentRouter {
    private var handler: ((FeedSessionIntent) -> Void)?

    func connect(_ handler: @escaping (FeedSessionIntent) -> Void) {
        self.handler = handler
    }

    func send(_ intent: FeedSessionIntent) {
        handler?(intent)
    }
}

/// What the session did when this launch started it.
///
/// It is the runtime's own statement rather than a log string, because the surface state below reads
/// it: "there was nothing to acquire from" is an answer the reader has to be given, not a message only
/// the log carries.
enum MainFeedSessionState: Equatable {
    /// `attach` has not run, or the catalogue has not been read yet: this launch is still in its
    /// bootstrap and the acquisition owner has been given nothing to watch.
    case notStarted
    /// The catalogue was read and the acquisition owner took on the sources this launch watches: the
    /// session is acquiring from them.
    case acquiring(sources: Int)
    /// The session refused to start because this launch had no catalogue to acquire from.
    case noCatalogue

    var diagnostic: String {
        switch self {
        case .notStarted: return "session=none"
        case .acquiring(let sources): return "session=acquiring(sources=\(sources))"
        case .noCatalogue: return "session=no-catalogue"
        }
    }
}

/// The page the screen draws in a launch whose runtime owns acquisition (plan §17: the feed UI receives
/// exclusively the session boundary's snapshots and intents).
///
/// It answers the three questions the screen used to ask the legacy loader — which phase the feed is
/// in, whether there is a page to draw, and which empty surface to show — from the session's own
/// publication. It has no access to `FeedLoader` by construction: the store keeps running in this mode
/// (hydration, filters, taxonomy, the cached page) and it is still the page for every selection the
/// session's plan was not built for, but it is not *this* surface's source of truth.
enum MainFeedSessionSurface: Equatable {
    /// The session has not published a snapshot yet: the screen shows the preparing surface.
    case preparing
    /// The session published an edition with cards: the screen draws the snapshot's rows.
    case content
    /// The session published an edition with no cards — or refused to start because this launch had no
    /// catalogue at all — and the screen draws the empty surface in the variant the runtime can state.
    case empty(FeedEmptyMode)

    /// The state one session's publication states.
    ///
    /// There is no `FeedLoader` in this function, and that is the property this slice exists to keep:
    /// the answer cannot be the legacy page's phase, its item count or its filters.
    static func forSession(
        snapshot: FeedPresentationSnapshot?,
        state: MainFeedSessionState,
        turning: Bool = false
    ) -> MainFeedSessionSurface {
        switch state {
        case .noCatalogue:
            // Nothing to acquire from is a definitive answer, not a wait: the legacy store has no
            // sources either, and the reader is shown the surface that says so.
            return .empty(.noSourcesEnabled)
        case .notStarted, .acquiring:
            // Under filters just chosen, the page those filters excluded is not an answer.
            guard let snapshot, !turning else { return .preparing }
            return snapshot.cards.isEmpty ? .empty(.generic) : .content
        }
    }
}

/// What the loading surface says on a launch whose runtime owns acquisition (plan §17, DoD2).
///
/// The legacy loading chrome reads the startup runway's counters — how many source fetches the *legacy*
/// engine has completed against its own target — and in the acquiring mode that engine's requests are
/// refused by the gate (`baseline.md` §8.26), so the number it showed was not this launch's acquisition
/// at all. This is the runtime's own statement instead.
///
/// There is no fraction in it, and that is the point: the legacy chrome filled a bar and printed
/// `Int(progressFraction * 100)%`, and the runtime has no measurement for "how much of the feed is
/// loaded". Plan §16's rule is that no figure is stated without one (`sem inventar números "aprovados"`),
/// so the surface states what the session did — the catalogue it is acquiring from and how many sources
/// the acquisition owner took on — rather than a percentage.
enum MainFeedLoadingStatement: Equatable {
    /// The catalogue has not been read yet, so the session states nothing about sources: the launch is
    /// in its bootstrap (OPML, taxonomy, the first page) and the acquisition owner has not been given
    /// anything to watch.
    case readingCatalogue
    /// The session is acquiring: `catalogueSources` sources were offered to the acquisition owner, which
    /// took on `watched` of them.
    case acquiring(catalogueSources: Int, watched: WatchedSources)
    /// Nothing to acquire from: this launch had no catalogue. The screen draws the empty surface for it
    /// (`MainFeedSessionSurface.empty(.noSourcesEnabled)`), never this one; the case exists so the
    /// mapping is total and so a surface that ever did draw it could not fall into the legacy lane.
    case noCatalogue

    /// The acquisition owner's own watch report in the surface's terms: how many of the catalogue's
    /// sources this launch watches, and how many of them no target could be composed for
    /// (`V2AcquisitionReport.watched` / `.refused`). The count is the window the owner showed the
    /// coordinator at watch time (`V2Acquisition.windowWidth`), not the whole catalogue: the window moves
    /// as demand persists, so it is progress rather than a total.
    struct WatchedSources: Equatable {
        let count: Int
        let refused: Int
    }

    /// The statement one session's state and the acquisition owner's watch report produce.
    ///
    /// There is no `FeedLoader` in this function, the same way there is none in
    /// `MainFeedSessionSurface.forSession`: the answer cannot be the legacy runway's counters. The
    /// report is nil in exactly one combination — a session that has not reached the owner — and that
    /// combination is `.readingCatalogue`'s, because the runtime writes the state and the report in the
    /// same turn (`MainFeedRuntime.startSession`).
    static func forSession(
        state: MainFeedSessionState,
        report: V2AcquisitionReport?
    ) -> MainFeedLoadingStatement {
        switch state {
        case .notStarted:
            return .readingCatalogue
        case .noCatalogue:
            return .noCatalogue
        case .acquiring(let sources):
            return .acquiring(
                catalogueSources: sources,
                watched: WatchedSources(
                    // The report is the last watch's, which a filter may have left larger than its own sources.
                    count: min(report?.watched ?? 0, sources),
                    refused: report?.refused.count ?? 0
                )
            )
        }
    }
}

/// What the empty surface says on a launch whose runtime owns acquisition (plan §17, DoD2).
///
/// The legacy empty surface read six pieces of the legacy loader — the loading state, the source count,
/// the fetch error count, the total fetched, whether its page has any source at all and how many of them
/// are disabled — to choose between its variants and to fill their figures. On the surface a launch's
/// runtime owns, none of them describe this launch: in the acquiring mode the legacy engine's requests
/// are refused by the gate (`baseline.md` §8.26), so its error and fetch figures count an acquisition
/// that never happens, and the page it holds for this selection is the cached one.
///
/// This is the runtime's own statement instead, and it has no `FeedLoader` in it. It carries the empty
/// variant the session can state and, where the legacy wording stated a source count, the session's own
/// acquisition statement — which is `MainFeedLoadingStatement`, the loading surface's own value, so the
/// two surfaces on one launch cannot state its acquisition differently.
struct FeedEmptyStatement: Equatable {
    /// The empty variant. `MainFeedSessionSurface.empty` produces `.generic` (a published edition with
    /// no cards) and `.noSourcesEnabled` (nothing to acquire from) — never the legacy page's `.fetching`
    /// or `.noResults`, which are that page's filters' answers and not the session's.
    let mode: FeedEmptyMode
    /// The acquisition this launch states, as the loading surface states it too. No legacy counter is in
    /// it: the figures are the catalogue the session was offered and how many sources the acquisition
    /// owner took on.
    let acquisition: MainFeedLoadingStatement
    /// Every site of this feed is refusing requests: the page is empty because nobody answered.
    var isUnanswered = false

    /// The statement one session's surface and acquisition state produce.
    ///
    /// There is no `FeedLoader` here, the same way there is none in `MainFeedSessionSurface.forSession`:
    /// the answer cannot be the legacy page's loading state or its source count.
    static func forSession(
        surface: MainFeedSessionSurface,
        state: MainFeedSessionState,
        report: V2AcquisitionReport?,
        hosts: Set<String> = [],
        sitesDown: Set<String> = []
    ) -> FeedEmptyStatement? {
        guard case .empty(let mode) = surface else { return nil }
        return FeedEmptyStatement(
            mode: mode,
            acquisition: MainFeedLoadingStatement.forSession(state: state, report: report),
            isUnanswered: !hosts.isEmpty && hosts.isSubset(of: sitesDown)
        )
    }
}

/// The Main Feed's runtime for one launch (plan §13, §14 PR-13).
///
/// It opens the runtime, or records why it could not, and carries the screen's observations and intents. When
/// the runtime's database cannot be opened there is no `full`: the legacy store draws and fetches for that
/// launch, and the next one tries again.
@MainActor
@Observable
final class MainFeedRuntime: RuntimeBackgroundRefreshing {
    /// The runtime that acquires and draws the feed. Nil only when it could not be opened.
    let full: V2FullRuntime?
    let presentation: MainFeedPresentation
    /// The per-surface plans and the materialization identities every surface is given.
    ///
    /// The runtime owns it so the screen, the presentation and a card's action all read the same
    /// context: a card presented under one surface's identity cannot execute against another's.
    let surfaceContexts: SurfaceContextAdapters
    /// Why `full` is absent, when it is.
    let openingFailure: String?

    /// True when the runtime owns acquisition, so no legacy producer may issue a request.
    var ownsAcquisition: Bool { full != nil }
    /// What the session did when this launch started it, when this launch has one.
    private(set) var sessionState: MainFeedSessionState = .notStarted
    /// The acquisition owner's own watch report, as this runtime took it when the session started.
    ///
    /// It is the screen's copy of `V2FullRuntime.report`, taken in the one callback where the runtime
    /// states it (`V2FullRuntime.start(onWatched:)`), because the acquiring runtime is not observable and
    /// a read taken any later would be a read after the first publication — the loading surface the copy
    /// exists for is gone by then.
    private(set) var acquisitionReport: V2AcquisitionReport?
    /// What the sources have brought since the last watch, and what the catalogue holds by kind of content.
    /// Both are the waiting screen's, and nothing else reads them.
    private(set) var arrivals = FeedArrivals()
    private(set) var catalogueKinds: [MediaKind: Int] = [:]
    /// The sites this feed asks, and the ones that are down. Only the empty page reads them.
    private var catalogueHosts: Set<String> = []
    private var sitesDown: Set<String> = []
    private var unansweredTask: Task<Void, Never>?
    /// The session's own counters, when this launch has one, for the diagnostics line.
    var sessionDiagnostics: String { sessionState.diagnostic }

    /// What the loading surface says, when the screen is on the surface the session owns and the session
    /// has not published yet.
    ///
    /// Nil everywhere else — every mode that composes no acquiring runtime, and every selection this
    /// launch's session was not built for — and then the loading chrome reads the startup runway exactly
    /// as it did before this entry point existed.
    var sessionLoadingStatement: MainFeedLoadingStatement? {
        guard sessionSurface == .preparing else { return nil }
        return MainFeedLoadingStatement.forSession(state: sessionState, report: acquisitionReport)
    }

    /// What the empty surface says, when the screen is on the surface the session owns and the session
    /// states an empty page.
    ///
    /// Nil everywhere else — every mode that composes no acquiring runtime, and every selection this
    /// launch's session was not built for — and then the empty surface reads the legacy loader exactly as
    /// it did before this entry point existed. The guard is `sessionSurface`, the same value the loading
    /// statement is guarded by: the lane is selected by that value and never by a mode string.
    var sessionEmptyStatement: FeedEmptyStatement? {
        guard let surface = sessionSurface else { return nil }
        return FeedEmptyStatement.forSession(
            surface: surface,
            state: sessionState,
            report: acquisitionReport,
            hosts: catalogueHosts,
            sitesDown: sitesDown
        )
    }

    /// What the header chip states, when the screen is on the surface the session owns.
    ///
    /// The chip is drawn for the whole screen rather than for one of its content branches, so unlike the
    /// loading chrome it is the session's in **every** state of that surface — preparing, content and
    /// empty — and its guard is the surface itself rather than `sessionLoadingStatement`'s
    /// `sessionSurface == .preparing`. Nil everywhere else — every mode that composes no acquiring
    /// runtime, and every selection this launch's session was not built for — and then the chip reads the
    /// legacy startup runway exactly as it did before this entry point existed.
    ///
    /// The statement is `MainFeedLoadingStatement`, the loading surface's own value: the chip, the loading
    /// chrome and the empty surface of one launch state its acquisition in one sentence.
    var sessionChipStatement: MainFeedLoadingStatement? {
        guard sessionSurface != nil else { return nil }
        return MainFeedLoadingStatement.forSession(state: sessionState, report: acquisitionReport)
    }

    /// The page the screen draws in a launch whose runtime owns acquisition, or nil when the screen
    /// draws the legacy page.
    ///
    /// Nil is the answer in two cases, and they are different things: every mode that composes no
    /// acquiring runtime; and the acquiring mode on a selection its plan was not built for (a bookmark
    /// box, a Smart Feed, a collection — those keep their own legacy page, which the store still holds).
    ///
    /// Before the screen attaches, `pageSource` is `.none`: the launch claims its selection first, so the
    /// first frame is already that selection's, stating that nothing has been published.
    var sessionSurface: MainFeedSessionSurface? {
        switch presentation.pageSource {
        case .legacyPage:
            return nil
        case .sessionSnapshot where presentation.hidesEveryCard && !isTurningPage:
            return .empty(.generic)
        case .sessionSnapshot:
            _ = presentation.holdsCards  // What the screen follows of the snapshot.
            return MainFeedSessionSurface.forSession(
                snapshot: presentation.snapshot,
                state: sessionState,
                turning: isTurningPage
            )
        case .none:
            guard ownsAcquisition else { return nil }
            return MainFeedSessionSurface.forSession(snapshot: nil, state: sessionState)
        }
    }

    /// Whether the page says that it is finished. The old engine knows the end of its own page only: what it
    /// concluded about a selection the reader has left says nothing about the session's.
    func showsEndOfFeed(legacyReachedEnd: Bool) -> Bool {
        legacyReachedEnd && sessionSurface == nil
    }

    private weak var loader: FeedLoader?
    /// Schedules replenishment for one viewport observation the session did not take.
    ///
    /// Production routes it to the legacy store: a launch that owns acquisition answers the viewport
    /// through the session (`handle(.viewportChanged)`), so every trigger that reaches here belongs to the
    /// legacy lane — the modes that own no acquisition, and a launch whose composition failed. The seam
    /// exists so the trigger itself is observable without publishing a page (a real publication writes the
    /// process-wide page cache — `docs/runtime-v2/baseline.md` §8.3).
    private var replenishHandler: (@MainActor (_ lastVisibleOrdinal: Int, _ publishedOrdinalCount: Int) async -> Void)?
    private var refreshTask: Task<Void, Never>?
    /// The page at hand is about to be replaced: other filters were chosen, the stored page is of another view,
    /// or a refresh is taking its time. It is not drawn meanwhile.
    var isTurningPage: Bool { turningTo != nil || opensOnAnotherPage || awaitsTopics || coversForRefresh }
    private var turningTo: ReaderFilterRule? {
        didSet {
            guard (turningTo == nil) != (oldValue == nil) else { return }
            FeedMetrics.stopwatch(turningTo == nil ? "filter end" : "filter begin")
        }
    }
    /// The filters the session is being opened under, until it has a plan of its own.
    private var openingRule: ReaderFilterRule?
    private var opensOnAnotherPage = false
    /// The saved filters name topics, which are only known with the catalogue.
    private var awaitsTopics = false
    private var coversForRefresh = false
    private var refreshCount = 0
    private var refreshing: (number: Int, from: EditionID?)?
    private var lastCenterCardID: PublicationCardID?
    private var centerCrossingCount = 0
    private var cardVisibilityCount = 0
    /// How many opens this launch routed to the session's durable read path. `0` on a page the session
    /// does not own, where the open is the legacy store's own write (see `handle(.opened)`).
    private var sessionReadIntents = 0

    init(
        full: V2FullRuntime?,
        openingFailure: String?,
        router: MainFeedIntentRouter,
        presentation: MainFeedPresentation? = nil,
        surfaceContexts: SurfaceContextAdapters = SurfaceContextAdapters()
    ) {
        self.full = full
        self.openingFailure = openingFailure
        self.surfaceContexts = surfaceContexts
        let store = full == nil ? nil : FeedScreenStore(intentHandler: { intent in router.send(intent) })
        self.presentation = presentation ?? MainFeedPresentation(store: store, contexts: surfaceContexts)
        router.connect { [weak self] intent in self?.handle(intent) }
    }

    /// Builds a runtime around an already-built presentation.
    ///
    /// Only for tests that exercise the observation and intent path: production always goes through
    /// `launch`, which is the one place the mode is decided.
    /// - Parameter router: the same router the caller gave to its `FeedScreenStore`, so intents the
    ///   store forwards arrive here.
    static func testing(
        router: MainFeedIntentRouter,
        presentation: MainFeedPresentation,
        replenisher: @escaping @MainActor (Int, Int) async -> Void
    ) -> MainFeedRuntime {
        let runtime = MainFeedRuntime(
            full: nil,
            openingFailure: nil,
            router: router,
            presentation: presentation
        )
        runtime.replenishHandler = replenisher
        return runtime
    }

    static func launch(
        applicationSupportDirectory: URL = MainFeedRuntime.defaultApplicationSupportDirectory
    ) -> MainFeedRuntime {
        var full: V2FullRuntime?
        var failure: String?
        do {
            full = try V2FullRuntime.open(applicationSupportDirectory: applicationSupportDirectory)
        } catch {
            failure = error.localizedDescription
        }
        let runtime = MainFeedRuntime(full: full, openingFailure: failure, router: MainFeedIntentRouter())
        // Closed only once the runtime exists: without it the legacy store is the only one that can fetch.
        if full != nil { LegacyAcquisitionGate.close() }
        Log.feed.info("\(runtime.diagnostics)")
        return runtime
    }

    var diagnostics: String {
        var line = "runtime-v2 " + (openingFailure.map { "not-opened=\($0)" } ?? "opened")
        line += " presentation=\(presentation.store == nil ? "legacy" : "v2-snapshots")"
        line += " center-crossings=\(centerCrossingCount) visibility-samples=\(cardVisibilityCount)"
        line += " read-intents=\(sessionReadIntents)"
        line += " rejected-snapshots=\(presentation.rejectedSnapshotCount)"
        // The gate's own observable: how many legacy requests the mode refused. A launch whose runtime
        // owns acquisition that reports zero refusals either issued no legacy demand at all or was not
        // gated, and the two must be distinguishable from the log.
        line += " legacy-gate=\(LegacyAcquisitionGate.isClosed ? "closed" : "open")"
        line += " legacy-requests-refused=\(LegacyAcquisitionGate.refusedRequestCount)"
        return line
    }

    // MARK: - Lifetime

    /// Follows the loader whose page this screen renders. Called once the app has its loader.
    ///
    /// In a mode whose runtime owns acquisition, the screen does **not** follow the legacy page for the
    /// selection the session's plan was built for: it follows the session. The legacy store keeps running
    /// — hydration, filters, taxonomy, the cached page — and it keeps its own pages, so every other
    /// selection (a bookmark box, a Smart Feed, a collection) still draws its own content from it while
    /// its fetches are refused by the gate.
    func attach(loader: FeedLoader) {
        self.loader = loader
        replenishHandler = { [weak self] lastVisibleOrdinal, publishedOrdinalCount in
            guard let self, let loader = self.loader else { return }
            await loader.loadMoreIfNeeded(
                viewportLastVisibleOrdinal: lastVisibleOrdinal,
                publishedOrdinalCount: publishedOrdinalCount
            )
        }
        guard let full else {
            presentation.attach(loader)
            return
        }
        // The source registry is live user state: imports and enable/disable changes after launch must
        // replace the acquisition owner's catalogue. Observe its two revisions rather than individual
        // UI commands so every mutation path has the same effect.
        isCatalogueObservationAttached = true
        armCatalogueObservation()
        // What the reader asked for is observed beside which sources exist: an editorial change is a new
        // plan for this same session, not a catalogue restart (contract P0.4).
        armEditorialObservation()
        // A background demand is served by this same engine.
        RuntimeAcquisitionProvider.adopt(self)

        // The session's plan is built from the loader's own selectors, so the selection it owns is known
        // before the catalogue arrives — and it is claimed before the legacy page is followed, or the
        // cached page would be materialized for a surface the session is about to own.
        presentation.onSelectionChanged = { [weak self] contextKey in
            self?.adoptSelectionIfNeeded(contextKey)
        }
        let filtersAreRead = loader.restoreFiltersForOpening()
        guard Self.composes(loader) else {
            presentation.attach(loader)
            return
        }
        let surface = surfaceContexts.mainFeed(loader: loader)
        claimedSelection = surface.contextKeyText
        // The launch's own selection is the session's from the start, so the session's surface says "not
        // yet" rather than materializing the cached legacy page it is about to replace.
        presentation.beginSession(contextKey: surface.contextKeyText)
        presentation.attach(loader)
        startSession(full: full, surface: surface, loader: loader)
        awaitsTopics = !filtersAreRead
    }

    /// The selection the session currently owns, mirrored here because this is what decides whether a
    /// move is one the runtime serves.
    private var claimedSelection: String?
    private let boxes = BookmarkBoxes()
    /// A recipe reads the countries and topics that are off as well: only the source's own switch keeps it out.
    private static func isOff(_ url: String, in loader: FeedLoader) -> Bool {
        loader.activeRecipe == nil
            ? !loader.sourceRegistry.isSourceEnabled(url) : loader.sourceRegistry.isSourceExplicitlyDisabled(url)
    }
    /// Whether the runtime composes the selection on screen. A box's, a Smart Feed's and the click history's
    /// cards are stored posts: a session for one would draw the whole supply under a title that promised those.
    private static func composes(_ loader: FeedLoader) -> Bool {
        loader.selectedBookmarkListID == nil
            && !loader.activePreset.isSmartFeed && !loader.activePreset.isLastClicked
    }

    /// The current source-catalogue snapshot registered with the one acquisition owner.
    ///
    /// It is reused across context/session switches so a Bookmark Box cannot accidentally shrink the
    /// process-wide watch to the subjects visible in that box. It is invalidated only when
    /// `SourceRegistry.sourceRevision` or `enablementRevision` changes, at which point the same owner
    /// re-registers the new full enabled set.
    ///
    /// It belongs to one set of reader filters: a filter narrows what is worth fetching.
    private var launchDescriptors: LaunchSources?
    /// Those worked out since the catalogue last moved, by filters.
    private var launches: [ReaderFilterRule: LaunchSources] = [:]
    private var launchesStamp: [Int] = []
    private var aheadTask: Task<Void, Never>?
    /// The sources last worked out, kept while the next ones are.
    private var letIn: LaunchSources?

    private struct LaunchSources {
        let rule: ReaderFilterRule
        let descriptors: [V2AcquisitionSourceDescriptor]
        /// The sources the reader lets in: what is not here is not shown, however it was stored.
        let facts: [String: FeedSource]
        /// Whether `facts` is a list the reader made, where being absent means being taken out.
        let isCollection: Bool
        let kinds: [MediaKind: Int]
        /// One without a host is never down.
        let hosts: Set<String>
        let recipe: RecipeOfFeed?
    }
    /// What says where a feed takes its stories from, taken together with its plan.
    private struct Selection {
        let preset: PresetSelector
        let recipe: FeedRecipe?

        @MainActor init(_ loader: FeedLoader) {
            preset = loader.activePreset
            recipe = loader.activeRecipe
        }
    }
    /// The session's own, for while the reader is somewhere the runtime does not compose.
    private var ownSelection: Selection?
    private let recipes = RecipeCatalogue()
    private var editorialTask: Task<Void, Never>?
    private var isCatalogueObservationAttached = false
    /// Observable proof for tests/diagnostics that a live catalogue mutation restarted the owner rather
    /// than falling through to the gated legacy fetch path.
    private(set) var catalogueRestartCount = 0
    /// Observable proof for tests/diagnostics that an editorial change reached the live plan.
    private(set) var editorialRestartCount = 0

    /// Re-arms observation of the source catalogue after each mutation.
    ///
    /// `withObservationTracking` fires once, so the callback must re-arm itself. Only revisions are
    /// observed; deriving `enabledSources` here would allocate the complete source array on every
    /// observation pass.
    private func armCatalogueObservation() {
        guard isCatalogueObservationAttached, let loader else { return }
        withObservationTracking {
            _ = loader.sourceRegistry.sourceRevision
            _ = loader.sourceRegistry.enablementRevision
            _ = loader.presetSourcesRevision
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isCatalogueObservationAttached else { return }
                self.sourceCatalogueDidChange()
                self.armCatalogueObservation()
            }
        }
    }

    /// Invalidates the acquisition owner's catalogue after an import, removal or enablement change.
    ///
    /// If the reader is currently on a compatibility surface, only the cached descriptor set is
    /// invalidated; returning to a runtime-owned surface will rebuild it then. If the runtime-owned
    /// surface is visible now, its running session watches the new source set. The session itself is never
    /// replaced for it: at launch the catalogue arrives while the reader is already on the restored page,
    /// and a second session would take that page away from under them.
    private func sourceCatalogueDidChange() {
        launchDescriptors = nil
        guard ownsAcquisition,
              presentation.selectionContextKey == claimedSelection,
              let full,
              let loader
        else { return }
        catalogueRestartCount += 1
        followCatalogue(full: full, surface: surfaceContexts.mainFeed(loader: loader), loader: loader)
    }

    /// Re-arms observation of the reader's editorial inputs after each change.
    ///
    /// The catalogue observation above watches *which sources exist*; this one watches *what the reader
    /// asked for*. They are different events with different answers: a catalogue change re-registers the
    /// acquisition, an editorial change is a new plan for the same context and reaches the running
    /// session as a successor composition (contract P0.4). The properties are the loader's own selectors
    /// — the ones `SurfaceContextAdapters.mainFeedInputs` reads — so what is observed and what is
    /// composed cannot drift; `ContentFilterStore` is observed too, because the enabled filters are an
    /// editorial input with no selector on the loader.
    private func armEditorialObservation() {
        guard isCatalogueObservationAttached, let loader else { return }
        withObservationTracking {
            _ = loader.presetIdentity
            _ = loader.selectedRegion
            _ = loader.selectedContentType
            _ = loader.selectedLanguages
            _ = loader.selectedNodeIDs
            _ = SurfaceContextAdapters.declaredContentFilters
            _ = LookSettings.shared.appLook
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isCatalogueObservationAttached else { return }
                self.editorialInputsDidChange()
                self.armEditorialObservation()
            }
        }
    }

    /// Resolves the plan the reader's new inputs state and hands it to the live session.
    ///
    /// A change that moves the *context* (the preset or the bookmark box are part of the scope key) is not
    /// a revision change: `adoptSelectionIfNeeded` and the selection it follows own that case, and passing
    /// it here would ask one session to compose another screen's feed. What reaches the session is a plan
    /// for the context it already serves.
    private func editorialInputsDidChange() {
        guard ownsAcquisition,
              let full,
              let loader,
              let claimedSelection
        else { return }
        let surface = surfaceContexts.mainFeed(loader: loader)
        guard surface.contextKeyText == claimedSelection else { return }
        let selection = Selection(loader)
        ownSelection = selection
        let rule = ReaderFilterRule(plan: surface.plan.plan)
        if rule != full.currentPlan().map({ ReaderFilterRule(plan: $0.plan) }) ?? openingRule {
            turningTo = rule
        } else if turningTo != rule {
            // Back to the filters of the page on screen before the others reached the session.
            turningTo = nil
        }
        // The latest filter wins: one still working out its sources is not worth fetching for.
        editorialTask?.cancel()
        aheadTask?.cancel()
        editorialTask = Task { [weak self] in
            // Before the catalogue loads there is nothing to narrow; `startSession` watches it when it does.
            let launch = loader.sourceRegistry.sources.isEmpty
                ? nil
                : await self?.launchSources(for: surface.plan.plan, of: selection, loader: loader)
            guard !Task.isCancelled, let self else { return }
            if let launch, case .acquiring = self.sessionState {
                self.catalogueChanged(to: launch)
                self.sessionState = .acquiring(sources: launch.descriptors.count)
            }
            FeedMetrics.stopwatch("sources ready")
            await full.planReplaced(surface.plan, descriptors: launch?.descriptors, sources: launch?.facts, recipe: launch?.recipe)
            self.editorialRestartCount += 1
            guard !Task.isCancelled else { return }
            self.turningTo = nil
            self.prepareNextPages()
        }
    }

    /// Uncovers the page once it is the one the reader's filters asked for.
    private func pageArrived(_ page: FeedPresentationSnapshot, full: V2FullRuntime) {
        if let refreshing, refreshing.from != page.editionID { refreshEnded() }
        guard let current = full.currentPlan(), page.editorialRevision == current.editorialRevision else { return }
        if opensOnAnotherPage { opensOnAnotherPage = false }
        if let turningTo, ReaderFilterRule(plan: current.plan) == turningTo { self.turningTo = nil }
    }

    /// Whatever could be composed has been: with nothing better to show, the page at hand is the page.
    private func openingEnded() {
        opensOnAnotherPage = false
        awaitsTopics = false
    }

    /// The acquisition work for a plan's filters, reused while neither the filters nor the catalogue move.
    private func launchSources(for plan: FeedPlan, of selection: Selection, loader: FeedLoader) async -> LaunchSources {
        let rule = ReaderFilterRule(plan: plan)
        let stamp = catalogueStamp(loader)
        if let ready = launches[rule], stamp == launchesStamp {
            letIn = ready
            launchDescriptors = ready
            return ready
        }
        let launch = await workOutSources(for: plan, of: selection, rule: rule, loader: loader)
        if stamp == catalogueStamp(loader) {
            remember(launch, stamp: stamp)
            launchDescriptors = launch
            letIn = launch
        }
        return launch
    }

    private func catalogueStamp(_ loader: FeedLoader) -> [Int] {
        [
            Int(loader.sourceRegistry.sourceRevision), Int(loader.sourceRegistry.enablementRevision),
            loader.presetSourcesRevision
        ]
    }

    private func remember(_ launch: LaunchSources, stamp: [Int]) {
        // Worked out while the recipe was changing: these sources are of the other one.
        if let recipe = launch.recipe, recipe.identity != launch.rule.preset { return }
        // One for each kind of content. More would be other filters', and each is a list of the whole catalogue.
        if stamp != launchesStamp || launches.count >= 5 { launches = [:] }
        launchesStamp = stamp
        launches[launch.rule] = launch
    }

    /// What the reader is most likely to ask next is a new page or another kind of content: the sources and the first
    /// pictures of each are got ready while they read, and the change is there when they make it.
    private func prepareNextPages() {
        aheadTask?.cancel()
        // Pictures that may never be seen are not worth a short battery or a metered line.
        guard ownsAcquisition, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              loader?.networkMonitor.isConstrained == false else { return }
        aheadTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            let shown = self?.loader?.selectedContentType ?? .all
            for kind in [shown] + [.video, .audio, .text, .all].filter({ $0 != shown }) {
                guard !Task.isCancelled, let self, let full = self.full, let loader = self.loader,
                      Self.composes(loader) else { return }
                guard let plan = self.surfaceContexts.mainFeedPlan(loader: loader, showing: kind) else { continue }
                let rule = ReaderFilterRule(plan: plan.plan)
                let stamp = self.catalogueStamp(loader)
                let launch: LaunchSources
                if let ready = self.launches[rule], stamp == self.launchesStamp {
                    launch = ready
                } else {
                    launch = await self.workOutSources(for: plan.plan, of: Selection(loader), rule: rule, loader: loader)
                    guard !Task.isCancelled, stamp == self.catalogueStamp(loader) else { return }
                    self.remember(launch, stamp: stamp)
                }
                await full.prepareAhead(plan, sources: launch.facts)
            }
        }
    }

    private func workOutSources(
        for plan: FeedPlan, of selection: Selection, rule: ReaderFilterRule, loader: FeedLoader
    ) async -> LaunchSources {
        var preset: PresetSources?
        do {
            preset = try await loader.presetSources(of: selection.preset, recipe: selection.recipe)
        } catch {
            Log.feed.error("runtime-v2 preset-sources-unreadable error=\(String(describing: error))")
        }
        var recipe: RecipeOfFeed?
        if case .recipe(let asked) = preset {
            recipe = RecipeOfFeed(
                identity: selection.preset.identity(digest: asked.editorialDigest),
                compiled: await recipes.compiled(asked, registry: loader.sourceRegistry)
            )
        }
        let sources = await ReaderFilterRule.scope(
            for: plan, registry: loader.sourceRegistry, preset: preset, compiled: recipe?.compiled
        )
        await loader.sourceRegistry.settleActiveCounts()
        let lookup = loader.sourceRegistry.lookupSnapshot()
        let enabled = loader.sourceRegistry.enabledSources
        let narrows = rule.isPreset && preset != nil
        var isCollection = false
        if narrows, case .members = preset { isCollection = true }
        return await Task.detached(priority: .userInitiated) { [recipe] in
            let facts = !narrows && rule.readsWholeCatalogue
                ? lookup.withoutDisabled
                : Dictionary((narrows ? sources : enabled).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let descriptors = V2AcquisitionSourceDescriptor.descriptors(
                for: sources, inLanes: rule.isShowcase, of: recipe?.compiled
            )
            return LaunchSources(
                rule: rule,
                descriptors: descriptors,
                facts: facts,
                isCollection: isCollection,
                kinds: descriptors.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 },
                hosts: Set(descriptors.map { $0.host ?? "" }),
                recipe: recipe
            )
        }.value
    }

    /// Adopts a selection the reader moved to, when its cards are ones the runtime can compose.
    ///
    /// The presentation reports every move off the session's selection and this decides: a preset gets a
    /// session of its own, and what is only stored (`composes`) keeps the page read from there.
    private func adoptSelectionIfNeeded(_ contextKey: String) {
        guard let full, let loader else { return }
        guard contextKey != claimedSelection else { return }
        guard Self.composes(loader) else { return }
        let surface = surfaceContexts.mainFeed(loader: loader)
        claimedSelection = surface.contextKeyText
        // The stored page is the old engine's, with whatever it last fetched: the reader waits for the real one.
        presentation.beginSession(contextKey: surface.contextKeyText)
        startSession(full: full, surface: surface, loader: loader)
    }

    /// Composes the launch's session and starts following its snapshots.
    ///
    /// The plan comes from the loader's own selectors (`SurfaceContextAdapters`), which is why this is
    /// where the session is built rather than at launch: a plan that named no context would be a plan
    /// for no screen.
    private func startSession(full: V2FullRuntime, surface: FeedSurfaceContext, loader: FeedLoader) {
        // The mode's read path for local content search (plan §14 PR-14 clause two): a launch whose
        // runtime owns acquisition searches the index Admission fills, and the two are installed
        // together so the search cannot read an index this mode does not write. `stop()` removes it
        // again, the way it reopens the gate.
        loader.useCanonicalContentSearch(
            CanonicalContentSearch(database: full.database, registry: loader.sourceRegistry)
        )
        keepAnswers(full: full, loader: loader)
        presentation.isSaved = { [weak loader] in loader?.bookmarkedIDs.contains($0) ?? false }
        boxes.preferred = { [weak loader] in loader?.preferredBookmarkListID }
        presentation.catalogued = { [weak loader] in loader?.source(forURL: $0) }
        presentation.turnedOff = { [weak self, weak loader] url in
            guard let self, let loader, let letIn = self.letIn,
                  letIn.facts[OPMLParser.normalizeURL(url)] == nil
            else { return false }
            // A source the catalogue has not named yet was not turned off by anyone.
            return letIn.isCollection || loader.removedSourceURLs.contains(OPMLParser.normalizeURL(url))
                || (loader.source(forURL: url) != nil && Self.isOff(url, in: loader))
        }
        loader.clearRuntimeHistory = { Task { await full.clearHistory() } }
        loader.recipeSupply = full.database
        loader.runtimePage = { [weak presentation] in presentation?.sections.flatMap(\.rows) ?? [] }
        sessionTask?.cancel()
        catalogueTask?.cancel()
        sessionStartCount += 1
        turningTo = nil
        openingRule = ReaderFilterRule(plan: surface.plan.plan)
        ownSelection = Selection(loader)
        opensOnAnotherPage = false
        awaitsTopics = false
        refreshEnded()
        sessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // A session that was already running belongs to the selection the reader has left. Its
            // intervals flush, its tasks are cancelled and its pins are released (plan §11) before the
            // next one opens; on the first start there is nothing to end, which is why this needs no
            // guard of its own.
            await full.teardown()
            // The reader's stored page first, and the catalogue after it. `attach` runs before
            // `loader.start()` — the screen attaches its runtime and only then starts the loader — and the
            // sources arrive with the OPML load, which is the slow part of bootstrap. Waiting for them put
            // the catalogue between the reader and a publication that needs neither catalogue nor
            // network: a valid local edition could be delayed by tens of seconds of OPML work it does not
            // depend on (contract I-4, P0.3). So the session opens on the plan alone — it restores the
            // checkpoint and the stored edition and paints them — and the acquisition follows when the
            // catalogue exists.
            await full.start(
                plan: surface,
                renderEnvironment: MainFeedPresentation.renderEnvironment(),
                userActions: Self.durableUserActions(full: full, loader: loader, boxes: self.boxes),
                onPageOwed: { self.opensOnAnotherPage = true },
                onSnapshot: { [weak self] snapshot, media in
                    await self?.presentation.prepareRows(for: snapshot, media: media)
                    guard !Task.isCancelled, let self else { return }
                    self.presentation.applySnapshot(
                        snapshot, localMedia: media.images, audio: media.audio, sources: media.sources,
                        facts: media.facts, seconds: media.seconds
                    )
                    self.pageArrived(snapshot, full: full)
                }
            )
        }
        followCatalogue(full: full, surface: surface, loader: loader)
    }

    private var answersTask: Task<Void, Never>?

    /// What a search or a source page downloads also becomes supply for the feed (`RSSFetcher.sharesAnswers`), one
    /// document at a time and behind the reader's own results.
    private func keepAnswers(full: V2FullRuntime, loader: FeedLoader) {
        guard answersTask == nil else { return }
        let (answers, arrived) = AsyncStream.makeStream(of: FeedAnswer.self)
        loader.reportAnswers { arrived.yield($0) }
        answersTask = Task(priority: .utility) {
            for await answer in answers { await full.keep(answer) }
        }
    }

    /// The plan of the session `surface` opened: what the loader asks for, or what the session runs on while the loader
    /// is on another selection.
    private func ownPlan(_ full: V2FullRuntime, _ surface: FeedSurfaceContext, _ loader: FeedLoader) -> ResolvedFeedPlan {
        let asked = surfaceContexts.mainFeed(loader: loader)
        guard asked.contextKeyText != surface.contextKeyText else {
            ownSelection = Selection(loader)
            return asked.plan
        }
        return full.currentPlan() ?? surface.plan
    }

    /// Hands the running session the sources it acquires from, now and again whenever they change.
    private func followCatalogue(full: V2FullRuntime, surface: FeedSurfaceContext, loader: FeedLoader) {
        catalogueTask?.cancel()
        let opening = sessionTask
        catalogueTask = Task { @MainActor [weak self] in
            await opening?.value
            guard !Task.isCancelled, let self else { return }
            // The process-wide source set is reused across *surface* adoption: a Bookmark Box must not
            // replace the acquisition catalogue with a narrower selection. Imports and enablement changes
            // invalidate `launchDescriptors` through the registry-revision observer above; only that
            // explicit catalogue mutation causes this branch to rebuild the enabled set.
            if self.launchDescriptors == nil {
                let isEmpty = await self.catalogue(loader).isEmpty
                guard !Task.isCancelled else { return }
                guard !isEmpty else {
                    self.sessionState = .noCatalogue
                    self.openingEnded()
                    Log.feed.error("runtime-v2: no catalogue sources to acquire from; the session is not started")
                    return
                }
            }
            // The filters are restored around the catalogue load, so they are read now and not at attach.
            // Fetching before they are would open on a page the reader filtered out.
            while loader.isRestoringFilters {
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled else { return }
            }
            await full.reportArrivals { [weak self] arrival in
                Task { @MainActor in self?.arrivals.add(arrival) }
            }
            await full.reportSitesDown { [weak self] sites in
                Task { @MainActor in self?.sitesDownChanged(to: sites) }
            }
            // A filter that moves meanwhile is read again, up to the moment of the watch: sources of the one before
            // would take the place of its own.
            var launch: LaunchSources
            repeat {
                let plan = self.ownPlan(full, surface, loader).plan
                launch = await self.launchSources(for: plan, of: self.ownSelection ?? Selection(loader), loader: loader)
                guard !Task.isCancelled else { return }
                // The session opened on the plan of the moment it started, and a change that landed while it was
                // opening had no session to reach.
                let latest = self.ownPlan(full, surface, loader)
                if launch.rule == ReaderFilterRule(plan: latest.plan), full.currentPlan()?.plan != latest.plan {
                    await full.planReplaced(latest)
                    guard !Task.isCancelled else { return }
                }
            } while launch.rule != ReaderFilterRule(plan: self.ownPlan(full, surface, loader).plan)
            FeedMetrics.stopwatch("sources ready")
            if full.owesPageForPlan { self.opensOnAnotherPage = true }
            self.awaitsTopics = false
            self.presentation.sourcesChanged()
            await full.watch(
                descriptors: launch.descriptors,
                sources: launch.facts,
                recipe: launch.recipe,
                for: launch.rule
            ) { [weak self] report in
                guard let self else { return }
                // Together, in one turn: the state and the report the loading surface's statement is
                // built from. A state that arrived without its report would make the surface state a
                // watch that has not happened (see `MainFeedLoadingStatement.forSession`). The state is
                // written even when the restore already painted: the surface reads its own snapshot, and
                // the statement is what the loading chrome would say if there were no page.
                self.acquisitionReport = report
                self.catalogueChanged(to: launch)
                self.sessionState = .acquiring(sources: launch.descriptors.count)
            }
            await full.waitForDelivery()
            guard !Task.isCancelled else { return }
            // Every card of the stored page is from a source that is off now: the reader gets another page
            // instead of being told that there is nothing.
            if self.presentation.hidesEveryCard {
                self.coversForRefresh = true
                await self.refresh()
                guard !Task.isCancelled else { return }
            }
            self.openingEnded()
            self.prepareNextPages()
        }
    }

    private func catalogueChanged(to launch: LaunchSources) {
        catalogueKinds = launch.kinds
        catalogueHosts = launch.hosts
    }

    /// The app's durable user-state port for a runtime card: the two databases a bookmark has to be
    /// readable in, and the runtime that projects it.
    ///
    /// It is built here because both halves need the loader's own store: a bookmark taken on a runtime card
    /// must be readable in the reader's bookmark boxes, which live there (ADR-004 D6, D12).
    @MainActor
    private static func durableUserActions(
        full: V2FullRuntime,
        loader: FeedLoader,
        boxes: BookmarkBoxes
    ) -> RuntimeCardUserActions {
        let bookmarks = loader.bookmarkStore
        let bridge = UserStateBridge(
            bookmarks: bookmarks,
            projections: UserStateProjectionStore(database: full.database)
        )
        // Repair both runtime projections from the durable user authority. This is deliberately
        // fire-and-forget: current content can render immediately, while a crash that landed the
        // user.sqlite operation but not one of the runtime projections is repaired idempotently.
        Task { @MainActor in
            _ = await bridge.reconcileForLaunch()
        }
        loader.markBookmarksInRuntime = { _ = await bridge.reconcileForLaunch() }
        return RuntimeCardUserActions(
            cards: full.repository,
            userState: bridge,
            legacy: LegacyContentProjection(
                bookmarks: bookmarks,
                mappings: LegacyMappingStore(),
                database: full.database
            ),
            boxes: boxes
        )
    }

    /// Waits until the loader has a catalogue, bounded and cancellable.
    ///
    /// Polling is deliberate here and is not the page's rule: the page waits on `withObservationTracking`
    /// because it must not take a second copy of a value that changes under it, while this waits for a
    /// *precondition* — "the catalogue exists" — that is monotone (a load fills it and nothing empties it
    /// mid-launch). The interval is coarse because the wait is on the order of the OPML load, and the
    /// deadline is what keeps a launch that never loads a catalogue from hanging on a spinning task.
    private func catalogue(_ loader: FeedLoader, within timeout: Duration = .seconds(30)) async -> [FeedSource] {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if !loader.sourceRegistry.sources.isEmpty {
                // Counted away from the main actor: asked for before that, they are counted here and now.
                await loader.sourceRegistry.settleActiveCounts()
                let sources = loader.enabledSources
                if !sources.isEmpty { return sources }
            }
            if Task.isCancelled { return [] }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return loader.enabledSources
    }

    private var sessionTask: Task<Void, Never>?
    private var catalogueTask: Task<Void, Never>?
    /// Observable proof for tests/diagnostics that one selection has one session.
    private(set) var sessionStartCount = 0

    /// Production has no caller: the process is the lifetime. Tests stop what they launched.
    func stop() {
        sessionTask?.cancel()
        catalogueTask?.cancel()
        editorialTask?.cancel()
        isCatalogueObservationAttached = false
        // The background demand's owner goes back to none: this launch is no longer composed, and a
        // provider left pointing at it would answer a demand through a stopped runtime.
        RuntimeAcquisitionProvider.resign(self)
        // The mode's process-wide state goes back the way it was found: the mirror sink, the drain
        // loop and the acquisition gate. Production never calls this (the process is the lifetime);
        // tests do, and a closed gate left behind would refuse the next test's legacy fetches.
        LegacyAcquisitionGate.open()
        // The mode's search read path goes back too: a store left pointing at a runtime database the
        // next launch does not compose would search an index nothing writes.
        loader?.useCanonicalContentSearch(nil)
        loader?.clearRuntimeHistory = nil
        loader?.markBookmarksInRuntime = nil
        loader?.recipeSupply = nil
        loader?.runtimePage = nil
        presentation.detach()
        refreshTask?.cancel()
    }

    // MARK: - Observations

    /// One viewport observation from the scroll surface.
    ///
    /// It carries identities, not pixels and not work: the ordinals are dictionary hits and the
    /// callback starts no selection, no fetch and no decode (ADR-007 H-16).
    ///
    /// In a launch whose runtime owns acquisition the reader may be on a selection the session's plan
    /// was not built for; those rows are the legacy page's, their ordinals are that page's own, and they
    /// mean nothing in the session's window — so the session is not told where the reader is on a page it
    /// does not own.
    func viewportChanged(visibleItemIDs: [String]) {
        if ownsAcquisition, presentation.pageSource != .sessionSnapshot { return }
        var first: (id: String, ordinal: Int)?
        var last: (id: String, ordinal: Int)?
        for id in visibleItemIDs {
            guard let ordinal = presentation.ordinalByItemID[id] else { continue }
            if first == nil || ordinal < first!.ordinal { first = (id, ordinal) }
            if last == nil || ordinal > last!.ordinal { last = (id, ordinal) }
        }
        guard let first, let last else {
            Log.feed.info("[Viewport] ids=\(visibleItemIDs.count) resolved=0 pageSource=\(String(describing: self.presentation.pageSource)) ordinals=\(self.presentation.ordinalByItemID.count) — observation dropped before the load-more path")
            return
        }

        let anchor = presentation.viewportAnchor(firstVisibleItemID: first.id)
        let sent = presentation.sendViewport(
            firstVisibleOrdinal: first.ordinal,
            lastVisibleOrdinal: last.ordinal,
            anchor: anchor
        )
        Log.feed.info("[Viewport] ids=\(visibleItemIDs.count) first=\(first.ordinal) last=\(last.ordinal) sent=\(sent ? 1 : 0) ownsAcq=\(self.ownsAcquisition ? 1 : 0) pageSource=\(String(describing: self.presentation.pageSource))")
        if !sent {
            replenish(lastVisibleOrdinal: last.ordinal)
        }
        reportCenterCrossing(firstVisibleOrdinal: first.ordinal, lastVisibleOrdinal: last.ordinal)
    }

    /// The fraction a card must be visible for this screen to report it.
    ///
    /// `onScrollVisibilityChange` fires with a Bool: the view knows a row crossed a threshold, and
    /// nothing about how much of it was on screen. This is that threshold, and it is the policy's own
    /// `minVisibleFraction`, so the observation below states the bound the view actually crossed instead
    /// of inventing a fraction — the screen passes this number as its scroll threshold, and the number
    /// the callback fires under and the number the observation declares are one by construction.
    static let cardVisibilityThreshold = ExposurePolicy.baseline.minVisibleFraction

    /// One row becoming visible, from the per-card visibility callback (ADR-007 D2).
    ///
    /// The callback fires on a transition, so the one thing it can state about a card is that it crossed
    /// the threshold and is now at least `cardVisibilityThreshold` visible. The observation carries
    /// exactly that: `edge: .entered`, the contract's own name for the crossing, and the declared bound
    /// as the fraction — never a measurement the renderer does not have. It is telemetry and not a
    /// request: it selects nothing, fetches nothing and decodes nothing, and no work is done in the
    /// callback (ADR-007 H-16). A row that merely re-renders reports nothing, because the callback is
    /// about a transition; a repeat that does arrive is a sample the tracker coalesces at its own window.
    ///
    /// The session is told only about the page it owns, and that page is decided the way the viewport
    /// observation decides it: a runtime row's item id is the display id the bridge synthesizes
    /// (`card:<card id>`), which names no `feed_item` row, so the legacy read-state write is meaningful
    /// only on a page whose rows are the legacy store's own. On every other selection, and in every other
    /// mode, that call is the one that runs — the same call, with the same id, that the screen made
    /// before this entry point existed.
    func cardBecameVisible(itemID: String) {
        if FeedHealth.shared.isListening { FeedHealth.shared.cardBecameVisible(itemID) }
        if presentation.pageSource == .sessionSnapshot, let card = presentation.cardByItemID[itemID] {
            // Both halves of the observation are validated values: the policy's own `minVisibleFraction`
            // and a direction this statement does not carry (it is not a movement across the viewport).
            if let observation = try? ViewportObservation(
                cardID: card.id,
                visibleFraction: Self.cardVisibilityThreshold,
                edge: .entered
            ) {
                presentation.send(.cardVisibility(observation))
            }
            return
        }
        loader?.markAsSeen(itemID)
    }

    // MARK: - Intents

    func opened(itemID: String) {
        guard let card = presentation.cardByItemID[itemID] else {
            loader?.markAsClicked(itemID)
            return
        }
        // The operation id is the app's, minted here like the bookmark's: the `read` fact is keyed by
        // the durable operation that owns it, and the port confirms under this same id (ADR-007 D7).
        let intent = FeedSessionIntent.opened(
            cardID: card.id,
            operationID: UUID().uuidString
        )
        if presentation.send(intent) {
            if presentation.pageSource == .sessionSnapshot, !card.isRead, let item = presentation.item(itemID) {
                Task { await loader?.learn(fromOpening: item) }
            }
            return
        }
        loader?.markAsClicked(itemID)
    }

    /// The bookmark control of a card. With a box, the card goes into that one, or out of it.
    func toggleBookmark(itemID: String, in box: Int64? = nil) {
        // The player keeps the episode of a card whose page is gone, and the card is still in the database.
        let cardID = presentation.pageSource == .sessionSnapshot ? presentation.cardByItemID[itemID]?.id : nil
        guard let cardID = cardID ?? Self.sessionCard(itemID) else {
            loader?.toggleBookmark(itemID, listID: box)
            return
        }
        let operationID = UUID().uuidString
        if let box { boxes.choose(box, for: operationID) }
        let isSaved = presentation.cardByItemID[itemID]?.isBookmarked ?? false
        let intent = FeedSessionIntent.toggleBookmark(
            cardID: cardID, wanted: box != nil || !isSaved, operationID: operationID
        )
        if presentation.send(intent) { return }
        loader?.toggleBookmark(itemID, listID: box)
    }

    private static func sessionCard(_ itemID: String) -> PublicationCardID? {
        guard itemID.hasPrefix("card:card:") else { return nil }
        return Int64(itemID.dropFirst("card:card:".count)).flatMap { try? PublicationCardID($0) }
    }

    /// One bounded background demand, served by the live runtime (contract I-9, P1.1).
    ///
    /// With no composed runtime there is nothing to serve it with: the demand is answered as empty rather
    /// than routed to an engine this launch does not own, which is the difference between "background did
    /// nothing" and "background woke a second acquisition tree".
    func runBackgroundMaintenance(_ demand: BackgroundRefreshDemand) async -> BackgroundRefreshDemandReport {
        guard let full else { return BackgroundRefreshDemandReport() }
        return await full.runBackgroundMaintenance(demand)
    }

    /// Runs a refresh. The page it replaces stays while the new one is nearly ready; past that it is covered,
    /// so that the reader does not start on cards about to be taken away.
    func coverWhileRefreshing(_ work: () async -> Void) async {
        FeedMetrics.stopwatch("refresh begin")
        defer { FeedMetrics.stopwatch("refresh end") }
        refreshCount += 1
        let refresh = refreshCount
        refreshing = (refresh, presentation.snapshot?.editionID)
        let cover = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.refreshing?.number == refresh else { return }
            self.coversForRefresh = true
        }
        await work()
        cover.cancel()
        if refreshing?.number == refresh { refreshEnded() }
        prepareNextPages()
    }

    private func refreshEnded() {
        refreshing = nil
        coversForRefresh = false
    }

    /// Reloads the page. The intent path owns the effect when there is one.
    func refresh() async {
        if presentation.send(.refresh) {
            await refreshTask?.value
            return
        }
        await loader?.pullToRefresh()
    }

    /// While the page is empty because its site does not answer, the reader has nothing to scroll and so
    /// nothing that would ask again. The page asks by itself until it has something.
    private func sitesDownChanged(to sites: Set<String>) {
        sitesDown = sites
        guard !sites.isEmpty, unansweredTask == nil else { return }
        unansweredTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled, !self.sitesDown.isEmpty else { break }
                if self.sessionEmptyStatement?.isUnanswered == true { await self.full?.askUnansweredSites() }
            }
            self?.unansweredTask = nil
        }
    }

    /// The reader came back to the app, or the network did. One owner answers: the old engine's own refresh
    /// is refused by the gate, so sending it there left the feed on screen without the news.
    func readerReturned() async {
        guard ownsAcquisition else {
            await loader?.refreshIfStale()
            return
        }
        await full?.readerReturned()
    }

    func sceneChanged(isActive: Bool) {
        guard let full else { return }
        Task {
            // Leaving writes down what was seen and releases old images: iOS is asked for the time to finish.
            var hold = UIBackgroundTaskIdentifier.invalid
            if !isActive {
                hold = UIApplication.shared.beginBackgroundTask {
                    UIApplication.shared.endBackgroundTask(hold)
                    hold = .invalid
                }
            }
            await full.lifecycleChanged(isActive ? .active : .background)
            if hold != .invalid { UIApplication.shared.endBackgroundTask(hold) }
        }
    }

    // MARK: - Intent effects

    private func handle(_ intent: FeedSessionIntent) {
        switch intent {
        case let .viewportChanged(firstVisibleOrdinal, lastVisibleOrdinal, anchor):
            // The observation is the session's to reduce, anchor included: it sets the anchor, shifts its
            // own window, closes the intervals of the cards it evicted and asks for at most one page per
            // tail ordinal (ADR-007 H-16, plan §11 — `FeedSessionReducer.shouldReplenish`). Replenishing
            // here instead — which the runtime did, through a refresh — made every visible update a
            // successor edition and acquired for it, whether or not the reader asked for one, and recorded
            // nothing from the anchor the renderer sent. A launch that owns no acquisition has no session
            // and keeps the legacy lane's own trigger.
            guard ownsAcquisition else {
                replenish(lastVisibleOrdinal: lastVisibleOrdinal)
                return
            }
            Task { [weak self] in
                await self?.full?.viewportChanged(
                    firstVisibleOrdinal: firstVisibleOrdinal,
                    lastVisibleOrdinal: lastVisibleOrdinal,
                    anchor: anchor
                )
            }
        case let .centerCrossed(cardID, direction):
            centerCrossingCount += 1
            // `centerCrossed` is a fact of its own (ADR-007 D5) and the interval it belongs to lives in
            // the session's tracker, so it has to reach the session: counting it here and handing it to no
            // one was telemetry the reader's own exposure history never saw. The count above stays the
            // boundary's own instrument, and on a page the session does not own it is the whole of what
            // this does — the rows there are not the session's cards.
            guard ownsAcquisition, presentation.pageSource == .sessionSnapshot else { return }
            Task { [weak self] in
                await self?.full?.centerCrossed(cardID: cardID, direction: direction)
            }
        case .cardVisibility(let observation):
            cardVisibilityCount += 1
            // The intent's effect is the session's: exposure is its own record of the cards it showed
            // (ADR-007 D1/D6), and the tracker there owns the coalescing, the dwell and every fact that
            // results. A launch that owns no acquisition has no session to record it, and the count above
            // is then the whole of what it does — the observation is dropped by being handed to no one,
            // never written by a second owner.
            guard ownsAcquisition else { return }
            Task { [weak self] in
                await self?.full?.trackExposure(observation)
            }
        case .opened(let cardID, let operationID):
            // The page decides, exactly as it does for a card's visibility: on the surface the session
            // owns, the open is the session's durable read (mirroring the bookmark), and the display id
            // the presentation synthesizes (`card:<card id>`) — which names no `feed_item` row — never
            // reaches the legacy read state. On every other page and in every other mode the legacy call
            // runs verbatim, with the id that page's own rows carry: a legacy row's open still writes
            // `feed_item.is_read`, in the acquiring mode included, because that page is that store's.
            guard presentation.pageSource == .sessionSnapshot else {
                guard let itemID = presentation.itemIDByCardID[cardID] else { return }
                loader?.markAsClicked(itemID)
                return
            }
            // A launch that composes no acquiring runtime has no session to receive it: the intent is
            // dropped by being handed to no one, never written by a second owner.
            guard ownsAcquisition else { return }
            sessionReadIntents += 1
            Task { [weak self] in
                await self?.full?.markRead(cardID: cardID, operationID: operationID)
            }
        case .toggleBookmark(let cardID, let wanted, let operationID):
            // A mode whose runtime owns acquisition owns the durable bookmark too. The legacy store keys a
            // bookmark to the item id the *presentation* holds, and for a runtime card that id is the
            // display id the bridge synthesized (`card:<ordinal>`): a row neither the app's own bookmark
            // surface nor a legacy relaunch can hydrate, so routing the tap there would store a bookmark
            // that is invisible everywhere. The session writes it through the app's port instead, which
            // keys it to a legacy item id and projects the content row legacy reads.
            if ownsAcquisition {
                Task { [weak self] in
                    await self?.full?.setBookmarked(
                        cardID: cardID,
                        wanted: wanted,
                        operationID: operationID
                    )
                    await self?.loader?.refreshBookmarkState()
                }
                return
            }
            guard let itemID = presentation.itemIDByCardID[cardID] else { return }
            loader?.toggleBookmark(itemID)
        case .refresh:
            // A mode whose runtime owns acquisition refreshes through the session: the legacy store's
            // pull-to-refresh would be a second owner asking for the same bytes (and is refused by the
            // gate anyway, so routing it there would produce a refresh that does nothing).
            refreshTask = Task { [weak self] in
                guard let self else { return }
                if self.ownsAcquisition {
                    await self.coverWhileRefreshing { await self.full?.refresh() }
                } else {
                    await self.loader?.pullToRefresh()
                }
            }
        case .switchContext(let key):
            Log.feed.info("runtime-v2 context switch requested: \(key.canonicalSerialization)")
        }
    }

    /// Replenishment is scheduled asynchronously, never awaited by the scroll callback: the viewport
    /// reports where the reader is, the runtime decides what that costs (plan §11).
    private func replenish(lastVisibleOrdinal: Int) {
        guard let replenishHandler else { return }
        let ordinalCount = presentation.ordinalCount
        Task {
            await replenishHandler(lastVisibleOrdinal, ordinalCount)
        }
    }

    /// Center crossing is a weaker fact than dwell and is reported on both edges (ADR-007 D5).
    ///
    /// The middle of the visible set is the card at the viewport center for a single-column feed,
    /// which is the only shape this surface renders.
    private func reportCenterCrossing(firstVisibleOrdinal: Int, lastVisibleOrdinal: Int) {
        let middle = (firstVisibleOrdinal + lastVisibleOrdinal) / 2
        guard let itemID = presentation.itemIDByOrdinal[middle],
              let card = presentation.cardByItemID[itemID]
        else { return }
        guard card.id != lastCenterCardID else { return }
        let direction = (lastCenterCardID.map { presentation.ordinalByCardID[$0] ?? 0 } ?? 0) <= middle ? 1 : -1
        lastCenterCardID = card.id
        if presentation.send(.centerCrossed(cardID: card.id, direction: direction)) { return }
        centerCrossingCount += 1
    }

    static var defaultApplicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.temporaryDirectory
    }
}
