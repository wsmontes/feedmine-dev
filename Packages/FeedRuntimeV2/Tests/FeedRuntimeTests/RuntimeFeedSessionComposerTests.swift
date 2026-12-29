import XCTest
import FeedConnectorSyndication
import FeedDomain
import GRDB
import FeedStorage

@testable import FeedRuntime

/// The composition path end to end on a real database: plan → select → sequence → media → publish →
/// read back, and the replenishment that keeps a feed going when the edition the reader is already on
/// runs out of published cards (contract I-1/I-2).
///
/// The supply is admitted through the real Admission path (`SelectionTestCase`) and the publication goes
/// through the real repository, so what these tests assert is what the shipping path does — not a spy's
/// opinion of it.
final class RuntimeFeedSessionComposerTests: SelectionTestCase {
    /// The plan a composer reads, replaceable between compositions.
    ///
    /// It is the same shape the app's live session reads its plan through (`V2FullRuntime`'s box): the
    /// composer takes its plan source once, so a replaceable box is what makes an editorial change reach a
    /// running composition (contract P0.4).
    final class ComposerPlanBox: @unchecked Sendable {
        private let lock = NSLock()
        private var plan: FeedCompositionPlan?

        init(_ plan: FeedCompositionPlan) {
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

    private var repository: PublicationRepository { PublicationRepository(database: database) }

    private func makeComposer(
        context: ContextKey,
        plan: ResolvedFeedPlan,
        projections: PlanProjections
    ) -> RuntimeFeedSessionComposer {
        makeComposer(
            context: context,
            box: ComposerPlanBox(FeedCompositionPlan(
                plan: plan,
                projections: projections,
                seed: Data("composition-seed-0000000000000000".utf8)
            )),
            projections: projections
        )
    }

    /// A composer whose plan can be replaced between compositions, the way the app's live session reads
    /// its plan through a box (contract P0.4).
    private func makeComposer(
        context: ContextKey,
        box: ComposerPlanBox,
        projections: PlanProjections
    ) -> RuntimeFeedSessionComposer {
        RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { $0 == context ? box.current() : nil },
            coordinator: PublicationCoordinator(repository: repository, clock: clock)
        )
    }

    private func compositionPlan(
        _ plan: ResolvedFeedPlan,
        projections: PlanProjections
    ) -> FeedCompositionPlan {
        FeedCompositionPlan(
            plan: plan,
            projections: projections,
            seed: Data("composition-seed-0000000000000000".utf8)
        )
    }

    /// The admitted items a set of published cards froze, by object key. The frozen payload names the
    /// canonical record, never a URL or a protocol key (ADR-002 D3), so the mapping back to the
    /// fixture's own names is the durable record id.
    private func objectKeys(
        of cards: [PublishedCardRecord],
        admitted admittedCount: Int = RuntimeFeedSessionComposerTests.fixtureObjectCount
    ) throws -> Set<String> {
        var byRecord: [OriginRecordID: String] = [:]
        for index in 0..<admittedCount {
            let objectKey = "\(fixtureObjectPrefix)-\(index)"
            byRecord[try OriginRecordID(recordID(objectKey))] = objectKey
        }
        return Set(try cards.map { card in
            try XCTUnwrap(byRecord[card.payload.origin.originRecordID], "unknown record")
        })
    }

    private static let fixtureObjectCount = 60
    private let fixtureObjectPrefix = "item"

    private func plan(_ key: EditorialSourceKey, region: String = "", applySeen: Bool = false) throws -> FeedPlan {
        try makePlan(
            sourceSelection: [SourceSelection(sourceKey: key, enabled: true)],
            budget: try makeBudget(cardLimit: 10, poolLimit: 20, providerQuota: 20),
            applySeen: applySeen,
            region: region
        )
    }

    /// A replenishment is more of the feed the reader is already on: it appends a segment to the same
    /// edition, its ordinals continue, and it publishes the part of the canonical pool the last
    /// composition did not use — never the same page again, and never a false end while eligible supply
    /// remains (contract I-1).
    func testAReplenishmentAppendsTheUnpublishedPartOfThePool() async throws {
        let source = try insertSource("catalog:replenish")
        let key = try sourceKey("catalog:replenish")
        try admitItems(Self.fixtureObjectCount, prefix: fixtureObjectPrefix, source: source)

        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let composer = makeComposer(
            context: resolved.context,
            plan: resolved,
            projections: projections
        )

        let first = try await composer.compose(context: resolved.context, reason: .cold, at: clockDate)
        XCTAssertEqual(first.cards.count, 10, "the first composition publishes the plan's card limit")
        let editionID = first.edition.editionID
        let firstKeys = try objectKeys(of: first.cards)
        XCTAssertEqual(firstKeys.count, 10)

        // No new admission between the two: the pool the reader's edition was composed from still holds
        // sixty admitted items, so the replenishment has to publish the part of it the first page did
        // not use.
        let second = try await composer.compose(
            context: resolved.context,
            reason: .replenishment,
            at: clockDate
        )

        XCTAssertEqual(
            second.edition.editionID,
            editionID,
            "a replenishment appends to the edition the reader is on instead of replacing it"
        )
        XCTAssertEqual(try repository.segments(in: editionID).count, 2, "one appended segment")
        XCTAssertEqual(
            second.cards.map(\.payload.absoluteOrdinal),
            Array(10..<20),
            "the appended cards continue the edition's own ordinal space"
        )
        XCTAssertEqual(try repository.cards(in: editionID).count, 20)
        XCTAssertEqual(
            try repository.edition(editionID)?.tail.absoluteOrdinal,
            19,
            "the edition's published tail moved to the last appended card"
        )

        let secondKeys = try objectKeys(of: second.cards)
        XCTAssertEqual(secondKeys.count, 10)
        XCTAssertTrue(
            secondKeys.isDisjoint(with: firstKeys),
            "a replenishment publishes what the edition has not published, not the same page again"
        )

        // The first segment is immutable: appending a segment changed no card it already held.
        let all = try repository.cards(in: editionID)
        XCTAssertEqual(Set(all.prefix(10).map(\.payload.cardID)), Set(first.cards.map(\.payload.cardID)))
        XCTAssertEqual(all.prefix(10).map(\.payloadDigest), first.cards.map(\.payloadDigest))
    }

    /// A replenishment with no new supply publishes nothing and keeps the edition: the honest end of
    /// the attempts at that checkpoint, not a silently repeated page and not a second edition.
    func testAReplenishmentWithoutNewSupplyPublishesNothing() async throws {
        let source = try insertSource("catalog:exhausted")
        let key = try sourceKey("catalog:exhausted")
        try admitItems(10, prefix: "only", source: source)

        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let composer = makeComposer(
            context: resolved.context,
            plan: resolved,
            projections: projections
        )

        let first = try await composer.compose(context: resolved.context, reason: .cold, at: clockDate)
        XCTAssertEqual(first.cards.count, 10, "the whole supply is published in one segment")

        let supply = try SelectionSupplyRepository().supplyGeneration(in: database)
        _ = supply

        let second = try await composer.compose(
            context: resolved.context,
            reason: .replenishment,
            at: clockDate
        )
        XCTAssertEqual(second.edition.editionID, first.edition.editionID, "the edition stays visible")
        XCTAssertTrue(second.cards.isEmpty, "nothing new was appended")
        XCTAssertEqual(try repository.segments(in: first.edition.editionID).count, 1)
        XCTAssertEqual(try repository.cards(in: first.edition.editionID).count, 10)
    }

    /// An editorial revision is a different view of the same supply, not more of the same one.
    ///
    /// A composition under a new revision publishes what the revision the reader left had already
    /// published — otherwise a filter change would come back empty and look like it did nothing — and
    /// the edition it replaced stays in the log. Returning to the first revision composes under it again,
    /// from local supply, without any new admission (contract I-7, P0.4; gate G-4).
    func testASuccessorUnderANewRevisionPublishesTheOtherViewOfTheSameSupply() async throws {
        let source = try insertSource("catalog:views")
        let key = try sourceKey("catalog:views")
        try admitItems(20, prefix: fixtureObjectPrefix, source: source)

        let projections = projections(catalogKeys: [key])
        let resolvedA = try resolver.resolve(try plan(key), projections: projections)
        let resolvedB = try resolver.resolve(try plan(key, region: "br"), projections: projections)
        XCTAssertEqual(resolvedB.context, resolvedA.context, "a filter is an input of one context")
        XCTAssertNotEqual(
            resolvedB.editorialRevision,
            resolvedA.editorialRevision,
            "and it is an editorial input, so the revision moves"
        )

        let box = ComposerPlanBox(compositionPlan(resolvedA, projections: projections))
        let composer = makeComposer(
            context: resolvedA.context,
            box: box,
            projections: projections
        )

        let first = try await composer.compose(context: resolvedA.context, reason: .cold, at: clockDate)
        XCTAssertEqual(first.cards.count, 10, "the first view publishes its page")
        let firstKeys = try objectKeys(of: first.cards, admitted: 20)

        // The reader changes the region. The plan the session composes under is replaced, exactly as the
        // app's live session replaces it, and the composition is asked for the same way.
        box.store(compositionPlan(resolvedB, projections: projections))
        let second = try await composer.compose(context: resolvedB.context, reason: .refresh, at: clockDate)

        XCTAssertNotEqual(second.edition.editionID, first.edition.editionID, "a new revision is a new edition")
        XCTAssertEqual(second.edition.editorialRevision, resolvedB.editorialRevision)
        XCTAssertEqual(second.edition.successorOfEditionID, first.edition.editionID)
        XCTAssertEqual(
            try objectKeys(of: second.cards, admitted: 20),
            firstKeys,
            "the new view publishes the supply the old view showed, because the old view's page is not this view's repetition"
        )

        // Returning to the first view composes under its revision again, from the same local supply: the
        // cards it published are a repetition *there*, so the next page of that view is what it publishes.
        box.store(compositionPlan(resolvedA, projections: projections))
        let third = try await composer.compose(context: resolvedA.context, reason: .refresh, at: clockDate)

        XCTAssertEqual(third.edition.editorialRevision, resolvedA.editorialRevision)
        XCTAssertEqual(third.edition.successorOfEditionID, second.edition.editionID)
        XCTAssertEqual(third.cards.count, 10, "the return publishes the next page of the view it returned to")
        XCTAssertTrue(
            try objectKeys(of: third.cards, admitted: 20).isDisjoint(with: firstKeys),
            "and not the page that view had already shown"
        )
        XCTAssertEqual(
            try repository.edition(first.edition.editionID)?.state,
            .superseded,
            "the edition the reader left is retained, not erased"
        )
        XCTAssertEqual(try repository.activeEditions().count, 1, "one visible edition per context")
    }

    /// The owner's refill is the session's own composition path: it appends a segment to the edition the
    /// reader is on and reports the ordinals the edition gained, so the owner's checkpoint, attempts and
    /// exhaustion states come from what actually happened rather than from a promise (contract §6's "one
    /// owner per responsibility": the runway decides, the session composes).
    func testARefillAskedByTheSupplyOwnerComposesThroughTheSessionAndReportsProgress() async throws {
        let source = try insertSource("catalog:runway")
        let key = try sourceKey("catalog:runway")
        try admitItems(40, prefix: fixtureObjectPrefix, source: source)

        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let composer = makeComposer(
            context: resolved.context,
            plan: resolved,
            projections: projections
        )
        let pressure = SpySupplyPressure()
        let session = FeedSession(
            state: FeedSessionState(
                stamp: SessionStamp(1),
                context: resolved.context,
                historyScope: .main,
                historyPolicy: resolved.plan.historyPolicy,
                renderEnvironment: try SessionFixture.renderEnvironment()
            ),
            repository: repository,
            checkpoints: SessionCheckpointStore(database: database),
            facts: ExposureFactStore(database: database),
            composer: composer,
            userActions: SpyUserActions(),
            clock: TestMonotonicClock(),
            editorialClock: clock,
            supplyPressure: pressure.port
        )

        _ = await session.start()
        await session.drainPendingWork()
        let started = try XCTUnwrap(try repository.activeEdition(for: resolved.context))
        XCTAssertEqual(started.tail.absoluteOrdinal, 9, "the first page is ten cards")
        XCTAssertEqual(
            pressure.activations.last?.nextOrdinal,
            10,
            "the owner's checkpoint is the first ordinal the edition has not published"
        )

        let outcome = await session.refill(RunwayRefillRequest(
            editionID: started.editionID,
            context: resolved.context,
            fromOrdinal: 10,
            purpose: .readerDemand,
            itemLimit: 24,
            byteLimit: 2 * 1024 * 1024,
            deadline: clockDate.addingTimeInterval(10)
        ))

        XCTAssertEqual(outcome.stop, .delivered)
        XCTAssertEqual(outcome.producedItems, 10, "the ordinals the edition gained")
        XCTAssertEqual(outcome.consumedSequenceable, 10)
        XCTAssertEqual(outcome.nextOrdinal, 20, "where the next refill continues")
        XCTAssertGreaterThan(outcome.producedBytes, 0, "the window carries the estimate of what arrived")

        let refilled = try XCTUnwrap(try repository.activeEdition(for: resolved.context))
        XCTAssertEqual(refilled.editionID, started.editionID, "an append, not a new edition")
        XCTAssertEqual(refilled.tail.absoluteOrdinal, 19)
        XCTAssertEqual(try repository.segments(in: started.editionID).count, 2)
        await session.teardown()
    }

    /// The contract's own gate at the runtime boundary (G-1): a continuous scroll crosses more than one
    /// supply episode —
    ///
    /// ```text
    /// published tail exhausted → new supply episode → new publication → the reader continues
    /// ```
    ///
    /// — instead of reaching a false end while eligible supply remains. Everything below the screen is
    /// the production composition: the real session, the real composer, the real repository, real
    /// admitted supply.
    func testAContinuousScrollCrossesSupplyEpisodesWithoutAFalseEnd() async throws {
        let source = try insertSource("catalog:episodes")
        let key = try sourceKey("catalog:episodes")
        try admitItems(40, prefix: fixtureObjectPrefix, source: source)

        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let composer = makeComposer(
            context: resolved.context,
            plan: resolved,
            projections: projections
        )
        let session = FeedSession(
            state: FeedSessionState(
                stamp: SessionStamp(1),
                context: resolved.context,
                historyScope: .main,
                historyPolicy: resolved.plan.historyPolicy,
                renderEnvironment: try SessionFixture.renderEnvironment(),
                windowConfiguration: try FeedWindowConfiguration(
                    maximumReferences: 12,
                    decodedByteBudget: 1_000_000,
                    margin: 2
                )
            ),
            repository: repository,
            checkpoints: SessionCheckpointStore(database: database),
            facts: ExposureFactStore(database: database),
            composer: composer,
            userActions: SpyUserActions(),
            clock: TestMonotonicClock(),
            editorialClock: clock,
            pageSize: 4
        )

        _ = await session.start()
        let started = await session.currentState()
        let editionID = try XCTUnwrap(started.visibleEdition)
        XCTAssertGreaterThan(started.window.referenceCount, 0, "the first composition paints")

        // The reader keeps scrolling towards the tail. Each pass is one viewport observation, which is
        // all the screen ever sends.
        for _ in 0..<40 {
            let tail = await session.currentState().window.tailOrdinal ?? -1
            await session.send(.viewportChanged(
                firstVisibleOrdinal: tail - 1,
                lastVisibleOrdinal: tail,
                anchor: nil
            ))
            await session.drainPendingWork()
        }

        let statistics = await session.currentStatistics()
        let state = await session.currentState()
        XCTAssertGreaterThanOrEqual(
            statistics.supplyRefillsPublished,
            2,
            "the scroll crossed more than one supply episode"
        )
        XCTAssertGreaterThanOrEqual(
            try repository.segments(in: editionID).count,
            3,
            "each episode appended its own segment to the edition the reader is on"
        )
        XCTAssertGreaterThan(
            try repository.cards(in: editionID).count,
            20,
            "more than the first two pages are published"
        )
        XCTAssertEqual(state.visibleEdition, editionID, "the reader's edition was never swapped")
        XCTAssertGreaterThan(
            state.window.referenceCount,
            0,
            "the reader never reached a blank end while supply remained"
        )

        // The continuation is complete, not merely non-empty: every admitted item is reachable across
        // the episodes, in the editorial order, with none skipped by the pool's bound.
        let published = try repository.cards(in: editionID)
        XCTAssertEqual(
            try objectKeys(of: published, admitted: 40),
            Set((0..<40).map { "\(fixtureObjectPrefix)-\($0)" }),
            "the whole eligible supply is published across the episodes"
        )
        await session.teardown()
    }

    // MARK: - Variety: what was seen stays seen, and sources take turns

    /// The reader scrolled this far. Only the last card reports, as when a fast scroll outruns the rest.
    private func scroll(to card: PublishedCardRecord) throws {
        _ = try ExposureFactStore(database: database).append([
            ExposureFact(
                type: .viewportEntered,
                editionID: card.payload.editionID,
                cardID: card.payload.cardID,
                scope: .main,
                bootSessionID: "boot",
                observedAtMs: 1_000,
                policyVersion: ExposurePolicy.baseline.version
            ),
        ], policy: .baseline)
    }

    private func records(_ cards: [PublishedCardRecord]) -> [OriginRecordID] {
        cards.map(\.payload.origin.originRecordID)
    }

    func testWhatScrolledPastNeverReturnsUnderAnotherFilterOrLaunch() async throws {
        let source = try insertSource("catalog:seen")
        let key = try sourceKey("catalog:seen")
        try admitItems(30, prefix: fixtureObjectPrefix, source: source)
        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let first = try await makeComposer(context: resolved.context, plan: resolved, projections: projections)
            .compose(context: resolved.context, reason: .cold, at: clockDate)
        try scroll(to: first.cards[5])

        // A new composer is a new launch, and another region is another filter.
        let other = try resolver.resolve(try plan(key, region: "countries/brazil", applySeen: true), projections: projections)
        let second = try await makeComposer(context: other.context, plan: other, projections: projections)
            .compose(context: other.context, reason: .refresh, at: clockDate)

        XCTAssertFalse(second.cards.isEmpty)
        let published = Set(records(second.cards))
        XCTAssertTrue(published.isDisjoint(with: records(Array(first.cards[...5]))), "it scrolled past: it was seen")
        XCTAssertFalse(
            published.isDisjoint(with: records(Array(first.cards[6...]))),
            "a card that was only prepared was never seen"
        )
    }

    func testALongScrollNeverRepeatsACardAfterItLeavesTheRepetitionWindow() async throws {
        let source = try insertSource("catalog:long")
        let key = try sourceKey("catalog:long")
        try admitItems(90, prefix: fixtureObjectPrefix, source: source)
        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let composer = makeComposer(context: resolved.context, plan: resolved, projections: projections)
        var all = records(try await composer
            .compose(context: resolved.context, reason: .cold, at: clockDate).cards)
        for round in 0..<10 {
            // Every refill brings something, which is what sends the walk back over the whole supply.
            try admitItems(1, prefix: "new\(round)", source: source)
            all += records(try await composer
                .compose(context: resolved.context, reason: .replenishment, at: clockDate).cards)
        }
        XCTAssertEqual(all.count, Set(all).count)
        XCTAssertEqual(all.count, 100)
    }

    /// A catalogue with sources still to ask, as the shipping one has.
    private struct OpenCatalogue: FeedCompositionAcquiring {
        func acquire(
            for plan: ResolvedFeedPlan, reason: FeedSessionCompositionReason, at: Date
        ) async -> AcquisitionRunSummary? {
            var summary = AcquisitionRunSummary(purpose: .bootstrap, stop: .planCompleted)
            summary.catalogueRemains = true
            return summary
        }
    }

    func testSourcesAndKindsTakeTurnsAndAShownSourceGoesToTheEndOfTheQueue() async throws {
        var keys: [EditorialSourceKey] = []
        var sources: [SourceID] = []
        for index in 0..<8 {
            let name = "catalog:turn\(index)"
            sources.append(try insertSource(name))
            keys.append(try sourceKey(name))
        }
        func admit(_ range: Range<Int>) throws {
            for index in range {
                try admitItems(
                    6, prefix: "s\(index)", source: sources[index], mediaRoles: index < 2 ? [.audio] : []
                )
            }
        }
        try admit(0..<4)
        let projections = projections(catalogKeys: keys)
        let resolved = try resolver.resolve(try makePlan(
            sourceSelection: keys.map { SourceSelection(sourceKey: $0, enabled: true) },
            budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 8),
            applySeen: false
        ), projections: projections)
        let composition = compositionPlan(resolved, projections: projections)
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { _ in composition },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: OpenCatalogue()
        )

        let first = try await composer.compose(context: resolved.context, reason: .cold, at: clockDate).cards
        let turns = first.map(\.payload.origin.sourceID)
        XCTAssertEqual(Set(turns.prefix(4)).count, 4, "every source speaks before one speaks twice")
        XCTAssertEqual(first.count, 4, "one card each: the next ones come from the next sources")
        for (left, right) in zip(turns, turns.dropFirst()) { XCTAssertNotEqual(left, right) }
        let audio = Set(sources[..<2])
        XCTAssertEqual(
            turns.prefix(4).map { audio.contains($0!) }.reduce(into: [Bool]()) { if $0.last != $1 { $0.append($1) } }.count,
            4, "audio and text alternate"
        )

        try admit(4..<8)
        let second = try await composer
            .compose(context: resolved.context, reason: .replenishment, at: clockDate).cards
        XCTAssertEqual(
            Set(second.prefix(4).map(\.payload.origin.sourceID)), Set(sources[4...]),
            "the sources already shown wait behind the ones that were not"
        )
    }

    /// A shown source waits for the new ones, however much it still has to say. Only when nobody new came do
    /// the ones that waited longest return, and only a few of them.
    func testAShownSourceDoesNotReturnWhileNewOnesArrive() async throws {
        let names = (0..<11).map { "catalog:wait\($0)" }
        let sources = try names.map { try insertSource($0) }
        let keys = try names.map { try sourceKey($0) }
        for index in 0..<10 { try admitItems(6, prefix: "w\(index)", source: sources[index]) }
        let projections = projections(catalogKeys: keys)
        let resolved = try resolver.resolve(try makePlan(
            sourceSelection: keys.map { SourceSelection(sourceKey: $0, enabled: true) },
            budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 8),
            applySeen: false
        ), projections: projections)
        let composition = compositionPlan(resolved, projections: projections)
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { _ in composition },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: OpenCatalogue()
        )
        func compose(_ reason: FeedSessionCompositionReason) async throws -> [SourceID?] {
            try await composer.compose(context: resolved.context, reason: reason, at: clockDate)
                .cards.map(\.payload.origin.sourceID)
        }

        let first = try await compose(.cold)
        XCTAssertEqual(Set(first).count, 10)
        XCTAssertEqual(first.count, 10)
        try admitItems(6, prefix: "w10", source: sources[10])
        let second = try await compose(.replenishment)
        XCTAssertEqual(second, [sources[10]], "the ten already shown go on waiting")
        let third = try await compose(.replenishment)
        XCTAssertEqual(third, Array(first.prefix(4)), "the longest waiting, and not all of them")
    }

    /// Videos kept from when their site answered reach the page however much came in since: buried behind the
    /// newest posts, and from channels already shown, they still take the turn of their kind.
    func testAReserveTakesTheTurnOfItsKindWhenNothingNewOfItCame() async throws {
        let kinds = try await pageWithReserve(texts: 12, videos: 12)
        XCTAssertEqual(kinds.count, 12)
        XCTAssertEqual(kinds.filter { $0 }.count, 6, "one card in two is a video, as there are two kinds")
        for (left, right) in zip(kinds, kinds.dropFirst()) { XCTAssertNotEqual(left, right) }
    }

    /// It is spent a turn at a time. When the others have nothing more to say the page ends, and the next ones
    /// are asked: it is not a page of twenty videos in a row.
    func testAReserveDoesNotFillThePageTheOthersLeaveShort() async throws {
        let kinds = try await pageWithReserve(texts: 3, videos: 12)
        XCTAssertEqual(kinds.filter { !$0 }.count, 3)
        XCTAssertGreaterThanOrEqual(kinds.filter { $0 }.count, 3)
        for (left, right) in zip(kinds, kinds.dropFirst()) { XCTAssertNotEqual(left, right) }
    }

    /// Every kind has the same share: with texts and podcasts to show, one card in three is from the reserve,
    /// when all of them come from sources shown a while ago.
    func testAReserveTakesNoMoreThanTheTurnOfItsKind() async throws {
        let kinds = try await pageWithReserve(texts: 12, videos: 12, oddTextsArePodcasts: true, allWereShown: true)
        XCTAssertEqual(kinds.count, 12)
        XCTAssertEqual(kinds.filter { $0 }.count, 4)
    }

    /// A reader who asks for videos alone gets a page of them.
    func testAReserveFillsAPageThatHasNoOtherKind() async throws {
        let stored = try await pageWithReserve(texts: 0, videos: 12)
        XCTAssertEqual(stored.count, 12)
    }

    /// And so it does when a few of them have just come.
    func testAReserveCompletesAPageOfItsOwnKind() async throws {
        let page = try await pageWithReserve(texts: 3, videos: 12, allAreVideos: true)
        XCTAssertEqual(page.count, 12)
    }

    /// One page of as many texts, just admitted, over videos admitted before them. True where a card is a video.
    private func pageWithReserve(
        texts: Int, videos: Int, allAreVideos: Bool = false, oddTextsArePodcasts: Bool = false, allWereShown: Bool = false
    ) async throws -> [Bool] {
        let names = (0..<12).map { "catalog:text\($0)" } + (0..<12).map { "https://www.youtube.com/feeds/\($0)" }
        let sources = try names.map { try insertSource($0) }
        let keys = try names.map { try sourceKey($0) }
        let projections = projections(catalogKeys: keys)
        let resolved = try resolver.resolve(try makePlan(
            sourceSelection: keys.map { SourceSelection(sourceKey: $0, enabled: true) },
            // A page reads the 36 rows admitted last: the videos, admitted before them, are out of sight.
            budget: try SelectionBudget(
                cardLimit: 12, oversampleFactor: 1, poolLimit: 12, scanRowsPerStep: 36, maxScanSteps: 1,
                providerQuota: 8, diversityTarget: 2
            ),
            applySeen: false
        ), projections: projections)
        let composition = compositionPlan(resolved, projections: projections)
        let isVideo: @Sendable (EditorialSourceKey) -> Bool = { $0.catalogIdentity.contains("youtube.com/feeds/") }
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { _ in composition },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: OpenCatalogue(),
            kind: { candidate in
                if allAreVideos || isVideo(candidate.sourceKey) { return "video" }
                let isOdd = candidate.sourceKey.catalogIdentity.last?.wholeNumberValue.map { $0 % 2 == 1 } ?? false
                return oddTextsArePodcasts && isOdd ? "audio" : "text"
            },
            reserve: FeedReserve(kind: "video", sourceKeyContains: "youtube.com/feeds/")
        )
        if allWereShown {
            // Every source speaks once, and then another for a hundred cards.
            let filler = try insertSource("catalog:filler")
            for (index, source) in sources.enumerated() { try admitItems(1, prefix: "old\(index)", source: source) }
            try admitItems(100, prefix: "filler", source: filler)
            for shown in [keys, [try sourceKey("catalog:filler")]] {
                let past = self.projections(catalogKeys: shown)
                let page = compositionPlan(try resolver.resolve(try makePlan(
                    sourceSelection: shown.map { SourceSelection(sourceKey: $0, enabled: true) },
                    budget: try makeBudget(cardLimit: 100, poolLimit: 100, providerQuota: 100),
                    applySeen: false
                ), projections: past), projections: past)
                let cards = try await RuntimeFeedSessionComposer(
                    database: database, repository: repository, plans: FeedPlanSource { _ in page },
                    coordinator: PublicationCoordinator(repository: repository, clock: clock)
                ).compose(context: page.plan.context, reason: .refresh, at: clockDate).cards
                XCTAssertEqual(cards.count, shown.count == 1 ? 100 : shown.count)
            }
        }
        for index in 12..<(12 + videos) { try admitItems(3, prefix: "v\(index)", source: sources[index]) }
        for index in 0..<texts { try admitItems(36 / texts, prefix: "t\(index)", source: sources[index]) }
        let page = try await composer.compose(
            context: resolved.context, reason: allWereShown ? .refresh : .cold, at: clockDate
        ).cards
        return try page.map { try XCTUnwrap(sources.firstIndex { [id = $0.payload.origin.sourceID] in $0 == id }) >= 12 }
    }

    /// Counts what the network was asked, over a catalogue with sources still to ask.
    private actor CountingCatalogue: FeedCompositionAcquiring {
        private(set) var asked: [FeedSessionCompositionReason] = []
        func acquire(
            for plan: ResolvedFeedPlan, reason: FeedSessionCompositionReason, at: Date
        ) async -> AcquisitionRunSummary? {
            asked.append(reason)
            return await OpenCatalogue().acquire(for: plan, reason: reason, at: at)
        }
    }

    /// Other filters are answered from what is already here when that fills a screen (contract I-4), and only
    /// with sources the reader is not coming from: with too few of those, the network is asked first.
    func testAnotherFilterIsAnsweredFromLocalSupplyWhenItsSourcesHaveRested() async throws {
        let names = (0..<12).map { "catalog:local\($0)" }
        let sources = try names.map { try insertSource($0) }
        let keys = try names.map { try sourceKey($0) }
        for index in 0..<4 { try admitItems(3, prefix: "l\(index)", source: sources[index]) }
        let projections = projections(catalogKeys: keys)
        func view(_ region: String) throws -> FeedCompositionPlan {
            compositionPlan(try resolver.resolve(try makePlan(
                sourceSelection: keys.map { SourceSelection(sourceKey: $0, enabled: true) },
                budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 8),
                applySeen: false,
                region: region
            ), projections: projections), projections: projections)
        }
        let box = ComposerPlanBox(try view(""))
        let catalogue = CountingCatalogue()
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { _ in box.current() },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: catalogue
        )
        let context = try view("").plan.context
        _ = try await composer.compose(context: context, reason: .cold, at: clockDate)

        box.store(try view("br"))
        _ = try await composer.compose(context: context, reason: .refresh, at: clockDate)
        var asked = await catalogue.asked
        XCTAssertEqual(asked, [.cold, .refresh], "only the sources just shown are here: new ones are worth the wait")

        for index in 4..<12 { try admitItems(3, prefix: "l\(index)", source: sources[index]) }
        box.store(try view("fr"))
        let page = try await composer.compose(context: context, reason: .refresh, at: clockDate)
        asked = await catalogue.asked
        XCTAssertEqual(asked, [.cold, .refresh], "a screenful is here: nobody waits for the network")
        XCTAssertEqual(Set(page.cards.map(\.payload.origin.sourceID)), Set(sources[4...]))
        XCTAssertTrue(page.supplyRemains, "the next page asks the sources this one did not")

        _ = try await composer.compose(context: context, reason: .refresh, at: clockDate)
        asked = await catalogue.asked
        XCTAssertEqual(asked, [.cold, .refresh, .refresh], "the reader's own refresh still goes for news")
    }

    /// A network that answers when it is told to.
    private actor SlowCatalogue: FeedCompositionAcquiring {
        private(set) var asked = 0
        private var isSlow = false
        func slowDown() { isSlow = true }
        func acquire(
            for plan: ResolvedFeedPlan, reason: FeedSessionCompositionReason, at: Date
        ) async -> AcquisitionRunSummary? {
            asked += 1
            if isSlow { try? await Task.sleep(for: .seconds(20)) }
            return await OpenCatalogue().acquire(for: plan, reason: reason, at: at)
        }
    }

    private actor MediaCalls: FeedCompositionMediaPreparing {
        private(set) var sizes: [Int] = []
        private(set) var ahead: [[OriginRevisionID]] = []
        private(set) var asked: [[OriginRevisionID]] = []
        func prepareAhead(for sequence: EditorialSequence) {
            ahead.append(sequence.cards.map(\.choice.originRevisionID))
        }
        func prepareMedia(for sequence: EditorialSequence, at: Date) async -> [PublishedCardMediaPlan] {
            sizes.append(sequence.cards.count)
            asked.append(sequence.cards.map(\.choice.originRevisionID))
            return []
        }
    }

    /// Knows some pictures, and may take its time to say so.
    private actor PictureDouble: FeedCompositionMediaPreparing {
        private let facts: PictureFacts?
        private let delay: Duration
        private(set) var reads: [[OriginRevisionID]] = []
        private(set) var prepared: [EditorialSequence] = []

        init(_ facts: PictureFacts? = nil, delay: Duration = .zero) {
            self.facts = facts
            self.delay = delay
        }

        func prepareMedia(for sequence: EditorialSequence, at: Date) async -> [PublishedCardMediaPlan] {
            prepared.append(sequence)
            return []
        }

        /// Deaf to its deadline.
        func readPictures(
            for ids: [OriginRevisionID], until deadline: ContinuousClock.Instant
        ) async -> [OriginRevisionID: PictureFacts] {
            reads.append(ids)
            if delay > .zero { try? await Task.sleep(for: delay) }
            return facts.map { facts in Dictionary(uniqueKeysWithValues: ids.map { ($0, facts) }) } ?? [:]
        }
    }

    /// Pictures as they come in the app: each site takes its time, a few at once, and they are measured one by one.
    private final class PicturesOnTheWay: FeedCompositionMediaPreparing, @unchecked Sendable {
        private let store: PictureFactsStore
        private let site: Duration, reading: TimeInterval, isDead: Bool, allowsAhead: Bool
        private let queue = DispatchQueue(label: "pictures")
        private let errands = PictureErrands(together: 4)
        private let lock = NSLock()
        private var got: [OriginRevisionID] = []
        private var laid: [EditorialSequence] = []
        private var isOpeningOver = false

        init(
            _ store: PictureFactsStore, site: Duration = .milliseconds(100), reading: TimeInterval = 0.055,
            isDead: Bool = false, allowsAhead: Bool = true
        ) {
            (self.store, self.site, self.reading) = (store, site, reading)
            (self.isDead, self.allowsAhead) = (isDead, allowsAhead)
        }

        /// Whose pictures were asked of their sites, in order.
        var asked: [OriginRevisionID] { lock.withLock { got } }
        var prepared: [EditorialSequence] { lock.withLock { laid } }

        private func get(_ id: OriginRevisionID) async {
            lock.withLock { got.append(id) }
            try? await Task.sleep(for: site)
        }

        /// A good photo of its own for every story.
        private func measure(_ id: OriginRevisionID) -> PictureFacts {
            Thread.sleep(forTimeInterval: reading)
            let facts = PictureFacts(width: 1600, height: 900), digest = "d\(id.rawValue)"
            try? store.save(facts, digest: digest)
            try? store.link(id, to: digest)
            return facts
        }

        func prepareMedia(for sequence: EditorialSequence, at: Date) async -> [PublishedCardMediaPlan] {
            lock.withLock {
                laid.append(sequence)
                isOpeningOver = false
            }
            await errands.leave(sequence.cards.map(\.choice.originRevisionID))
            let ids = sequence.cards.map(\.choice.originRevisionID).filter { !asked.contains($0) }
            await withTaskGroup(of: Void.self) { group in
                for id in ids {
                    group.addTask { [self] in
                        await get(id)
                        guard !isDead else { return }
                        queue.async {
                            if sequence.isOpening, self.lock.withLock({ self.isOpeningOver }) { return }
                            _ = self.measure(id)
                        }
                    }
                }
            }
            return []
        }

        func finishReading(until deadline: ContinuousClock.Instant) async {
            // Whoever measures may be stuck, too.
            if isDead { try? await Task.sleep(for: .seconds(5)) }
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                lock.withLock { isOpeningOver = true }
            }
            await withCheckedContinuation { done in queue.async { done.resume() } }
        }

        private func read(_ id: OriginRevisionID) async -> PictureFacts? {
            await get(id)
            guard !isDead else { return nil }
            return await withCheckedContinuation { done in queue.async { done.resume(returning: self.measure(id)) } }
        }

        func startReading(_ ids: [OriginRevisionID]) async { await errands.start(ids) { await self.read($0) } }

        func readPictures(
            for ids: [OriginRevisionID], until deadline: ContinuousClock.Instant
        ) async -> [OriginRevisionID: PictureFacts] {
            await errands.read(ids, until: deadline - .milliseconds(20)) { await self.read($0) }
        }

        func getsPicturesAhead() async -> Bool { allowsAhead }
    }

    /// The same pictures by a clock that moves only when somebody waits for them: each arrives 100 ms after it is asked
    /// for, four at once, and takes 55 ms to be measured, one at a time.
    private actor PicturesByTheClock: FeedCompositionMediaPreparing {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var instant = ContinuousClock.now
            var now: ContinuousClock.Instant { lock.withLock { instant } }
            func move(to later: ContinuousClock.Instant) { lock.withLock { instant = max(instant, later) } }
            /// Whoever sleeps by it only wakes up when it is cancelled: the pictures always answer in time.
            var time: PageTime { PageTime(now: { self.now }, sleep: { _ in try? await Task.sleep(for: .seconds(60)) }) }
        }

        private static let site: Duration = .milliseconds(100), reading: Duration = .milliseconds(55)
        nonisolated let clock = Clock()
        private let store: PictureFactsStore
        private let cardsOut: @Sendable () -> Int
        private var queue: [OriginRevisionID] = []
        private var coming: [(id: OriginRevisionID, at: ContinuousClock.Instant)] = []
        private var readerIsFree: ContinuousClock.Instant
        /// With how many cards were out by then.
        private(set) var asked: [(id: OriginRevisionID, cardsOut: Int)] = []

        init(_ store: PictureFactsStore, cardsOut: @escaping @Sendable () -> Int) {
            (self.store, self.cardsOut) = (store, cardsOut)
            readerIsFree = clock.now
        }

        private func ask(_ id: OriginRevisionID, at instant: ContinuousClock.Instant) {
            asked.append((id, cardsOut()))
            coming.append((id, instant + Self.site))
        }

        private func askNext(at instant: ContinuousClock.Instant) {
            while coming.count < 4, !queue.isEmpty { ask(queue.removeFirst(), at: instant) }
        }

        /// Lets the time pass until all is measured, or until `deadline`.
        private func measure(until deadline: ContinuousClock.Instant) -> [OriginRevisionID: PictureFacts] {
            var measured: [OriginRevisionID: PictureFacts] = [:]
            while let next = coming.first {
                let end = max(readerIsFree, next.at) + Self.reading
                guard end <= deadline else {
                    clock.move(to: deadline)
                    break
                }
                coming.removeFirst()
                (readerIsFree, measured[next.id]) = (end, PictureFacts(width: 1600, height: 900))
                clock.move(to: end)
                try? store.save(PictureFacts(width: 1600, height: 900), digest: "d\(next.id.rawValue)")
                try? store.link(next.id, to: "d\(next.id.rawValue)")
                askNext(at: end)
            }
            return measured
        }

        func prepareMedia(for sequence: EditorialSequence, at: Date) async -> [PublishedCardMediaPlan] {
            let ids = sequence.cards.map(\.choice.originRevisionID)
            queue.removeAll { sequence.isOpening || ids.contains($0) }
            let begun = Set(asked.map(\.id)), start = clock.now
            for id in ids where !begun.contains(id) { ask(id, at: start) }
            clock.move(to: start + Self.site)
            return []
        }

        func finishReading(until deadline: ContinuousClock.Instant) async {
            _ = measure(until: deadline)
            // The one being measured ends, and the others are left.
            if let next = coming.first, next.at <= deadline { readerIsFree = max(readerIsFree, next.at) + Self.reading }
            coming = []
        }

        func startReading(_ ids: [OriginRevisionID]) async {
            queue = ids
            askNext(at: clock.now)
        }

        func readPictures(
            for ids: [OriginRevisionID], until deadline: ContinuousClock.Instant
        ) async -> [OriginRevisionID: PictureFacts] {
            let onTheWay = Set(coming.map(\.id))
            queue = ids.filter { !onTheWay.contains($0) }
            askNext(at: clock.now)
            return measure(until: deadline - .milliseconds(20))
        }
    }

    /// The reader opens the app for the first time, and what they see is already a magazine.
    func testTheFirstScreensAreAMagazine() async throws {
        let media = PicturesByTheClock(PictureFactsStore(database: database)) { [database] in
            (try? database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM published_card") }) ?? 0
        }
        var (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine
        )
        composer.time = media.clock.time
        let started = media.clock.now
        let opening = try await composer.compose(context: plan.context, reason: .cold, at: clockDate).cards
        let opened = media.clock.now
        XCTAssertEqual(opening.count, 5)
        XCTAssertTrue(opening.contains { $0.layout?.form.key != "card" && $0.layout?.form.isPictureLed == true })
        XCTAssertEqual(opened - started, .milliseconds(100 + 150), "its pictures, and a moment")
        let refill = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate).cards
        let forms = (opening + refill).compactMap { $0.layout?.form.key }
        XCTAssertEqual(forms.count, 29)
        XCTAssertGreaterThanOrEqual(forms.count { $0 != "card" }, 15, "\(forms)")
        let asked = await media.asked
        XCTAssertEqual(Set(asked.map(\.id)).count, asked.count, "no picture twice")
        XCTAssertEqual(asked.count { $0.cardsOut == 0 }, 5, "never a sixth picture before the opening is out")
    }

    /// Those that follow are on their way while the reader looks at the first ones, before anybody asks for them.
    func testTheNextPicturesStartWhenTheOpeningIsOut() async throws {
        let media = PicturesOnTheWay(PictureFactsStore(database: database))
        let (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine
        )
        let shown = try await composer.compose(context: plan.context, reason: .cold, at: clockDate).cards
        try await Task.sleep(for: .milliseconds(300))
        let next = media.asked.dropFirst(5)
        XCTAssertGreaterThanOrEqual(next.count, 4)
        XCTAssertTrue(Set(next).isDisjoint(with: shown.map(\.payload.origin.originRevisionID)))
        let refill = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate).cards
        XCTAssertFalse(Set(next.prefix(4)).isDisjoint(with: refill.map(\.payload.origin.originRevisionID)))
    }

    /// Nothing arrives and nobody says so: the opening takes what its cards took, and a moment.
    func testADeadNetworkHoldsTheOpeningOnlyAMomentMore() async throws {
        let media = PicturesOnTheWay(PictureFactsStore(database: database), site: .milliseconds(400), isDead: true)
        let (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine
        )
        let started = ContinuousClock.now
        let opening = try await composer.compose(context: plan.context, reason: .cold, at: clockDate).cards
        let took = ContinuousClock.now - started
        XCTAssertEqual(opening.count, 5)
        XCTAssertGreaterThan(took, .milliseconds(400))
        XCTAssertLessThan(took, .milliseconds(400 + 150 + 250), "with what the composition itself takes")
    }

    /// On a line the reader pays for, the pages are made of the pictures of the batch and no other is got.
    func testPicturesFarAheadAreLeftWhereTheReaderPays() async throws {
        for allows in [true, false] {
            let media = PicturesOnTheWay(
                PictureFactsStore(database: database), site: .zero, reading: 0, allowsAhead: allows
            )
            let (composer, plan, _, _) = try manySources(
                40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine,
                named: allows ? "free" : "paid"
            )
            let reason: FeedSessionCompositionReason = allows ? .cold : .refresh
            _ = try await composer.compose(context: plan.context, reason: reason, at: clockDate)
            try await Task.sleep(for: .milliseconds(300))
            let ahead = media.asked.count - 5
            if allows { XCTAssertGreaterThan(ahead, 24) } else { XCTAssertEqual(ahead, 24) }
            let before = Set(media.asked)
            let cards = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate).cards
            XCTAssertEqual(cards.count, 24)
            if !allows {
                let own = Set(media.prepared.last?.cards.map(\.choice.originRevisionID) ?? [])
                let others = Set(media.asked).subtracting(before).subtracting(own)
                XCTAssertTrue(others.isEmpty, "\(others.count)")
            }
        }
    }

    private func manySources(
        _ count: Int, acquisition: any FeedCompositionAcquiring, media: (any FeedCompositionMediaPreparing)? = nil,
        openingCards: Int?, eligibility: FeedEligibilitySource? = nil, roles: [MediaRole] = [],
        look: FeedLook? = nil, named prefix: String = "many"
    ) throws -> (composer: RuntimeFeedSessionComposer, plan: ResolvedFeedPlan, box: ComposerPlanBox, other: FeedCompositionPlan) {
        let names = (0..<count).map { "catalog:\(prefix)\($0)" }
        let sources = try names.map { try insertSource($0) }
        let keys = try names.map { try sourceKey($0) }
        for index in 0..<count { try admitItems(2, prefix: "\(prefix.prefix(1))\(index)", source: sources[index], mediaRoles: roles) }
        let projections = projections(catalogKeys: keys)
        func view(_ region: String) throws -> FeedCompositionPlan {
            let plain = compositionPlan(try resolver.resolve(try makePlan(
                sourceSelection: keys.map { SourceSelection(sourceKey: $0, enabled: true) },
                budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 8),
                applySeen: false,
                region: region
            ), projections: projections), projections: projections)
            return FeedCompositionPlan(
                plan: plain.plan, projections: projections, seed: plain.seed, look: look ?? plain.look
            )
        }
        let box = ComposerPlanBox(try view(""))
        let composer = RuntimeFeedSessionComposer(
            database: database, repository: repository, plans: FeedPlanSource { _ in box.current() },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: acquisition, media: media, eligibility: eligibility, openingCards: openingCards
        )
        return (composer, try view("").plan, box, try view("br"))
    }

    private func pages(_ look: FeedLook, media: MediaCalls? = nil) throws -> (RuntimeFeedSessionComposer, ContextKey) {
        let (composer, plan, box, _) = try manySources(40, acquisition: OpenCatalogue(), media: media, openingCards: 5)
        let original = try XCTUnwrap(box.current())
        box.store(FeedCompositionPlan(plan: plan, projections: original.projections, seed: original.seed, look: look))
        return (composer, plan.context)
    }

    /// The very stories, in the very order, and nothing asked of their pictures.
    func testCardsPublishExactlyWhatTheyDidBefore() async throws {
        let media = PictureDouble(PictureFacts(width: 1600, height: 900))
        let (composer, plan, _, _) = try manySources(
            24, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .cards
        )
        var keys: [OriginRecordID: String] = [:]
        for source in 0..<24 {
            for story in 0..<2 { keys[try OriginRecordID(recordID("m\(source)-\(story)"))] = "\(source)-\(story)" }
        }
        var batches: [[String]] = []
        for reason in [FeedSessionCompositionReason.cold, .replenishment, .replenishment, .replenishment] {
            let batch = try await composer.compose(context: plan.context, reason: reason, at: clockDate).cards
            XCTAssertTrue(batch.allSatisfy { $0.layout == nil })
            let first = try XCTUnwrap(batch.first?.payload)
            let stored = try repository.cards(in: first.editionID, fromOrdinal: first.absoluteOrdinal, limit: .max)
            XCTAssertEqual(stored, batch)
            batches.append(records(batch).compactMap { keys[$0] })
        }
        XCTAssertEqual(batches, Self.cardsOfBefore)
        let (reads, prepared) = await (media.reads, media.prepared)
        XCTAssertTrue(reads.isEmpty)
        XCTAssertEqual(prepared.map(\.cards.count), batches.map(\.count))
    }

    /// Under cards a rule changes the stories it names. The others are published as they always were, in the same order.
    func testARuleUnderCardsLeavesTheOtherCardsAsTheyWere() async throws {
        let named = ["catalog:many14", "catalog:many16"]
        var look = FeedLook(base: .cards)
        look.custom = ["pair": CustomForm(count: 2, picture: .noPicture)]
        look.rules = [.init(when: .init(names: named), use: ["pair"])]
        let (composer, plan, _, _) = try manySources(24, acquisition: OpenCatalogue(), openingCards: 5, look: look)
        var keys: [OriginRecordID: String] = [:]
        for source in 0..<24 {
            for story in 0..<2 { keys[try OriginRecordID(recordID("m\(source)-\(story)"))] = "\(source)-\(story)" }
        }
        var cards: [PublishedCardRecord] = []
        for reason in [FeedSessionCompositionReason.cold, .replenishment, .replenishment] {
            cards += try await composer.compose(context: plan.context, reason: reason, at: clockDate).cards
        }
        XCTAssertEqual(cards.map { $0.layout != nil }, cards.map { ["14-1", "16-1"].contains(keys[$0.payload.origin.originRecordID]) })
        XCTAssertEqual(cards.compactMap(\.layout?.slot), [0, 1])
        XCTAssertEqual(Set(cards.compactMap(\.layout?.form.key)), ["pair"])
        XCTAssertEqual(
            records(cards.filter { $0.layout == nil }).compactMap { keys[$0] },
            Self.cardsOfBefore.flatMap { $0 }.filter { !["14-1", "16-1"].contains($0) }
        )
    }

    /// The cards of always are part of what was read too: the next batch goes on as if there had been no end to the last.
    func testShortBatchesUnderCardsGiveThePagesOfALongOne() async throws {
        let named = [1, 10, 13, 14].map { "catalog:many\($0)" }
        var look = FeedLook(base: .cards)
        // The second only when the first was seen in the last three pages.
        look.custom = [
            "first": CustomForm(count: 2, picture: .noPicture, weight: 50),
            "second": CustomForm(count: 2, picture: .noPicture, weight: 30),
        ]
        look.rules = [.init(when: .init(names: named), use: ["first", "second"])]
        let (composer, plan, _, _) = try manySources(24, acquisition: OpenCatalogue(), openingCards: 5, look: look)
        var cards: [PublishedCardRecord] = []
        // The first batch ends between the two pages, after two cards.
        for reason in [FeedSessionCompositionReason.cold, .replenishment, .replenishment] {
            cards += try await composer.compose(context: plan.context, reason: reason, at: clockDate).cards
        }
        let stories = Self.cardsOfBefore.flatMap { $0 }.prefix(24).enumerated().map { index, name in
            StoryFacts(
                id: Int64(index), source: "catalog:many" + name.prefix { $0 != "-" }, media: "text", title: name, look: look
            )
        }
        let long = PageLayoutStep.compose(stories, lanes: [:], after: [], screensRead: 0, limit: 24, seed: 1).pages
        XCTAssertEqual(long.prefix(6).map(\.form.key), ["card", "first", "card", "card", "first", "card"])
        let pages = cards.filter { $0.layout?.slot ?? 0 == 0 }.map { $0.layout?.form.key ?? "card" }
        XCTAssertEqual(Array(pages.prefix(long.count)), long.map(\.form.key))

        let history = try repository.pageHistory(in: XCTUnwrap(cards.first).payload.editionID)
        XCTAssertEqual(history.pages.map(\.form.key), pages.suffix(20))
        XCTAssertTrue(history.pages.allSatisfy { $0.sources.count == $0.form.count })
        XCTAssertEqual(history.screensRead, 0.45 * Double(pages.count), accuracy: 0.001)
    }

    private static let cardsOfBefore = [
        ["0-1", "1-1", "10-1", "11-1", "12-1"],
        ["13-1", "14-1", "15-1", "16-1", "17-1", "18-1", "19-1", "2-1", "20-1", "21-1"],
        ["22-1", "23-1", "3-1", "4-1", "5-1", "6-1", "7-1", "8-1", "9-1"],
        ["0-0", "1-0", "10-0", "11-0"],
    ]

    /// From the text of the feeds: only the episodes say how long they are, some in one way and some in another.
    func testDurationsReachThePages() async throws {
        func item(_ name: String, _ media: String) -> String {
            """
            <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" \
            xmlns:media="http://search.yahoo.com/mrss/"><channel><title>\(name)</title><item><title>About \(name)</title>\
            <guid>\(name)</guid><link>https://example.test/\(name)</link>\(media)</item></channel></rss>
            """
        }
        func enclosure(_ name: String) -> String {
            #"<enclosure url="https://example.test/\#(name).mp3" type="audio/mpeg" length="1"/>"#
        }
        var feeds: [String] = []
        for index in 0..<9 {
            feeds.append(item("long\(index)", enclosure("long\(index)") + "<itunes:duration>1:02:0\(index)</itunes:duration>"))
            feeds.append(item(
                "short\(index)",
                #"<media:content url="https://example.test/short\#(index).mp3" type="audio/mpeg" duration="1200"/>"#
            ))
            feeds.append(item("silent\(index)", enclosure("silent\(index)") + "<itunes:duration>0</itunes:duration>"))
        }
        var names: [EditorialSourceKey] = []
        for (index, feed) in feeds.enumerated() {
            let name = "catalog:episodes\(index)", source = try insertSource(name)
            names.append(try sourceKey(name))
            let translation = try SyndicationTranslator().translate(
                data: Data(feed.utf8),
                scope: ExternalScopeKey(namespace: SyndicationNamespace.connector, scopeKey: "feed\(index)"),
                observedAt: clockDate, maxItems: 10,
                enrollment: SyndicationSourceEnrollment(sourceID: source)
            ).get()
            try admit(translation.observations, batchID: "episodes\(index)")
        }
        var look = FeedLook(base: .cards)
        look.rules = [.init(when: .init(longerThan: 20), use: ["duration-bars"])]
        var magazine = FeedLook.magazine
        magazine.forms = ["duration-bars": 2]
        for (look, wanted) in [(look, "long"), (magazine, "")] {
            let projections = projections(catalogKeys: names)
            let plain = compositionPlan(try resolver.resolve(try makePlan(
                sourceSelection: names.map { SourceSelection(sourceKey: $0, enabled: true) },
                budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 8),
                applySeen: false, region: wanted
            ), projections: projections), projections: projections)
            let box = ComposerPlanBox(FeedCompositionPlan(
                plan: plain.plan, projections: projections, seed: plain.seed, look: look
            ))
            let composer = RuntimeFeedSessionComposer(
                database: database, repository: repository, plans: FeedPlanSource { _ in box.current() },
                coordinator: PublicationCoordinator(repository: repository, clock: clock),
                acquisition: ReadCatalogue(), kind: { $0.mediaRoles.contains(.audio) ? "audio" : "text" }
            )
            var bars: [String] = []
            for reason in [wanted.isEmpty ? .refresh : FeedSessionCompositionReason.cold, .replenishment] {
                bars += try await composer.compose(context: plain.plan.context, reason: reason, at: clockDate).cards
                    .filter { $0.layout?.form.key == "duration-bars" }.compactMap(\.payload.title)
            }
            XCTAssertGreaterThanOrEqual(bars.count, 4)
            XCTAssertTrue(bars.allSatisfy { !$0.contains("silent") && (wanted.isEmpty || $0.contains(wanted)) }, "\(bars)")
        }
    }

    /// The first pages are made of what is known. What is not costs the reader a wait.
    func testTheOpeningNeverReadsPictures() async throws {
        let media = PictureDouble()
        let (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine
        )
        for reason in [FeedSessionCompositionReason.cold, .refresh] {
            _ = try await composer.compose(context: plan.context, reason: reason, at: clockDate)
        }
        var reads = await media.reads
        XCTAssertTrue(reads.isEmpty)
        _ = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
        reads = await media.reads
        XCTAssertEqual(reads.count, 1)
        XCTAssertGreaterThan(reads.first?.count ?? 0, 24, "the pages may use stories from far ahead")
    }

    /// No picture arrived in time: the pages are those of stories that may have one.
    func testAPictureNotMeasuredIsNotAStoryWithoutOne() async throws {
        var look = FeedLook.magazine
        look.rules = [.init(when: .init(not: .init(shows: ["food"])), use: ["title-columns"])]
        let (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: PictureDouble(), openingCards: 5, roles: [.image], look: look
        )
        for reason in [FeedSessionCompositionReason.cold, .replenishment, .replenishment] {
            let cards = try await composer.compose(context: plan.context, reason: reason, at: clockDate).cards
            XCTAssertFalse(cards.isEmpty)
            XCTAssertEqual(Set(cards.map { $0.layout?.form.key }), ["card"])
        }
    }

    /// Whoever reads the pictures may be stuck behind anything. The page is not.
    func testAPageWaitsForPicturesOnlySoLong() async throws {
        let media = PictureDouble(PictureFacts(width: 1600, height: 900), delay: .seconds(3))
        let (composer, plan, _, _) = try manySources(
            60, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine
        )
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        // The first cards after the opening are worth a longer wait: there are five to look at.
        for (least, most) in [(990, 1_600), (290, 900)] {
            let started = ContinuousClock.now
            let page = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
            let waited = ContinuousClock.now - started
            XCTAssertEqual(page.cards.count, 24)
            XCTAssertGreaterThan(waited, .milliseconds(least))
            XCTAssertLessThan(waited, .milliseconds(most))
        }
    }

    func testPicturesReadInTimeReachThePage() async throws {
        let media = PictureDouble(PictureFacts(width: 1600, height: 900))
        let (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: .magazine
        )
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        let page = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
        XCTAssertTrue(page.cards.contains { ["mural", "quiet-photo"].contains($0.layout?.form.key) })
    }

    /// Measured for a page before, by whatever feed, and asked of nobody again.
    func testPicturesAlreadyMeasuredReachEvenTheOpening() async throws {
        let media = PictureDouble()
        var look = FeedLook.magazine
        look.rules = [.init(when: .init(picture: ["own"]), use: ["quiet-photo"])]
        let (composer, plan, _, _) = try manySources(
            40, acquisition: OpenCatalogue(), media: media, openingCards: 5, roles: [.image], look: look
        )
        let store = PictureFactsStore(database: database)
        let revisions = try await database.read { try Int64.fetchAll($0, sql: "SELECT id FROM origin_revision") }
        for id in revisions {
            try store.save(PictureFacts(width: 1600, height: 900), digest: "d\(id)")
            try store.link(try OriginRevisionID(id), to: "d\(id)")
        }
        for reason in [FeedSessionCompositionReason.cold, .replenishment] {
            let cards = try await composer.compose(context: plan.context, reason: reason, at: clockDate).cards
            XCTAssertEqual(Set(cards.map { $0.layout?.form.key }), ["quiet-photo"])
        }
        let reads = await media.reads
        XCTAssertTrue(reads.isEmpty)
    }

    /// What the segment says of itself is about its own size, not about how far ahead its pages looked.
    func testAShortBatchSaysHowMuchItWanted() async throws {
        let media = PictureDouble()
        let (composer, plan, _, _) = try manySources(
            8, acquisition: OpenCatalogue(), media: media, openingCards: 5, look: .magazine
        )
        for reason in [FeedSessionCompositionReason.cold, .replenishment] {
            _ = try await composer.compose(context: plan.context, reason: reason, at: clockDate)
        }
        let prepared = await media.prepared
        XCTAssertEqual(prepared.count, 2)
        for sequence in prepared {
            guard case .partial(let shortfall) = sequence.status else { return XCTFail("\(sequence.status)") }
            XCTAssertEqual(shortfall.requested, 24)
        }
    }

    /// The page has more to give, and the network may never answer.
    func testTheFirstCardsAfterAMadeOpeningDoNotWaitForTheNetwork() async throws {
        let network = SlowCatalogue()
        let (composer, plan, _, _) = try manySources(40, acquisition: network, openingCards: 5, look: .magazine)
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        await network.slowDown()
        let started = ContinuousClock.now
        let page = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(page.cards.count, 24)
        XCTAssertTrue(page.supplyRemains)
        try await Task.sleep(for: .milliseconds(50))
        let asked = await network.asked
        XCTAssertEqual(asked, 2, "it was asked beside the page")
    }

    /// Nothing else to bring.
    private struct ReadCatalogue: FeedCompositionAcquiring {
        func acquire(
            for plan: ResolvedFeedPlan, reason: FeedSessionCompositionReason, at: Date
        ) async -> AcquisitionRunSummary? { AcquisitionRunSummary(purpose: .bootstrap, stop: .planCompleted) }
    }

    /// What the opening left is no longer wanted: only the network can say whether there is more.
    func testARefillWithNothingStoredWaitsForTheNetwork() async throws {
        let network = AskedCatalogue(), off = SourcesOff()
        let (composer, plan, _, _) = try manySources(
            40, acquisition: network, openingCards: 5,
            eligibility: FeedEligibilitySource { _ in { !off.contains($0.sourceKey) } }, look: .magazine
        )
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        for index in 0..<40 { off.insert(try sourceKey("catalog:many\(index)")) }
        let page = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
        XCTAssertTrue(page.cards.isEmpty)
        let reasons = await network.reasons
        XCTAssertEqual(reasons, [.cold, .replenishment])
    }

    /// Pages take stories out of order, and still every one comes out, once.
    func testNoStoryIsLostToThePages() async throws {
        let (composer, plan, _, _) = try manySources(60, acquisition: ReadCatalogue(), openingCards: 5, look: .magazine)
        var shown: [OriginRecordID] = []
        for page in 0..<40 {
            let composition = try await composer.compose(
                context: plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            )
            shown += records(composition.cards)
            if composition.cards.isEmpty { break }
        }
        XCTAssertEqual(shown.count, 120)
        XCTAssertEqual(Set(shown).count, 120)
    }

    func testTheOpeningDoesNotWaitForMorePictures() async throws {
        let media = MediaCalls()
        let (composer, context) = try pages(.magazine, media: media)
        let opening = try await composer.compose(context: context, reason: .cold, at: clockDate)
        let sizes = await media.sizes
        XCTAssertEqual(sizes, [opening.cards.count])
        XCTAssertTrue((1...5).contains(opening.cards.count))
    }

    func testAPageIsNeverSplitBetweenSegments() async throws {
        let (composer, context) = try pages(.magazine)
        for reason in [FeedSessionCompositionReason.cold, .replenishment, .replenishment] {
            let result = try await composer.compose(context: context, reason: reason, at: clockDate)
            XCTAssertFalse(result.cards.isEmpty)
            for card in result.cards {
                let layout = try XCTUnwrap(card.layout)
                XCTAssertEqual(layout.pageStart + layout.slot, card.payload.absoluteOrdinal)
                let members = result.cards.filter { $0.layout?.pageStart == layout.pageStart }
                XCTAssertEqual(members.compactMap { $0.layout?.slot }, Array(0..<layout.form.count))
            }
        }
    }

    func testRhythmGoesOnAfterRelaunch() async throws {
        let (composer, plan, box, _) = try manySources(80, acquisition: OpenCatalogue(), openingCards: 5)
        let original = try XCTUnwrap(box.current())
        box.store(FeedCompositionPlan(plan: plan, projections: original.projections, seed: original.seed, look: .magazine))
        var cards = [PublishedCardRecord]()
        for reason in [FeedSessionCompositionReason.cold, .replenishment, .replenishment, .replenishment] {
            let result = try await composer.compose(context: plan.context, reason: reason, at: clockDate)
            cards += result.cards
        }
        let id = try XCTUnwrap(cards.last?.payload.editionID)
        let past = try PublicationRepository(database: database).pageHistory(in: id)
        let forms = cards.compactMap { $0.layout }.filter { $0.slot == 0 }.map(\.form)
        XCTAssertGreaterThan(forms.count, 20)
        XCTAssertEqual(past.pages.map(\.form), Array(forms.suffix(20)))
        // The pages before go by the names the next stories go by, whatever name was printed on the card.
        let records = PageLayoutStep(
            database: database, repository: repository, media: nil, kind: { _ in "text" },
            source: { ("name of " + $0.catalogIdentity, "topic of " + $0.catalogIdentity, nil) }
        ).records(of: past)
        let last = try XCTUnwrap(records.last)
        XCTAssertEqual(last.sources.count, last.form.count)
        XCTAssertTrue(last.sources.allSatisfy { $0.hasPrefix("name of catalog:many") })
        XCTAssertTrue(last.topics.allSatisfy { $0.hasPrefix("topic of catalog:many") })
        XCTAssertEqual(last.topics.count, last.form.count)
        XCTAssertEqual(past.screensRead, forms.reduce(0) { $0 + $1.height }, accuracy: 0.001)
    }

    func testABadPageFormOpensAsCards() async throws {
        let (composer, context) = try pages(.magazine)
        let result = try await composer.compose(context: context, reason: .cold, at: clockDate)
        XCTAssertNotNil(result.cards.first?.layout)
        try database.write { try $0.execute(sql: "UPDATE published_card SET page_form = 'bad'") }
        let cards = try repository.cards(in: result.edition.editionID)
        XCTAssertEqual(cards.map(\.payloadDigest), result.cards.map(\.payloadDigest))
        XCTAssertTrue(cards.allSatisfy { $0.layout == nil })
    }

    /// The page opens with the cards that fill the screen, and the refills bring the rest of the same page.
    func testAPageOpensWithItsFirstCardsAndTheRefillsBringTheRestInOrder() async throws {
        let media = MediaCalls()
        let (composer, plan, _, _) = try manySources(24, acquisition: OpenCatalogue(), media: media, openingCards: 5)
        func compose(_ reason: FeedSessionCompositionReason) async throws -> FeedSessionComposition {
            try await composer.compose(context: plan.context, reason: reason, at: clockDate)
        }
        let opening = try await compose(.cold)
        XCTAssertEqual(opening.cards.count, 5)
        XCTAssertTrue(opening.supplyRemains)
        let second = try await compose(.replenishment)
        let third = try await compose(.replenishment)
        XCTAssertEqual([second.cards.count, third.cards.count], [10, 9])
        let page = opening.cards + second.cards + third.cards
        XCTAssertEqual(Set(page.map(\.payload.origin.sourceID)).count, 24, "one card of each source, as in the whole page")
        XCTAssertEqual(page.map(\.payload.absoluteOrdinal), Array(page[0].payload.absoluteOrdinal..<(page[0].payload.absoluteOrdinal + 24)))
        XCTAssertEqual(second.edition.editionID, opening.edition.editionID)
        let sizes = await media.sizes
        XCTAssertEqual(sizes, [5, 10, 9], "no picture is asked for twice")
    }

    /// Another filter's first pictures can be got ready before it is chosen, and that alone publishes nothing.
    func testThePicturesGotReadyAheadAreTheOnesThePageThenAsksFor() async throws {
        try await picturesGotReadyAhead(look: .cards)
    }

    func testThePicturesGotReadyAheadAreThoseOfTheMadePageToo() async throws {
        try await picturesGotReadyAhead(look: .magazine)
    }

    private func picturesGotReadyAhead(look: FeedLook) async throws {
        let media = MediaCalls()
        var look = look
        if look.composes { look.rules = [.init(when: .init(picture: ["own"]), use: ["quiet-photo"])] }
        let (composer, plan, box, other) = try manySources(
            24, acquisition: OpenCatalogue(), media: media, openingCards: 5, look: look
        )
        let first = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        await composer.prepareAhead(other, admitting: nil)
        XCTAssertEqual(try repository.activeEdition(for: plan.context)?.editionID, first.edition.editionID)
        box.store(other)
        let ahead = await media.ahead
        // Those further down have the pictures a rule wants. The opening goes without them.
        let store = PictureFactsStore(database: database)
        try store.save(PictureFacts(width: 1600, height: 900), digest: "photo")
        for id in try await database.read({ try Int64.fetchAll($0, sql: "SELECT id FROM origin_revision") }) {
            let revision = try OriginRevisionID(id)
            if !(ahead.first ?? []).contains(revision) { try store.link(revision, to: "photo") }
        }
        _ = try await composer.compose(context: plan.context, reason: .refresh, at: clockDate)
        let asked = await media.asked
        XCTAssertEqual(ahead.count, 1)
        XCTAssertEqual(ahead[0].count, 5)
        if look.composes {
            // A page has its own order.
            XCTAssertEqual(Set(asked.last ?? []), Set(ahead[0]))
        } else {
            XCTAssertTrue(asked.contains(ahead[0]))
        }
    }

    /// The parts still to come leave with a page that is replaced.
    func testARefreshForgetsTheRestOfThePageBefore() async throws {
        let (composer, plan, box, other) = try manySources(24, acquisition: OpenCatalogue(), openingCards: 5)
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        box.store(other)
        let page = try await composer.compose(context: plan.context, reason: .refresh, at: clockDate)
        XCTAssertEqual(page.cards.count, 5)
        let rest = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
        XCTAssertEqual(rest.edition.editionID, page.edition.editionID)
        XCTAssertTrue(Set(records(rest.cards)).isDisjoint(with: records(page.cards)))
    }

    /// The reader's refresh gives the news a moment, and then shows what is here that they have not seen.
    func testARefreshDoesNotWaitForASlowNetworkWhenThereIsAPageHere() async throws {
        let network = SlowCatalogue()
        let (composer, plan, _, _) = try manySources(24, acquisition: network, openingCards: 5)
        let first = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        await network.slowDown()
        let started = ContinuousClock.now
        let page = try await composer.compose(context: plan.context, reason: .refresh, at: clockDate)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(page.cards.count, 5)
        XCTAssertTrue(Set(records(page.cards)).isDisjoint(with: records(first.cards)))
        let asked = await network.asked
        XCTAssertEqual(asked, 2, "the news were asked for all the same")
    }

    /// The pictures of what follows a page's opening come when they are let through.
    private actor HeldMedia: FeedCompositionMediaPreparing {
        private var opened = false
        private var isHeld = true
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func prepareAhead(for sequence: EditorialSequence) {}
        func release() {
            isHeld = false
            for one in waiting { one.resume() }
            waiting = []
        }
        func prepareMedia(for sequence: EditorialSequence, at: Date) async -> [PublishedCardMediaPlan] {
            if opened, isHeld { await withCheckedContinuation { waiting.append($0) } }
            opened = true
            return []
        }
    }

    /// Cancelled while it waits for pictures, a refill ends at once and publishes nothing, and its cards are still
    /// the next ones.
    func testARefillCancelledWhileItWaitsForPicturesPublishesNothingAndCanBeAskedAgain() async throws {
        let media = HeldMedia()
        let (composer, plan, _, _) = try manySources(24, acquisition: OpenCatalogue(), media: media, openingCards: 5)
        let clockDate = clockDate
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        let tail = try XCTUnwrap(try repository.activeEdition(for: plan.context)).tail.absoluteOrdinal
        let work = Task { try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate) }
        try await Task.sleep(for: .milliseconds(100))
        work.cancel()
        let late = Task { try await Task.sleep(for: .seconds(2)); await media.release() }
        let started = ContinuousClock.now
        let result = await work.result
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1), "it does not wait for the pictures")
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(try repository.activeEdition(for: plan.context)?.tail.absoluteOrdinal, tail)

        _ = try? await late.value
        let again = try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate)
        XCTAssertEqual(again.cards.count, 10)
        XCTAssertEqual(again.cards.first?.payload.absoluteOrdinal, tail + 1)
    }

    /// The filters changed while the pictures came, and nobody cancelled: the cards of the old ones stay out.
    func testARefillWhoseFiltersChangedWhileItWaitedPublishesNothing() async throws {
        let media = HeldMedia()
        let (composer, plan, box, other) = try manySources(24, acquisition: OpenCatalogue(), media: media, openingCards: 5)
        let clockDate = clockDate
        _ = try await composer.compose(context: plan.context, reason: .cold, at: clockDate)
        let tail = try XCTUnwrap(try repository.activeEdition(for: plan.context)).tail.absoluteOrdinal
        let work = Task { try await composer.compose(context: plan.context, reason: .replenishment, at: clockDate) }
        try await Task.sleep(for: .milliseconds(100))
        box.store(other)
        await media.release()
        let result = await work.result
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(try repository.activeEdition(for: plan.context)?.tail.absoluteOrdinal, tail)
    }

    private actor AskedCatalogue: FeedCompositionAcquiring {
        private(set) var reasons: [FeedSessionCompositionReason] = []
        func acquire(
            for plan: ResolvedFeedPlan, reason: FeedSessionCompositionReason, at: Date
        ) async -> AcquisitionRunSummary? {
            reasons.append(reason)
            return await OpenCatalogue().acquire(for: plan, reason: reason, at: at)
        }
    }

    /// What a refill asked for some time ago is not the news the reader pulls down for.
    func testARefreshAsksTheNetworkAgainEvenWhenARefillsAnswerIsWaiting() async throws {
        let network = AskedCatalogue()
        let (composer, plan, _, _) = try manySources(24, acquisition: network, openingCards: 5)
        for reason in [FeedSessionCompositionReason.cold, .replenishment] {
            _ = try await composer.compose(context: plan.context, reason: reason, at: clockDate)
        }
        try await Task.sleep(for: .milliseconds(100))
        _ = try await composer.compose(context: plan.context, reason: .refresh, at: clockDate)
        let reasons = await network.reasons
        XCTAssertEqual(reasons, [.cold, .replenishment, .refresh])
    }

    /// Filters changed while a page waits for the network: that page is made for nobody.
    func testACompositionThatIsCancelledPublishesNothingAndEndsAtOnce() async throws {
        let network = SlowCatalogue()
        await network.slowDown()
        let (composer, plan, _, _) = try manySources(8, acquisition: network, openingCards: 5)
        let clockDate = clockDate
        let work = Task { try await composer.compose(context: plan.context, reason: .cold, at: clockDate) }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        work.cancel()
        let result = await work.result
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertThrowsError(try result.get())
        XCTAssertNil(try repository.activeEdition(for: plan.context))
    }

    /// With other sources still to come, one source never stands next to itself, in a page or across two.
    func testOneSourceNeverFollowsItselfWhileOthersMayCome() async throws {
        let names = ["catalog:alone", "catalog:later"]
        let sources = try names.map { try insertSource($0) }
        let keys = try names.map { try sourceKey($0) }
        try admitItems(6, prefix: "alone", source: sources[0])
        let projections = projections(catalogKeys: keys)
        let resolved = try resolver.resolve(try makePlan(
            sourceSelection: keys.map { SourceSelection(sourceKey: $0, enabled: true) },
            budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 8),
            applySeen: false
        ), projections: projections)
        let composition = compositionPlan(resolved, projections: projections)
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { _ in composition },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: OpenCatalogue()
        )
        func compose(_ reason: FeedSessionCompositionReason) async throws -> FeedSessionComposition {
            try await composer.compose(context: resolved.context, reason: reason, at: clockDate)
        }

        let first = try await compose(.cold)
        XCTAssertEqual(first.cards.count, 1)
        try admitItems(1, prefix: "alone-again", source: sources[0])
        let second = try await compose(.replenishment)
        XCTAssertEqual(second.cards.count, 0, "the same source again is worse than asking the next ones")
        XCTAssertTrue(second.supplyRemains, "and it is not the end")
        try admitItems(3, prefix: "later", source: sources[1])
        let third = try await compose(.replenishment).cards.map(\.payload.origin.sourceID)
        XCTAssertEqual(third.first, sources[1])
        for (left, right) in zip(third, third.dropFirst()) { XCTAssertNotEqual(left, right) }
    }

    // MARK: - The reader's filters

    private struct RuleUndecidable: Error {}

    private func filteredComposer(
        _ plan: ResolvedFeedPlan,
        projections: PlanProjections,
        eligibility: FeedEligibilitySource
    ) -> RuntimeFeedSessionComposer {
        let composition = compositionPlan(plan, projections: projections)
        return RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { $0 == plan.context ? composition : nil },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            eligibility: eligibility
        )
    }

    /// A candidate the reader's filter refuses is never published, in the first page or a later one, and
    /// the ones it admits are still found behind it.
    func testTheReadersRuleIsHardEligibilityOnEveryPage() async throws {
        let wanted = try insertSource("catalog:wanted")
        let other = try insertSource("catalog:other")
        let wantedKey = try sourceKey("catalog:wanted")
        let otherKey = try sourceKey("catalog:other")
        try admitItems(40, prefix: "other", source: other)
        try admitItems(15, prefix: "item", source: wanted)

        let projections = projections(catalogKeys: [wantedKey, otherKey])
        let resolved = try resolver.resolve(
            try makePlan(budget: try makeBudget(cardLimit: 10, poolLimit: 20, providerQuota: 20), applySeen: false),
            projections: projections
        )
        let composer = filteredComposer(resolved, projections: projections, eligibility: FeedEligibilitySource { _ in
            { $0.sourceKey == wantedKey }
        })

        let first = try await composer.compose(context: resolved.context, reason: .cold, at: clockDate)
        let second = try await composer.compose(context: resolved.context, reason: .replenishment, at: clockDate)

        let published = Set((first.cards + second.cards).map(\.payload.origin.originRecordID.rawValue))
        let expected = Set(try (0..<15).map { UInt64(try recordID("item-\($0)")) })
        XCTAssertEqual(Set(published.map { UInt64($0) }), expected, "all fifteen matching items and nothing else")
    }

    /// A rule that cannot be decided yet refuses the composition before an edition is opened.
    func testAnUndecidableRuleRefusesTheCompositionAndOpensNoEdition() async throws {
        let source = try insertSource("catalog:undecidable")
        let key = try sourceKey("catalog:undecidable")
        try admitItems(5, prefix: "item", source: source)
        let projections = projections(catalogKeys: [key])
        let resolved = try resolver.resolve(try plan(key), projections: projections)
        let composer = filteredComposer(resolved, projections: projections, eligibility: FeedEligibilitySource { _ in
            throw RuleUndecidable()
        })

        do {
            _ = try await composer.compose(context: resolved.context, reason: .cold, at: clockDate)
            XCTFail("the composition must be refused")
        } catch is RuleUndecidable {}
        XCTAssertNil(try repository.activeEdition(for: resolved.context))
    }

    // MARK: - A feed made by a recipe

    /// Pages choose among what waits, and each lane keeps its part of the feed, with its own look. The part is checked in
    /// the hundred cards before the end of each batch; in the middle of one a lane may be further from it.
    func testTheSharesHoldInAFeedOfPages() async throws {
        var bold = FeedLook(base: .magazine)
        bold.custom = ["three": CustomForm(count: 3, picture: .noPicture, weight: 120)]
        let lanes = [
            LaneFixture(name: "News", share: 40, sources: 20, stories: 12, look: bold),
            LaneFixture(name: "Science", share: 30, sources: 16, stories: 12, look: .magazine),
            LaneFixture(name: "Food", share: 20, sources: 12, stories: 12, look: FeedLook(base: .cards)),
            LaneFixture(name: "Cinema", share: 10, sources: 8, stories: 12, look: FeedLook(base: .magazine, density: 1)),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan()
        let recipe = try compiled(lanes)
        var composer = recipeComposer(ComposerPlanBox(plan), recipe, openingCards: 5)
        var published: [Int] = [], ends: [Int] = [], shown: [OriginRecordID] = []
        for page in 0..<12 {
            // The app is opened again in the middle of it.
            if page == 6 { composer = recipeComposer(ComposerPlanBox(plan), recipe, openingCards: 5) }
            let cards = try await composer.compose(
                context: plan.plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            ).cards
            let own = try self.lanes(of: cards)
            published += own
            shown += records(cards)
            ends.append(published.count)
            for (card, lane) in zip(cards, own) {
                // The lane of cards has the cards of always, which are in no page.
                guard lane != 2 else { XCTAssertNil(card.layout); continue }
                let key = try XCTUnwrap(card.layout?.form.key)
                if lane != 0 { XCTAssertNotEqual(key, "three") }
            }
            try admitItems(3, prefix: "late\(page)", source: try XCTUnwrap(sources(ofLane: page % 4).first))
        }
        XCTAssertEqual(published.count, 5 + 11 * 24)
        XCTAssertEqual(Set(shown).count, shown.count)
        XCTAssertTrue(try storedForms().contains("three"))
        for end in ends where end >= 100 {
            for lane in lanes.indices {
                let count = published[(end - 100)..<end].count { $0 == lane }
                XCTAssertEqual(Double(count), lanes[lane].share, accuracy: 5, "lane \(lane) at \(end)")
            }
        }
    }

    private func storedForms() throws -> Set<String> {
        Set(try repository.cards(in: XCTUnwrap(repository.activeEdition(for: recipePlan().plan.context)).editionID)
            .compactMap { $0.layout?.form.key })
    }

    /// The two oldest stories of a lane are the last of it to arrive, and a rule wants them side by side.
    func testARuleFindsItsStoriesFarAheadInAFeedWithLanes() async throws {
        let rare = ["catalog:lane0-20", "catalog:lane0-21"]
        var look = FeedLook(base: .magazine)
        look.custom = ["pair": CustomForm(count: 2, picture: .noPicture, needs: .init(names: rare))]
        look.rules = [.init(when: .init(names: rare), use: ["pair"])]
        var threes = FeedLook(base: .magazine)
        threes.custom = ["three": CustomForm(count: 3, picture: .noPicture, weight: 160)]
        let lanes = [
            LaneFixture(name: "News", share: 50, sources: 20, stories: 1, look: look),
            LaneFixture(name: "Science", share: 30, sources: 20, stories: 1, look: threes),
            LaneFixture(name: "Food", share: 20, sources: 20, stories: 1, look: .magazine),
        ]
        try admitLanes(lanes)
        for name in rare {
            let source = try insertSource(name)
            laneOfSource[source] = 0
            try admitItems(1, prefix: name, source: source, authoredAt: { _ in Date(timeIntervalSince1970: 1) })
        }
        let plan = try recipePlan()
        let recipe = CompiledRecipe(
            FeedRecipe(name: "x", lanes: lanes.enumerated().map {
                .init(name: $1.name, share: $1.share, from: .init(topic: ["topic\($0)"]), look: $1.look)
            }),
            sources: [22, 20, 20].enumerated().flatMap { lane, count in
                (0..<count).map {
                    RecipeSource(key: laneSource(lane, $0), title: "\(lane) \($0)", region: "global", media: "text",
                                 topic: "topic\(lane)")
                }
            }
        )
        let composer = recipeComposer(ComposerPlanBox(plan), recipe, openingCards: 5)
        _ = try await composer.compose(context: plan.plan.context, reason: .cold, at: clockDate)
        let page = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate).cards
        XCTAssertEqual(page.count, 24)
        XCTAssertEqual(page.count { $0.layout?.form.key == "pair" }, 2)
        XCTAssertEqual(Double(try self.lanes(of: page).count { $0 == 0 }), 12, accuracy: 3)
    }

    /// As in a feed of cards: once it is found it keeps its share, for what a page did not take is not forgotten.
    func testALaneFarDownKeepsItsShareInAFeedOfPages() async throws {
        let lanes = [
            LaneFixture(name: "Deep", share: 25, stories: 5, isBroad: true, look: .magazine),
            LaneFixture(name: "News", share: 50, sources: 40, stories: 10, isBroad: true, look: .magazine),
            LaneFixture(name: "Few", share: 25, sources: 6, stories: 20, look: .magazine),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan(budget: try smallWindows())
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        var pages: [[Int]] = []
        for page in 0..<14 {
            pages.append(try self.lanes(of: try await composer.compose(
                context: plan.plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            ).cards))
        }
        let first = try XCTUnwrap(pages.firstIndex { $0.contains(0) })
        XCTAssertLessThanOrEqual(first, 5)
        let since = pages[(first + 1)...].joined()
        XCTAssertEqual(Double(since.count { $0 == 0 }) / Double(since.count), 0.25, accuracy: 0.05, "\(pages)")
    }

    /// A lane found far down the supply is remembered story by story until each one is out, whatever order the pages
    /// take them in.
    func testPagesLoseNoStoryOfASparseLane() async throws {
        let lanes = [
            LaneFixture(name: "Deep", share: 25, sources: 6, stories: 4, isBroad: true, look: .magazine),
            LaneFixture(name: "News", share: 75, sources: 40, stories: 6, isBroad: true, look: .magazine),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan(budget: try smallWindows())
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes), openingCards: 5)
        var shown: [OriginRecordID] = []
        for page in 0..<80 {
            let composition = try await composer.compose(
                context: plan.plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            )
            shown += records(composition.cards)
            if composition.cards.isEmpty, !composition.supplyRemains { break }
        }
        XCTAssertEqual(shown.count, 264)
        XCTAssertEqual(Set(shown).count, 264)
    }

    /// One lane and what is stored of it.
    private struct LaneFixture {
        var name: String
        var share: Double
        var sources = 12
        var stories = 12
        /// Its catalogue is too large to be read by source: only the walk down the supply finds its stories.
        var isBroad = false
        var look: FeedLook?
    }

    /// The lane of each source, whatever the lane is called now.
    private var laneOfSource: [SourceID: Int] = [:]

    private func laneSource(_ lane: Int, _ source: Int) -> String { "catalog:lane\(lane)-\(source)" }

    /// Stores the stories of the lanes, the last lane on top of the supply.
    private func admitLanes(_ lanes: [LaneFixture]) throws {
        for (lane, fixture) in lanes.enumerated() {
            for source in 0..<fixture.sources {
                let id = try insertSource(laneSource(lane, source))
                laneOfSource[id] = lane
                try admitItems(fixture.stories, prefix: "lane\(lane)-\(source)", source: id)
            }
        }
    }

    private func compiled(_ lanes: [LaneFixture]) throws -> CompiledRecipe {
        CompiledRecipe(
            FeedRecipe(name: "x", lanes: lanes.enumerated().map {
                .init(name: $1.name, share: $1.share, from: .init(topic: ["topic\($0)"]), look: $1.look)
            }),
            sources: lanes.enumerated().flatMap { lane, fixture in
                (0..<(fixture.isBroad ? LaneDemand.narrowLimit + 1 : fixture.sources)).map {
                    RecipeSource(
                        key: laneSource(lane, $0), title: "\(lane) \($0)", region: "global", media: "text",
                        topic: "topic\(lane)"
                    )
                }
            }
        )
    }

    /// The plan of a feed made by a recipe. Another `edit` is another revision of the same feed.
    private func recipePlan(
        edit: String = "a", scopeKey: String = "main", budget: SelectionBudget = .initial
    ) throws -> FeedCompositionPlan {
        let projections = projections(catalogKeys: [])
        return compositionPlan(try resolver.resolve(
            try makePlan(
                scopeKey: scopeKey, budget: budget, applySeen: false, presetIdentity: "recipe-\(edit)"
            ), projections: projections
        ), projections: projections)
    }

    /// How many stories the recipe was asked the lane of.
    private final class Judgements: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        func take() -> Int { lock.withLock { defer { count = 0 }; return count } }
    }

    private func recipeComposer(
        _ box: ComposerPlanBox, _ recipe: CompiledRecipe, acquisition: (any FeedCompositionAcquiring)? = nil,
        media: (any FeedCompositionMediaPreparing)? = nil, reserve: FeedReserve? = nil, openingCards: Int? = nil,
        eligibility: FeedEligibilitySource? = nil, judgements: Judgements? = nil, asked: Judgements? = nil
    ) -> RuntimeFeedSessionComposer {
        let now = clockDate
        return RuntimeFeedSessionComposer(
            database: database, repository: repository, plans: FeedPlanSource { _ in box.current() },
            coordinator: PublicationCoordinator(repository: repository, clock: clock), acquisition: acquisition,
            media: media, eligibility: eligibility, reserve: reserve,
            recipe: { plan in
                asked?.add()
                guard plan.presetIdentity.hasPrefix("recipe") else { return nil }
                return (recipe, { candidate in
                    judgements?.add()
                    return recipe.lane(of: RecipeStory(
                        sourceKey: candidate.sourceKey.catalogIdentity, text: candidate.filterText,
                        publishedAt: candidate.sortDate, now: now, language: { nil }
                    ))
                })
            },
            openingCards: openingCards
        )
    }

    private func lanes(of cards: [PublishedCardRecord]) throws -> [Int] {
        try cards.map { try XCTUnwrap(laneOfSource[try XCTUnwrap($0.payload.origin.sourceID)]) }
    }

    /// The turns of lanes that never lack a source, page by page, from what was published alone.
    private func turns(_ shares: [Double], after published: [Int] = [], pages: [Int]) -> [Int] {
        let all = Set(shares.indices)
        var log = published
        for page in pages {
            var turns = RecipeTurns(shares: shares, published: log)
            for _ in 0..<page { log.append(turns.next(stocked: all, free: all)!) }
        }
        return Array(log.dropFirst(published.count))
    }

    private func storedColumn(_ column: String) throws -> [String?] {
        try database.read {
            try Optional<String>.fetchAll($0, sql: "SELECT \(column) FROM published_card ORDER BY publication_card_id")
        }
    }

    private let four = [
        LaneFixture(name: "News", share: 45), LaneFixture(name: "Science", share: 30),
        LaneFixture(name: "Food", share: 15), LaneFixture(name: "Cinema", share: 10),
    ]

    func testTheLaneOfEachCardIsStored() async throws {
        try admitLanes(four)
        let plan = try recipePlan()
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(four), openingCards: 5)
        var cards = try await composer.compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        XCTAssertEqual(cards.count, 5)
        // The rest of the page goes out by another way, and remembers its lanes too.
        cards += try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate).cards
        XCTAssertEqual(cards.count, 15)
        let names = try lanes(of: cards).map { four[$0].name }
        XCTAssertEqual(try storedColumn("lane"), names)
        XCTAssertEqual(try storedColumn("kind"), Array(repeating: "text", count: 15))
        XCTAssertEqual(try repository.publishedLanes(for: plan.plan.context, limit: 6), Array(names.suffix(6)))
    }

    /// A new composer for every page, on the same database.
    func testTheSharesGoOnAfterARelaunch() async throws {
        try admitLanes(four)
        let plan = try recipePlan()
        let recipe = try compiled(four)
        var published: [Int] = []
        for page in 0..<5 {
            published += try lanes(of: await recipeComposer(ComposerPlanBox(plan), recipe).compose(
                context: plan.plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            ).cards)
        }
        XCTAssertEqual(published.count, 120)
        XCTAssertEqual(published, turns(recipe.lanes.map(\.share), pages: [24, 24, 24, 24, 24]))
        for start in 0...20 {
            for lane in four.indices {
                let count = published[start..<(start + 100)].count { $0 == lane }
                XCTAssertEqual(Double(count), four[lane].share, accuracy: 5)
            }
        }
    }

    /// Editing the recipe is another revision of the same feed: the turns go on from what was published.
    func testTheTurnsGoOnAfterTheRecipeIsEdited() async throws {
        try admitLanes(four)
        let box = ComposerPlanBox(try recipePlan())
        let context = try XCTUnwrap(box.current()).plan.context
        // Seven cards, so that the turns stop in the middle of a round.
        box.store(try recipePlan(budget: try makeBudget(cardLimit: 7, poolLimit: 96, providerQuota: 8)))
        let first = try lanes(of: await recipeComposer(box, try compiled(four))
            .compose(context: context, reason: .cold, at: clockDate).cards)
        var edited = four
        edited[0].share = 40
        edited[3].share = 15
        let recipe = try compiled(edited)
        box.store(try recipePlan(edit: "b"))
        let second = try lanes(of: await recipeComposer(box, recipe)
            .compose(context: context, reason: .refresh, at: clockDate).cards)
        let shares = recipe.lanes.map(\.share)
        XCTAssertEqual(second, turns(shares, after: first, pages: [24]))
        XCTAssertNotEqual(second, turns(shares, pages: [24]), "as a feed that starts over would have it")
    }

    func testALaneRenamedByTheReaderIsForgotten() async throws {
        let two = [LaneFixture(name: "News", share: 50), LaneFixture(name: "Science", share: 50)]
        try admitLanes(two)
        let box = ComposerPlanBox(try recipePlan())
        let context = try XCTUnwrap(box.current()).plan.context
        let first = try lanes(of: await recipeComposer(box, try compiled(two))
            .compose(context: context, reason: .cold, at: clockDate).cards)
        var renamed = two
        renamed[0].name = "World"
        box.store(try recipePlan(edit: "b"))
        let second = try lanes(of: await recipeComposer(box, try compiled(renamed))
            .compose(context: context, reason: .refresh, at: clockDate).cards)
        XCTAssertEqual(second, turns([0.5, 0.5], after: first.filter { $0 == 1 }, pages: [24]))
        XCTAssertEqual(second.count { $0 == 0 }, 12, accuracy: 2)
    }

    /// Cards published without a recipe, as all were before the lane was stored.
    func testCardsWithoutALaneCountForNothing() async throws {
        try admitLanes(four)
        let projections = projections(catalogKeys: [])
        let box = ComposerPlanBox(compositionPlan(
            try resolver.resolve(try makePlan(applySeen: false), projections: projections), projections: projections
        ))
        let context = try XCTUnwrap(box.current()).plan.context
        let recipe = try compiled(four)
        let before = try await recipeComposer(box, recipe).compose(context: context, reason: .cold, at: clockDate).cards
        XCTAssertEqual(before.count, 24)
        XCTAssertEqual(try storedColumn("lane"), Array(repeating: nil, count: 24))
        XCTAssertEqual(try repository.publishedLanes(for: context, limit: 100), [])
        box.store(try recipePlan())
        let after = try await recipeComposer(box, recipe)
            .compose(context: context, reason: .refresh, at: clockDate).cards
        XCTAssertEqual(try lanes(of: after), turns(recipe.lanes.map(\.share), pages: [24]))
    }

    /// The reader's filters are answered without the network, by the recipe and not by the reserve.
    func testAPageFromWhatIsStoredFollowsTheRecipe() async throws {
        let reserved = try insertSource("https://www.youtube.com/feeds/1")
        try admitItems(5, prefix: "reserve", source: reserved)
        try admitLanes(four)
        let box = ComposerPlanBox(try recipePlan())
        let context = try XCTUnwrap(box.current()).plan.context
        let catalogue = CountingCatalogue()
        let recipe = try compiled(four)
        let composer = recipeComposer(
            box, recipe, acquisition: catalogue,
            reserve: FeedReserve(kind: "video", sourceKeyContains: "youtube.com/feeds/")
        )
        let first = try lanes(of: await composer.compose(context: context, reason: .cold, at: clockDate).cards)
        box.store(try recipePlan(edit: "b"))
        let page = try await composer.compose(context: context, reason: .refresh, at: clockDate)
        let asked = await catalogue.asked
        XCTAssertEqual(asked, [.cold], "nobody waited for the network")
        XCTAssertEqual(try lanes(of: page.cards), turns(recipe.lanes.map(\.share), after: first, pages: [24]))
        XCTAssertTrue(page.supplyRemains)
    }

    func testAnotherPresetComposesAsBefore() async throws {
        try admitLanes(four)
        let projections = projections(catalogKeys: [])
        let plan = compositionPlan(
            try resolver.resolve(try makePlan(applySeen: false), projections: projections), projections: projections
        )
        let pool = try engine.draft(
            plan: plan.plan, projections: projections, seed: plan.seed, newestFirst: true, in: database
        )
        let expected = SourceRotation(
            lastShown: [:], previousKind: nil, previousSource: nil, kind: SourceRotation.declaredKind
        ).arrange(pool.choices, limit: 24, moreSourcesMayCome: false)
        let page = try await recipeComposer(ComposerPlanBox(plan), try compiled(four))
            .compose(context: plan.plan.context, reason: .cold, at: clockDate)
        XCTAssertEqual(
            page.cards.map(\.payload.origin.originRecordID),
            sequencer.sequence(draft: pool.offering(expected), plan: plan.plan).cards.map(\.choice.originRecordID)
        )
        XCTAssertFalse(page.supplyRemains)
        XCTAssertEqual(try storedColumn("lane") + storedColumn("kind"), Array(repeating: nil, count: 48))
    }

    /// Three cards of one kind end a page, and another launch makes the next one.
    func testARunOfOneKindIsSeenAcrossPagesAndLaunches() async throws {
        var lane = LaneFixture(name: "All", share: 1, sources: 30, stories: 2)
        try admitLanes([lane])
        let audio = try insertSource(laneSource(0, 30))
        lane.sources = 31
        let plan = try recipePlan(budget: try makeBudget(cardLimit: 3, poolLimit: 96, providerQuota: 8))
        let recipe = try compiled([lane])
        _ = try await recipeComposer(ComposerPlanBox(plan), recipe)
            .compose(context: plan.plan.context, reason: .cold, at: clockDate)
        // Months old, so that only its kind can bring it.
        try admitItems(
            1, prefix: "audio", source: audio, mediaRoles: [.audio],
            authoredAt: { _ in SelectionInstant.offset(-300 * 86_400) }
        )
        let next = try await recipeComposer(ComposerPlanBox(plan), recipe)
            .compose(context: plan.plan.context, reason: .replenishment, at: clockDate).cards
        XCTAssertEqual(next.first?.payload.origin.sourceID, audio)
    }

    /// A page reads fifty rows of the supply at a time.
    private func smallWindows(cardLimit: Int = 12) throws -> SelectionBudget {
        try SelectionBudget(
            cardLimit: cardLimit, oversampleFactor: 2, poolLimit: 24, scanRowsPerStep: 50, maxScanSteps: 1,
            providerQuota: 8, diversityTarget: 2
        )
    }

    /// Hundreds of newer stories of the other lanes stand on top of it, and more keep coming.
    func testALaneFarDownTheSupplyStillArrives() async throws {
        let lanes = [
            LaneFixture(name: "Deep", share: 25, stories: 5, isBroad: true),
            LaneFixture(name: "News", share: 50, sources: 40, stories: 10, isBroad: true),
            LaneFixture(name: "Few", share: 25, sources: 6, stories: 20),
        ]
        try admitLanes(lanes)
        let late = try insertSource("catalog:lane1-40")
        laneOfSource[late] = 1
        let plan = try recipePlan(budget: try smallWindows())
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        var pages: [[Int]] = []
        for page in 0..<10 {
            let composition = try await composer.compose(
                context: plan.plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            )
            pages.append(try self.lanes(of: composition.cards))
            XCTAssertTrue(composition.supplyRemains)
            try admitItems(1, prefix: "late\(page)", source: late)
        }
        let first = try XCTUnwrap(pages.firstIndex { $0.contains(0) })
        XCTAssertLessThanOrEqual(first, 4, "150 rows further down at each page")
        for page in pages[first...] {
            XCTAssertEqual(Double(page.count { $0 == 0 }), 3, accuracy: 1, "and once it is found it keeps its share")
        }
    }

    /// One source with more stories than the lane wants stands on the others, and a lane of few sources has nothing more
    /// to give: neither means that there are no other voices further down.
    func testALaneOfOneVoiceIsLookedForFurtherDown() async throws {
        let lanes = [
            LaneFixture(name: "Wide", share: 90, sources: 20, stories: 2, isBroad: true),
            LaneFixture(name: "Few", share: 10, sources: 1, stories: 1),
        ]
        try admitLanes(lanes)
        try admitItems(60, prefix: "nobody", source: try insertSource("catalog:nobody"))
        let loud = try insertSource(laneSource(0, 20))
        laneOfSource[loud] = 0
        try admitItems(23, prefix: "loud", source: loud)
        let plan = try recipePlan(budget: try smallWindows())
        let page = try await recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
            .compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        XCTAssertEqual(Set(page.map(\.payload.origin.sourceID)).count, 12)
    }

    /// The pool is full of the first window, so what is found under it takes the place of some of that and does not
    /// make it larger. Both are still there for the pages that follow.
    func testWhatAFullPoolLeavesOutIsShownLater() async throws {
        let lanes = [LaneFixture(name: "Wide", share: 100, sources: 60, stories: 2, isBroad: true)]
        try admitLanes(lanes)
        let loud = try insertSource(laneSource(0, 60))
        laneOfSource[loud] = 0
        try admitItems(60, prefix: "loud", source: loud)
        let plan = try recipePlan(budget: try smallWindows())
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        var pages: [[PublishedCardRecord]] = []
        while pages.count < 60 {
            let page = try await composer.compose(
                context: plan.plan.context, reason: pages.isEmpty ? .cold : .replenishment, at: clockDate
            )
            if page.cards.isEmpty, !page.supplyRemains { break }
            pages.append(page.cards)
        }
        XCTAssertEqual(Set(pages.joined().map(\.payload.origin.originRecordID)).count, 180)
        XCTAssertEqual(pages.joined().count, 180)
        for page in pages.prefix(5) {
            XCTAssertEqual(Set(page.map(\.payload.origin.sourceID)).count, 12, "each card from another source")
        }
        let quiet = pages.joined().prefix(130).count { $0.payload.origin.sourceID != loud }
        XCTAssertGreaterThanOrEqual(quiet, 110, "and none of them waits for the loud one to end")
    }

    /// Pictures got ready for a page nobody asked for yet: what was found for it is still there for the page itself.
    func testAPagePreparedAheadLeavesWhatItFoundWhereItWas() async throws {
        let lanes = [
            LaneFixture(name: "Deep", share: 50, sources: 2, stories: 2, isBroad: true),
            LaneFixture(name: "News", share: 50, sources: 20, stories: 5, isBroad: true),
        ]
        try admitLanes(lanes)
        let box = ComposerPlanBox(try recipePlan(budget: try smallWindows()))
        let context = try XCTUnwrap(box.current()).plan.context
        let media = MediaCalls()
        let composer = recipeComposer(box, try compiled(lanes), media: media, openingCards: 12)
        _ = try await composer.compose(context: context, reason: .cold, at: clockDate)
        let other = try recipePlan(edit: "b", budget: try smallWindows())
        await composer.prepareAhead(other, admitting: nil, at: clockDate)
        box.store(other)
        let page = try await composer.compose(context: context, reason: .refresh, at: clockDate).cards
        XCTAssertEqual(try self.lanes(of: page).count { $0 == 0 }, 4)
        let (ahead, asked) = await (media.ahead, media.asked)
        XCTAssertEqual(ahead, [try XCTUnwrap(asked.last)])
    }

    /// A few deep stories of a lane that takes every other card, under a window of the others.
    private func admitDeepLane(_ stories: Int = 5) throws -> [LaneFixture] {
        let lanes = [
            LaneFixture(name: "Deep", share: 50, sources: stories, stories: 1, isBroad: true),
            LaneFixture(name: "News", share: 50, sources: 20, stories: 4, isBroad: true),
        ]
        try admitLanes(lanes)
        return lanes
    }

    /// The page is replaced when only three of its cards went out: the deep stories chosen for the rest of it were
    /// shown to nobody, and the page that comes instead has them.
    func testARefreshBeforeTheRestOfThePageFindsTheDeepLaneAgain() async throws {
        let lanes = try admitDeepLane()
        let plan = try recipePlan(budget: try smallWindows(cardLimit: 8))
        let composer = recipeComposer(
            ComposerPlanBox(plan), try compiled(lanes), acquisition: OpenCatalogue(), openingCards: 3
        )
        for refresh in 0..<3 {
            let page = try await composer.compose(
                context: plan.plan.context, reason: refresh == 0 ? .cold : .refresh, at: clockDate
            ).cards
            let turns = try self.lanes(of: page)
            XCTAssertEqual(turns.count, 3)
            XCTAssertTrue(zip(turns, turns.dropFirst()).allSatisfy { $0 != $1 }, "refresh \(refresh): \(turns)")
            // New supply, or the refresh has nothing to say.
            try admitItems(1, prefix: "new\(refresh)", source: try XCTUnwrap(laneOfSource.first { $0.value == 1 }?.key))
        }
    }

    /// The deep stories were shown long ago, and a new page may show them again: it looks for them from the top, not
    /// from where the scrolling before it had got to.
    func testARefreshAfterALongScrollLooksFromTheTop() async throws {
        let lanes = try admitDeepLane()
        let plan = try recipePlan(budget: try smallWindows(cardLimit: 8))
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        var cards = try await composer.compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        while cards.count < 72 {
            let page = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate).cards
            if page.isEmpty { break }
            cards += page
        }
        XCTAssertFalse(try self.lanes(of: cards.suffix(50)).contains(0))
        try admitItems(1, prefix: "new", source: try XCTUnwrap(laneOfSource.first { $0.value == 1 }?.key))
        let page = try await composer.compose(context: plan.plan.context, reason: .refresh, at: clockDate).cards
        XCTAssertTrue(try self.lanes(of: page).contains(0))
    }

    private func sources(ofLane lane: Int) -> [SourceID] {
        laneOfSource.filter { $0.value == lane }.map(\.key).sorted { $0.rawValue < $1.rawValue }
    }

    /// Much arrives while the reader scrolls, and the deep stories among it are under more news than the first window
    /// holds: the refills look there too, though the lane had been looked for further down.
    func testWhatArrivesUnderTheFirstWindowIsFoundByTheRefills() async throws {
        let lanes = try admitDeepLane()
        let plan = try recipePlan(budget: try smallWindows(cardLimit: 8))
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        for reason in [FeedSessionCompositionReason.cold, .replenishment] {
            _ = try await composer.compose(context: plan.plan.context, reason: reason, at: clockDate)
        }
        for source in sources(ofLane: 0) { try admitItems(1, prefix: "late\(source.rawValue)", source: source) }
        for source in sources(ofLane: 1) { try admitItems(5, prefix: "over\(source.rawValue)", source: source) }
        var turns: [Int] = []
        for _ in 0..<4 {
            let page = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate)
            turns += try self.lanes(of: page.cards)
        }
        XCTAssertEqual(turns.count { $0 == 0 }, 5, "\(turns)")
    }

    /// News arrive before every refill, more than a window of them: the search goes on down to the old stories.
    func testSteadyArrivalsDoNotKeepTheSearchFromTheBottom() async throws {
        let lanes = [
            LaneFixture(name: "Deep", share: 50, sources: 5, stories: 1, isBroad: true),
            LaneFixture(name: "News", share: 50, sources: 20, stories: 20, isBroad: true),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan(budget: try smallWindows(cardLimit: 8))
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        var turns = try self.lanes(
            of: try await composer.compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        )
        XCTAssertFalse(turns.contains(0), "they are further down than one page looks")
        for refill in 0..<14 {
            for source in sources(ofLane: 1) { try admitItems(3, prefix: "steady\(refill)-\(source.rawValue)", source: source) }
            let page = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate)
            turns += try self.lanes(of: page.cards)
        }
        XCTAssertEqual(turns.count { $0 == 0 }, 5, "\(turns)")
    }

    /// A filter turned on and off again: the feed is looked for from the top, as the first time.
    func testAFilterTurnedOnAndOffFindsTheDeepLaneAgain() async throws {
        let lanes = try admitDeepLane(4)
        let budget = try smallWindows(cardLimit: 8)
        let box = ComposerPlanBox(try recipePlan(budget: budget))
        let context = try XCTUnwrap(box.current()).plan.context
        let composer = recipeComposer(box, try compiled(lanes), acquisition: OpenCatalogue(), openingCards: 3)
        for (step, edit) in ["a", "b", "a", "b"].enumerated() {
            box.store(try recipePlan(edit: edit, budget: budget))
            let page = try await composer.compose(context: context, reason: step == 0 ? .cold : .refresh, at: clockDate)
            let turns = try self.lanes(of: page.cards)
            XCTAssertEqual(turns.count, 3)
            XCTAssertTrue(zip(turns, turns.dropFirst()).allSatisfy { $0 != $1 }, "\(step): \(turns)")
        }
    }

    /// A source is turned off while the rest of a page waits: the page is chosen again, with the deep stories the
    /// first choice had.
    func testTheRestOfAPageThatIsDroppedIsFoundAgain() async throws {
        let lanes = try admitDeepLane(4)
        let plan = try recipePlan(budget: try smallWindows(cardLimit: 8))
        let off = SourcesOff(), media = MediaCalls()
        let composer = recipeComposer(
            ComposerPlanBox(plan), try compiled(lanes), acquisition: OpenCatalogue(), media: media, openingCards: 3,
            eligibility: FeedEligibilitySource { _ in { !off.contains($0.sourceKey) } }
        )
        let first = try await composer.compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        // One of the news that wait with the deep stories.
        while await media.asked.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let asked = await media.asked
        let waiting = asked[1]
        let names = try await database.read { db in
            try waiting.compactMap {
                try String.fetchOne(db, sql: """
                    SELECT source.editorial_key FROM selection_supply AS supply
                    JOIN source ON source.id = supply.source_id WHERE supply.origin_revision_id = ?
                    """, arguments: [$0.rawValue])
            }
        }
        off.insert(try sourceKey(try XCTUnwrap(names.first { $0.contains("lane1-") })))
        let next = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate).cards
        let turns = try self.lanes(of: first + next)
        XCTAssertGreaterThanOrEqual(turns.count, 8, "the page was chosen again: \(turns)")
        XCTAssertEqual(turns.count { $0 == 0 }, 4, "\(turns)")
    }

    private final class SourcesOff: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<EditorialSourceKey> = []
        func insert(_ key: EditorialSourceKey) { lock.withLock { _ = keys.insert(key) } }
        func contains(_ key: EditorialSourceKey) -> Bool { lock.withLock { keys.contains(key) } }
    }

    /// A story reposted by eight sources goes out once. The others leave no hole in the page, and no source meets
    /// itself where they were.
    func testRepostsLeaveNoHoleInThePage() async throws {
        let lanes = [LaneFixture(name: "All", share: 1, sources: 12, stories: 0)]
        try admitLanes(lanes)
        let ids = laneOfSource.keys.sorted { $0.rawValue < $1.rawValue }
        try admit([SelectionFeedObject(objectKey: "story", observedAt: SelectionInstant.offset(500))], source: ids[0])
        for index in 1..<8 {
            try admit([SelectionFeedObject(
                objectKey: "repost\(index)", observedAt: SelectionInstant.offset(500),
                relations: [(verb: "repostOf", target: "story")]
            )], source: ids[index])
        }
        for index in 8..<12 { try admitItems(6, prefix: "own\(index)", source: ids[index]) }
        let projections = projections(catalogKeys: [])
        let plan = compositionPlan(try resolver.resolve(try makePlan(
            budget: try makeBudget(cardLimit: 12, poolLimit: 96, providerQuota: 8), applySeen: false,
            repetition: try RepetitionPolicy(window: 48, limit: 1, allowsDistinctOccurrence: false),
            presetIdentity: "recipe"
        ), projections: projections), projections: projections)
        let page = try await recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
            .compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        XCTAssertEqual(page.count, 12)
        let sources = page.map(\.payload.origin.sourceID)
        for (left, right) in zip(sources, sources.dropFirst()) { XCTAssertNotEqual(left, right) }
        XCTAssertEqual(sources.count { ids[..<8].contains($0!) }, 1)
    }

    /// Another feed was read in between: the source right above is still the one of this feed.
    func testTheSourceRightAboveIsTheOneOfThisFeed() async throws {
        let lanes = [LaneFixture(name: "All", share: 1, sources: 2, stories: 6)]
        try admitLanes(lanes)
        let mine = try recipePlan(budget: try makeBudget(cardLimit: 2, poolLimit: 96, providerQuota: 8))
        let recipe = try compiled(lanes)
        let composer = recipeComposer(ComposerPlanBox(mine), recipe)
        let first = try await composer.compose(context: mine.plan.context, reason: .cold, at: clockDate).cards
        let above = try XCTUnwrap(first.last?.payload.origin.sourceID)
        let aboveKey = try sourceKey(laneSource(0, laneOfSource.keys.sorted { $0.rawValue < $1.rawValue }.firstIndex(of: above)!))
        let other = try recipePlan(scopeKey: "other", budget: try makeBudget(cardLimit: 1, poolLimit: 96, providerQuota: 8))
        let between = try await recipeComposer(
            ComposerPlanBox(other), recipe, eligibility: FeedEligibilitySource { _ in { $0.sourceKey != aboveKey } }
        ).compose(context: other.plan.context, reason: .cold, at: clockDate).cards
        XCTAssertNotEqual(between.first?.payload.origin.sourceID, above)
        let next = try await composer.compose(context: mine.plan.context, reason: .replenishment, at: clockDate).cards
        XCTAssertNotEqual(next.first?.payload.origin.sourceID, above)
    }

    /// Asked for once, for it costs what the app makes it cost.
    func testTheRecipeIsAskedForOnceInAComposition() async throws {
        try admitLanes(four)
        let box = ComposerPlanBox(try recipePlan())
        let context = try XCTUnwrap(box.current()).plan.context
        let asked = Judgements()
        let composer = recipeComposer(box, try compiled(four), acquisition: OpenCatalogue(), asked: asked)
        for (edit, reason) in [("a", FeedSessionCompositionReason.cold), ("b", .refresh), ("b", .replenishment)] {
            box.store(try recipePlan(edit: edit))
            _ = try await composer.compose(context: context, reason: reason, at: clockDate)
            XCTAssertEqual(asked.take(), 1, "\(reason)")
        }
    }

    /// Brings something of no use, over and over, for a second.
    private struct RestlessCatalogue: FeedCompositionAcquiring {
        let database: RuntimeDatabase
        func acquire(
            for plan: ResolvedFeedPlan, reason: FeedSessionCompositionReason, at: Date
        ) async -> AcquisitionRunSummary? {
            guard reason == .refresh else { return nil }
            for _ in 0..<50 {
                try? await database.write { try $0.execute(sql: "UPDATE supply_generation SET value = value + 1") }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }
    }

    /// While the network brings things that do not make a page, the whole supply is not searched at each of them.
    func testAWaitingPageDoesNotSearchAtEveryArrival() async throws {
        let lanes = [LaneFixture(name: "News", share: 1, sources: 3, stories: 1, isBroad: true)]
        try admitLanes(lanes)
        let box = ComposerPlanBox(try recipePlan())
        let context = try XCTUnwrap(box.current()).plan.context
        let judgements = Judgements()
        let composer = recipeComposer(
            box, try compiled(lanes), acquisition: RestlessCatalogue(database: database), judgements: judgements
        )
        _ = try await composer.compose(context: context, reason: .cold, at: clockDate)
        _ = judgements.take()
        box.store(try recipePlan(edit: "b"))
        let page = try await composer.compose(context: context, reason: .refresh, at: clockDate)
        XCTAssertEqual(page.cards.count, 3)
        XCTAssertLessThanOrEqual(judgements.take() / 3, 12, "one reading for each arrival would be fifty")
    }

    /// Two lanes down the supply, one of them never found: looking for it neither hides the other nor goes on forever.
    func testALaneThatIsAlwaysEmptyNeitherHoldsAPageNorIsLookedForForever() async throws {
        let lanes = [
            LaneFixture(name: "Never", share: 30, sources: 0, isBroad: true),
            LaneFixture(name: "Deep", share: 20, stories: 5, isBroad: true),
            LaneFixture(name: "News", share: 50, sources: 40, stories: 10, isBroad: true),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan(budget: try smallWindows())
        let judgements = Judgements()
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes), judgements: judgements)
        var published: [Int] = [], pages = 0, judged: [Int] = []
        while true {
            let page = try await composer.compose(
                context: plan.plan.context, reason: pages == 0 ? .cold : .replenishment, at: clockDate
            )
            pages += 1
            judged.append(judgements.take())
            published += try self.lanes(of: page.cards)
            if page.cards.isEmpty, !page.supplyRemains { break }
            guard pages < 80 else { return XCTFail("it never ends") }
        }
        XCTAssertEqual(published.count, 460, "everything there is was shown")
        XCTAssertLessThanOrEqual(try XCTUnwrap(judged.max()), 200, "four windows a page at most")
        XCTAssertLessThan(try XCTUnwrap(published.firstIndex(of: 1)), 60)
    }

    /// A lane found a little at a time, over several windows: what a page finds and does not use is found again, and
    /// looking for the other lane does not take the windows this one needs.
    func testNoStoryOfASparseLaneIsLeftBehind() async throws {
        let lanes = [
            LaneFixture(name: "Sparse", share: 40, sources: 30, stories: 0, isBroad: true),
            LaneFixture(name: "News", share: 60, sources: 30, stories: 0, isBroad: true),
        ]
        try admitLanes(lanes)
        let ids = Dictionary(uniqueKeysWithValues: laneOfSource.keys.sorted { $0.rawValue < $1.rawValue }.enumerated().map { ($0, $1) })
        for round in 0..<30 {
            try admitItems(round % 2 == 0 ? 8 : 2, prefix: "sparse\(round)", source: try XCTUnwrap(ids[round]))
            for source in 0..<10 {
                try admitItems(3, prefix: "news\(round)-\(source)", source: try XCTUnwrap(ids[30 + source * 3 + round % 3]))
            }
        }
        let plan = try recipePlan(budget: try smallWindows())
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        var published: [Int] = []
        for page in 0..<110 {
            let composition = try await composer.compose(
                context: plan.plan.context, reason: page == 0 ? .cold : .replenishment, at: clockDate
            )
            published += try self.lanes(of: composition.cards)
            if composition.cards.isEmpty, !composition.supplyRemains { break }
        }
        XCTAssertEqual(published.count { $0 == 0 }, 150)
        XCTAssertEqual(published.count { $0 == 1 }, 900)
        for start in 0...200 {
            XCTAssertEqual(Double(published[start..<(start + 100)].count { $0 == 0 }), 40, accuracy: 5)
        }
    }

    /// The page ends where one source would follow itself. The next one goes on with it, for nobody else is left.
    func testAShortPageIsNotTheEndOfTheFeed() async throws {
        let lanes = [
            LaneFixture(name: "Much", share: 50, sources: 1, stories: 10),
            LaneFixture(name: "Little", share: 50, sources: 1, stories: 2),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan()
        let composer = recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
        let first = try await composer.compose(context: plan.plan.context, reason: .cold, at: clockDate)
        XCTAssertLessThan(first.cards.count, 12)
        XCTAssertFalse(first.cards.isEmpty)
        XCTAssertTrue(first.supplyRemains)
        let second = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate)
        XCTAssertEqual(first.cards.count + second.cards.count, 12)
        let third = try await composer.compose(context: plan.plan.context, reason: .replenishment, at: clockDate)
        XCTAssertTrue(third.cards.isEmpty)
        XCTAssertFalse(third.supplyRemains, "and this is")
    }

    /// A lane of one source keeps its places in the page, whatever the provider quota is.
    func testTheQuotaDoesNotMoveTheTurnsOfALaneOfOneSource() async throws {
        let lanes = [
            LaneFixture(name: "One", share: 50, sources: 1, stories: 30), LaneFixture(name: "Many", share: 50),
        ]
        try admitLanes(lanes)
        let plan = try recipePlan(budget: try makeBudget(cardLimit: 24, poolLimit: 96, providerQuota: 3))
        let page = try await recipeComposer(ComposerPlanBox(plan), try compiled(lanes))
            .compose(context: plan.plan.context, reason: .cold, at: clockDate).cards
        XCTAssertEqual(try self.lanes(of: page), turns([0.5, 0.5], pages: [24]))
    }
}
