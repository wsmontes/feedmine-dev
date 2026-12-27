import Foundation
import FeedDomain
import FeedStorage

/// What one composition needs that only the composition root knows (plan §11, ADR-002 D6).
///
/// The runtime can read canonical supply, but it cannot invent *which* plan a screen is showing: the
/// plan's source selection, its filters and its editorial revision come from the app's own selectors
/// (`MainFeedPlan.Inputs`), and the projections the revision is computed from come from the
/// catalogue and the reader's user state. The composition root therefore states them once per context,
/// and the composer only checks that what it was handed agrees with the context it was asked for.
public struct FeedCompositionPlan: Sendable {
    public let plan: ResolvedFeedPlan
    /// The projections the plan's `editorialRevision` was computed from. The composer passes them back
    /// to Selection unchanged, so the engine can prove the revision is reproducible (ADR-002 D6).
    public let projections: PlanProjections
    /// Per-edition randomness for the plan's declared exploration weight.
    public let seed: Data

    public init(plan: ResolvedFeedPlan, projections: PlanProjections, seed: Data) {
        self.plan = plan
        self.projections = projections
        self.seed = seed
    }
}

/// Resolves the plan a context composes under. `nil` means the context is not one this composition can
/// serve, which is a refusal rather than an empty composition.
public struct FeedPlanSource: Sendable {
    private let provide: @Sendable (ContextKey) -> FeedCompositionPlan?

    public init(_ provide: @escaping @Sendable (ContextKey) -> FeedCompositionPlan?) {
        self.provide = provide
    }

    public func compositionPlan(for context: ContextKey) -> FeedCompositionPlan? { provide(context) }
}

/// The reader's filters as a rule over candidates.
///
/// The plan carries language, region, content type, mood and topics as the app's own vocabulary, and the
/// catalogue facts they are decided against (a source's language and region) belong to the app too. So the
/// composition root states the rule and Selection applies it as hard eligibility; without one, those plan
/// fields would move the editorial revision and constrain nothing.
///
/// It throws when the rule cannot be decided yet, e.g. a region filter before the catalogue is loaded.
/// Refusing the composition keeps the visible page; guessing would publish cards the reader filtered out,
/// or skip past supply that does match.
public struct FeedEligibilitySource: Sendable {
    public typealias Rule = @Sendable (SupplyCandidate) -> Bool

    private let provide: @Sendable (ResolvedFeedPlan) throws -> Rule?

    public init(_ provide: @escaping @Sendable (ResolvedFeedPlan) throws -> Rule?) {
        self.provide = provide
    }

    /// `nil` when the plan constrains nothing.
    public func rule(for plan: ResolvedFeedPlan) throws -> Rule? { try provide(plan) }
}

/// What a composition does before it selects: it acquires (plan §14, ADR-005 D6/D8).
///
/// Acquisition is a step of composition and not a side effect beside it. A launch that composes without
/// acquiring selects against an empty supply and publishes nothing.
public protocol FeedCompositionAcquiring: Sendable {
    /// Runs one bounded episode for the plan's context and returns what it did, or `nil` when this
    /// composition needs no acquisition (a plan whose supply is already local and fresh).
    func acquire(
        for plan: ResolvedFeedPlan,
        reason: FeedSessionCompositionReason,
        at: Date
    ) async -> AcquisitionRunSummary?
}

/// Prepares the selected sequence for publication without exposing media/network implementation to
/// FeedRuntime. The app composition root is the only place that can see FeedStorage and FeedMedia
/// together, so it implements this port and returns protocol-free publication plans.
///
/// A failed candidate is represented by a placeholder/no-media entry in its returned plan; media
/// failure never erases otherwise publishable text.
public protocol FeedCompositionMediaPreparing: Sendable {
    func prepareMedia(
        for sequence: EditorialSequence,
        at: Date
    ) async -> [PublishedCardMediaPlan]

    /// Gets the same ready for a page nobody asked for yet, so that `prepareMedia` finds it done.
    func prepareAhead(for sequence: EditorialSequence) async
}

extension FeedCompositionMediaPreparing {
    public func prepareAhead(for sequence: EditorialSequence) async {}
}

public enum FeedSessionComposerError: Error, Equatable, Sendable {
    /// The composition root has no plan for this context. Composing would mean selecting under a plan
    /// nobody declared.
    case planUnavailable(ContextKey)
    /// The plan handed back is for another context: composing it would publish the wrong surface's feed.
    case planContextMismatch(expected: ContextKey, provided: ContextKey)
    /// The editorial revision the plan carries is not one this build's resolver can reproduce.
    case revisionNotReproducible(String)
    /// The edition could not be opened or read.
    case editionUnavailable(EditionID)
    /// The append failed. The previous edition stays visible (ADR-002 D9).
    case publicationFailed(String)
    /// A composition for this edition is already running here.
    case alreadyInFlight(EditionID)
}

/// The production `FeedSessionComposer`: plan → acquire → select → sequence → publish → read back.
///
/// It is the whole composition path the session's port describes, and it owns no state of its own: the
/// single-flight, the draft pins and the tail compare-and-swap live in `PublicationCoordinator`, the
/// canonical reads in `SelectionSupplyRepository`, and the plan comes from the composition root. Every
/// step that can be slow (acquisition, selection, the append) happens before a transaction opens, and
/// the edition the snapshot names is read back after the commit, so the session is never handed a
/// composition that was not durable.
///
/// Media is prepared through an injected port before publication. FeedRuntime never imports FeedMedia:
/// the composition root performs that boundary crossing and returns protocol-free media plans. A
/// candidate that cannot be prepared still becomes a deterministic placeholder, so media failure never
/// makes text disappear and the renderer remains network-free.
/// One composition decision, reported so a publication path is never silent.
///
/// An episode that appends an edition is the most consequential thing the runtime does, and until this
/// existed nothing said it had happened: a launch was observed running a successor-edition loop at
/// seventeen editions a second with the whole app log showing twelve distinct lines and no repeats.
public struct FeedCompositionEvent: Sendable {
    public enum Decision: String, Sendable {
        /// A segment was appended.
        case published
        /// Nothing had been admitted since the last composition: the visible edition already says
        /// everything canonical supply can say, so nothing was appended.
        case unchanged
        /// The acquisition ran and selection found nothing to publish.
        case empty
        /// The composition was refused or broke. Three in a row close the feed, so it is never silent.
        case failed
    }

    public let context: String
    public let reason: FeedSessionCompositionReason
    public let decision: Decision
    public let editionID: String
    public let publishedCards: Int
    /// Why it failed: the refusal's own name, never content.
    public let failure: String?

    public init(
        context: String,
        reason: FeedSessionCompositionReason,
        decision: Decision,
        editionID: String,
        publishedCards: Int,
        failure: String? = nil
    ) {
        self.context = context
        self.reason = reason
        self.decision = decision
        self.editionID = editionID
        self.publishedCards = publishedCards
        self.failure = failure
    }

    /// One line, no content and no URL (plan §16).
    public var diagnostic: String {
        "composition context=\(context) reason=\(reason.rawValue) decision=\(decision.rawValue) "
            + "edition=\(editionID) cards=\(publishedCards)" + (failure.map { " failure=\($0)" } ?? "")
    }
}

/// What the last composition of each context admitted, so a refresh can tell "supply moved" from "the
/// reader's viewport moved" (ADR-002 D4: a `SupplyGeneration` increment never invalidates a plan, and
/// an increment that did not happen cannot justify a new edition).
private actor CompositionLedger {
    /// Where a context's walk stands: the key window it reads. New supply arrives at the head of the walk,
    /// so the cursor only stands while the supply it was measured against is the supply in hand.
    struct Window: Sendable {
        var cursor: Int64?
        var generation: UInt64 = 0
    }

    private var generation: [String: UInt64] = [:]
    private var edition: [String: EditionID] = [:]
    private var windows: [String: Window] = [:]
    private var lastKinds: [EditionID: String] = [:]
    private var depths: [String: [Int: Int64]] = [:]

    func record(context: String, supplyGeneration: UInt64, editionID: EditionID) {
        generation[context] = supplyGeneration
        edition[context] = editionID
    }

    func record(context: String, window: Window) {
        windows[context] = window
    }

    func lastSupplyGeneration(context: String) -> UInt64? { generation[context] }
    func record(lastKind: String, of edition: EditionID) { lastKinds[edition] = lastKind }
    func lastKind(of edition: EditionID) -> String? { lastKinds[edition] }
    func record(context: String, depths: [Int: Int64]) {
        self.depths[context, default: [:]].merge(depths) { _, new in new }
    }
    func forgetDepths(context: String) { depths[context] = nil }
    /// How far down the supply each lane of a recipe was looked for, below the window everyone reads. New supply
    /// arrives above it, so it stands when that window goes back to the top.
    func depths(context: String) -> [Int: Int64] { depths[context] ?? [:] }
    func lastEdition(context: String) -> EditionID? { edition[context] }
    func lastWindow(context: String) -> Window? { windows[context] }
}

/// What a page chose beyond what the reader needs first. It is published by the refills that follow, in the same
/// order, with its pictures already on the way.
private actor PageRemainder {
    struct Part: Sendable {
        let edition: EditionID
        let revision: EditorialRevision
        let sequence: EditorialSequence
        let media: Task<[PublishedCardMediaPlan], Never>
    }

    private var parts: [Part] = []

    func replace(with parts: [Part]) {
        for part in self.parts { part.media.cancel() }
        self.parts = parts
    }

    /// The next part of that page. A page of another edition, or under other filters, has nothing left to give.
    func next(of edition: EditionID, under revision: EditorialRevision) -> Part? {
        guard let part = parts.first else { return nil }
        guard part.edition == edition, part.revision == revision else {
            replace(with: [])
            return nil
        }
        parts.removeFirst()
        return part
    }

    /// A part that was not published after all is the next one again, unless another page came meanwhile.
    func putBack(_ part: Part) {
        if let next = parts.first, next.edition != part.edition || next.revision != part.revision { return }
        parts.insert(part, at: 0)
    }

    var isEmpty: Bool { parts.isEmpty }
}

/// The one visit to the network at a time, which goes on while a page is made of what is already here.
private actor SupplyErrand {
    private struct Running {
        let revision: EditorialRevision
        let task: Task<AcquisitionRunSummary?, Never>
        var summary: AcquisitionRunSummary??
    }

    private var running: Running?

    /// Starts one, unless one for the same filters is out or came back and nobody used what it brought. For `news`
    /// what came back before does not count: the reader is asking now.
    func start(
        for revision: EditorialRevision, news: Bool = false,
        _ work: @escaping @Sendable () async -> AcquisitionRunSummary?
    ) async {
        if let running {
            let isStale = news && running.summary != nil
            guard running.revision != revision || running.task.isCancelled || isStale else { return }
            running.task.cancel()
            _ = await running.task.value
            guard self.running?.task == running.task else { return await start(for: revision, news: news, work) }
        }
        let task = Task(operation: work)
        running = Running(revision: revision, task: task)
        Task {
            let summary = await task.value
            finished(task, with: summary)
        }
    }

    private func finished(_ task: Task<AcquisitionRunSummary?, Never>, with summary: AcquisitionRunSummary?) {
        guard running?.task == task else { return }
        running?.summary = .some(summary)
    }

    /// What it brought, once. `nil` while it is out.
    func collect() -> AcquisitionRunSummary?? {
        guard let summary = running?.summary else { return nil }
        running = nil
        return .some(summary)
    }

    func cancel() { running?.task.cancel() }
}

/// A kind of content whose site does not always answer. What is stored of it is spent when little new comes.
public struct FeedReserve: Sendable {
    public let kind: String
    /// What the keys of its sources have in common.
    public let sourceKeyContains: String

    public init(kind: String, sourceKeyContains: String) {
        self.kind = kind
        self.sourceKeyContains = sourceKeyContains
    }
}

/// A recipe at work: what it asks of the pool, and whose turn each story takes.
private struct RecipeAtWork: Sendable {
    let recipe: CompiledRecipe
    let demand: LaneDemand
    private let index: [String: Int]

    init(_ recipe: CompiledRecipe, poolLimit: Int, lane: @escaping @Sendable (SupplyCandidate) -> Int?) {
        self.recipe = recipe
        demand = LaneDemand(recipe, poolLimit: poolLimit, lane: lane)
        index = Dictionary(uniqueKeysWithValues: demand.keys.enumerated().map { ($1, $0) })
    }

    func lane(of choice: SelectionChoice) -> Int? { choice.lane.flatMap { index[$0] } }

    /// The lanes of published cards. One the reader took out or renamed since then is nobody's.
    func lanes(named names: [String]) -> [Int] { names.compactMap { index[$0] } }

    /// What a lane lacks for its turns of a page, as parts of them.
    struct Need {
        let stories: Double
        /// A source rests between its cards, however many stories it has.
        let voices: Double
    }

    /// The lanes in need that only a walk down the supply finds.
    func needs(in draft: SelectionDraft, cards: Int) -> [Int: Need] {
        var stories: [Int: Int] = [:]
        var voices: [Int: Set<EditorialSourceKey>] = [:]
        for choice in draft.choices {
            guard let lane = lane(of: choice) else { continue }
            stories[lane, default: 0] += 1
            voices[lane, default: []].insert(choice.candidate.sourceKey)
        }
        return demand.keys.indices.reduce(into: [:]) { needs, lane in
            let turns = recipe.lanes[lane].share * Double(cards)
            guard demand.narrow[lane] == nil, Double(voices[lane]?.count ?? 0) < turns else { return }
            needs[lane] = Need(
                stories: max(0, 1 - Double(stories[lane, default: 0]) / turns),
                voices: 1 - Double(voices[lane]?.count ?? 0) / turns
            )
        }
    }

    /// The same, taking new stories of these lanes and no others, and noting them.
    func demand(of lanes: Set<Int>, noting found: StoriesFound) -> LaneDemand {
        LaneDemand(
            lane: { [lane = demand.lane] candidate in
                guard let mine = lane(candidate), lanes.contains(mine) else { return nil }
                found.add(candidate.originRecordID, to: mine)
                return mine
            },
            keys: demand.keys, wanted: demand.wanted, narrow: demand.narrow
        )
    }
}

/// What the search for each lane met. The pool does not tell: when it is full, some of what was found, or of what was
/// there before, is left out of it.
private final class StoriesFound: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Int: Set<OriginRecordID>] = [:]

    func add(_ story: OriginRecordID, to lane: Int) { lock.withLock { _ = found[lane, default: []].insert(story) } }
    func stories(of lane: Int) -> Set<OriginRecordID> { lock.withLock { found[lane] ?? [] } }
}

public struct RuntimeFeedSessionComposer: FeedSessionComposer {
    private let database: RuntimeDatabase
    private let repository: PublicationRepository
    private let plans: FeedPlanSource
    private let acquisition: (any FeedCompositionAcquiring)?
    private let media: (any FeedCompositionMediaPreparing)?
    private let eligibility: FeedEligibilitySource?
    private let engine: SelectionEngine
    private let sequencer: EditorialSequencer
    private let kind: @Sendable (SupplyCandidate) -> String
    private let reserve: FeedReserve?
    private let lanes: @Sendable (FeedPlan) -> @Sendable (EditorialSourceKey) -> FeedLane?
    /// The recipe of a plan and the lane it gives a story. `nil` for a feed that has none.
    private let recipe: @Sendable (FeedPlan) -> (CompiledRecipe, @Sendable (SupplyCandidate) -> Int?)?
    private let coordinator: PublicationCoordinator
    private let supply: SelectionSupplyRepository
    private let ledger = CompositionLedger()
    private let remainder = PageRemainder()
    private let errand = SupplyErrand()
    /// How many cards a new page opens with; the others follow. `nil` publishes the page whole.
    private let openingCards: Int?
    /// Where a composition reports itself. `nil` in a composition with no diagnostics.
    private let observe: (@Sendable (FeedCompositionEvent) -> Void)?

    public init(
        database: RuntimeDatabase,
        repository: PublicationRepository,
        plans: FeedPlanSource,
        coordinator: PublicationCoordinator,
        acquisition: (any FeedCompositionAcquiring)? = nil,
        media: (any FeedCompositionMediaPreparing)? = nil,
        eligibility: FeedEligibilitySource? = nil,
        engine: SelectionEngine = SelectionEngine(),
        sequencer: EditorialSequencer = EditorialSequencer(),
        kind: (@Sendable (SupplyCandidate) -> String)? = nil,
        reserve: FeedReserve? = nil,
        lanes: @escaping @Sendable (FeedPlan) -> @Sendable (EditorialSourceKey) -> FeedLane? = { _ in { _ in nil } },
        recipe: @escaping @Sendable (FeedPlan) -> (CompiledRecipe, @Sendable (SupplyCandidate) -> Int?)? = { _ in nil },
        openingCards: Int? = nil,
        observe: (@Sendable (FeedCompositionEvent) -> Void)? = nil
    ) {
        self.database = database
        self.repository = repository
        self.plans = plans
        self.coordinator = coordinator
        self.acquisition = acquisition
        self.media = media
        self.eligibility = eligibility
        self.engine = engine
        self.sequencer = sequencer
        self.kind = kind ?? SourceRotation.declaredKind
        self.reserve = reserve
        self.lanes = lanes
        self.recipe = recipe
        self.openingCards = openingCards
        self.supply = SelectionSupplyRepository()
        self.observe = observe
    }

    public func compose(
        context: ContextKey,
        reason: FeedSessionCompositionReason,
        at: Date
    ) async throws -> FeedSessionComposition {
        do {
            return try await composeEdition(context: context, reason: reason, at: at)
        } catch {
            observe?(FeedCompositionEvent(
                context: context.canonicalSerialization,
                reason: reason,
                decision: .failed,
                editionID: "none",
                publishedCards: 0,
                failure: (error as? FeedSessionComposerError).map { "\($0)" } ?? "\(type(of: error))"
            ))
            throw error
        }
    }

    private func composeEdition(
        context: ContextKey,
        reason: FeedSessionCompositionReason,
        at: Date
    ) async throws -> FeedSessionComposition {
        guard let input = plans.compositionPlan(for: context) else {
            throw FeedSessionComposerError.planUnavailable(context)
        }
        guard input.plan.context == context else {
            throw FeedSessionComposerError.planContextMismatch(
                expected: context,
                provided: input.plan.context
            )
        }

        // The reader's filters as a rule. Asked for first, because a rule that cannot be decided yet must
        // refuse the composition before anything is fetched or opened for it.
        let admits = try eligibility?.rule(for: input.plan)

        // 1. Acquire. The result is deliberately not interpreted here: what was fetched is what
        //    Admission admitted, and Selection reads the canonical projection rather than a count.
        //
        //    A page under other filters does not wait for it when what is already here fills a screen
        //    (contract I-4); the runway asks for the rest once that page is up.
        if reason == .replenishment,
           let rest = try await restOfPage(input.plan, context: context, admitting: admits, at: at) {
            return rest
        }
        let (acquired, local) = await acquire(for: input, reason: reason, context: context, admitting: admits, at: at)
        // Replaced by other filters meanwhile: what follows would be made for nobody.
        try Task.checkCancellation()
        let supplyRemains = local != nil || acquired?.catalogueRemains ?? false

        // 2. The guard that makes an idle launch reach a steady state.
        //
        //    A refresh is driven by the viewport, and a snapshot re-materializes the screen, which can
        //    produce another viewport observation. Without this, each lap legitimately appended a
        //    successor edition — one in-flight composition per *edition* never engages, because the lap
        //    creates a new edition each time — and a launch was observed appending seventeen editions a
        //    second with no user input, indefinitely.
        //
        //    Canonical supply is what a composition can add something *from*: if it has not moved since
        //    the last composition of this context, the visible edition already says everything it can
        //    say, and the honest answer to a refresh is that edition.
        //
        //    It is deliberately *only* the refresh that is guarded. A cold composition and a context
        //    switch open an edition, and a replenishment is not the viewport's spontaneous refresh at
        //    all: it is the reader having consumed the published tail, and the supply it must publish
        //    from is the canonical supply already admitted — a pool the last composition used only
        //    part of. Guarding that on "supply moved" would end the feed with eligible supply still in
        //    the pool, which is exactly the false terminal end contract I-1 forbids. Its own bound is
        //    the session's attempt budget at that checkpoint, and the sequencer's honest `empty`.
        //
        //    The guard also requires the visible edition to be under *this* plan's editorial revision:
        //    a reader who changed a filter is not asking for the page they already have, and answering
        //    with an edition composed under the revision they just left would keep the old filters on
        //    screen (contract I-7, P0.4).
        let supplyGeneration = (try? supply.supplyGeneration(in: database)) ?? 0
        let ledgerWindow = Self.continuesTheContext(reason)
            ? await ledger.lastWindow(context: ledgerKey(context, input.plan.editorialRevision))
            : nil
        let usableWindow = ledgerWindow?.generation == supplyGeneration ? ledgerWindow : nil
        if reason == .refresh, local == nil,
           let active = try? repository.activeEdition(for: context),
           active.editorialRevision == input.plan.editorialRevision,
           let lastGeneration = await ledger.lastSupplyGeneration(
               context: ledgerKey(context, input.plan.editorialRevision)
           ),
           lastGeneration == supplyGeneration {
            // Nothing was appended, so what this composition adds is nothing: the same filter the
            // success path uses names exactly the cards beyond the edition's published tail, and here
            // that set is empty by construction. Returning the whole edition instead would make the
            // session believe supply moved, clear its checkpoint and ask again — the loop this guard
            // exists to stop.
            let cards = (try? repository.cards(
                in: active.editionID,
                fromOrdinal: active.tail.absoluteOrdinal + 1,
                limit: .max
            )) ?? []
            observe?(FeedCompositionEvent(
                context: context.canonicalSerialization,
                reason: reason,
                decision: .unchanged,
                editionID: active.editionID.description,
                publishedCards: cards.count
            ))
            return FeedSessionComposition(edition: active, cards: cards)
        }

        // 3. Open the edition this composition appends to. A refresh builds a successor so the segment
        //    that is visible keeps the ordinal space it was published under (ADR-001 D9).
        let opening = Self.opening(for: reason)
        let opened: EditionOpeningResult
        do {
            opened = try coordinator.openEdition(opening, plan: input.plan, seed: input.seed, at: at)
        } catch let failure as PublicationFailure {
            throw FeedSessionComposerError.publicationFailed(failure.description)
        }

        // 3. The token is read *before* selection, so the CAS expectation names the tail the
        //    composition actually started from (ADR-002 D11b).
        let token: PublicationToken
        do {
            token = try coordinator.token(for: opened.edition.editionID)
        } catch let failure as PublicationFailure {
            throw FeedSessionComposerError.publicationFailed(failure.description)
        } catch {
            throw FeedSessionComposerError.editionUnavailable(opened.edition.editionID)
        }

        // 4. Select. A revision the engine cannot reproduce is a refusal, never a composition under
        //    inputs the revision does not name (ADR-002 D6).
        //
        //    What this edition already holds and what the reader has seen are not candidates at all, so the
        //    pool is made of what is left and the feed goes on while anything is (contract I-1). A box is
        //    exempt: its content *is* the reader's own set, seen or not.
        //
        //    The walk starts at the supply admitted last. When a window holds nothing to offer it opens the
        //    next one, a bounded number of times, so a supply that really has run out answers empty.
        let isFeed = input.plan.subjectSelection == nil
        let recipe = recipeAtWork(for: input.plan)
        let past = try local?.past
            ?? readerPast(of: input.plan, context: context, in: opened.edition.editionID, under: recipe)
        let selected: Selected
        if let local {
            selected = local.selected
        } else {
            if !Self.continuesTheContext(reason) {
                await ledger.forgetDepths(context: ledgerKey(context, input.plan.editorialRevision))
            }
            selected = try await select(
                input, past: past, under: recipe, admitting: admits, from: usableWindow?.cursor
            )
        }
        var draft = selected.draft
        let windowCursor = selected.cursor

        // 5. Sequence against what this context already published, so the repetition window is real
        //    and a refresh does not recur the page the reader is looking at (ADR-007 D13).
        //
        //    The window is the occurrences of *this* revision: a refresh is more of the same view, an
        //    editorial change is a different view of the same supply, and suppressing the new view's cards
        //    because the view the reader just left had published them would make a filter change publish
        //    nothing at all (contract I-7, P0.4).
        //
        //    A plan whose cards are the reader's own saved subjects is exempt. A box's content *is* that
        //    set, so sequencing it against its own history suppresses the whole page — measured
        //    2026-09-18 (baseline §8.62): a box's session restored 3 cards, the screen drew the session's
        //    page (`page-source=session-snapshot`), the viewport's refresh composed a successor, and that
        //    successor published `decision=empty` because every card it selected had just been published
        //    by this same context. ADR-007 D12 already states this for `seen` — a bookmark scope may not
        //    exclude — and one box's membership is the same kind of fact.
        //    The turns come first: which source speaks next, and with what kind of content.
        let editionID = opened.edition.editionID
        let poolIsEmpty = draft.choices.isEmpty
        if let local {
            draft = draft.offering(local.page)
        } else if let recipe {
            draft = draft.offering(arrange(
                draft.choices, by: recipe, for: input, past: past,
                previousSource: reason == .replenishment ? past.lastShown.max { $0.value < $1.value }?.key : nil,
                at: at
            ))
        } else if isFeed {
            let reserved = try reserved(input, past: past, admitting: admits, besides: draft.choices)
            draft = draft.offering(SourceRotation(
                lastShown: past.lastShown,
                previousKind: await ledger.lastKind(of: editionID),
                previousSource: reason == .replenishment ? past.lastShown.max { $0.value < $1.value }?.key : nil,
                kind: kind,
                reserved: Set(reserved.map(\.candidate.sourceKey)),
                lane: lanes(input.plan.plan)
            ).arrange(
                draft.choices + reserved,
                limit: input.plan.budget.cardLimit,
                moreSourcesMayCome: supplyRemains
            ))
        }
        let sequence = sequencer.sequence(
            draft: draft, plan: input.plan, history: past.history, isArranged: recipe != nil
        )
        // A recipe ends the page where one source would follow itself, and a lane may have stories further down than
        // this composition went. Neither is the end of the feed; a pool of which nothing could be published is.
        let poolRemains = recipe != nil && (poolIsEmpty || !sequence.cards.isEmpty)
            && (selected.stoppedEarly || draft.choices.count < selected.draft.choices.count)
        if let last = sequence.cards.last {
            await ledger.record(lastKind: kind(last.choice.candidate), of: editionID)
        }
        // Only here: what a page that was got ready, or was too small, found is still to be shown.
        if !selected.searches.isEmpty {
            let shown = Set(sequence.cards.map(\.choice.originRecordID))
            await ledger.record(
                context: ledgerKey(context, input.plan.editorialRevision),
                depths: Dictionary(uniqueKeysWithValues: selected.searches.map { ($0.lane, $0.depth(after: shown)) })
            )
        }
        await ledger.record(
            context: ledgerKey(context, input.plan.editorialRevision),
            window: CompositionLedger.Window(
                cursor: poolIsEmpty || draft.choices.isEmpty ? (selected.next ?? windowCursor) : windowCursor,
                generation: supplyGeneration
            )
        )

        // 6. Prepare media outside the publication transaction. The port returns one plan per selected
        //    revision; failed candidates stay explicit placeholders rather than becoming renderer work.
        //
        //    A new page does not wait for the pictures of the cards below the fold: it opens with the first
        //    ones, and the refill that follows brings the others, chosen here and already being prepared.
        let parts = reason == .replenishment ? [sequence] : openingCards.map(sequence.parts) ?? [sequence]
        let mediaPlans = await media?.prepareMedia(for: parts[0], at: at) ?? []
        try Task.checkCancellation()

        // 7. Append. `nothingToPublish` is not a failure: an edition whose supply is short publishes
        //    the segment it can and reports the shortfall.
        let outcome = await coordinator.publish(PublicationRequest(
            plan: input.plan,
            sequence: parts[0],
            token: token,
            media: mediaPlans,
            activation: opened.activation,
            kind: kind
        ))
        if reason != .replenishment {
            await remainder.replace(with: prepare(Array(parts.dropFirst()), of: editionID, at: at))
        }
        switch outcome {
        case .published, .nothingToPublish:
            break
        case .alreadyInFlight(let edition):
            throw FeedSessionComposerError.alreadyInFlight(edition)
        case .failed(let failure):
            throw FeedSessionComposerError.publicationFailed(failure.description)
        }

        // 8. Read back what is now durable: the edition row after the commit and the cards this
        //    composition added to it. The session's window is materialized from these rows and nothing
        //    else.
        //
        //    What is read back is *what this composition appended*, not the whole edition: a
        //    replenishment adds a segment to the edition the reader is already on, and handing back
        //    everything that edition has ever published would re-materialize its whole history for every
        //    page. The opening's own tail is the boundary of what is new — for a first or successor
        //    edition that tail is empty, so the whole (fresh) edition comes back.
        guard let edition = try repository.edition(opened.edition.editionID) else {
            throw FeedSessionComposerError.editionUnavailable(opened.edition.editionID)
        }
        let cards = try repository.cards(
            in: edition.editionID,
            fromOrdinal: opened.edition.tail.absoluteOrdinal + 1,
            limit: .max
        )
        await ledger.record(
            context: ledgerKey(context, input.plan.editorialRevision),
            supplyGeneration: supplyGeneration,
            editionID: edition.editionID
        )
        observe?(FeedCompositionEvent(
            context: context.canonicalSerialization,
            reason: reason,
            decision: cards.isEmpty ? .empty : .published,
            editionID: edition.editionID.description,
            publishedCards: cards.count
        ))
        return FeedSessionComposition(
            edition: edition,
            cards: cards,
            supplyRemains: supplyRemains || poolRemains || parts.count > 1
        )
    }

    /// Gets ready the pictures of the cards a page under this plan would open with, from what is stored. It publishes
    /// nothing, and a page that comes out different has only lost the pictures it does not share.
    public func prepareAhead(
        _ input: FeedCompositionPlan, admitting rule: FeedEligibilitySource.Rule?, at: Date = Date()
    ) async {
        guard let openingCards, let media,
              let local = await localPage(for: input, context: input.plan.context, admitting: rule, at: at),
              !Task.isCancelled
        else { return }
        let page = sequencer.sequence(
            draft: local.selected.draft.offering(local.page), plan: input.plan, history: local.past.history,
            isArranged: recipeAtWork(for: input.plan) != nil
        )
        await media.prepareAhead(for: page.parts(opening: openingCards)[0])
    }

    /// Prepares the pictures of what follows a page's opening, the nearest cards first.
    private func prepare(_ parts: [EditorialSequence], of edition: EditionID, at: Date) -> [PageRemainder.Part] {
        var previous: Task<[PublishedCardMediaPlan], Never>?
        return parts.map { part in
            let before = previous
            let task = Task { [media] in
                _ = await before?.value
                guard !Task.isCancelled else { return [PublishedCardMediaPlan]() }
                return await media?.prepareMedia(for: part, at: at) ?? []
            }
            previous = task
            return PageRemainder.Part(edition: edition, revision: part.editorialRevision, sequence: part, media: task)
        }
    }

    /// Publishes the next part of the page on screen, or answers `nil` when all of it is out. The network is asked
    /// meanwhile, for the page after it.
    private func restOfPage(
        _ plan: ResolvedFeedPlan, context: ContextKey, admitting admits: FeedEligibilitySource.Rule?, at: Date
    ) async throws -> FeedSessionComposition? {
        guard let active = try? repository.activeEdition(for: context),
              let part = await remainder.next(of: active.editionID, under: plan.editorialRevision)
        else { return nil }
        // A source turned off since then takes its cards with it: the page is chosen again.
        guard part.sequence.cards.allSatisfy({ admits?($0.choice.candidate) ?? true }) else {
            await remainder.replace(with: [])
            return nil
        }
        if let acquisition {
            await errand.start(for: plan.editorialRevision) {
                await acquisition.acquire(for: plan, reason: .replenishment, at: at)
            }
        }
        let opened: EditionOpeningResult
        let token: PublicationToken
        do {
            opened = try coordinator.openEdition(.visible, plan: plan, seed: part.sequence.seed, at: at)
            token = try coordinator.token(for: opened.edition.editionID)
        } catch let failure as PublicationFailure {
            throw FeedSessionComposerError.publicationFailed(failure.description)
        }
        guard opened.edition.editionID == part.edition else { return nil }
        let pictures: [PublishedCardMediaPlan]
        do {
            pictures = try await Self.value(of: part.media)
            guard plans.compositionPlan(for: context)?.plan.editorialRevision == plan.editorialRevision else {
                throw CancellationError()
            }
        } catch {
            await remainder.putBack(part)
            throw error
        }
        let outcome = await coordinator.publish(PublicationRequest(
            plan: plan,
            sequence: part.sequence,
            token: token,
            media: pictures,
            activation: opened.activation,
            kind: kind
        ))
        switch outcome {
        case .published, .nothingToPublish: break
        case .alreadyInFlight(let edition): throw FeedSessionComposerError.alreadyInFlight(edition)
        case .failed(let failure): throw FeedSessionComposerError.publicationFailed(failure.description)
        }
        guard let edition = try repository.edition(part.edition) else {
            throw FeedSessionComposerError.editionUnavailable(part.edition)
        }
        let cards = try repository.cards(
            in: edition.editionID, fromOrdinal: opened.edition.tail.absoluteOrdinal + 1, limit: .max
        )
        observe?(FeedCompositionEvent(
            context: context.canonicalSerialization,
            reason: .replenishment,
            decision: cards.isEmpty ? .empty : .published,
            editionID: edition.editionID.description,
            publishedCards: cards.count
        ))
        return FeedSessionComposition(edition: edition, cards: cards, supplyRemains: true)
    }

    /// Pictures on their way, which whoever waits for them can stop waiting for.
    private static func value(
        of media: Task<[PublishedCardMediaPlan], Never>
    ) async throws -> [PublishedCardMediaPlan] {
        let (arrival, arrived) = AsyncStream.makeStream(of: [PublishedCardMediaPlan].self)
        Task {
            arrived.yield(await media.value)
            arrived.finish()
        }
        for await pictures in arrival {
            try Task.checkCancellation()
            return pictures
        }
        throw CancellationError()
    }

    /// How long the reader's own refresh gives the network to bring news before using what is here.
    private static let patienceForNews: Duration = .milliseconds(400)
    /// How often a page that is waiting looks at whether what has arrived is enough.
    private static let glance: Duration = .milliseconds(20)

    /// Asks the network, and tells when the page need not wait for all of it: a page under other filters is made of
    /// what is stored, when that fills a screen; the reader's refresh gives the news a moment first.
    private func acquire(
        for input: FeedCompositionPlan,
        reason: FeedSessionCompositionReason,
        context: ContextKey,
        admitting admits: FeedEligibilitySource.Rule?,
        at: Date
    ) async -> (AcquisitionRunSummary?, LocalPage?) {
        guard let acquisition else { return (nil, nil) }
        let plan = input.plan
        let active = reason == .refresh ? try? repository.activeEdition(for: context) : nil
        let localPage = {
            active == nil ? nil : await self.localPage(for: input, context: context, admitting: admits, at: at)
        }
        let isOtherView = active.map { $0.editorialRevision != plan.editorialRevision } ?? false
        if isOtherView, let page = await localPage() { return (nil, page) }

        await errand.start(for: plan.editorialRevision, news: reason == .refresh) {
            await acquisition.acquire(for: plan, reason: reason, at: at)
        }
        let started = ContinuousClock.now
        var lookedAt = isOtherView ? try? supply.supplyGeneration(in: database) : nil
        while !Task.isCancelled {
            if let summary = await errand.collect() { return (summary, await localPage()) }
            if active != nil, isOtherView || ContinuousClock.now - started > Self.patienceForNews,
               let generation = try? supply.supplyGeneration(in: database), generation != lookedAt {
                lookedAt = generation
                if let page = await localPage() { return (nil, page) }
            }
            try? await Task.sleep(for: Self.glance)
        }
        await errand.cancel()
        return (nil, nil)
    }

    /// What the reader already had: the page stays clear of it, and its sources wait their turn.
    private struct ReaderPast {
        var dealtWith: Set<OriginRecordID> = []
        var history = PublishedHistory.empty
        var lastShown: [EditorialSourceKey: Int64] = [:]
        /// The lanes and the kinds of the last cards of this feed, oldest first, when a recipe makes it. They belong to
        /// the context: neither a relaunch nor an edit of the recipe starts them over.
        var lanes: [Int] = []
        var kinds: [String] = []
    }

    private func recipeAtWork(for plan: ResolvedFeedPlan) -> RecipeAtWork? {
        guard plan.subjectSelection == nil, let (compiled, lane) = recipe(plan.plan) else { return nil }
        return RecipeAtWork(compiled, poolLimit: plan.budget.poolLimit, lane: lane)
    }

    private func readerPast(
        of plan: ResolvedFeedPlan, context: ContextKey, in edition: EditionID?, under recipe: RecipeAtWork?
    ) throws -> ReaderPast {
        let isFeed = plan.subjectSelection == nil
        do {
            var past = ReaderPast()
            if isFeed, let edition { past.dealtWith = try repository.publishedRecords(in: edition) }
            if isFeed, plan.historyPolicy.applySeen {
                past.dealtWith.formUnion(try repository.seenRecords(in: plan.historyPolicy.scope))
            }
            if isFeed {
                past.history = try repository.publishedOccurrences(
                    for: context,
                    editorialRevision: plan.editorialRevision,
                    editions: max(1, plan.repetitionPolicy.window)
                )
                past.lastShown = try repository.lastShownSources()
            }
            if let recipe {
                past.lanes = recipe.lanes(
                    named: try repository.publishedLanes(for: context, limit: RecipeTurns.memory)
                )
                past.kinds = try repository.publishedKinds(for: context, limit: RecipeRotation.sameKind)
            }
            return past
        } catch {
            // Composing without them would show the reader what they have already seen.
            throw FeedSessionComposerError.publicationFailed("history is unreadable: \(error)")
        }
    }

    /// The pool a page is made of, and the window it was read from.
    private struct Selected {
        let draft: SelectionDraft
        let cursor: Int64?
        /// Where the window under it starts.
        let next: Int64?
        var searches: [LaneSearch] = []
        /// A lane short of choices may have more further down than this composition went.
        var stoppedEarly = false
    }

    private func select(
        _ input: FeedCompositionPlan,
        past: ReaderPast,
        under recipe: RecipeAtWork?,
        admitting admits: FeedEligibilitySource.Rule?,
        from cursor: Int64?
    ) async throws -> Selected {
        let recent = Set(
            past.history.occurrences.suffix(input.plan.repetitionPolicy.window).map(\.originRevisionID)
        )
        let dealtWith = past.dealtWith
        let offers: FeedEligibilitySource.Rule = { candidate in
            !dealtWith.contains(candidate.originRecordID)
                && !recent.contains(candidate.originRevisionID)
                && admits?(candidate) ?? true
        }
        func read(
            from cursor: Int64?, _ lanes: LaneDemand?, addingTo earlier: SelectionDraft? = nil
        ) throws -> SelectionDraft {
            do {
                return try engine.draft(
                    plan: input.plan,
                    projections: input.projections,
                    seed: input.seed,
                    from: cursor,
                    newestFirst: true,
                    lanes: lanes,
                    addingTo: earlier,
                    admitting: offers,
                    in: database
                )
            } catch let error as SelectionError {
                throw FeedSessionComposerError.revisionNotReproducible("\(error)")
            }
        }
        var cursor = cursor
        var advances = 0
        var draft = try read(from: cursor, recipe?.demand)
        while draft.choices.isEmpty, advances < Self.maximumWindowAdvances,
              let next = draft.readReport.nextCursor, next < (cursor ?? Int64.max) {
            cursor = next
            advances += 1
            draft = try read(from: cursor, recipe?.demand, addingTo: recipe == nil ? nil : draft)
        }
        let end = draft.readReport.nextCursor
        guard let recipe, !draft.supplyExhausted, let end else {
            return Selected(draft: draft, cursor: cursor, next: end)
        }

        // One lane can keep the pool from being empty for as long as another has next to nothing in this window, so a
        // lane that could not take its turns of a page is looked for further down, by itself. The search goes on from
        // page to page, so an empty lane costs one reading of the supply and not one a page.
        let cards = input.plan.budget.cardLimit
        let depths = await ledger.depths(context: ledgerKey(input.plan.context, input.plan.editorialRevision))
        /// Where each of them goes on from.
        var reached: [Int: Int64] = [:]
        let found = StoriesFound()
        for lane in recipe.needs(in: draft, cards: cards).keys { reached[lane] = min(depths[lane] ?? end, end) }
        var reads: [Int: Int] = [:]
        var short: [Int] = []
        while true {
            // Stories come before voices, for the shares hang on them. Then each has its turn before one is looked for
            // twice, or the first would leave no window for the others. Then the one that lacks most.
            short = recipe.needs(in: draft, cards: cards)
                .map { lane, need in
                    (
                        lane: lane, from: reached[lane, default: Self.bottom],
                        order: (need.stories > 0 ? 0 : 1, reads[lane, default: 0], -need.stories, -need.voices, lane)
                    )
                }
                .filter { $0.from > Self.bottom }
                .sorted { $0.order < $1.order }
                .map(\.lane)
            guard let start = short.first.flatMap({ reached[$0] }), advances < Self.maximumWindowAdvances
            else { break }
            advances += 1
            let lanes = Set(short.filter { reached[$0] == start })
            draft = try read(from: start, recipe.demand(of: lanes, noting: found), addingTo: draft)
            let next = draft.supplyExhausted ? nil : draft.readReport.nextCursor.flatMap { $0 < start ? $0 : nil }
            for lane in lanes {
                reached[lane] = next ?? Self.bottom
                reads[lane, default: 0] += 1
            }
        }
        let needs = recipe.needs(in: draft, cards: cards)
        let searches = reached.map { lane, reached in
            LaneSearch(
                lane: lane, reached: reached, found: found.stories(of: lane),
                isShort: needs[lane].map { $0.stories > 0 } ?? false
            )
        }
        return Selected(draft: draft, cursor: cursor, next: end, searches: searches, stoppedEarly: !short.isEmpty)
    }

    /// How a lane was looked for below the window everyone reads.
    private struct LaneSearch {
        let lane: Int
        let reached: Int64
        let found: Set<OriginRecordID>
        /// Too few stories for the turns of a page.
        let isShort: Bool

        /// Where the next page looks for it: at the newest story that was found and not shown. A lane that is short
        /// uses all it got, and one it left would hold the search back.
        func depth(after page: Set<OriginRecordID>) -> Int64 {
            guard !isShort, let left = found.subtracting(page).map(\.rawValue).max() else { return reached }
            return max(reached, left + 1)
        }
    }

    /// Below every row of the supply.
    private static let bottom: Int64 = 0

    /// The page a recipe makes of a pool.
    private func arrange(
        _ choices: [SelectionChoice], by recipe: RecipeAtWork, for input: FeedCompositionPlan, past: ReaderPast,
        previousSource: EditorialSourceKey?, at now: Date
    ) -> [SelectionChoice] {
        RecipeRotation(
            recipe: recipe.recipe, seed: input.seed, lastShown: past.lastShown, previousSource: previousSource,
            published: past.lanes, kind: kind
        ).arrange(
            choices, lane: recipe.lane, limit: input.plan.budget.cardLimit, at: now, previousKinds: past.kinds
        )
    }

    /// What the page takes from the reserve: posts the pool did not reach, one source at a time, when the pool
    /// has too few of that kind to take its turns. Its sources rest between cards like any other.
    private func reserved(
        _ input: FeedCompositionPlan,
        past: ReaderPast,
        admitting admits: FeedEligibilitySource.Rule?,
        besides pool: [SelectionChoice]
    ) throws -> [SelectionChoice] {
        guard let reserve else { return [] }
        let lastShown = past.lastShown
        let now = lastShown.values.max() ?? 0
        let isRested: @Sendable (EditorialSourceKey) -> Bool = { source in
            lastShown[source].map { now - $0 >= SourceRotation.rest } ?? true
        }
        let ready = Set(pool.filter { kind($0.candidate) == reserve.kind }.map(\.candidate.sourceKey).filter(isRested))
        // With another kind to alternate with, half a page is all it can take.
        guard ready.count < input.plan.budget.cardLimit / 2 else { return [] }
        let recent = Set(
            past.history.occurrences.suffix(input.plan.repetitionPolicy.window).map(\.originRevisionID)
        )
        let dealtWith = past.dealtWith
        do {
            return try engine.draft(
                plan: input.plan,
                projections: input.projections,
                seed: input.seed,
                newestFirst: true,
                sourceKeyContains: reserve.sourceKeyContains,
                admitting: { candidate in
                    !ready.contains(candidate.sourceKey)
                        && isRested(candidate.sourceKey)
                        && !dealtWith.contains(candidate.originRecordID)
                        && !recent.contains(candidate.originRevisionID)
                        && admits?(candidate) ?? true
                },
                in: database
            ).choices
        } catch let error as SelectionError {
            throw FeedSessionComposerError.revisionNotReproducible("\(error)")
        }
    }

    /// A page made of what is stored.
    private struct LocalPage {
        let past: ReaderPast
        let selected: Selected
        let page: [SelectionChoice]
    }

    /// The page that can be made from here: a screenful, each card from a source the reader is not coming from.
    /// What cannot be read is answered by the network, as before.
    private func localPage(
        for input: FeedCompositionPlan,
        context: ContextKey,
        admitting admits: FeedEligibilitySource.Rule?,
        at now: Date
    ) async -> LocalPage? {
        let recipe = recipeAtWork(for: input.plan)
        guard input.plan.subjectSelection == nil,
              let past = try? readerPast(of: input.plan, context: context, in: nil, under: recipe),
              let selected = try? await select(input, past: past, under: recipe, admitting: admits, from: nil)
        else { return nil }
        let pool = selected.draft.choices
        let page: [SelectionChoice]
        if let recipe {
            page = arrange(pool, by: recipe, for: input, past: past, previousSource: nil, at: now)
        } else {
            guard let reserved = try? reserved(input, past: past, admitting: admits, besides: pool) else { return nil }
            page = SourceRotation(
                lastShown: past.lastShown, previousKind: nil, previousSource: nil, kind: kind,
                reserved: Set(reserved.map(\.candidate.sourceKey)), lane: lanes(input.plan.plan)
            ).arrange(
                pool + reserved, limit: input.plan.budget.cardLimit, moreSourcesMayCome: true, settlesForOthers: false
            )
        }
        // Fewer than this is what the rotation gives when every source here was just shown.
        guard page.count > SourceRotation.returning else { return nil }
        return LocalPage(past: past, selected: selected, page: page)
    }

    /// The ledger's key: a context **and** the editorial revision it composes under.
    ///
    /// The walk state belongs to a *view* of the feed, not to the context alone. A reader who changes a
    /// filter is looking at a different view of the same supply, and carrying the walk of the view they
    /// left into it would start their new page in the middle of the catalog — the new view's first page is
    /// the top of its own ranking, not the next slice of the previous one (contract P0.4). The supply
    /// generation recorded here is per view for the same reason: what "supply moved since this view last
    /// composed" means is a fact about this view's compositions.
    private func ledgerKey(_ context: ContextKey, _ revision: EditorialRevision) -> String {
        "\(context.canonicalSerialization)|\(revision.digest)"
    }

    public func releaseResources(for editions: [EditionID]) async {
        // The only per-composition resource this composer holds is the coordinator's draft pins, and
        // `PublicationCoordinator` releases them on every exit path of `publish`. There is nothing
        // here to release, and pretending otherwise would double-release someone else's state.
    }

    /// Whether a composition of this reason continues a context the runtime has already read canonical
    /// supply for. A cold open and a context switch start a context and read from the beginning; a
    /// replenishment and a refresh continue one, so they resume the walk.
    static func continuesTheContext(_ reason: FeedSessionCompositionReason) -> Bool {
        switch reason {
        case .cold, .contextSwitch: return false
        case .refresh, .replenishment: return true
        }
    }

    /// How many key windows one composition may open while looking for supply the context has not dealt
    /// with. A bound, not a product assumption (§8.6): a window whose candidates are all ineligible for
    /// this plan is skipped, and the bound is what keeps a supply with nothing to offer from turning one
    /// composition into an unbounded scan. The cursor the composition leaves behind is where the next one
    /// continues, so nothing is lost by stopping here.
    static let maximumWindowAdvances = 3

    /// Which edition a composition appends to.
    ///
    /// A cold open or a context switch builds the first edition of a context; an explicit refresh
    /// replaces the visible edition with its successor (ADR-001 D9). A **replenishment** is neither: the
    /// reader is at the end of the feed they are already on, so the composition appends a segment to that
    /// same edition. The ordinals keep counting in one space, the session's window appends after the tail
    /// it holds, and the position, the anchor and the history the reader was navigating survive (I-6, I-7).
    static func opening(for reason: FeedSessionCompositionReason) -> EditionOpening {
        switch reason {
        case .cold, .contextSwitch: return .first(epoch: 1)
        case .refresh: return .successor
        case .replenishment: return .visible
        }
    }
}

extension EditorialSequence {
    /// The same order in parts, each a sequence of its own: the first with `opening` cards, the others with twice that.
    func parts(opening: Int) -> [EditorialSequence] {
        guard opening > 0, cards.count > opening else { return [self] }
        var starts = [0]
        while let last = starts.last, case let next = last + (last == 0 ? opening : opening * 2), next < cards.count {
            starts.append(next)
        }
        return zip(starts, starts.dropFirst() + [cards.count]).map { start, end in
            EditorialSequence(
                context: context, editorialRevision: editorialRevision, seed: seed, status: status,
                cards: cards[start..<end].enumerated().map { ordinal, card in
                    PlannedCard(
                        ordinal: ordinal, choice: card.choice, isRepeatOccurrence: card.isRepeatOccurrence,
                        previousOccurrenceEdition: card.previousOccurrenceEdition
                    )
                },
                counts: counts, relaxations: relaxations
            )
        }
    }
}
