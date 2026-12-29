import Foundation
import Observation
import UIKit
import FeedDomain
import FeedUIBridge

/// One row of the Main Feed as the renderer receives it.
///
/// The V2 card is the data contract: identity, ordinal, media decision, layout and chrome. `item` is
/// the explicit debt the plan names for PR-13 — the snapshot has no publication date, no source line
/// and no section yet, so the screen still reads those from the item. Moving them into the snapshot is
/// PR-14's job; until then the item is text and placement only, never a decision.
///
/// A reference: the list copies its rows at every card passed, and an unchanged row is the very same one.
final class MainFeedRow: Identifiable, Sendable {
    let card: CardPresentation
    let mediaSlot: CardMediaSlot
    let item: FeedItem
    /// The post's durable identity, for a card whose own id lasts as long as its page.
    let savedID: String?
    /// What was measured of its picture, for a card of a page.
    let facts: PictureFacts?
    /// Where it stands in a page this app can draw.
    let place: PagePlace?

    init(
        card: CardPresentation, mediaSlot: CardMediaSlot, item: FeedItem, savedID: String? = nil, facts: PictureFacts? = nil
    ) {
        self.card = card
        self.mediaSlot = mediaSlot
        self.item = item
        self.savedID = savedID
        self.facts = facts
        place = card.page.flatMap { PagePlace($0.layout) }
    }

    var id: String { item.id }

    /// The same row, the same height, without the decoded image: what a card outside the window costs.
    var withoutPixels: MainFeedRow {
        guard mediaSlot.localImage != nil else { return self }
        return MainFeedRow(card: card, mediaSlot: .empty, item: item, savedID: savedID, facts: facts)
    }
}

/// Only what tells the pages apart: the list is gone through at every card passed.
struct PagePlace: Equatable, Sendable {
    let start: Int
    let slot: Int
    let count: Int

        /// Nil for a page whose form this version has no drawing for: its stories are cards.
        init?(_ layout: PublishedLayout) {
            guard layout.form.custom != nil || HouseForms.form(for: layout.form.key) != nil else { return nil }
        start = layout.pageStart
        slot = layout.slot
        count = layout.form.count
    }
}

/// One row of the list: a page with all its stories, or a card on its own.
struct MainFeedPageRow: Identifiable, Equatable {
    /// The first story's.
    let id: String
    /// Nil for a card.
    let form: PageForm?
    let rows: [MainFeedRow]

    /// The same rows draw the same page.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.form == rhs.form && lhs.rows.elementsEqual(rhs.rows, by: ===)
    }

    /// Stories in a row that were published as one page are drawn as one. When one of them is gone, the others are cards.
    static func pages(of rows: [MainFeedRow]) -> [MainFeedPageRow] {
        var pages: [MainFeedPageRow] = []
        pages.reserveCapacity(rows.count)
        var index = 0
        while index < rows.count {
            let row = rows[index]
            if let place = row.place, place.slot == 0, index + place.count <= rows.count {
                let stories = rows[index..<index + place.count]
                if stories.enumerated().allSatisfy({ $1.place?.start == place.start && $1.place?.slot == $0 }) {
                    pages.append(MainFeedPageRow(id: row.id, form: row.card.page?.layout.form, rows: Array(stories)))
                    index += place.count
                    continue
                }
            }
            pages.append(MainFeedPageRow(id: row.id, form: nil, rows: [row]))
            index += 1
        }
        return pages
    }

    /// The rows without the pages that are not all here yet. The window ends anywhere: half a page shown as cards would turn
    /// into a page before the reader's eyes.
    static func arrived(_ rows: [MainFeedRow]) -> [MainFeedRow] {
        var held: [Int: Int] = [:]
        for case let place? in rows.lazy.map(\.place) { held[place.start, default: 0] += 1 }
        guard !held.isEmpty else { return rows }
        return rows.filter { row in row.place.map { held[$0.start] == $0.count } ?? true }
    }
}

struct MainFeedSection: Identifiable {
    let id: String
    let title: String
    let showsHeader: Bool
    let rows: [MainFeedRow]
    /// The same rows as the list draws them.
    let pages: [MainFeedPageRow]

    init(id: String, title: String, showsHeader: Bool, rows: [MainFeedRow]) {
        self.id = id
        self.title = title
        self.showsHeader = showsHeader
        self.rows = rows
        pages = MainFeedPageRow.pages(of: rows)
    }
}

/// What the screen needs beside one snapshot, resolved before it is drawn: the decoded photos, the address
/// each episode plays from, and the feed each card came from.
struct SnapshotMedia {
    var images: [PublicationCardID: RenderImage] = [:]
    var audio: [PublicationCardID: String] = [:]
    var sources: [PublicationCardID: String] = [:]
    /// Of the cards that are in pages only, as the seconds are.
    var facts: [PublicationCardID: PictureFacts] = [:]
    var seconds: [PublicationCardID: Int] = [:]
}

/// What one row is made from. The same input makes the same row, so it is made once.
struct SessionRowInput: Sendable, Equatable {
    let card: CardPresentation
    let image: RenderImage?
    let audio: String?
    let source: String?
    let catalogued: FeedSource?
    let facts: PictureFacts?
    let seconds: Int?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.image?.image === rhs.image?.image && lhs.card == rhs.card && lhs.audio == rhs.audio
            && lhs.source == rhs.source && lhs.catalogued == rhs.catalogued
            && lhs.facts == rhs.facts && lhs.seconds == rhs.seconds
    }
}

/// The legacy page this pipeline is given to turn into a snapshot.
///
/// It is a value rather than a read of `FeedLoader` so the transformation can be exercised without
/// driving a publication: publishing a page writes the process-wide page cache
/// (`docs/runtime-v2/baseline.md` §8.3), and a test that only wants to state "this page" must not
/// leave one behind.
struct MainFeedPage {
    let sections: [FeedLoader.DateSection]
    let cards: [FeedCardPresentation]
    let band: FeedLoader.FeedLayout
    let contextKey: String

    /// The page as the loader is currently publishing it. Read on the main actor: the page is
    /// published there by `FeedDisplayState`.
    @MainActor
    init(loader: FeedLoader, contexts: SurfaceContextAdapters) {
        self.sections = loader.dateSections
        self.cards = loader.cards
        self.band = loader.layout
        self.contextKey = MainFeedPresentation.contextKey(for: loader, contexts: contexts)
    }

    init(
        sections: [FeedLoader.DateSection],
        cards: [FeedCardPresentation],
        band: FeedLoader.FeedLayout,
        contextKey: String
    ) {
        self.sections = sections
        self.cards = cards
        self.band = band
        self.contextKey = contextKey
    }
}

/// Which page the presentation is drawing, and where it came from.
///
/// The row contract is the same in every case; what changes is the source of truth the rows came from,
/// which is what the screen's phase, emptiness and empty-state variant must follow.
enum MainFeedPageSource: Equatable {
    /// Nothing has been materialized yet: the screen is at its first render, before its runtime attached.
    case none
    /// The rows were mapped from the legacy loader's published page for the selection the screen is on.
    case legacyPage
    /// The rows are the runtime session's own snapshot, for the surface its plan was built for.
    case sessionSnapshot

    var diagnostic: String {
        switch self {
        case .none: return "none"
        case .legacyPage: return "legacy-page"
        case .sessionSnapshot: return "session-snapshot"
        }
    }
}

/// Turns the legacy published page into the Main Feed's presentation (plan §14 PR-13).
///
/// The direction is the point of this slice: acquisition stays legacy, so the page that exists is the
/// legacy one, and this type states it in the presentation vocabulary the runtime will produce
/// natively once it owns publication (PR-14/PR-15). It is the only place the page becomes
/// presentation, so no view ever sees `FeedItem`'s protocol inference.
///
/// The mapping is the same in both modes; what the mode decides is whether a `FeedScreenStore` is in
/// the path. With one, every page is published as a `FeedPresentationSnapshot` — stamp, sequence,
/// context and rejection counting included — and the screen routes its observations through it. Without
/// one (legacy), the page is mapped for display and the legacy path stays the only owner, which is
/// what the mode table says legacy means.
@MainActor
@Observable
final class MainFeedPresentation {
    /// The V2 transport, non-nil exactly when this launch's mode puts V2 presentation in front of the
    /// user. The screen renders `sections` from here and sends its intents here.
    let store: FeedScreenStore?
    /// The last snapshot applied to the store. Nil in legacy mode, where no snapshot is published.
    ///
    /// The window moves at every card passed and the screen only asks whether there is a page: it follows
    /// `holdsCards`, and is not drawn again for each of them.
    @ObservationIgnored private(set) var snapshot: FeedPresentationSnapshot? {
        didSet {
            let now = snapshot.map { !$0.cards.isEmpty }
            if now != holdsCards { holdsCards = now }
        }
    }
    /// Whether the session's page has cards. `nil` before its first page.
    private(set) var holdsCards: Bool?
    /// Decoded local visuals for the session snapshot currently retained. They are presentation cache,
    /// not editorial state, and are cleared when a new session claims the surface.
    @ObservationIgnored private var sessionMedia = SnapshotMedia()
    /// The rows of the window, by card, with what each was made from.
    @ObservationIgnored private var madeRows: [PublicationCardID: (from: SessionRowInput, row: MainFeedRow)] = [:]
    /// The catalogue's entry for a feed address: a card's language and category are its source's.
    @ObservationIgnored var catalogued: (String) -> FeedSource? = { _ in nil }
    /// Whether the reader took a source out. Its cards leave the page at once, and the others stay put.
    @ObservationIgnored var turnedOff: (String) -> Bool = { _ in false }
    /// Whether the post with this durable id is in one of the reader's boxes.
    @ObservationIgnored var isSaved: (String) -> Bool = { _ in false }
    /// The page has cards, and all of them are from sources the reader took out.
    private(set) var hidesEveryCard = false
    private(set) var sections: [MainFeedSection] = [] {
        didSet {
            var pages: [String: String] = [:]
            for page in sections.lazy.flatMap(\.pages) where page.form != nil {
                for row in page.rows { pages[row.id] = page.id }
            }
            if pages != pageOfStory { pageOfStory = pages }
        }
    }
    /// The page each story is drawn in, for those that are in one.
    @ObservationIgnored private(set) var pageOfStory: [String: String] = [:]
    /// What was known of each picture when its page was first drawn: a page on screen keeps its cuts and its colors.
    @ObservationIgnored private var statedFacts: [PublicationCardID: PictureFacts?] = [:]
    /// Every card of the edition the reader went through, in order. The session's window bounds what is
    /// decoded; the list itself never loses a row above the reader, because a height that vanishes there
    /// moves the content under the finger.
    @ObservationIgnored private var sessionRows: [MainFeedRow] = []
    /// No row of the session is left out for being from a source that is off.
    @ObservationIgnored private var drawsEveryRow = true
    @ObservationIgnored private var sessionRowsEdition: EditionID?
    /// The ordinals whose rows hold pixels: those of the last window.
    @ObservationIgnored private var drawnOrdinals: [Int] = []
    /// The reader's boxes as the page last followed them.
    @ObservationIgnored private var followedBookmarks: Set<String>?
    /// Which source the rows on screen came from. The screen's phase, emptiness and empty-state variant
    /// follow this, not the mode string: a page can only state where it came from.
    private(set) var pageSource: MainFeedPageSource = .none
    /// The context key the session's plan was built for, when this launch has a session. Nil in every
    /// other launch, and then every selection's page is the legacy one.
    ///
    /// It exists because a launch's session owns **one selection**, not the whole screen: the context
    /// key is the preset and the bookmark box (`SurfaceContextAdapters.mainFeedInputs`), so a reader who
    /// taps a bookmark box, a Smart Feed or a collection moves to a selection the session's plan was not
    /// built for. Those surfaces keep drawing their own legacy page — which the store still holds, since
    /// `LegacyAcquisitionGate` refuses fetches and not local reads — and no surface ever draws another
    /// surface's content.
    private(set) var sessionContextKey: String?
    /// The context key of the last page the legacy loader published, which is the selection the screen
    /// is on as the loader states it.
    private(set) var selectionContextKey: String?

    private var sessionStamp: SessionStamp
    private var sequence: UInt64 = 0
    /// The edition of the composition currently published, allocated by the surface-context owner
    /// (`SurfaceContextAdapters`) and read from it here. Allocation is ephemeral while the runtime
    /// database is not composed — monotonic inside this launch — and the runtime owns a durable
    /// allocation once it owns publication (PR-15).
    private(set) var currentEdition: EditionID?
    /// The per-surface plans and materialization identities, owned by `MainFeedRuntime`.
    let contexts: SurfaceContextAdapters

    /// Item id → published ordinal. The viewport observation reports the ordinals of the cards the
    /// renderer can see, and replenishment is defined in the page's own index space.
    @ObservationIgnored private(set) var ordinalByItemID: [String: Int] = [:]
    @ObservationIgnored private var healthEdition: EditionID?
    private(set) var ordinalCount: Int = 0
    /// The newest card for one item, so an intent can name the card it acts on.
    @ObservationIgnored private(set) var cardByItemID: [String: CardPresentation] = [:]
    /// The reverse of `cardByItemID`: an intent that carries a card identity is resolved back to the
    /// legacy item the effect still needs.
    @ObservationIgnored private(set) var itemIDByCardID: [PublicationCardID: String] = [:]
    func item(_ id: String) -> FeedItem? {
        sections.lazy.flatMap(\.rows).first { $0.item.id == id }?.item
    }

    /// The item at one published ordinal, for the center-crossing observation.
    @ObservationIgnored private(set) var itemIDByOrdinal: [Int: String] = [:]
    /// The published ordinal of one card, for the direction of a center crossing.
    @ObservationIgnored private(set) var ordinalByCardID: [PublicationCardID: Int] = [:]
    /// Rejected snapshots, as the store counted them. Zero in legacy mode, where nothing is published.
    var rejectedSnapshotCount: Int { store?.rejectedSnapshotCount ?? 0 }

    private weak var loader: FeedLoader?
    private var isAttached = false

    init(
        store: FeedScreenStore?,
        sessionStamp: SessionStamp = SessionStamp(UInt64(Date().timeIntervalSince1970 * 1000)),
        contexts: SurfaceContextAdapters = SurfaceContextAdapters()
    ) {
        self.store = store
        self.sessionStamp = sessionStamp
        self.contexts = contexts
    }

    // MARK: - Lifetime

    /// Starts following one loader's published page.
    ///
    /// The observation is `withObservationTracking` rather than a poll: the page is published on the
    /// main actor by `FeedDisplayState`, and a copy taken on a timer would be a second truth. The
    /// tracked read is re-armed after every change; the tracking callback fires on the write and the
    /// rebuild runs one main-actor turn later, so it reads what the write produced.
    ///
    /// The selectors that compose the context key are tracked with the page: a reader moving to another
    /// preset or bookmark box moves to another selection, and the page for it has to be followed (or
    /// declined) at that moment, not at the next page mutation.
    func attach(_ loader: FeedLoader) {
        self.loader = loader
        isAttached = true
        followLegacyPage(loader)
        armObservation()
    }

    func detach() {
        isAttached = false
        loader = nil
    }

    /// Declares the selection this launch's session owns.
    ///
    /// It is called before the legacy page is followed: the session's plan is built from the loader's
    /// selectors, so the key it owns is known before the catalogue arrives, and claiming it first is
    /// what keeps the cached legacy page from being drawn for a surface the session is about to own.
    /// The store is told the key it must expect, which is the statement `expectContext` used to make.
    func beginSession(contextKey: String) {
        store?.expect(contextKey: contextKey)
        sessionContextKey = contextKey
        selectionContextKey = contextKey
        // A selection the runtime adopts gets a session of its own, and a session of its own gets a
        // stamp of its own: the store accepts a snapshot only when its stamp is newer than the last
        // one's, and the sequence only breaks ties *inside* one stamp. Without this, an adopted
        // selection's first snapshot (sequence 1) was refused as older than the selection the reader
        // left (sequence 4+), so the session composed its page and the screen never drew it — measured
        // 2026-09-18 (baseline §8.62): a bookmark box's session composed one card, the store rejected it,
        // and the box kept its legacy page. The stamp is opaque and monotonic here, which is all the
        // contract asks: the wall clock, or one past the current stamp when two sessions start inside
        // the same millisecond.
        sessionStamp = SessionStamp(max(
            UInt64(Date().timeIntervalSince1970 * 1000),
            sessionStamp.rawValue + 1
        ))
        snapshot = nil
        sessionMedia = SnapshotMedia()
        sessionRows = []
        madeRows = [:]
        statedFacts = [:]
        drawnOrdinals = []
        restoreSessionPage()
    }


    private func armObservation() {
        guard let loader else { return }
        withObservationTracking {
            _ = loader.items
            _ = loader.cards
            _ = loader.dateSections
            _ = loader.feedDisplayPhase
            _ = loader.layout
            _ = loader.activePreset
            _ = loader.selectedBookmarkListID
            _ = loader.bookmarkedIDs
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isAttached, let loader = self.loader else { return }
                if self.followedBookmarks != loader.bookmarkedIDs {
                    self.followedBookmarks = loader.bookmarkedIDs
                    self.bookmarksChanged()
                }
                self.followLegacyPage(loader)
                self.armObservation()
            }
        }
    }

    /// The selection the screen has moved to, when it is not the one the session owns.
    ///
    /// The presentation is the only thing that sees the page's own key, so it reports the change and the
    /// runtime decides whether it can serve it — a selection whose cards are legacy rows keeps its own
    /// page, and only the runtime knows which those are (`MainFeedRuntime.adoptSelectionIfNeeded`).
    var onSelectionChanged: ((String) -> Void)?

    /// Follows the loader's page for the selection the screen is on.
    ///
    /// The selection is stated by the page itself — `MainFeedPage.contextKey` is the preset and the
    /// bookmark box — and it is what decides between the two sources: the session's snapshot for the
    /// surface its plan was built for, the legacy page for every other selection, in every mode. The
    /// legacy store still holds those other selections in a launch whose runtime owns acquisition,
    /// because the gate refuses fetches and not local reads.
    ///
    /// A selection the session does not own is reported before the legacy page is published, so the
    /// runtime can consider adopting it; the page the reader sees in the meantime is the legacy one,
    /// which is what every selection but the session's own draws.
    private func followLegacyPage(_ loader: FeedLoader) {
        // The page itself only when it is drawn: this runs at every change of the old engine's.
        let contextKey = Self.contextKey(for: loader, contexts: contexts)
        if selectionContextKey != contextKey { selectionContextKey = contextKey }
        if let sessionContextKey, contextKey == sessionContextKey {
            restoreSessionPage()
            return
        }
        // The screen moved off the session's selection. Reporting it is not the same as drawing the
        // legacy page for it: this call happens first and does not block the fallback below, which is
        // what the reader sees while the session for the new selection is being built.
        onSelectionChanged?(contextKey)
        // Adopted: the session's surface is the page now, and the old engine's would cover it.
        if sessionContextKey == contextKey { return }
        publish(MainFeedPage(loader: loader, contexts: contexts))
    }

    /// Draws the session's own page, for the selection the session's plan was built for.
    ///
    /// With no snapshot published yet the surface is empty rather than the previous selection's rows:
    /// what the screen draws is never another surface's page, and the empty surface is the session
    /// saying "not yet" (`MainFeedSessionSurface.preparing`).
    ///
    /// It draws nothing when the screen is already drawing the session's page, for the same reason
    /// `applySnapshot` refuses an unchanged statement: writing `sections` re-renders the screen, a
    /// re-render re-fires the scroll surface's visibility observation, and that observation drives the
    /// next composition. This is the path that runs on every legacy page mutation in the acquiring mode,
    /// so an unconditional rebuild here would be the successor-edition loop again.
    private func restoreSessionPage() {
        guard sessionContextKey != nil else { return }
        guard let snapshot else {
            if pageSource != .sessionSnapshot {
                apply(rows: [], sections: [], from: .sessionSnapshot)
            }
            return
        }
        guard pageSource != .sessionSnapshot else { return }
        materialize(snapshot)
    }

    // MARK: - Publication

    /// States one page in the V2 vocabulary and materializes it as the rows the screen draws.
    ///
    /// In a launch whose runtime owns acquisition this is reached only for a selection the session does
    /// not own (`followLegacyPage`), and the page is *not* published to the store: the store carries one
    /// session's stream whose sequence space this page does not share, and a page consumed there could
    /// refuse the session's next snapshot as older than the applied one.
    @discardableResult
    func publish(_ page: MainFeedPage) -> FeedPresentationSnapshot {
        let published = Dictionary(
            page.cards.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var cards: [CardPresentation] = []
        var sections: [MainFeedSection] = []
        var ordinal = 0

        for section in page.sections {
            var rows: [MainFeedRow] = []
            rows.reserveCapacity(section.items.count)
            for item in section.items {
                let value = MainFeedCardBridge.value(
                    item: item,
                    ordinal: ordinal,
                    presentation: published[item.id],
                    band: page.band
                )
                rows.append(MainFeedRow(card: value.card, mediaSlot: value.mediaSlot, item: item))
                cards.append(value.card)
                ordinal += 1
            }
            sections.append(MainFeedSection(
                id: section.id,
                title: section.title,
                showsHeader: section.showsHeader,
                rows: rows
            ))
        }

        let edition = contexts.materializationEdition(surface: .main, scopeKey: page.contextKey)
        currentEdition = edition
        apply(rows: sections.flatMap(\.rows), sections: sections, from: .legacyPage)

        sequence += 1
        let next = FeedPresentationSnapshot(
            sessionStamp: sessionStamp,
            sequence: sequence,
            contextKey: page.contextKey,
            editionID: edition,
            editorialRevision: nil,
            renderEnvironment: Self.renderEnvironment(),
            cards: cards
        )
        guard sessionContextKey == nil else { return next }
        store?.expect(contextKey: page.contextKey)
        if let store, store.apply(next) {
            snapshot = next
        }
        return next
    }

    // MARK: - Snapshot publication

    /// States one runtime snapshot as the page the screen draws.
    ///
    /// This is the other direction of the same boundary `publish(_ page:)` crosses: there the legacy
    /// page becomes a snapshot, here the runtime's snapshot becomes rows. Which of the two draws is
    /// decided per selection, not per mode: a snapshot is materialized as the rows only while the screen
    /// is on the surface the session's plan was built for, and is otherwise retained — the reader may be
    /// on a bookmark box or a Smart Feed whose own legacy page is on screen, and no surface draws
    /// another surface's page — until the reader comes back to it (`restoreSessionPage`).
    ///
    /// The `FeedItem` in each row is the text and placement the views still read (`rollout.md` §2.1:
    /// the snapshot carries no section yet, and the views take excerpt, date, source line and address
    /// from the item). It is built from the snapshot's own fields — never from `feedmine.sqlite`, which
    /// does not hold runtime-acquired content — and it is display-only: every intent a row can emit is
    /// routed through the store by card identity, never by this item's id.
    ///
    /// The rows are drawn as one headerless list because the snapshot carries no sectioning: the
    /// runtime states publication order, and inventing "Today"/"This Week" headers here would be a
    /// second grouping rule beside `FeedLoader`'s.
    @discardableResult
    func applySnapshot(
        _ snapshot: FeedPresentationSnapshot,
        localMedia: [PublicationCardID: RenderImage] = [:],
        audio: [PublicationCardID: String] = [:],
        sources: [PublicationCardID: String] = [:],
        facts: [PublicationCardID: PictureFacts] = [:],
        seconds: [PublicationCardID: Int] = [:]
    ) -> FeedPresentationSnapshot? {
        store?.expect(contextKey: snapshot.contextKey)
        guard let store, store.apply(snapshot) else { return nil }
        // A snapshot that says exactly what the last one said materializes nothing *while it is already
        // the page*. This is not an optimization: writing `sections` re-renders the screen, a re-render
        // re-fires the scroll surface's visibility observation, and that observation drives the next
        // composition — the feedback that turned a legitimate refresh into a successor-edition loop.
        // When the cards and the edition are the same, the rows already say this, so nothing is written
        // and the lap ends here. A bookmark, a read state or a new edition all change `cards` and pass
        // through. A page that is *not* the session's has to be rebuilt even from an unchanged snapshot:
        // those rows belong to another selection.
        let alreadySaysThis = pageSource == .sessionSnapshot
            && self.snapshot?.cards == snapshot.cards
            && self.snapshot?.editionID == snapshot.editionID
        self.snapshot = snapshot
        sessionMedia = SnapshotMedia(images: localMedia, audio: audio, sources: sources, facts: facts, seconds: seconds)
        // Every card on screen reads it.
        if currentEdition != snapshot.editionID { currentEdition = snapshot.editionID }
        guard selectionContextKey == snapshot.contextKey else { return snapshot }
        if alreadySaysThis {
            return snapshot
        }
        materialize(snapshot)
        return snapshot
    }

    /// Draws one statement of the session's page: the rows, and the ordinal maps the intents resolve
    /// through.
    private func materialize(_ snapshot: FeedPresentationSnapshot) {
        var made: [PublicationCardID: (from: SessionRowInput, row: MainFeedRow)] = [:]
        let window = rowInputs(for: snapshot, media: sessionMedia).map { input in
            let known = madeRows[input.card.id].flatMap { $0.from == input ? $0.row : nil }
            let row = known ?? Self.sessionRow(from: input)
            let shown = marked(row) ?? row
            made[input.card.id] = (input, shown)
            return shown
        }
        madeRows = made
        let isNewEdition = snapshot.editionID == nil || sessionRowsEdition != snapshot.editionID
        sessionRowsEdition = snapshot.editionID
        let released = isNewEdition ? [] : release(outside: window)
        if isNewEdition { sessionRows = window } else { merge(window) }
        drawnOrdinals = window.map(\.card.absoluteOrdinal)
        if !isNewEdition, pageSource == .sessionSnapshot, ordinalCount > 0, drawsEveryRow, !window.contains(where: isOff) {
            // The reader went on by a card or two: only the window has anything new to say.
            for row in window { index(row) }
            let rows = MainFeedPageRow.arrived(sessionRows)
            sections = Self.sections(of: rows)
            if ordinalCount != rows.count { ordinalCount = rows.count }
        } else {
            applySessionRows()
        }
        if FeedHealth.shared.isListening {
            FeedHealth.shared.pageChanged(
                (released + window).map(Self.healthCard), isNewEdition: healthEdition != snapshot.editionID
            )
        }
        healthEdition = snapshot.editionID
    }

    /// Makes the rows of a page about to be stated, away from the main thread: the text of a post takes longer to
    /// clean than a frame lasts.
    func prepareRows(for snapshot: FeedPresentationSnapshot, media: SnapshotMedia) async {
        let missing = rowInputs(for: snapshot, media: media).filter { madeRows[$0.card.id]?.from != $0 }
        guard !missing.isEmpty else { return }
        for (input, row) in await Self.makeRows(from: missing) { madeRows[input.card.id] = (input, row) }
    }

    @concurrent
    private nonisolated static func makeRows(
        from inputs: [SessionRowInput]
    ) async -> [(SessionRowInput, MainFeedRow)] {
        inputs.map { ($0, sessionRow(from: $0)) }
    }

    private nonisolated static func sessionRow(from input: SessionRowInput) -> MainFeedRow {
        sessionRow(
            for: input.card, image: input.image, audio: input.audio, source: input.source, catalogued: input.catalogued,
            facts: input.facts, seconds: input.seconds
        )
    }

    private func rowInputs(for snapshot: FeedPresentationSnapshot, media: SnapshotMedia) -> [SessionRowInput] {
        snapshot.cards.map { card in
            SessionRowInput(
                card: card, image: media.images[card.id], audio: media.audio[card.id],
                source: media.sources[card.id], catalogued: media.sources[card.id].flatMap(catalogued),
                facts: facts(of: card, in: media), seconds: media.seconds[card.id]
            )
        }
    }

    private func facts(of card: CardPresentation, in media: SnapshotMedia) -> PictureFacts? {
        guard card.page != nil else { return nil }
        if let stated = statedFacts[card.id] { return stated }
        let facts = media.facts[card.id]
        statedFacts[card.id] = .some(facts)
        return facts
    }

    private func isOff(_ row: MainFeedRow) -> Bool { !row.item.sourceURL.isEmpty && turnedOff(row.item.sourceURL) }

    private static func sections(of rows: [MainFeedRow]) -> [MainFeedSection] {
        rows.isEmpty ? [] : [MainFeedSection(id: "runtime-snapshot", title: "", showsHeader: false, rows: rows)]
    }

    private func applySessionRows() {
        // Told before the sources are left out: a page waits for a story on its way, and not for one taken out.
        let arrived = MainFeedPageRow.arrived(sessionRows)
        let rows = arrived.filter { !isOff($0) }
        drawsEveryRow = !sessionRows.contains(where: isOff)
        apply(rows: rows, sections: Self.sections(of: rows), from: .sessionSnapshot)
        let hidesAll = rows.isEmpty && !arrived.isEmpty
        if hidesEveryCard != hidesAll { hidesEveryCard = hidesAll }
    }

    /// The reader's boxes changed: the cards on screen follow.
    func bookmarksChanged() {
        guard sessionRows.contains(where: { marked($0) != nil }) else { return }
        sessionRows = sessionRows.map { marked($0) ?? $0 }
        if pageSource == .sessionSnapshot { applySessionRows() }
    }

    /// The row as the reader's boxes have it, or nothing when it already says so.
    private func marked(_ row: MainFeedRow) -> MainFeedRow? {
        guard let id = row.savedID, isSaved(id) != row.card.isBookmarked else { return nil }
        return MainFeedRow(
            card: Self.restated(row.card, isBookmarked: isSaved(id)),
            mediaSlot: row.mediaSlot, item: row.item, savedID: id, facts: row.facts
        )
    }

    private nonisolated static func restated(
        _ card: CardPresentation,
        title: String? = nil,
        isBookmarked: Bool,
        affordances: CardPresentation.Affordances? = nil
    ) -> CardPresentation {
        CardPresentation(
            id: card.id,
            absoluteOrdinal: card.absoluteOrdinal,
            title: title ?? card.title,
            subtitle: card.subtitle,
            media: card.media,
            layout: card.layout,
            isBookmarked: isBookmarked,
            isRead: card.isRead,
            affordances: affordances ?? card.affordances,
            publishedAt: card.publishedAt,
            sourceTitle: card.sourceTitle,
            link: card.link,
            page: card.page
        )
    }

    /// The reader turned sources on or off: the page on screen follows.
    func sourcesChanged() {
        guard pageSource == .sessionSnapshot,
              sessionRows.contains(where: { turnedOff($0.item.sourceURL) == (cardByItemID[$0.item.id] != nil) })
        else { return }
        applySessionRows()
    }

    /// Lets go of the pixels of the rows the window no longer holds, and answers which rows those were.
    private func release(outside window: [MainFeedRow]) -> [MainFeedRow] {
        let held = Set(window.map(\.card.absoluteOrdinal))
        var released: [MainFeedRow] = []
        for ordinal in drawnOrdinals where !held.contains(ordinal) {
            let index = place(of: ordinal)
            guard index < sessionRows.count, sessionRows[index].card.absoluteOrdinal == ordinal else { continue }
            sessionRows[index] = sessionRows[index].withoutPixels
            released.append(sessionRows[index])
        }
        return released
    }

    /// Both lists are in ordinal order; where both state a card, the window's statement is the newer one.
    private func merge(_ window: [MainFeedRow]) {
        guard let first = window.first?.card.absoluteOrdinal, let last = window.last?.card.absoluteOrdinal else { return }
        let range = place(of: first)..<place(of: last + 1)
        let held = Set(window.map(\.card.absoluteOrdinal))
        let between = sessionRows[range].filter { !held.contains($0.card.absoluteOrdinal) }
        sessionRows.replaceSubrange(range, with: between.isEmpty
            ? window
            : (window + between).sorted { $0.card.absoluteOrdinal < $1.card.absoluteOrdinal })
    }

    /// Where a card with this ordinal is, or would go, among the session's rows.
    private func place(of ordinal: Int) -> Int {
        var low = 0, high = sessionRows.count
        while low < high {
            let middle = (low + high) / 2
            if sessionRows[middle].card.absoluteOrdinal < ordinal { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func healthCard(_ row: MainFeedRow) -> FeedHealth.Card {
        var hasPublishedImage = false
        if case .local = row.card.media { hasPublishedImage = true }
        return FeedHealth.Card(
            id: row.item.id,
            ordinal: row.card.absoluteOrdinal,
            content: FeedHealth.content(
                source: row.item.sourceTitle, title: row.item.title, published: row.item.publishedAt
            ),
            source: row.item.sourceTitle,
            hasPublishedImage: hasPublishedImage,
            drawsImage: row.mediaSlot.localImage != nil,
            reservesFrame: row.mediaSlot.reservesFrame
        )
    }

    /// Writes one page as the rows the screen draws, and re-derives every lookup the intents use.
    ///
    /// Both sources state a page the same way: rows in publication order, each carrying the card it
    /// draws and the item the views read. Everything else — the ordinals, the card lookup, the reverse
    /// aliases — is a function of those rows, so it is derived here rather than built twice.
    private func apply(rows: [MainFeedRow], sections: [MainFeedSection], from source: MainFeedPageSource) {
        var ordinals: [String: Int] = [:]
        var byItemID: [String: CardPresentation] = [:]
        var byCardID: [PublicationCardID: String] = [:]
        var byOrdinal: [Int: String] = [:]
        var ordinalByCard: [PublicationCardID: Int] = [:]
        ordinals.reserveCapacity(rows.count)
        byItemID.reserveCapacity(rows.count)
        byCardID.reserveCapacity(rows.count)
        byOrdinal.reserveCapacity(rows.count)
        ordinalByCard.reserveCapacity(rows.count)
        for row in rows {
            ordinals[row.item.id] = row.card.absoluteOrdinal
            byItemID[row.item.id] = row.card
            byCardID[row.card.id] = row.item.id
            byOrdinal[row.card.absoluteOrdinal] = row.item.id
            ordinalByCard[row.card.id] = row.card.absoluteOrdinal
        }

        self.sections = sections
        ordinalByItemID = ordinals
        if ordinalCount != rows.count { ordinalCount = rows.count }
        cardByItemID = byItemID
        itemIDByCardID = byCardID
        itemIDByOrdinal = byOrdinal
        ordinalByCardID = ordinalByCard
        if pageSource != source {
            pageSource = source
            // The mode line is logged once, at launch, when nothing has been attached yet. This is the
            // line that says which page the screen ended up drawing from, and it is emitted when that
            // changes rather than on every page mutation.
            let selection = selectionContextKey ?? "none"
            Log.feed.info("runtime-v2 page-source=\(source.diagnostic) selection=\(selection)")
        }
    }

    private func index(_ row: MainFeedRow) {
        ordinalByItemID[row.item.id] = row.card.absoluteOrdinal
        cardByItemID[row.item.id] = row.card
        itemIDByCardID[row.card.id] = row.item.id
        itemIDByOrdinal[row.card.absoluteOrdinal] = row.item.id
        ordinalByCardID[row.card.id] = row.card.absoluteOrdinal
    }

    /// One session card as the row the screen draws.
    nonisolated static func sessionRow(
        for card: CardPresentation,
        image: RenderImage?,
        audio: String?,
        source: String? = nil,
        catalogued: FeedSource? = nil,
        facts: PictureFacts? = nil,
        seconds: Int? = nil
    ) -> MainFeedRow {
        // The kind of a card is decided where every other surface's is: from what the item declares.
        let item = displayItem(for: card, audio: audio, source: source, catalogued: catalogued, seconds: seconds)
        let savedID = FeedItem.generateID(
            sourceURL: source ?? "", guid: nil, link: card.link?.absoluteString,
            title: card.title.isEmpty ? nil : card.title, publishedAt: card.publishedAt
        )
        let card = restated(
            card, title: item.title, isBookmarked: card.isBookmarked, affordances: MainFeedCardBridge.affordances(for: item)
        )
        return MainFeedRow(
            card: card,
            mediaSlot: mediaSlot(for: card, localMedia: image.map { [card.id: $0] } ?? [:]),
            item: item,
            savedID: savedID,
            facts: facts
        )
    }

    /// The text one runtime card draws, in the shape the views already read.
    ///
    /// Everything here comes from the card: the title, the excerpt, the declared date, the source's
    /// display name and feed, the address the card opens and, for an episode, the one it plays from. What a legacy
    /// item carries and a runtime card does not, an image URL, stays absent rather than being synthesized.
    nonisolated static func displayItem(
        for card: CardPresentation,
        audio: String? = nil,
        source: String? = nil,
        catalogued: FeedSource? = nil,
        seconds: Int? = nil
    ) -> FeedItem {
        FeedItem(
            id: "card:\(card.id)",
            sourceTitle: card.sourceTitle ?? "",
            sourceURL: source ?? "",
            category: catalogued?.category ?? "",
            title: FeedTextSanitizer.displayExcerpt(card.title, limit: .max),
            excerpt: FeedTextSanitizer.displayExcerpt(card.subtitle ?? ""),
            url: card.link?.absoluteString ?? "",
            imageURL: nil,
            publishedAt: card.publishedAt ?? Date(timeIntervalSince1970: 0),
            // An address nothing can play is no episode: the card would promise headphones and fail.
            audioURL: FeedItem.resolvedMediaURL(from: audio, baseURL: card.link?.absoluteString)?.absoluteString,
            duration: seconds.map(TimeInterval.init),
            region: catalogued?.region ?? "global",
            language: catalogued?.language,
            isRead: card.isRead,
            isBookmarked: card.isBookmarked,
            sectionDayOffset: card.publishedAt.map(Calendar.current.isDateInToday) == true ? 0 : 1
        )
    }

    /// The media slot a snapshot card draws.
    ///
    /// A `.local` publication is exposed as pixels only when the runtime prewarmed those exact
    /// published bytes. If local materialization failed, the renderer gets the deterministic
    /// content-type placeholder immediately. There is intentionally no "empty while downloading"
    /// state on the V2 path and no URL is available here.
    nonisolated static func mediaSlot(
        for card: CardPresentation,
        localMedia: [PublicationCardID: RenderImage] = [:]
    ) -> CardMediaSlot {
        switch card.media {
        case .none:
            return .none
        case .placeholder:
            return .placeholder(MainFeedCardBridge.placeholderKind(card.affordances.placeholder))
        case .local:
            if let image = localMedia[card.id] {
                return .local(image)
            }
            return .placeholder(MainFeedCardBridge.placeholderKind(card.affordances.placeholder))
        }
    }

    /// Sends one intent on the V2 path, if this mode has one. Returns `false` in legacy mode, where
    /// the caller performs the legacy action itself.
    @discardableResult
    func send(_ intent: FeedSessionIntent) -> Bool {
        guard let store else { return false }
        store.send(intent)
        return true
    }

    /// Reports the viewport through the store's cheap observation channel.
    @discardableResult
    func sendViewport(
        firstVisibleOrdinal: Int,
        lastVisibleOrdinal: Int,
        anchor: FeedWindowAnchor?
    ) -> Bool {
        guard let store else { return false }
        store.sendViewport(
            firstVisibleOrdinal: firstVisibleOrdinal,
            lastVisibleOrdinal: lastVisibleOrdinal,
            anchor: anchor
        )
        return true
    }

    /// The composition key of the screen: what has to change before the visible edition is a new one.
    /// It is the preset and the bookmark box — the two selectors the feed switches on — and nothing
    /// about how the current page happens to be materialized.
    ///
    /// Since PR-14 this is the surface-context adapter's `ContextKey` for the Main Feed, serialized:
    /// the screen and the runtime's plans used to carry two identities for the same thing.
    static func contextKey(for loader: FeedLoader, contexts: SurfaceContextAdapters) -> String {
        contexts.contextKeyText(loader: loader)
    }

    // MARK: - Viewport

    /// One viewport observation, in the vocabulary the session reduces.
    func viewportAnchor(firstVisibleItemID: String?) -> FeedWindowAnchor? {
        guard let firstVisibleItemID,
              let ordinal = ordinalByItemID[firstVisibleItemID],
              let card = cardByItemID[firstVisibleItemID],
              let edition = currentEdition
        else { return nil }
        return FeedWindowAnchor.top(of: card.id, ordinal: ordinal, editionID: edition)
    }

    /// The render environment of this process, read once per publication.
    ///
    /// A revision that cannot be read is stated as unspecified instead of being invented: the value is
    /// identity for re-materialization (ADR-002 D7), so a wrong one is worse than an absent one.
    static func renderEnvironment() -> RenderEnvironmentRevision {
        let traits = UITraitCollection.current
        let widthClass = traits.horizontalSizeClass == .regular ? "regular" : "compact"
        let direction = traits.layoutDirection == .rightToLeft ? "rtl" : "ltr"
        let scale = traits.displayScale > 0 ? Int(traits.displayScale) : 0
        return (try? RenderEnvironmentRevision(
            layoutWidthClass: widthClass,
            dynamicTypeSize: traits.preferredContentSizeCategory.rawValue,
            localeIdentifier: Locale.current.identifier,
            textDirection: direction,
            displayScale: scale
        )) ?? .unspecified
    }
}
