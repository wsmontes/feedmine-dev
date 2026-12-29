import FeedConnectorSyndication
import Foundation
import FeedDomain
import FeedMedia
import FeedRuntime
import FeedStorage

/// The durable user-state port for a runtime-composed card (plan §5.2, ADR-004 D6/D7, D12).
///
/// `FeedSessionUserActions` exists so durable intentions have exactly one path: the session never writes
/// user state itself, and the app decides how a card's identity maps onto the authority that holds
/// bookmarks and read state. For a card the runtime composed, this type is that mapping, and it spans
/// three databases in the order ADR-004 D6 fixes:
///
/// 1. **The durable subject.** A card becomes a legacy item id — the value `user.sqlite` is keyed by and
///    legacy hydration reads (`BookmarkStore.bookmarkedItems` joins `bookmark_item.item_id` to
///    `feedmine.sqlite.feed_item`, and that join is the only hydration build 17 has). It is derived the
///    way the legacy reader derives its own ids (`FeedItem.generateID` over the source URL and what the
///    card froze: the external action's URL, or the title and the declared date), so a legacy re-fetch of
///    the same article lands on the same id instead of beside it.
/// 2. **The authority and the runtime projection**, through `UserStateBridge`: the intention, the
///    `bookmark_item` row and the snapshot commit in `user.sqlite` first, the runtime's
///    `user_state_projection` after. A failure here is reported and the session keeps the state it was
///    showing (`FeedSession.performBookmark`).
/// 3. **The legacy compatibility projection**, through `LegacyContentProjection`: the `feed_item` row
///    legacy hydrates, its retention pin, and the durable alias (`legacy_item_map`) that lets the runtime
///    — and a reader holding only these two databases — resolve the subject back to the canonical record.
///    It runs for the card the reader acted on and for no other, and it is what makes the bookmark
///    survive the rollback ADR-004 D12 keeps open.
///
/// Every store write is idempotent on its own key, so a retry re-runs the whole path and heals whatever
/// is missing; a step that fails marks the operation failed and throws, rather than reporting an action
/// as done that a relaunch would not show.
///
/// `setRead` takes the same path with one fewer step: read has no authority row in `user.sqlite`.
struct RuntimeCardUserActions: FeedSessionUserActions {
    let cards: PublicationRepository
    let userState: UserStateBridge
    let legacy: LegacyContentProjection
    let boxes: BookmarkBoxes

    func setBookmarked(
        cardID: PublicationCardID,
        wanted: Bool,
        operationID: String
    ) async throws -> FeedSessionUserState {
        guard let card = try cards.card(cardID) else {
            throw RuntimeCardUserActionError.cardUnavailable(cardID)
        }
        let at = Date()
        let subject = try await LegacyUserSubject(card: card, legacy: legacy, at: at)

        // A box the reader picked takes the card, or lets go of it. A plain tap saves to their own box, and
        // on a saved card takes it out of every one: the mark it clears means "in some box".
        var wanted = wanted
        let targets: [Int64?]
        if let box = await boxes.take(operationID) {
            wanted = try await !legacy.bookmarks.isBookmarked(itemID: subject.itemID, listID: box)
            targets = [box]
        } else if wanted {
            targets = [await boxes.usual()]
        } else {
            let holding = try await legacy.bookmarks.boxes(holding: subject.itemID)
            targets = holding.isEmpty ? [nil] : holding
        }
        for (index, box) in targets.enumerated() {
            let outcome = await userState.setBookmarked(
                itemID: subject.itemID,
                wanted: wanted,
                operationID: index == 0 ? operationID : "\(operationID)-\(index)",
                listID: box,
                snapshot: subject.snapshot,
                at: at
            )
            guard outcome.state == .applied else {
                throw RuntimeCardUserActionError.notDurable(
                    cardID,
                    reason: outcome.reason ?? "the user database write did not complete"
                )
            }
        }

        if wanted {
            do {
                try await legacy.write(subject.content, alias: subject.alias)
            } catch {
                // The bookmark is stored; only the legacy projection is owed. The operation must not
                // claim to be applied, which is the same rule the runtime projection follows — and a
                // retry with a new operation id re-runs the whole path.
                let reason = "legacy content projection failed: \(error.localizedDescription)"
                try? await userState.bookmarks.markOperation(
                    operationID, state: .failed, reason: reason, at: at
                )
                throw RuntimeCardUserActionError.notDurable(cardID, reason: reason)
            }
        }

        // Read state is answered from what the reader would see, in both databases that can hold it:
        // the runtime's own projection of the read intent (the port below writes it) and the legacy
        // content row (every build before this one, and the legacy lane, write that one). A hard `false`
        // would take the read overlay off a card this launch already marked read.
        let read = await readState(subjectID: subject.itemID)
        return FeedSessionUserState(
            cardID: cardID,
            // The card-level state is global across bookmark boxes. The action's `wanted` applies to
            // the list this write targeted; another list may still contain the same durable subject.
            bookmarked: await bookmarkState(subjectID: subject.itemID),
            read: read,
            operationID: operationID
        )
    }

    /// Marks one card read, durably (ADR-004 D6/D7, ADR-007 D5/D7; plan §5.2).
    ///
    /// The card becomes the same durable subject as a bookmark's, never the card id this runtime allocated.
    /// The runtime's own projection of the read is written first, then the content row "Last clicked" shows.
    func setRead(
        cardID: PublicationCardID,
        operationID: String
    ) async throws -> FeedSessionUserState {
        guard let card = try cards.card(cardID) else {
            throw RuntimeCardUserActionError.cardUnavailable(cardID)
        }
        let at = Date()
        let subject = try await LegacyUserSubject(card: card, legacy: legacy, at: at)

        let outcome = userState.setRead(
            itemID: subject.itemID,
            operationID: operationID,
            at: at
        )
        guard outcome.state == .applied else {
            throw RuntimeCardUserActionError.notDurable(
                cardID,
                reason: outcome.reason ?? "the runtime projection of the read did not complete"
            )
        }
        do {
            try await legacy.recordOpened(subject.content, alias: subject.alias, at: at)
        } catch {
            // The card is read all the same; only the click history misses it.
            Log.feed.error("runtime-v2 click-not-recorded error=\(String(describing: error))")
        }

        return FeedSessionUserState(
            cardID: cardID,
            bookmarked: await bookmarkState(subjectID: subject.itemID),
            read: true,
            operationID: operationID
        )
    }

    /// Whether the reader would see this subject as read.
    ///
    /// Two databases can answer, and both answers are honest: the runtime's own projection of the read
    /// intent (written by `setRead`) and the legacy content row the legacy lane writes. Either alone
    /// would deny a read the other recorded, and the session adopts this value into the card it shows.
    private func readState(subjectID: String) async -> Bool {
        if (try? userState.projections.projection(kind: .read, subjectID: subjectID))?.wanted == true {
            return true
        }
        return (try? await legacy.isRead(itemID: subjectID)) ?? false
    }

    /// Whether the reader would see this subject as bookmarked: the authority the app's own bookmark
    /// surface reads (`user.sqlite.bookmark_item`).
    ///
    /// A read confirmation carries the card's bookmark state as well (`FeedSessionUserState` is the whole
    /// confirmed state), so a hard `false` would take the bookmark overlay off a card the reader saved —
    /// including one saved by the legacy lane, which the runtime's own projection never saw.
    private func bookmarkState(subjectID: String) async -> Bool {
        (try? await legacy.bookmarks.isBookmarkedAnywhere(itemID: subjectID)) ?? false
    }
}

/// Which box a save goes to: the one the reader picked for this card, or else their preferred one.
@MainActor
final class BookmarkBoxes {
    var preferred: () -> Int64? = { nil }
    private var chosen: [String: Int64] = [:]

    func choose(_ box: Int64, for operationID: String) { chosen[operationID] = box }
    func usual() -> Int64? { preferred() }
    func take(_ operationID: String) -> Int64? { chosen.removeValue(forKey: operationID) }
}

/// One published card as durable user state: the subject both databases are keyed by, the bookmark's
/// snapshot, the legacy content row, and the alias that resolves the subject to canonical content.
///
/// The identity is the card's frozen declaration and nothing else — never the card id, which the runtime
/// allocates and a rebuild changes (ADR-004 D7: integer runtime ids are never the only reference).
struct LegacyUserSubject {
    let itemID: String
    let snapshot: BookmarkSnapshot
    let content: LegacyCardContent
    let alias: LegacyItemMapping

    init(card: PublishedCardRecord, legacy: LegacyContentProjection, at: Date) async throws {
        let payload = card.payload
        // The source URL is the one durable evidence of it (ADR-003 D18); a card's payload carries no
        // source URL, and D2 forbids deriving one.
        let sourceURL = try legacy.legacySourceURL(for: payload.origin.sourceID) ?? ""
        let link: String?
        if case .externalURL(let url) = payload.primaryAction {
            link = url.absoluteString
        } else {
            link = nil
        }

        let media = try? CanonicalSearchRepository().media(of: payload.origin.originRecordID, in: legacy.database)

        let itemID = FeedItem.generateID(
            sourceURL: sourceURL,
            guid: nil,
            link: link,
            title: payload.title,
            publishedAt: payload.publishedAt
        )
        let snapshot = BookmarkSnapshot(
            itemID: itemID,
            listID: await legacy.bookmarks.defaultListID(),
            title: FeedTextSanitizer.displayExcerpt(payload.title ?? "", limit: .max),
            url: link,
            sourceTitle: payload.origin.sourceDisplayName,
            sourceURL: sourceURL.isEmpty ? nil : sourceURL,
            excerpt: payload.primaryText.map { FeedTextSanitizer.displayExcerpt($0) },
            mediaURL: media?.image,
            authoredAt: payload.publishedAt,
            capturedAt: at
        )
        self.itemID = itemID
        self.snapshot = snapshot
        self.content = LegacyCardContent(snapshot: snapshot, audioURL: media?.audio)
        self.alias = LegacyItemMapper.mapping(
            legacyItemID: itemID,
            legacySourceURL: sourceURL,
            record: payload.origin.originRecordID,
            revision: payload.origin.originRevisionID,
            material: LegacyItemMapper.material(
                guid: nil,
                link: link,
                title: payload.title,
                publishedAt: payload.publishedAt,
                disambiguator: LegacyItemMapper.fallbackDisambiguator(legacyItemID: itemID)
            ),
            mappedAt: at
        )
    }
}

enum RuntimeCardUserActionError: Error, Equatable, CustomStringConvertible {
    /// The card identity names no row in the publication store.
    case cardUnavailable(PublicationCardID)
    /// The action is not durable: an authority write or a projection failed, and the session must keep
    /// the state it was showing instead of reporting success (plan §5.2 step 5).
    case notDurable(PublicationCardID, reason: String)

    var description: String {
        switch self {
        case .cardUnavailable(let cardID):
            return "card \(cardID) is not in the publication store; nothing durable can be keyed to it"
        case .notDurable(let cardID, let reason):
            return "the bookmark for card \(cardID) is not durable: \(reason)"
        }
    }
}

/// The plan a live session composes under, replaceable while the session runs.
///
/// The session's plan source is a closure taken once at composition, and the reader's editorial inputs —
/// region, content type, languages, taxonomy filters — change while the screen is open. Holding the
/// plan in a box is the smallest thing that lets the closure answer with the *current* plan without
/// giving the session a mutable object of its own. The lock is the same technique `ConnectorRegistry`
/// uses for the same reason.
private final class SessionPlan: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var plan: FeedCompositionPlan?

    init(_ plan: FeedCompositionPlan? = nil) {
        self.plan = plan
    }

    func store(_ plan: FeedCompositionPlan) {
        lock.lock()
        defer { lock.unlock() }
        self.plan = plan
    }

    func current() -> FeedCompositionPlan? {
        lock.lock()
        defer { lock.unlock() }
        return plan
    }
}

/// The supply offer the runway reads for one edition: how much canonical supply exists, how much of it
/// this edition has published, and how much is left for a refill to consume.
///
/// Two counts and a subtraction. The runway's own rule is that the offer is read once per *relevant
/// change* and never per viewport update; this answers inside that rule. `mediaPrepared` is deliberately
/// unobserved: the app has no cheap count for prepared bytes, and a stock nobody measured is not a stock.
struct RuntimeSupplyOffer: RunwaySupplyObserving {
    let database: RuntimeDatabase
    let repository: PublicationRepository

    func observeSupply(_ request: RunwaySupplyRequest) async -> RunwaySupplyObservation {
        let supply = SelectionSupplyRepository()
        let canonical = (try? supply.totalSupplyRows(in: database)) ?? 0
        let published = ((try? repository.edition(request.editionID)) ?? nil)
            .map { $0.tail.absoluteOrdinal + 1 } ?? 0
        let generation = (try? supply.supplyGeneration(in: database)) ?? 0
        return RunwaySupplyObservation(
            canonical: RunwayStockAmount(count: canonical, bytes: nil),
            sequenceable: RunwayStockAmount(count: max(0, canonical - published), bytes: nil),
            mediaPrepared: .unobserved,
            published: RunwayStockAmount(count: published, bytes: nil),
            supplyGeneration: generation,
            examinedRows: 2
        )
    }
}

/// The session a runway's refills run through, set the moment the session exists.
///
/// The composition order is forced: the session takes the pressure owner, and the owner takes the refill
/// port, so one of the two has to be a box. The box holds the session weakly — the runway and the session
/// therefore do not keep each other alive — and a refill asked for before the session exists is answered
/// as cancelled rather than crashing.
/// The catalogue entries the reader's filters are decided against. `nil` until the catalogue is watched.
private final class SourceFacts: Sendable {
    /// Sources and recipe worked out together, for one choice of feed and filters.
    private struct Known {
        let rule: ReaderFilterRule
        let sources: [String: FeedSource]
        let recipe: RecipeOfFeed?
    }

    private let lock = NSLock()
    nonisolated(unsafe) private var known: Known?
    /// The recipe before stays: a page of it may still be on its way. Its sources do not, as the reader may have
    /// turned one off since.
    nonisolated(unsafe) private var recipeBefore: RecipeOfFeed?

    func store(_ sources: [String: FeedSource], recipe: RecipeOfFeed?, for rule: ReaderFilterRule) {
        lock.lock()
        defer { lock.unlock() }
        if let last = known?.recipe, last.identity != recipe?.identity { recipeBefore = last }
        known = Known(rule: rule, sources: sources, recipe: recipe)
    }

    func readsPictures() -> Bool {
        let recipe = lock.withLock { known?.recipe }
        return recipe?.compiled.composes(over: .cards) ?? false
    }

    func recipe(of plan: FeedPlan) -> CompiledRecipe? {
        lock.lock()
        defer { lock.unlock() }
        return [known?.recipe, recipeBefore].compactMap { $0 }.first { $0.identity == plan.presetIdentity }?.compiled
    }

    /// Whether there is what it takes to compose the plan. A feed never opens with the sources or the recipe of
    /// another: that would be a page of neither.
    func allow(_ plan: FeedPlan) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return known.map { Self.serves($0, plan) } ?? false
    }

    /// The sources of the plan, `nil` when there are none of any feed yet.
    func sources(of plan: FeedPlan) throws -> [String: FeedSource]? {
        lock.lock()
        defer { lock.unlock() }
        guard let known else { return nil }
        guard Self.serves(known, plan) else { throw ReaderFilterRule.CatalogueNotLoaded() }
        return known.sources
    }

    private static func serves(_ known: Known, _ plan: FeedPlan) -> Bool {
        // The posts of a bookmark box are stored: it asks nothing of the sources.
        guard plan.subjectSelection == nil else { return true }
        let rule = ReaderFilterRule(plan: plan)
        // Without a recipe on either side the sources at hand are of the catalogue, and the filters go over them.
        guard rule.isRecipe || known.rule.isRecipe else { return true }
        return known.rule == rule && (!rule.isRecipe || known.recipe?.identity == plan.presetIdentity)
    }

    func current() -> [String: FeedSource]? {
        lock.lock()
        defer { lock.unlock() }
        return known?.sources
    }
}

private actor SessionRefillPort: RunwayRefilling {
    private weak var session: FeedSession?

    func store(_ session: FeedSession) {
        self.session = session
    }

    func refill(_ request: RunwayRefillRequest) async -> RunwayRefillOutcome {
        guard let session else {
            return RunwayRefillOutcome(
                producedItems: 0,
                producedBytes: 0,
                consumedSequenceable: 0,
                nextOrdinal: request.fromOrdinal,
                stop: .cancelled
            )
        }
        return await session.refill(request)
    }
}

/// How the feed is run: the acquisition owner, the session, and the snapshot stream.
///
/// The pieces are composed here because two of them need the
/// loader, which exists only after the screen attaches: the plan a surface composes under comes from the
/// app's own selectors (`SurfaceContextAdapters`), and the sources to acquire come from the catalogue the
/// loader holds. Everything that does *not* need the loader — the database, the transport, the
/// gate — is composed at launch, so a failure to open the runtime database is reported once and the
/// launch falls back to legacy instead of discovering it on first paint.
@MainActor
final class V2FullRuntime {
    let database: RuntimeDatabase
    let acquisition: V2Acquisition
    let repository: PublicationRepository
    let coordinator: PublicationCoordinator
    let media: V2MediaPipeline
    private let candidates: MediaCandidateRepository

    private let checkpoints: SessionCheckpointStore
    private let facts: ExposureFactStore
    private let editorialClock: any EditorialClock
    private let monotonicClock = SystemMonotonicClock()

    private var session: FeedSession?
    private var snapshotTask: Task<Void, Never>?
    /// The last snapshot the screen was handed, which trails the session's own by the reading of its images.
    private var delivered: FeedPresentationSnapshot?
    /// The supply-pressure owner of the live session, held for the session's lifetime (the session's port
    /// captures it weakly, so this is the strong reference).
    private var runway: RunwayController?
    /// The plan the live session composes under. Replaced when the reader's editorial inputs change.
    private var plan = SessionPlan()
    private let sourceFacts = SourceFacts()
    private var composer: RuntimeFeedSessionComposer?
    /// Set when the reader changed the plan and no page under it has been composed yet.
    private(set) var owesPageForPlan = false
    /// The watches composing a page that was owed when they began.
    private var owedPagesComposing = 0
    /// The last change wins, whichever finishes first.
    private var planChanges = 0
    /// The per-edition randomness the session composes with. It is not an identity (ADR-002 D3), and it
    /// stays fixed for one session so the same inputs keep ranking the same way within it.
    private var seed = Data()
    private(set) var sessionStamp: SessionStamp
    private(set) var contextKey: ContextKey?
    private(set) var report = V2AcquisitionReport()
    private(set) var startupReport: StartupReport?

    /// Opens the runtime over its database. One transport serves every fetch, so all of them pass
    /// `EndpointPolicy`.
    static func open(applicationSupportDirectory: URL) throws -> V2FullRuntime {
        let location = RuntimeDatabaseLocation.applicationSupport(applicationSupportDirectory)
        let database = try RuntimeDatabase.openRepairing(location, at: Date())
        let transport = PolicyEnforcingHTTPTransport()
        let clock = SystemEditorialClock()
        return V2FullRuntime(
            database: database,
            acquisition: V2Acquisition(
                database: database,
                transport: transport,
                clock: clock,
                ordersNewcomers: V2Acquisition.newcomers
            ),
            transport: transport,
            assetRoot: location.directory.appendingPathComponent("Assets", isDirectory: true),
            clock: clock
        )
    }

    init(
        database: RuntimeDatabase,
        acquisition: V2Acquisition,
        transport: any HTTPTransport,
        assetRoot: URL,
        clock: any EditorialClock = SystemEditorialClock()
    ) {
        self.database = database
        self.acquisition = acquisition
        self.editorialClock = clock
        self.checkpoints = SessionCheckpointStore(database: database)
        self.facts = ExposureFactStore(database: database)
        let repository = PublicationRepository(database: database)
        self.repository = repository
        self.candidates = MediaCandidateRepository(database: database)
        let media = V2MediaPipeline(
            database: database,
            transport: transport,
            rootDirectory: assetRoot,
            clock: clock,
            readsPictures: { [sourceFacts] in sourceFacts.readsPictures() },
            // Nor is a short battery for pictures that may never be seen.
            getsPicturesAhead: {
                NetworkPrice.current.allowsGettingAhead && !ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        )
        self.media = media
        self.coordinator = PublicationCoordinator(
            repository: repository,
            clock: clock,
            assets: media.assets
        )
        self.sessionStamp = SessionStamp(UInt64(Date().timeIntervalSince1970 * 1000))
    }

    /// Opens the session for one screen and hands every snapshot to `onSnapshot`, on the main actor.
    ///
    /// The session is opened *without* the source catalogue, and that order is the point: `start` reads
    /// the checkpoint and the stored edition and publishes the reader's own local page, which needs no
    /// catalogue, no selection and no network (ADR-002 D8, contract I-4). The catalogue — the slow part of
    /// bootstrap — arrives later, through `watch(descriptors:)`.
    ///
    /// - Parameters:
    ///   - surface: the plan and context this screen composes under, from the app's own selectors.
    ///   - renderEnvironment: the size class, type size, locale and scale the session materializes for.
    ///   - userActions: the app's durable user-state port. It is the caller's to compose because it needs
    ///     the legacy store — `user.sqlite` and the content database a bookmark has to be readable in —
    ///     which exists only once the loader does (`MainFeedRuntime.startSession`). The runtime does not
    ///     invent a subject of its own: a card id would be a bookmark legacy and a rebuild both lose.
    ///   - onSnapshot: one callback per published snapshot, with the visuals already resolved locally.
    func start(
        plan surface: FeedSurfaceContext,
        renderEnvironment: RenderEnvironmentRevision,
        userActions: any FeedSessionUserActions,
        onPageOwed: @MainActor () -> Void = {},
        onSnapshot: @escaping @MainActor (
            FeedPresentationSnapshot,
            SnapshotMedia
        ) async -> Void
    ) async {
        contextKey = surface.plan.context

        seed = Self.seed()
        plan = SessionPlan(FeedCompositionPlan(
            plan: surface.plan,
            // The plan declares no source selection: the enabled set is enforced by what this launch
            // acquires, not by the query. The projections' user-state half is empty because no
            // production read turns `user.sqlite` subjects into canonical stable keys yet — the gap is
            // named in the owner-swap report and belongs to the card-identity slice (rollout §7).
            projections: .empty,
            seed: seed
        ))
        let contextKey = surface.plan.context
        // The closure answers with the *current* plan, so replacing it (`planReplaced`) is what makes a
        // filter change reach the live session (contract P0.4): the composer reads the plan source once
        // per composition, which is exactly when a change should be seen.
        let box = plan
        let plans = FeedPlanSource { context in context == contextKey ? box.current() : nil }
        // The supply-pressure owner. It decides *when* supply is produced (pressure, hysteresis, bounded
        // attempts) and asks the session for one bounded refill; the session states where the reader is
        // and performs that refill through its single composition path (§6's "one owner per
        // responsibility"). It is built before the session because the session takes it, and the refill
        // port is the box that closes the loop once the session exists.
        let refillPort = SessionRefillPort()
        let runway = RunwayController(
            policy: .baseline,
            clock: editorialClock,
            supply: RuntimeSupplyOffer(database: database, repository: repository),
            refilling: refillPort,
            // The launch's one governor: the same object the media pipeline gates on, so a pressure
            // warning sheds one budget rather than two.
            governor: media.governor
        )
        self.runway = runway
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: plans,
            coordinator: coordinator,
            acquisition: acquisition,
            media: media.preparer,
            // The runtime is handed only the sources the reader lets in, so a stored post from any other is
            // one it does not know: turned off, removed, or read once on its own page.
            eligibility: FeedEligibilitySource { [sourceFacts] plan in
                try Self.admission(under: plan, from: sourceFacts.sources(of: plan.plan))
            },
            // A video's own record does not say it is one: the feed it came from does.
            kind: { candidate in
                if candidate.sourceKey.catalogIdentity.contains("youtube.com/feeds/") { return "video" }
                return candidate.mediaRoles.contains(.audio) ? "audio" : "text"
            },
            sourceInfo: { [sourceFacts] key in
                sourceFacts.current()?[key.catalogIdentity].map {
                    (name: $0.title, topic: $0.topic, language: $0.language)
                }
            },
            language: { candidate in
                RecipeCatalogue.language(headline: candidate.headline ?? "", text: candidate.filterText)
            },
            // YouTube's channel lists stop answering for hours or days at a time.
            reserve: FeedReserve(kind: "video", sourceKeyContains: "youtube.com/feeds/"),
            lanes: { [sourceFacts] plan in
                guard ReaderFilterRule(plan: plan).isShowcase, let known = sourceFacts.current() else { return { _ in nil } }
                return { key in known[key.catalogIdentity].map(Showcase.lane) }
            },
            recipe: { [sourceFacts, editorialClock] plan in
                guard let recipe = sourceFacts.recipe(of: plan) else { return nil }
                return (recipe, Self.lanes(of: recipe, now: editorialClock.now))
            },
            // Two or three fill the screen.
            openingCards: 5,
            // One line per composition, always. A publication path that logs nothing is a path nobody
            // can diagnose: a successor loop at seventeen editions a second produced a log with no
            // repeated line at all.
            observe: { event in
                Log.feed.info("runtime-v2 \(event.diagnostic)")
                FeedMetrics.stopwatch("composed \(event.reason.rawValue) \(event.publishedCards)")
                Task { @MainActor in FeedHealth.shared.composed(cards: event.publishedCards) }
            }
        )
        // A session of its own needs a stamp of its own. `FeedScreenStore.apply` accepts a snapshot by
        // `sessionStamp` first and only breaks ties *inside* one stamp by sequence, and this runtime used
        // to mint its stamp once at construction and hand the same one to every session it started - so a
        // second session's first snapshot (sequence 1) was refused as older than the first session's
        // (sequence 4+). Measured 2026-09-18 (baseline §8.62): a bookmark box's session composed its four
        // cards, published them, and the screen kept the legacy page, because the store never took them.
        // Monotonic even inside one millisecond, which is all the opaque contract asks.
        sessionStamp = SessionStamp(max(
            UInt64(Date().timeIntervalSince1970 * 1000),
            sessionStamp.rawValue + 1
        ))
        let session = FeedSession(
            state: FeedSessionState(
                stamp: sessionStamp,
                context: surface.plan.context,
                historyScope: surface.plan.historyPolicy.scope,
                historyPolicy: surface.plan.historyPolicy,
                renderEnvironment: renderEnvironment,
                // The catalogue arrives later (`watch`): until it does, a session with nothing stored
                // waits instead of publishing an empty edition (contract P0.3).
                supplyIsStated: false
            ),
            repository: repository,
            checkpoints: checkpoints,
            facts: facts,
            composer: composer,
            userActions: userActions,
            clock: monotonicClock,
            editorialClock: editorialClock,
            supplyPressure: FeedSessionSupplyPressure(
                activate: { [weak runway] edition, context, next in
                    guard let runway else { return }
                    _ = await runway.activate(edition: edition, context: context, nextOrdinal: next)
                },
                observeViewport: { [weak runway] observation in
                    guard let runway else { return }
                    let status = await runway.observeViewport(observation)
                    // Who decided not to ask for more, and why: a feed that stops has no other witness.
                    Log.feed.info(
                        "runtime-v2 runway last=\(observation.lastVisibleOrdinal) of=\(observation.materializedTailOrdinal) decision=\(String(describing: status.decision)) tail=\(String(describing: status.tail)) inFlight=\(status.counters.refillsInFlight) failed=\(status.counters.failedRefills)"
                    )
                },
                noteRelevantChange: { [weak runway] change in
                    guard let runway else { return }
                    _ = await runway.noteRelevantChange(change)
                },
                cancel: { [weak runway] in
                    guard let runway else { return }
                    await runway.cancelRefills()
                }
            ),
            resumesAfterSeen: surface.plan.subjectSelection == nil && surface.plan.historyPolicy.applySeen
        )
        self.session = session
        self.composer = composer
        await refillPort.store(session)
        // Known before the stored page is drawn: one about to be replaced is not put in front of the reader.
        if await !continueStoredPage(under: surface.plan) { onPageOwed() }
        startConsuming(session, onSnapshot: onSnapshot)
        await session.start()
        startupReport = await session.currentStartupReport()
    }

    private nonisolated static func lanes(
        of recipe: CompiledRecipe, now: Date
    ) -> @Sendable (SupplyCandidate) -> Int? {
        { candidate in
            recipe.lane(of: RecipeStory(
                sourceKey: candidate.sourceKey.catalogIdentity, text: candidate.filterText,
                publishedAt: candidate.sortDate, now: now
            ) { RecipeCatalogue.language(headline: candidate.headline ?? "", text: candidate.filterText) })
        }
    }

    /// What the reader's filters let in, given the sources they have.
    private nonisolated static func admission(
        under plan: ResolvedFeedPlan, from known: [String: FeedSource]?
    ) throws -> FeedEligibilitySource.Rule? {
        guard plan.plan.subjectSelection == nil else { return nil }
        let rule = ReaderFilterRule(plan: plan.plan)
        if known == nil, rule.needsCatalogue { throw ReaderFilterRule.CatalogueNotLoaded() }
        guard let sources = known, !sources.isEmpty else {
            guard rule.isActive else { return nil }
            return { candidate in rule.admits(candidate, source: nil) }
        }
        return { candidate in
            guard let source = sources[candidate.sourceKey.catalogIdentity] else { return false }
            return rule.admits(candidate, source: source)
        }
    }

    /// Gets ready the first pictures of the page these filters would give, should the reader choose them.
    func prepareAhead(_ plan: ResolvedFeedPlan, sources: [String: FeedSource]) async {
        guard plan.context == contextKey, let composer, let rule = try? Self.admission(under: plan, from: sources)
        else { return }
        let input = FeedCompositionPlan(plan: plan, projections: .empty, seed: seed)
        await Task.detached(priority: .utility) { await composer.prepareAhead(input, admitting: rule) }.value
    }

    /// Read away from the main actor: the database may be busy storing what just arrived.
    private func storedEdition(for context: ContextKey) async -> EditionSnapshot? {
        let repository = self.repository
        return await Task.detached(priority: .userInitiated) { try? repository.activeEdition(for: context) }.value
    }

    /// Lets the page the session restored go on. Only the clock moved: it keeps its own. More than that
    /// moved, as a filter: the page is of another view, and one under this plan is owed.
    /// - Returns: false when the stored page is not the one to show.
    private func continueStoredPage(under resolved: ResolvedFeedPlan) async -> Bool {
        guard let stored = await storedEdition(for: resolved.context),
              stored.editorialRevision != resolved.editorialRevision
        else { return true }
        let continued = await Self.plan(resolved, continuing: stored)
        // A filter that arrived meanwhile has been answered by `planReplaced`.
        guard plan.current()?.plan == resolved else { return !owesPageForPlan }
        if let continued {
            plan.store(FeedCompositionPlan(plan: continued, projections: .empty, seed: seed))
        } else if resolved.subjectSelection == nil {
            owesPageForPlan = true
            return false
        }
        return true
    }

    private nonisolated static func plan(
        _ resolved: ResolvedFeedPlan, continuing stored: EditionSnapshot
    ) async -> ResolvedFeedPlan? {
        await Task.detached(priority: .userInitiated) {
            FeedPlanResolver.plan(resolved, continuing: stored.editorialRevision, createdAt: stored.createdAt)
        }.value
    }

    /// Registers the sources this launch acquires from, once the catalogue exists.
    ///
    /// The watch is separate from `start` because the catalogue is the slow part of bootstrap and the
    /// reader's stored page must not wait for it (contract I-4, P0.3). What the watch adds is supply: a
    /// session that restored a local edition keeps it, and one that had nothing to show asks for a
    /// composition now that there is something to compose from.
    ///
    /// - Parameter rule: the choice `sources` and `recipe` were worked out for, when it may no longer be the one that runs.
    /// - Parameter onWatched: the owner's watch report, stated the moment it exists. It is the loading
    ///   surface's own source (`MainFeedLoadingStatement`), and this is the moment it is written: a
    ///   reader that took it later would read it after the first publication, when the loading surface is
    ///   already gone.
    func watch(
        descriptors: [V2AcquisitionSourceDescriptor],
        sources: [String: FeedSource] = [:],
        recipe: RecipeOfFeed? = nil,
        for rule: ReaderFilterRule? = nil,
        onWatched: @MainActor (V2AcquisitionReport) -> Void
    ) async {
        if let rule = rule ?? plan.current().map({ ReaderFilterRule(plan: $0.plan.plan) }) {
            sourceFacts.store(sources, recipe: recipe, for: rule)
        }
        report = await acquisition.watch(descriptors)
        onWatched(report)
        guard let session else { return }
        // The catalogue exists now, so the session that was opened without one can compose. A session
        // that restored a page composes nothing here: supply becoming available is not a reason to
        // replace what the reader is reading (contract I-4/I-7).
        let current = plan.current()?.plan
        // These sources may be of the filters before: then the page waits for its own.
        let pays = owesPageForPlan && current.map { sourceFacts.allow($0.plan) } == true
        let owed = pays ? current?.editorialRevision : nil
        // Cleared first: a filter that arrives while this one composes owes a page of its own.
        if pays { owesPageForPlan = false }
        if owed != nil { owedPagesComposing += 1 }
        await session.supplyStated(owing: owed)
        await settleOnCurrentPlan()
        if owed != nil { owedPagesComposing -= 1 }
        // The catalogue can move while the owed page is being composed: this watch is not over before it either.
        if owedPagesComposing > 0 { await session.waitForOwedPage() }
    }

    func reportArrivals(to handler: @escaping @Sendable (FeedArrival) -> Void) async {
        await acquisition.reportArrivals(to: handler)
    }

    /// Says which sites are down each time that changes.
    func reportSitesDown(to handler: @escaping @Sendable (Set<String>) -> Void) async {
        await acquisition.reportSitesDown(to: handler)
    }

    /// Puts what the reader's own surfaces downloaded where the feed takes its stories from.
    func keep(_ answer: FeedAnswer) async { await acquisition.keep(answer) }

    /// The page is empty because its site does not answer: asks again, as often as the site's waits allow.
    func askUnansweredSites() async {
        guard let session, sourceFacts.current() != nil else { return }
        await session.supplyStated()
    }

    /// The reader came back to the app, or the network did: a feed that had ended or given up is asked again.
    func readerReturned() async {
        guard let session, sourceFacts.current() != nil else { return }
        await acquisition.startNewLap()
        await session.supplyStated()
    }

    /// Leaving closes what the reader was looking at and writes it down, so it does not come back as new.
    func lifecycleChanged(_ lifecycle: FeedSessionLifecycle) async {
        await session?.lifecycleChanged(lifecycle)
        if lifecycle == .background { await releaseStorage() }
    }

    /// Gives back what the reader left behind, once in a while and when nobody is looking (ADR-004 D8).
    ///
    /// No limit is declared for editions: purging one deletes its cards, and those are what keep a story
    /// already seen from coming back.
    private func releaseStorage() async {
        let retention = RetentionCoordinator(
            database: database,
            media: media.retention,
            roots: ReadingRetentionRootProvider(),
            clock: editorialClock
        )
        do {
            if let last = try retention.lastRun(),
               editorialClock.now.timeIntervalSince(last.finishedAt) < Self.storageReleaseInterval { return }
            let policies = RetentionPolicyStore(database: database)
            try policies.declare(RetentionPolicy(
                retentionClass: .publishedAssetBytes, maxBytes: Int64(V2MediaPipeline.diskBudgetBytes)
            ))
            try policies.declare(RetentionPolicy(
                retentionClass: .connectorEvidence, maxAgeSeconds: Self.evidenceAgeSeconds
            ))
            let images = try await retention.run().result(for: .publishedAssetBytes)
            Log.feed.info(
                "runtime-v2 storage released images=\(images?.collected ?? 0) bytes=\(images?.freedBytes ?? 0) kept=\(images?.protected ?? 0)"
            )
        } catch {
            Log.feed.error("runtime-v2 storage-not-released error=\(String(describing: error))")
        }
    }

    private static let storageReleaseInterval: TimeInterval = 6 * 60 * 60
    /// The window the legacy store already keeps its content for.
    private static let evidenceAgeSeconds: Int64 = 30 * 24 * 60 * 60

    private func startConsuming(
        _ session: FeedSession,
        onSnapshot: @escaping @MainActor (
            FeedPresentationSnapshot,
            SnapshotMedia
        ) async -> Void
    ) {
        snapshotTask?.cancel()
        snapshotTask = Task { @MainActor in
            for await snapshot in await session.snapshots() {
                guard !Task.isCancelled else { return }
                Log.feed.info(
                    "runtime-v2 snapshot edition=\(snapshot.editionID?.description ?? "none") cards=\(snapshot.cards.count) sequence=\(snapshot.sequence) context=\(snapshot.contextKey)"
                )
                let media = await self.media(for: snapshot)
                guard !Task.isCancelled else { return }
                await onSnapshot(snapshot, media)
                guard !Task.isCancelled else { return }
                self.delivered = snapshot
            }
        }
    }

    /// Returns when the screen has the page the session holds, or when nothing is left to hand it over.
    func waitForDelivery() async {
        guard let latest = await session?.currentSnapshot() else { return }
        while !Task.isCancelled, let snapshotTask, !snapshotTask.isCancelled {
            if let delivered, delivered.sessionStamp == latest.sessionStamp,
               delivered.sequence >= latest.sequence { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func media(for snapshot: FeedPresentationSnapshot) async -> SnapshotMedia {
        let cards = snapshot.cards.map(\.id)
        let candidates = self.candidates
        let database = self.database
        async let audio = Task.detached(priority: .userInitiated) {
            (try? candidates.audioAddresses(for: cards)) ?? [:]
        }.value
        async let sources = Task.detached(priority: .userInitiated) {
            (try? LegacyMappingStore().sourceURLs(for: cards, in: database)) ?? [:]
        }.value
        async let pages = Self.pageMaterial(for: snapshot, in: database)
        return await SnapshotMedia(
            images: prewarmMedia(for: snapshot), audio: audio, sources: sources, facts: pages.facts, seconds: pages.seconds
        )
    }

    /// What only a page draws. A feed of cards asks the database nothing.
    private static func pageMaterial(
        for snapshot: FeedPresentationSnapshot, in database: RuntimeDatabase
    ) async -> (facts: [PublicationCardID: PictureFacts], seconds: [PublicationCardID: Int]) {
        let cards = snapshot.cards.filter { $0.page != nil }
        guard !cards.isEmpty else { return ([:], [:]) }
        return await Task.detached(priority: .userInitiated) {
            let digests = cards.compactMap { $0.page?.picture?.contentDigest }
            let known = (try? PictureFactsStore(database: database).facts(for: digests)) ?? [:]
            var facts: [PublicationCardID: PictureFacts] = [:]
            for card in cards { facts[card.id] = card.page?.picture.flatMap { known[$0.contentDigest] } }
            let seconds = (try? MediaCandidateRepository(database: database).durations(for: cards.map(\.id))) ?? [:]
            return (facts, seconds)
        }.value
    }

    /// Resolves the snapshot's published visuals before SwiftUI sees the page.
    ///
    /// Freshly prepared assets normally hit the decoded cache. Warm restore may decode from the
    /// content-addressed store. Neither path can access the network: a missing/corrupt asset is omitted
    /// here and presentation draws the publication's deterministic placeholder.
    private func prewarmMedia(
        for snapshot: FeedPresentationSnapshot
    ) async -> [PublicationCardID: RenderImage] {
        let localIDs = snapshot.cards.compactMap { card -> PublicationCardID? in
            if case .local = card.media { return card.id }
            return nil
        }
        guard !localIDs.isEmpty else { return [:] }

        let repository = self.repository
        let media = self.media
        return await withTaskGroup(of: (PublicationCardID, RenderImage?).self) { group in
            for cardID in localIDs {
                group.addTask {
                    guard let record = try? repository.card(cardID) else {
                        return (cardID, nil)
                    }
                    return (cardID, await media.prewarm(card: record))
                }
            }
            var result: [PublicationCardID: RenderImage] = [:]
            result.reserveCapacity(localIDs.count)
            for await (cardID, image) in group {
                if let image { result[cardID] = image }
            }
            return result
        }
    }

    /// Replaces the plan the live session composes under, and asks it to compose.
    ///
    /// This is how an editorial change reaches the running session (contract P0.4, I-7): the reader's
    /// filters are editorial *inputs* of one context, not a new context, so the session keeps its
    /// history, its window and its reading position and composes a successor edition under the new
    /// revision. The page the reader is on stays visible until the successor is usable, and the edition
    /// it came from stays in the log for retention to keep or reclaim — returning to the previous
    /// filters is a new composition under the revision that edition was published under, not a rebuild
    /// of the reader's position.
    ///
    /// A context that is not this session's is refused by doing nothing: a different preset or bookmark
    /// box is a *context switch*, which `MainFeedRuntime` performs by starting the session it belongs to.
    func planReplaced(
        _ plan: ResolvedFeedPlan,
        descriptors: [V2AcquisitionSourceDescriptor]? = nil,
        sources: [String: FeedSource]? = nil,
        recipe: RecipeOfFeed? = nil
    ) async {
        await replacePlan(plan, descriptors: descriptors, sources: sources, recipe: recipe)
        // The same filters can be stated twice, and the second statement finds the plan already replaced.
        // Neither is over before the page: a composition already running ends first, the owed one follows.
        await session?.waitForOwedPage()
        await waitForDelivery()
    }

    private func replacePlan(
        _ plan: ResolvedFeedPlan,
        descriptors: [V2AcquisitionSourceDescriptor]?,
        sources: [String: FeedSource]?,
        recipe: RecipeOfFeed?
    ) async {
        guard plan.context == contextKey else { return }
        // A change that resolves the same revision is not a change: the reader's inputs may have moved
        // through a value and back (a preset round trip), and composing for that would replace the page
        // they are on to publish the same view again. It is still the last word: another plan on its way here
        // does not arrive after it.
        planChanges += 1
        let change = planChanges
        if let current = self.plan.current()?.plan, current.editorialRevision == plan.editorialRevision {
            // The same page, but what is at hand may be of another selection the reader has been to.
            guard let sources, sourceFacts.current() != nil, !sourceFacts.allow(current.plan) else { return }
            sourceFacts.store(sources, recipe: recipe, for: ReaderFilterRule(plan: current.plan))
            if let descriptors { report = await acquisition.watch(descriptors) }
            await settleOnCurrentPlan()
            // With no page at all, one is made now that it can be.
            await session?.supplyStated()
            return
        }
        // Filters restored late, or changed and changed back, may be the ones the stored page was written under.
        var plan = plan
        if let stored = await storedEdition(for: plan.context),
           stored.editorialRevision != plan.editorialRevision,
           let continued = await Self.plan(plan, continuing: stored) {
            plan = continued
        }
        guard change == planChanges else { return }
        self.plan.store(FeedCompositionPlan(
            plan: plan,
            projections: .empty,
            seed: seed
        ))
        owesPageForPlan = true
        if let sources { sourceFacts.store(sources, recipe: recipe, for: ReaderFilterRule(plan: plan.plan)) }
        if let descriptors { report = await acquisition.watch(descriptors) }
        await settleOnCurrentPlan()
    }

    /// Asks the session for a page under the plan the reader last chose.
    ///
    /// Before the catalogue is watched there is nothing to compose from, so the page stays owed and `watch`
    /// pays it.
    private func settleOnCurrentPlan() async {
        guard owesPageForPlan, let session, let current = plan.current()?.plan, sourceFacts.allow(current.plan)
        else { return }
        let revision = current.editorialRevision
        // Cleared first: a filter that arrives while this one composes owes a page of its own.
        owesPageForPlan = false
        await session.planReplaced(with: revision)
    }

    /// The plan the live session composes under, for diagnostics and for a caller that has to state it.
    func currentPlan() -> ResolvedFeedPlan? { plan.current()?.plan }

    /// One refresh: the session composes a successor edition, which acquires again through the plan's
    /// own step (ADR-001 D9).
    func refresh() async {
        guard let session else { return }
        await session.send(.refresh)
        await session.drainPendingWork()
        await waitForDelivery()
    }

    /// Forgets what the reader saw and opened, at their request. The page on screen stays as it is.
    func clearHistory() async {
        do {
            try facts.clearHistory()
        } catch {
            Log.feed.error("runtime-v2 history-not-cleared error=\(String(describing: error))")
        }
    }

    /// One durable bookmark intention on a runtime card, performed by the session (plan §5.2).
    ///
    /// This is the effect the screen's intent selects when this runtime owns the feed: the session reduces
    /// the intent and calls the port the app composed (`RuntimeCardUserActions`), so the bookmark lands in
    /// `user.sqlite` and in the legacy content row a relaunch hydrates. Without a session there is no
    /// reader to confirm against and nothing is written — the intent is refused by doing nothing, never by
    /// writing against a database no one is showing.
    func setBookmarked(cardID: PublicationCardID, wanted: Bool, operationID: String) async {
        guard let session else { return }
        await session.send(.toggleBookmark(cardID: cardID, wanted: wanted, operationID: operationID))
        await session.drainPendingWork()
    }

    /// One durable read intention on a runtime card, performed by the session (plan §5.2, ADR-007 D5/D7).
    ///
    /// This is the effect the screen's open selects when this runtime owns the feed: the session reduces
    /// the intent, calls the app's port (`RuntimeCardUserActions`), adopts the confirmation into the card
    /// it publishes and mirrors the `read` fact into the tracker. Without a session there is no reader
    /// whose state could be confirmed, so the intent is dropped rather than written against a database
    /// no one is showing.
    func markRead(cardID: PublicationCardID, operationID: String) async {
        guard let session else { return }
        await session.send(.opened(cardID: cardID, operationID: operationID))
        await session.drainPendingWork()
    }

    /// One exposure observation from the screen, reduced by the session (ADR-007 D2).
    ///
    /// The view states a bound and an edge and nothing else: the tracker owns coalescing, credited dwell
    /// and every fact that results, and hands the facts to the store in batches, so this path performs no
    /// arithmetic and no I/O. Without a session nothing is showing a card and there is nothing to record
    /// about one, so the observation is dropped by being sent to no one rather than written elsewhere.
    func trackExposure(_ observation: ViewportObservation) async {
        guard let session else { return }
        await session.send(.cardVisibility(observation))
    }

    /// One viewport observation from the screen, reduced by the session (plan §11, ADR-007 H-16).
    ///
    /// The anchor is the one the renderer holds, and the session is what decides what the observation
    /// costs: it sets the anchor, shifts its own window, closes the intervals of the cards it evicted and
    /// asks for at most one page per tail ordinal (`FeedSessionReducer`, `shouldReplenish`). It is
    /// deliberately not a refresh: a scroll is not a demand for a successor edition, and routing it as one
    /// acquired and composed on every visible update. Without a session there is no window to move and no
    /// page to ask for, so the observation is dropped rather than turned into acquisition.
    func viewportChanged(
        firstVisibleOrdinal: Int,
        lastVisibleOrdinal: Int,
        anchor: FeedWindowAnchor?
    ) async {
        guard let session else { return }
        await session.send(.viewportChanged(
            firstVisibleOrdinal: firstVisibleOrdinal,
            lastVisibleOrdinal: lastVisibleOrdinal,
            anchor: anchor
        ))
    }

    /// One center crossing from the screen, recorded by the session's tracker (ADR-007 D5).
    ///
    /// `centerCrossed` is a fact of its own and the interval it belongs to lives in the tracker, so the
    /// observation has to arrive where that interval is: the runtime used to count the crossing and hand
    /// it to no one, and no fact could exist for it. A crossing for a card with no open interval is a
    /// no-op there, which is what makes a fast scroll past a card record nothing.
    func centerCrossed(cardID: PublicationCardID, direction: Int) async {
        guard let session else { return }
        await session.send(.centerCrossed(cardID: cardID, direction: direction))
    }

    func currentSnapshot() async -> FeedPresentationSnapshot? {
        await session?.currentSnapshot()
    }

    func currentStatistics() async -> FeedSessionStatistics? {
        await session?.currentStatistics()
    }

    func currentCounters() async -> V2AcquisitionCounters {
        await acquisition.currentCounters()
    }

    func frontierState() async -> String {
        await acquisition.frontierState()
    }

    /// Closes the session: intervals flush, tasks are cancelled and pins are released (plan §11).
    ///
    /// The supply-pressure owner is cancelled *before* the session ends: its refills run through the
    /// session, so a refill still in flight must be stopped while there is still a session to stop it.
    func teardown() async {
        snapshotTask?.cancel()
        snapshotTask = nil
        await runway?.cancelRefills()
        runway = nil
        await session?.teardown()
        session = nil
    }

    /// What the supply-pressure owner decided last, for diagnostics and for the product gate that proves
    /// the runway — not a heuristic — is what produces future supply.
    func runwayStatus() async -> RunwayStatus? {
        await runway?.currentStatus()
    }

    /// One bounded background demand, served by this launch's acquisition owner (contract I-9, P1.1).
    ///
    /// The demand's budget is the scheduler's (it is derived from the device conditions and the remaining
    /// BGTask window); what it spends is one `backgroundMaintenance` episode of the *same* coordinator,
    /// and what it fetches is admitted by the same engine the foreground feed reads from. No second
    /// engine, no special background fetch path.
    ///
    /// The report is stated in the scheduler's own terms, so the two owners are comparable: endpoints it
    /// led, endpoints it committed, endpoints that failed, items committed, and whether it was cancelled.
    /// `shared` stays zero — this owner coalesces its own work (one refill per target in the coordinator),
    /// but it holds no cross-demand ledger to report a shared claim from.
    func runBackgroundMaintenance(_ demand: BackgroundRefreshDemand) async -> BackgroundRefreshDemandReport {
        var report = BackgroundRefreshDemandReport()
        guard demand.isAllowed else { return report }
        let seconds = Double(demand.deadline.components.seconds)
            + Double(demand.deadline.components.attoseconds) / 1e18
        guard let summary = await acquisition.runBackgroundMaintenance(
            items: demand.sourceLimit,
            deadline: Date().addingTimeInterval(seconds),
            at: Date()
        ) else { return report }
        report.led = summary.targets
        report.attempted = summary.targets
        report.servedFresh = summary.duplicateBatches
        report.committed = summary.admittedBatches
        report.failed = summary.refusedBatches
        report.newItems = summary.admittedObservations
        report.cancelled = summary.stop == .cancelled
        return report
    }

    /// Per-edition randomness for the plan's exploration weight. A collision-free value is what the
    /// field is for; it is never an identity (ADR-002 D3).
    static func seed() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        return Data(bytes)
    }
}
