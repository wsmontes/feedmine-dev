import Synchronization
import XCTest
import Foundation
import GRDB
import FeedConnectorSyndication
import FeedDomain
import FeedRuntime
import FeedStorage
@testable import feedmine

/// The owner swap, observed end to end: a real HTTP answer becomes a feed the UI draws.
///
/// The chain under test is this slice's acceptance criterion, and every hop is a production type:
/// `URLSession` behind `PolicyEnforcingHTTPTransport` → `SyndicationAcquisitionSource` (the production
/// checkpoint/outcome bridge) → `SyndicationConnector` + `SyndicationTranslator` → `AcquisitionCoordinator`
/// → `AdmissionEngine` → the canonical projections → `SelectionEngine` → `PublicationCoordinator` →
/// `RuntimeFeedSessionComposer` → a `FeedSession` snapshot with cards.
///
/// Nothing here asserts wiring. It asserts what a consumer can observe: that the content is *visible to
/// Selection* (the membership claim's entire reason for existing — without it the supply row is
/// invisible to the eligibility predicate), that `origin_search` was projected, that the provider and
/// media claims survived Admission, that a second episode against a `304` admits nothing and proposes
/// nothing new, and that a card reaches the snapshot the screen draws.
///
/// It drives the session directly rather than `V2FullRuntime`, which needs a whole `FeedLoader` (OPML,
/// taxonomy, the legacy store) to state its plan; that composition is exercised by the app, not here.
///
/// The last two tests belong to the durable-user-action slice and are here for the same reason: the
/// harness is the only app-test fixture that publishes a *legitimate* runtime card (Admission validates
/// eligibility, so a card cannot simply be inserted), and the two halves of that slice's proof both need
/// one. They drive the session's own port and read back the legacy databases a relaunch reopens.
@MainActor
final class OwnerSwapAcquisitionTests: XCTestCase {
    private var directory: URL!
    private var database: RuntimeDatabase!
    private var stubSession: URLSession!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("owner-swap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try RuntimeDatabase(location: RuntimeDatabaseLocation(directory: directory))
        stubSession = Self.stubbedSession()
        StubURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        StubURLProtocol.reset()
        stubSession.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - The chain

    func testARealFetchBecomesASupplyRowSelectionCanSeeAndASnapshotTheUIShows() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))

        let refusalsBefore = LegacyAcquisitionGate.refusedRequestCount
        let harness = try makeHarness(endpoint: endpoint)
        await harness.session.start()
        await harness.session.drainPendingWork()

        // 1. The wire was read through the one policy-enforcing transport, by one owner.
        //
        //    The episode pulls a target *more than once*: `AcquisitionCoordinator`'s work-item loop keeps
        //    pulling until the item's observation budget is met or the frontier degrades — the live log
        //    for a cold launch reads `pulls=4 admitted=3`, and a refresh reads `pulls=2 admitted=2`. So
        //    "one request" was never the invariant, and asserting it made this test describe a runtime
        //    this codebase does not have (measured: requests=2, admitted=1, one row per canonical table,
        //    the extra pull answering as a duplicate with no canonical effect). The invariant that
        //    matters — and the one the acceptance criterion is about — is *one owner and one record*:
        //    every request goes to the one endpoint this target serves, and the canonical cardinalities
        //    below are all exactly 1.
        //
        //    Repeating the same endpoint inside a bounded, budgeted episode is not the double acquisition
        //    the owner swap exists to prevent: that is two *owners* drawing the same URL, which the model
        //    gate refuses and `LegacyAcquisitionGate.refusedRequestCount` counts.
        let requests = StubURLProtocol.requests()
        XCTAssertFalse(requests.isEmpty)
        XCTAssertEqual(
            Set(requests.compactMap { $0.url?.absoluteString }),
            [endpoint.absoluteString],
            "one target, one endpoint, one owner"
        )
        for request in requests {
            XCTAssertEqual(request.httpMethod, "GET")
        }

        // 2. Admission admitted the batch and projected the canonical content index.
        //
        //    The table is one row per *attempt* (`admission_batch.result` distinguishes an admitted
        //    batch from a refused or duplicate one), and the admitted count is deliberately not pinned to
        //    one: the episode pulls the target more than once, and the connector re-proposes the page it
        //    just fetched under a caught-up instruction — what it first called `makeCurrent` it now calls
        //    `duplicate` — which ADR-006 D2 makes a different batch. It is admitted, its observations
        //    replay, and the canon is untouched: the cardinalities below are all exactly 1, and that is
        //    the invariant. (Before §8.55 this second pull was a `batchConflict` — a refusal that ended
        //    the episode and committed nothing.)
        let admittedBatches: Int = try database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM admission_batch WHERE result = 'admitted'") ?? 0
        }
        let refusedBatches: Int = try database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM admission_batch WHERE result = 'batchConflict'") ?? 0
        }
        let batchShape: String = (try? describeBatches()) ?? "unreadable"
        let requestCount = StubURLProtocol.requests().count
        print("OWNER-SWAP-DIAG requests=\(requestCount) admitted=\(admittedBatches) rows=\(batchShape)")
        XCTAssertGreaterThanOrEqual(
            admittedBatches,
            1,
            "the fetch is admitted — requests=\(requestCount) rows=\(batchShape)"
        )
        XCTAssertEqual(refusedBatches, 0, "and nothing is refused — rows=\(batchShape)")
        XCTAssertEqual(try count("origin_search"), 1, "ingestion must populate the canonical index")
        XCTAssertEqual(try count("origin_record"), 1)

        // 3. The supply row is attributed to a source: without the membership the row exists but
        //    Selection's eligibility predicate cannot see it.
        let sources: [String] = try database.read { try String.fetchAll($0, sql: "SELECT source_id FROM selection_supply") }
        XCTAssertEqual(sources.count, 1)
        XCTAssertNotEqual(sources.first, "nil", "a supply row with no source enrolls nothing")

        // 4. Selection sees the candidate, with the claims that survived Admission.
        let page = try SelectionSupplyRepository().page(
            SupplyPageRequest(sourceSelection: [], after: nil, windowRows: 64),
            in: database
        )
        XCTAssertEqual(page.candidates.count, 1)
        XCTAssertEqual(
            page.candidates.first?.providerKey,
            ProviderStableKey(namespace: SyndicationNamespace.connector, providerKey: "https://example.test/"),
            "the attribution the channel declared must survive Admission"
        )
        XCTAssertEqual(page.candidates.first?.mediaRoles, [.audio], "the enclosure was classified from its MIME type")

        // 5. The composer published, and the session delivered a snapshot with the card in it.
        XCTAssertEqual(try count("published_card"), 1)
        let delivered = await harness.session.currentSnapshot()
        let snapshot = try XCTUnwrap(delivered)
        XCTAssertEqual(snapshot.cards.count, 1)
        let card = try XCTUnwrap(snapshot.cards.first)
        XCTAssertEqual(card.title, "First post")
        XCTAssertEqual(card.sourceTitle, "Example Channel")
        XCTAssertEqual(card.link?.absoluteString, "https://example.test/first")
        XCTAssertEqual(card.absoluteOrdinal, 0)
        XCTAssertEqual(snapshot.contextKey, harness.contextKey.canonicalSerialization)

        // 6. One acquisition, not two: one episode, one endpoint, one owner. The admitted-batch count is
        //    deliberately not pinned, for the reason step 2 records (§8.55) — what this step adds is that
        //    the owner drew the *one* endpoint, through *one* episode, and refused nothing.
        let ownerState = await harness.owner.state()
        XCTAssertEqual(ownerState.episodes, 1)
        XCTAssertGreaterThanOrEqual(ownerState.last?.admittedBatches ?? 0, 1)
        XCTAssertEqual(ownerState.last?.refusedBatches, 0, "a warm episode refuses nothing")
        XCTAssertEqual(
            LegacyAcquisitionGate.refusedRequestCount,
            refusalsBefore,
            "this harness never asks the legacy path, and the gate's counter is process-wide"
        )
    }

    func testASecondEpisodeAgainstA304AdmitsNothingAndProposesNothingNew() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let harness = try makeHarness(endpoint: endpoint)
        await harness.session.start()
        await harness.session.drainPendingWork()

        let before = try XCTUnwrap(
            AcquisitionTargetStore().snapshot(for: Self.targetID, in: database)
        )
        let admittedBefore: Int = try database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM admission_batch WHERE result = 'admitted'") ?? 0
        }

        // The endpoint now confirms the baseline the conditional request carries.
        StubURLProtocol.answer(status: 304, headers: ["ETag": "\"v1\""], body: Data())
        let second = await harness.coordinator.run(
            AcquisitionDemand(
                purpose: .bootstrap,
                holderID: "second-episode",
                deficit: SupplyDeficit(items: 24),
                deadline: Date().addingTimeInterval(20)
            ),
            catalogue: harness.catalogue,
            in: database
        )

        // `answer` resets the stub's log, so what is counted here is what this episode asked — one
        // conditional request, which is the whole point of the round trip.
        let requests = StubURLProtocol.requests()
        XCTAssertEqual(
            requests.count,
            1,
            "the second episode decided \(V2Acquisition.describe(second.stop)) with \(second.pulls) pull(s)"
        )
        XCTAssertEqual(
            requests.last?.value(forHTTPHeaderField: "If-None-Match"),
            "\"v1\"",
            "a 304 is only meaningful on the conditional request the checkpoint authorises"
        )
        XCTAssertEqual(second.admittedBatches, 0)
        XCTAssertEqual(second.pulls, 1)
        let admittedAfter: Int = try database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM admission_batch WHERE result = 'admitted'") ?? 0
        }
        XCTAssertEqual(admittedAfter, admittedBefore, "a 304 writes no admitted row")

        let after = try XCTUnwrap(AcquisitionTargetStore().snapshot(for: Self.targetID, in: database))
        XCTAssertEqual(after.checkpointRevision, before.checkpointRevision, "a 304 must not advance the checkpoint")
        XCTAssertEqual(after.checkpoint?.blob, before.checkpoint?.blob)
        XCTAssertEqual(try count("published_card"), 1, "an episode that admits nothing publishes nothing")
    }

    /// A second episode against an upstream that answers `200` with the same page is a replay, not a
    /// refusal.
    ///
    /// This is what a warm launch does, and it is the case the live log showed: `pulls=2 admitted=1
    /// stop=refused(batchConflict)` inside one episode, the same lease epoch, one deficit into the run.
    /// The connector re-fetches, the upstream is unchanged, and its own representation stamps have
    /// caught up — so what it first proposed as `makeCurrent` it now proposes as `duplicate`. That is a
    /// different body under the same lease, and the ledger key the connector built covered neither the
    /// instruction nor the lease: Admission answered `batchConflict`, a *refusal* that marks the target
    /// degraded, ends the episode and — the part that matters most — commits nothing. A checkpoint that
    /// never advances is why every launch re-fetched the same page unconditionally, forever.
    ///
    /// With the key covering the instruction as the digest does, the re-delivery is admitted, its
    /// observations replay without touching the canon, and the checkpoint advances — which is what lets
    /// the *next* launch see a `304`.
    func testASecondEpisodeAgainstAnUnchangedPageIsAReplayNotARefusal() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let harness = try makeHarness(endpoint: endpoint)
        await harness.session.start()
        await harness.session.drainPendingWork()
        XCTAssertEqual(try count("origin_record"), 1)

        // The next episodes, on the epoch the launch carries, with the same page upstream. The first of them
        // says "duplicate" where the launch said "make current", and that is committed once.
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        func anotherEpisode() async -> AcquisitionRunSummary {
            await harness.coordinator.run(
                AcquisitionDemand(
                    purpose: .bootstrap,
                    holderID: "another-episode",
                    deficit: SupplyDeficit(items: 24),
                    deadline: Date().addingTimeInterval(20)
                ),
                catalogue: harness.catalogue,
                in: database
            )
        }
        let redelivered = await anotherEpisode()
        XCTAssertEqual(redelivered.refusedBatches, 0)
        let before = try XCTUnwrap(AcquisitionTargetStore().snapshot(for: Self.targetID, in: database))
        let second = await anotherEpisode()

        if case .refused(let result) = second.stop {
            XCTFail("a re-delivery of unchanged content is not a refusal: \(result)")
        }
        XCTAssertEqual(second.refusedBatches, 0, "nothing was refused")
        XCTAssertEqual(try count("origin_record"), 1, "the canon is not duplicated")
        XCTAssertEqual(try count("origin_revision"), 1, "a re-delivery appends no revision")
        XCTAssertEqual(try count("published_card"), 1, "and publishes no second card")

        // The episode has nothing to commit — the content *and* the instruction are already known — so
        // it must not move the checkpoint either. What matters for the loop is the other half, asserted
        // at the top: it must not refuse. A refusal commits nothing *and* marks the target degraded, so
        // the connector's own validators never persist and the next launch re-fetches unconditionally.
        // Here the first episode already committed them, which is what makes the *next* fetch conditional.
        let after = try XCTUnwrap(AcquisitionTargetStore().snapshot(for: Self.targetID, in: database))
        XCTAssertEqual(
            after.checkpointRevision, before.checkpointRevision,
            "a replay is not a commit: the revision belongs to the batch that first carried the content"
        )
        XCTAssertNotNil(after.checkpoint, "the checkpoint the next launch resumes from is durable")
    }

    // MARK: - Durable user actions on a runtime card

    /// A bookmark taken on a runtime card is durable and reversible through the app's own bookmark
    /// surface.
    ///
    /// That surface is the legacy one (`FeedLoader.loadBookmarkedItems` → `FeedStore.bookmarkedItems` →
    /// `BookmarkStore.bookmarkedItems`), and it answers by joining `user.sqlite.bookmark_item.item_id` to
    /// `feedmine.sqlite.feed_item`. Neither database alone makes it answer: with no authority row the join
    /// has nothing to select, and with no content row it hydrates nothing. Both halves are asserted
    /// through that join, so removing either write fails this test.
    func testABookmarkOnARuntimeCardIsVisibleAndReversibleThroughTheBookmarkSurface() async throws {
        let container = try LegacyContainer(under: directory)
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let harness = try makeHarness(endpoint: endpoint, bookmarks: container.bookmarks)
        await harness.session.start()
        await harness.session.drainPendingWork()
        let published = await harness.session.currentSnapshot()
        let card = try XCTUnwrap(published?.cards.first)
        let link = try XCTUnwrap(card.link).absoluteString

        await harness.session.send(.toggleBookmark(cardID: card.id, wanted: true, operationID: "op-save"))
        await harness.session.drainPendingWork()

        // 1. The reader's own bookmark surface shows it, hydrated from content and not from the snapshot.
        let saved = try await container.bookmarks.bookmarkedItems()
        XCTAssertEqual(saved.count, 1, "a bookmark on a runtime card must reach the bookmark surface")
        let item = try XCTUnwrap(saved.first)
        XCTAssertEqual(item.title, card.title)
        XCTAssertEqual(item.url, link)
        XCTAssertEqual(item.sourceTitle, card.sourceTitle)
        XCTAssertEqual(item.sourceURL, endpoint.absoluteString)
        let hydration = try await container.bookmarks.hydration()
        XCTAssertEqual(hydration.items.map(\.id), [item.id])
        XCTAssertTrue(
            hydration.snapshotOnly.isEmpty,
            "the content row hydrated it; the snapshot stands in only when that row is gone"
        )

        // 2. The runtime's own projection and the durable alias agree with the authority.
        let projections = UserStateProjectionStore(database: harness.database)
        XCTAssertEqual(try projections.savedSubjects(), [item.id])
        let alias = try XCTUnwrap(
            try LegacyMappingStore().itemMapping(forLegacyItemID: item.id, in: harness.database),
            "a saved subject must resolve to canonical content (ADR-004 invariant 11)"
        )
        let cardRecord = try XCTUnwrap(try harness.repository.card(card.id))
        XCTAssertEqual(alias.record?.rawValue, cardRecord.payload.origin.originRecordID.rawValue)
        XCTAssertEqual(alias.revision?.rawValue, cardRecord.payload.origin.originRevisionID.rawValue)
        XCTAssertEqual(
            alias.confidence,
            .high,
            "the card froze an article link, so the legacy id is not a low-confidence fallback"
        )

        // 3. The session's own card carries the confirmed state.
        let afterSave = await harness.session.currentSnapshot()
        let confirmed = try XCTUnwrap(afterSave?.cards.first { $0.id == card.id })
        XCTAssertTrue(confirmed.isBookmarked)

        // 4. Reversible: the removal is absolute and takes the retention pin with it.
        await harness.session.send(.toggleBookmark(cardID: card.id, wanted: false, operationID: "op-unsave"))
        await harness.session.drainPendingWork()
        let afterRemoval = try await container.bookmarks.bookmarkedItems()
        let hydrationAfterRemoval = try await container.bookmarks.hydration()
        let stillSaved = try await container.bookmarks.isBookmarked(itemID: item.id)
        let pins = try await container.bookmarks.contentDB.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM bookmark_item")
        }
        XCTAssertTrue(afterRemoval.isEmpty)
        XCTAssertTrue(hydrationAfterRemoval.snapshotOnly.isEmpty)
        XCTAssertTrue(try projections.savedSubjects().isEmpty)
        XCTAssertFalse(stillSaved)
        XCTAssertEqual(pins, 0, "the legacy retention pin is removed with the bookmark")
        let removalSnapshot = await harness.session.currentSnapshot()
        XCTAssertFalse(try XCTUnwrap(removalSnapshot?.cards.first { $0.id == card.id }).isBookmarked)
    }

    /// One tap saves to the reader's own box; the lit bookmark takes the card out of every box; choosing a
    /// box files it there and nowhere else.
    func testSavingFollowsTheReadersBoxes() async throws {
        let container = try LegacyContainer(under: directory)
        let store = container.bookmarks
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let harness = try makeHarness(endpoint: endpoint, bookmarks: store)
        await harness.session.start()
        await harness.session.drainPendingWork()
        let current = await harness.session.currentSnapshot()
        let card = try XCTUnwrap(current?.cards.first).id
        let favorites = store.defaultListID()
        let later = try await store.createBookmarkList(name: "Later")
        let trips = try await store.createBookmarkList(name: "Trips")
        harness.boxes.preferred = { later }

        func boxes(after operation: String, wanted: Bool, in box: Int64? = nil) async throws -> [Int] {
            if let box { harness.boxes.choose(box, for: operation) }
            await harness.session.send(.toggleBookmark(cardID: card, wanted: wanted, operationID: operation))
            await harness.session.drainPendingWork()
            var counts: [Int] = []
            for box in [favorites, later, trips] { counts.append(try await store.bookmarkedItems(listID: box).count) }
            return counts
        }
        let tapped = try await boxes(after: "tap", wanted: true)
        XCTAssertEqual(tapped, [0, 1, 0])
        let filed = try await boxes(after: "file", wanted: true, in: trips)
        XCTAssertEqual(filed, [0, 1, 1])
        let filedAgain = try await boxes(after: "file-again", wanted: true, in: trips)
        XCTAssertEqual(filedAgain, [0, 1, 0], "the box it is already in lets go of it")
        _ = try await boxes(after: "file-back", wanted: true, in: trips)
        let untapped = try await boxes(after: "untap", wanted: false)
        XCTAssertEqual(untapped, [0, 0, 0])
    }

    /// The rollback half: a legacy relaunch hydrates the bookmark with its content.
    ///
    /// The relaunch is modelled the way it happens — new connections over the two files, and nothing
    /// carried over from the process that wrote them: no runtime database, no card id, no snapshot. What
    /// answers is the join build 17 performs. The fixture publishes two cards and the reader acts on one,
    /// so "nothing is written for content the reader did not act on" is measured rather than assumed.
    func testALegacyRelaunchHydratesABookmarkTakenOnARuntimeCard() async throws {
        let container = try LegacyContainer(under: directory)
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.twoItemRSS.utf8))
        let harness = try makeHarness(endpoint: endpoint, bookmarks: container.bookmarks)
        await harness.session.start()
        await harness.session.drainPendingWork()

        let published = await harness.session.currentSnapshot()
        let cards = try XCTUnwrap(published?.cards)
        XCTAssertEqual(cards.count, 2, "the fixture publishes two cards, so the negative below is not vacuous")
        let acted = try XCTUnwrap(cards.first)
        let actedLink = try XCTUnwrap(acted.link).absoluteString
        let actedDate = try XCTUnwrap(acted.publishedAt)

        await harness.session.send(.toggleBookmark(cardID: acted.id, wanted: true, operationID: "op-save"))
        await harness.session.drainPendingWork()

        // Only the acted-on card gets a legacy row: the projection is not an eager mirror of the feed.
        let projected = try await container.bookmarks.contentDB.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM feed_item")
        }
        XCTAssertEqual(projected, 1, "the untouched card must leave the legacy database alone")

        // A relaunch: new connections over the same two files, and no runtime database to consult.
        let relaunched = try container.relaunched()
        let hydrated = try await relaunched.bookmarkedItems()
        XCTAssertEqual(hydrated.count, 1)
        let saved = try XCTUnwrap(hydrated.first)
        XCTAssertEqual(saved.title, acted.title)
        XCTAssertEqual(saved.url, actedLink)
        XCTAssertEqual(saved.sourceTitle, acted.sourceTitle)
        XCTAssertEqual(saved.excerpt, acted.subtitle ?? "", "the excerpt is the text the card froze")
        XCTAssertEqual(saved.publishedAt, actedDate)
        let markedBookmarked = try await relaunched.isBookmarked(itemID: saved.id)
        XCTAssertTrue(markedBookmarked)

        // The subject the runtime wrote is the one the authority holds, and it is not a runtime id: the
        // display id the presentation synthesizes (`card:<cardID>`) is a row nothing can hydrate.
        let subjects = try await container.bookmarks.userDB.read {
            try String.fetchAll($0, sql: "SELECT item_id FROM bookmark_item")
        }
        XCTAssertEqual(subjects, [saved.id])
        XCTAssertNotEqual(saved.id, "card:\(acted.id)")

        // The pin the legacy retention pass consults, so a relaunch does not have to beat the GC to see it.
        let pins = try await container.bookmarks.contentDB.read {
            try String.fetchAll($0, sql: "SELECT item_id FROM bookmark_item")
        }
        XCTAssertEqual(pins, [saved.id])
    }

    /// A box's plan states its list, and the unboxed feed states no selection at all.
    ///
    /// This is the app half of the screen step §2.5 ordered: the box is a *selection* of the same screen,
    /// its cards are the saved subjects filed under that list, and the plan is where that is declared —
    /// the runtime's selection reads it (`SubjectSelection`, `baseline.md` §8.59) and the same key spells
    /// the list that the save path files (`UserStateBridge.listKey(for:)`, §8.60). A plan that stated a
    /// list for the unboxed feed would compose the whole saved set under the feed's title.
    func testABookmarkBoxStatesItsListAndTheUnboxedFeedStatesNothing() throws {
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        let contexts = SurfaceContextAdapters()

        XCTAssertNil(
            contexts.mainFeedInputs(loader: loader).subjectSelection,
            "the ordinary feed selects on its sources and on nothing else"
        )

        store.selectedBookmarkListID = 7
        XCTAssertEqual(
            contexts.mainFeedInputs(loader: loader).subjectSelection,
            .savedSubjects(kind: .bookmark, listKey: UserStateBridge.listKey(for: 7)),
            "the box's plan names the list in the one spelling the save path uses"
        )
        XCTAssertEqual(
            contexts.mainFeedInputs(loader: loader).scopeKey,
            "preset=\(loader.activePreset.cacheKey)|box=7",
            "and the key carries the box, so the plan and the selection cannot disagree"
        )
    }

    /// A bookmark files its list membership, and the launch pass restores one that is missing.
    ///
    /// A box's content is its list's membership (`baseline.md` §8.59), and the projection that answers
    /// the runtime's selection is written by the same port that writes the whole-set projection. The
    /// second half is the reason the pass exists: a card saved before this projection existed has no
    /// membership row, and its box would show only what was saved since — a wrong page rather than a
    /// missing one.
    func testABookmarkFilesItsListMembershipAndTheLaunchPassRestoresAMissingOne() async throws {
        let container = try LegacyContainer(under: directory)
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.twoItemRSS.utf8))
        let harness = try makeHarness(endpoint: endpoint, bookmarks: container.bookmarks)
        await harness.session.start()
        await harness.session.drainPendingWork()
        let delivered = await harness.session.currentSnapshot()
        let cards = try XCTUnwrap(delivered?.cards)
        XCTAssertEqual(cards.count, 2, "the fixture publishes two cards, so the negative below is not vacuous")

        // Both saved through the runtime, which is the path this test is about.
        for (index, card) in cards.enumerated() {
            await harness.session.send(
                .toggleBookmark(cardID: card.id, wanted: true, operationID: "op-save-\(index)")
            )
        }
        await harness.session.drainPendingWork()

        let defaultListID = await container.bookmarks.defaultListID()
        let listKey = UserStateBridge.listKey(for: defaultListID)
        let projections = UserStateProjectionStore(database: harness.database)
        let subjects = try projections.savedSubjects(kind: .bookmark).sorted()
        XCTAssertEqual(subjects.count, 2)
        for subject in subjects {
            let membership = try XCTUnwrap(
                try projections.listMembership(listKey: listKey, subjectID: subject),
                "a save through the runtime files the card into the list the store chose"
            )
            XCTAssertTrue(membership.wanted)
        }

        // One membership removed, which is what a save predating the projection looks like: the
        // authority and the whole-set projection still hold it.
        let removed = try XCTUnwrap(subjects.first)
        let bridge = UserStateBridge(bookmarks: container.bookmarks, projections: projections)
        try harness.database.write { database in
            try database.execute(
                sql: "DELETE FROM user_list_membership WHERE list_key = ? AND subject_id = ?",
                arguments: [listKey, removed]
            )
        }
        XCTAssertNil(try projections.listMembership(listKey: listKey, subjectID: removed))

        let report = await bridge.reconcileListMemberships()
        XCTAssertGreaterThanOrEqual(report.applied, 1, "the pass restores the missing membership")
        XCTAssertEqual(report.failed, 0)
        let restored = try XCTUnwrap(try projections.listMembership(listKey: listKey, subjectID: removed))
        XCTAssertTrue(restored.wanted)
        XCTAssertNotNil(try projections.projection(kind: .bookmark, subjectID: removed))

        // Idempotent: a second pass has nothing to do, because the operation id it keys on is the same.
        let again = await bridge.reconcileListMemberships()
        XCTAssertEqual(again.applied, 0, "a membership the pass already projected is not written twice")
        XCTAssertEqual(again.failed, 0)
    }

    /// An open on a runtime card becomes the runtime's own durable read state, through the same port a
    /// bookmark travels — and never under the display id.
    ///
    /// Every assertion is stored state: the runtime's projection of the read intent (keyed by the legacy
    /// subject the port derives), the `read` fact under the operation id ADR-007 D7 keys it by,
    /// `history_projection.read_at_ms` for that card and scope, the card the session publishes, and the row
    /// the reader's click history shows.
    func testAnOpenOnARuntimeCardIsDurablyReadInsideTheRuntimeAndNeverUnderItsDisplayID() async throws {
        let container = try LegacyContainer(under: directory)
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let harness = try makeHarness(endpoint: endpoint, bookmarks: container.bookmarks)
        await harness.session.start()
        await harness.session.drainPendingWork()
        let published = await harness.session.currentSnapshot()
        let card = try XCTUnwrap(published?.cards.first)

        await harness.session.send(.opened(cardID: card.id, operationID: "op-read"))
        await harness.session.drainPendingWork()

        // 1. The session's own card carries the confirmed state, which is what the screen draws.
        let afterOpen = await harness.session.currentSnapshot()
        XCTAssertTrue(
            try XCTUnwrap(afterOpen?.cards.first { $0.id == card.id }).isRead,
            "the card the session publishes is the one the port confirmed as read"
        )

        // 2. The runtime's own projection of the read intent, under the durable subject — never the
        //    display id the presentation synthesizes (`card:<cardID>`), which names no row anywhere.
        let projections = UserStateProjectionStore(database: harness.database)
        let subjects = try projections.savedSubjects(kind: .read)
        let subject = try XCTUnwrap(subjects.first, "the read reaches the runtime's own projection")
        XCTAssertEqual(subjects.count, 1)
        XCTAssertNotEqual(subject, "card:\(card.id)")
        let projection = try XCTUnwrap(try projections.projection(kind: .read, subjectID: subject))
        XCTAssertTrue(projection.wanted)
        XCTAssertEqual(projection.lastOperationID, "op-read")

        let scope = await harness.session.currentState().historyScope
        let edition = try XCTUnwrap(published?.editionID)
        await harness.session.teardown()

        // 3. The `read` fact, keyed by the operation that owns it, and the history projection it folds
        //    into for that card and scope.
        let facts = ExposureFactStore(database: harness.database)
        let read = try XCTUnwrap(try facts.fact(forKey: ExposureFact.key(
            type: .read,
            editionID: edition,
            cardID: card.id,
            scope: scope,
            visitOrdinal: 0,
            direction: nil,
            userStateOperationID: "op-read"
        )))
        XCTAssertEqual(read.eventType, .read)
        XCTAssertEqual(read.userStateOperationID, "op-read")
        let history = try XCTUnwrap(
            try HistoryProjectionStore(database: harness.database).projection(scope: scope, cardID: card.id)
        )
        XCTAssertNotNil(history.readAtMs, "read_at_ms is the read state a reader comes back to")
        XCTAssertNil(history.readClearedAtMs)

        // 4. "Last clicked" reads the content database: the opened post is there, once, with what it needs
        //    to be shown and played again.
        let rows = try await container.bookmarks.contentDB.read {
            try Row.fetchAll($0, sql: "SELECT * FROM feed_item")
        }
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(row["id"], subject)
        XCTAssertEqual(row["title"], "First post")
        XCTAssertEqual(row["is_read"], true)
        XCTAssertNotNil(row["clicked_at"] as Int?)
        XCTAssertEqual(row["audio_url"], "https://example.test/episode.mp3")
    }

    // MARK: - The local content search

    /// The local content search reads the canonical index and returns what Admission admitted.
    ///
    /// This is PR-14's clause two end to end: a real HTTP answer becomes a canonical record, Admission
    /// projects it into `origin_search`, and the app's own search path — `FeedStore.search` →
    /// `SearchEngine.unifiedSearch` → `CanonicalContentSearch` — answers with that record's title,
    /// address, source and media. Every assertion below is a fact about the admitted content, not about
    /// wiring: the canonical record is the only content in either database, so a result can only have
    /// come from the runtime's index.
    ///
    /// The index is read through the same installation the `v2Full` composition performs
    /// (`FeedStore.useCanonicalContentSearch`), because the mode decision — which index a launch reads —
    /// is what `SurfacePlanMigrationTests` pins directly.
    func testTheLocalContentSearchReturnsTheAdmittedCanonicalContent() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let harness = try makeHarness(endpoint: endpoint)
        await harness.session.start()
        await harness.session.drainPendingWork()

        // Precondition from the database rather than from the search: admission indexed one record.
        XCTAssertEqual(try count("origin_search"), 1)

        let store = try FeedStore(inMemory: true)
        store.registry.sources = [FeedSource(
            title: "Example Channel",
            url: endpoint.absoluteString,
            category: "News",
            region: "global",
            mediaKind: .text,
            language: "en"
        )]
        store.useCanonicalContentSearch(
            CanonicalContentSearch(database: database, registry: store.registry)
        )

        store.search("First", includeSources: false, includeContents: true, demandOnlineContent: false)
        await waitForSearch(store)

        let items = store.unifiedSearchResults.localItems
        XCTAssertEqual(items.count, 1, "the admitted record is the only content in either database")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.title, "First post")
        XCTAssertEqual(item.url, "https://example.test/first")
        XCTAssertEqual(item.sourceURL, endpoint.absoluteString)
        XCTAssertEqual(item.sourceTitle, "Example Channel")
        XCTAssertEqual(item.audioURL, "https://example.test/episode.mp3")
        XCTAssertEqual(item.id, CanonicalContentSearch.canonicalItemIDPrefix + "1")
        XCTAssertFalse(store.activeSearchDemandsOnlineContent, "a local index answer is not a network demand")
        XCTAssertEqual(store.sourceDemandCounters.demands, 0)

        // Opened from here, it is in what the reader read: only the engine had it until now.
        store.markAsClicked(item)
        var opened: [FeedItem] = []
        for _ in 0..<200 where opened.isEmpty {
            opened = await store.openedItems(limit: 5)
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(opened.map(\.title), ["First post"])
        XCTAssertEqual(opened.map(\.id), [CanonicalContentSearch.durable(item).id], "under the id its card has")
        XCTAssertEqual(opened.first?.audioURL, item.audioURL)

        store.search("First post", includeSources: false, includeContents: true, demandOnlineContent: false)
        await waitForSearch(store)
        XCTAssertEqual(store.unifiedSearchResults.localItems.map(\.isRead), [true], "once, and as read")
    }

    // MARK: - The catalogue bridge

    /// The `legacy_source_map` row the acquiring composition is the only writer of (ADR-003 D18), with
    /// the catalogue's own compact id as its key.
    ///
    /// The id is asserted by value, not by the row's existence: `catalog_source_id` is what D2's only
    /// translation (`LegacySourceMap.runtimeSource(forCatalogSource:)`) looks a runtime source up by, so
    /// a row written with any placeholder is a row that cannot resolve. Before the fix this test failed
    /// with no row at all — the composition wrote the catalogue's `none` (0), the table's
    /// `catalog_source_id > 0` check refused it, and the `try?` discarded the refusal.
    func testAProductionAdmissionWritesTheCatalogueSourceBridgeRow() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let source = FeedSource(
            title: "Example Channel",
            url: endpoint.absoluteString,
            category: "News",
            region: "global"
        )

        // The production owner and the production descriptors, exactly as `v2Full` composes them.
        let clock = SystemEditorialClock()
        let acquisition = V2Acquisition(
            database: database,
            transport: PolicyEnforcingHTTPTransport(session: stubSession),
            clock: clock
        )
        let watched = await acquisition.watch(V2AcquisitionSourceDescriptor.descriptors(for: [source]))
        XCTAssertEqual(watched.watched, 1, "the composition refused the source: \(watched.refused)")

        let plan = try resolvedMainPlan(clock: clock)
        let acquired = await acquisition.acquire(for: plan, reason: .cold, at: Date())
        let summary = try XCTUnwrap(acquired, "the composition acquired no episode")
        XCTAssertGreaterThanOrEqual(
            summary.admittedBatches,
            1,
            "the fixture must admit for this proof to be about admitted content: stop=\(V2Acquisition.describe(summary.stop))"
        )
        XCTAssertEqual(summary.refusedBatches, 0, "nothing may be refused here: \(V2Acquisition.describe(summary.stop))")
        XCTAssertEqual(try count("origin_record"), 1)

        // The catalogue's own compact id for the key: the value `SQLiteCatalogStore` inserts as
        // `catalog_source.id`, from the same normalized key the descriptor carries.
        let catalogSourceID = CatalogIdentity.sourceID(for: SourceKey(source.id))
        let row = try XCTUnwrap(try database.read { database in
            try Row.fetchOne(database, sql: """
                SELECT catalog_source_key, catalog_source_id, canonicalization_version,
                       runtime_source_id, legacy_url
                FROM legacy_source_map
                """)
        })
        XCTAssertEqual(row["catalog_source_key"] as String, source.id)
        XCTAssertEqual(
            row["catalog_source_id"] as Int64,
            Int64(catalogSourceID.rawValue),
            "the row must be keyed by the catalogue's compact id (\(catalogSourceID.rawValue)), not by a placeholder"
        )
        XCTAssertEqual(
            row["canonicalization_version"] as Int64,
            Int64(LegacySourceMapper.defaultCanonicalizationVersion)
        )
        XCTAssertEqual(row["legacy_url"] as String, source.id)

        // And it resolves: the catalogue id reaches the `source` row the composition allocated, through
        // the persisted mapping and not through any derivation (ADR-003 D2).
        let sourceRowID: Int64 = try database.read { database in
            try Int64.fetchOne(
                database,
                sql: "SELECT id FROM source WHERE editorial_key = ?",
                arguments: [source.id]
            ) ?? 0
        }
        XCTAssertGreaterThan(sourceRowID, 0, "the composition resolves a runtime source before it writes the bridge")
        XCTAssertEqual(row["runtime_source_id"] as Int64, sourceRowID)
        let mapping = try XCTUnwrap(try LegacyMappingStore().sourceMapping(
            for: LegacySourceMapper.editorialKey(for: LegacySourceMapper.catalogIdentity(
                key: source.id,
                normalizedURL: source.id,
                compactID: CatalogSourceID(catalogSourceID.rawValue)
            )),
            in: database
        ))
        XCTAssertEqual(
            try LegacySourceMap([mapping]).runtimeSource(
                forCatalogSource: CatalogSourceID(catalogSourceID.rawValue),
                canonicalizationVersion: LegacySourceMapper.defaultCanonicalizationVersion
            ),
            try FeedDomain.SourceID(UInt64(sourceRowID))
        )
    }

    /// One channel with `count` items, so a page and a refill both have something to publish.
    private static func rss(items count: Int) -> String {
        let entries = (0..<count).map { index in
            """
                <item>
                  <title>Post \(index)</title>
                  <link>https://example.test/post-\(index)</link>
                  <guid isPermaLink="false">post-\(index)</guid>
                  <pubDate>Mon, 15 Sep 2026 10:00:00 GMT</pubDate>
                  <description>An excerpt \(index)</description>
                </item>
            """
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
          <title>Example Channel</title>
          <link>https://example.test/</link>
          <description>A channel</description>
        \(entries)
        </channel></rss>
        """
    }

    /// Future supply is produced by the *pressure owner*, not by a heuristic in the session.
    ///
    /// The runway reads where the reader is, decides the runway is short (the reader is at the
    /// materialized tail), and asks the session for one bounded refill — which appends a segment to the
    /// edition the reader is already on. The session's own exhaustion heuristic is off whenever an owner
    /// is composed, so a second segment here can only come from the owner's decision (contract §6: "Main
    /// Feed future-supply pressure → Runtime V2 runway/demand").
    func testTheSupplyPressureOwnerAsksForTheRefillThatGrowsTheEdition() async throws {
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss(items: 30).utf8))
        let clock = SystemEditorialClock()
        let plan = try resolvedMainPlan(region: "", clock: clock)
        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let acquisition = V2Acquisition(database: database, transport: transport, clock: clock)
        let full = V2FullRuntime(
            database: database,
            acquisition: acquisition,
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        let surface = FeedSurfaceContext(
            plan: plan,
            editionID: try EditionID(1)
        )
        await full.start(
            plan: surface,
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: UnusedUserActions(),
            onSnapshot: { _, _ in }
        )
        let source = Self.source(url: "https://feeds.example.test/tech.xml")
        await full.watch(descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [source])) { _ in }

        let repository = PublicationRepository(database: database)
        let first = try XCTUnwrap(try repository.activeEdition(for: plan.context))
        let firstTail = first.tail.absoluteOrdinal
        XCTAssertEqual(firstTail, 4, "a page opens on its first cards, and the rest of it follows")
        XCTAssertEqual(try repository.segments(in: first.editionID).count, 1)

        // The reader is at the materialized tail. That is the whole signal the owner gets.
        let published = await full.currentSnapshot()
        let lastVisible = try XCTUnwrap(published?.cards.last?.absoluteOrdinal)
        await full.viewportChanged(
            firstVisibleOrdinal: lastVisible,
            lastVisibleOrdinal: lastVisible,
            anchor: nil
        )

        // The refill is the owner's own asynchronous work.
        var status = await full.runwayStatus()
        let scheduled = Date().addingTimeInterval(3)
        while (status?.counters.scheduledRefills ?? 0) == 0, Date() < scheduled {
            try? await Task.sleep(for: .milliseconds(20))
            status = await full.runwayStatus()
        }
        XCTAssertGreaterThanOrEqual(
            status?.counters.scheduledRefills ?? 0,
            1,
            "the owner asked for a refill: \(String(describing: status?.decision))"
        )

        // And what it asked for is what happened: a second segment on the same edition.
        var grown = try XCTUnwrap(try repository.activeEdition(for: plan.context))
        var after = await full.runwayStatus()
        var refills = await full.currentStatistics()
        let deadline = Date().addingTimeInterval(3)
        while grown.tail.absoluteOrdinal <= firstTail, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            grown = try XCTUnwrap(try repository.activeEdition(for: plan.context))
            after = await full.runwayStatus()
            refills = await full.currentStatistics()
        }
        XCTAssertEqual(grown.editionID, first.editionID, "a refill appends; it does not replace the edition")
        XCTAssertGreaterThan(
            grown.tail.absoluteOrdinal,
            firstTail,
            "the owner's refill produced supply: tail=\(String(describing: after?.tail)) decision=\(String(describing: after?.decision)) refillsPublished=\(refills?.supplyRefillsPublished ?? -1) refillsEmpty=\(refills?.supplyRefillsEmpty ?? -1)"
        )
        XCTAssertEqual(try repository.segments(in: first.editionID).count, 2)

        // The owner records the refill when its task completes, which is a turn after the commit it caused.
        var settled = await full.runwayStatus()
        let checkpointDeadline = Date().addingTimeInterval(2)
        while (settled?.tail.nextOrdinal ?? 0) < grown.tail.absoluteOrdinal + 1, Date() < checkpointDeadline {
            try? await Task.sleep(for: .milliseconds(20))
            settled = await full.runwayStatus()
        }
        XCTAssertEqual(
            settled?.tail.nextOrdinal,
            grown.tail.absoluteOrdinal + 1,
            "the owner's checkpoint moved with the edition it grew: \(String(describing: settled?.tail))"
        )
        await full.teardown()
    }

    /// A slow feed does not cost its cards their pictures.
    ///
    /// The time a page allows for pictures is counted from when it starts fetching them. Counted from the
    /// start of the composition, a feed that took longer than that to answer left none, and the card kept
    /// the stand-in artwork for good (seen on the reader's iPhone, 2026-12-22: a page saved after 8.6 s
    /// lost four pictures of four).
    /// The waiting screen has something to say: each answer is told as it comes, with what it brought.
    func testEachSourcesAnswerIsReportedAsItArrives() async throws {
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss(items: 3).utf8))
        let clock = SystemEditorialClock()
        let acquisition = V2Acquisition(
            database: database, transport: PolicyEnforcingHTTPTransport(session: stubSession), clock: clock
        )
        let (stream, told) = AsyncStream.makeStream(of: FeedArrival.self)
        await acquisition.reportArrivals { told.yield($0) }
        _ = await acquisition.watch(
            V2AcquisitionSourceDescriptor.descriptors(for: [Self.source(url: "https://feeds.example.test/told.xml")])
        )
        _ = await acquisition.acquire(for: try resolvedMainPlan(region: "", clock: clock), reason: .cold, at: clock.now)
        told.finish()
        var arrivals = FeedArrivals()
        for await arrival in stream { arrivals.add(arrival) }
        XCTAssertEqual(arrivals.items, 3)
        XCTAssertEqual(arrivals.latest.map(\.title), ["Legacy"])
    }

    /// What a search or a source page downloads is stored for the feed too: its latest twenty stories, without a
    /// second request and without joining what the feed watches.
    func testWhatASearchDownloadsIsStoredForTheFeed() async throws {
        StubURLProtocol.answer(status: 500, headers: [:], body: Data())
        let clock = SystemEditorialClock()
        let acquisition = V2Acquisition(
            database: database, transport: PolicyEnforcingHTTPTransport(session: stubSession), clock: clock
        )
        let answer = FeedAnswer(
            source: Self.source(url: "https://feeds.example.test/searched.xml"),
            body: Data(Self.rss(items: 150).utf8), etag: "\"v1\"", lastModified: nil
        )
        let kept = await acquisition.keep(answer)
        XCTAssertEqual(kept, 20)
        XCTAssertEqual(try count("origin_record"), 20)
        XCTAssertEqual(try count("origin_search"), 20)
        let longestKey = try database.read { db in
            try Int.fetchOne(db, sql: "SELECT MAX(LENGTH(batch_id)) FROM connector_evidence")
        }
        XCTAssertLessThan(try XCTUnwrap(longestKey), 300, "every evidence row repeats the key of its batch")
    }

    func testASlowFeedStillPublishesItsPicture() async throws {
        let clock = AdvancingClock()
        let shown = try await publishedPicture(["https://images.example.test/a.png"], clock: clock) { request in
            guard request.url?.pathExtension == "png" else { clock.advance(8); return nil }
            return Self.picture(width: 640)
        }
        XCTAssertEqual(shown, 640, "the picture was reachable, so the card shows it")
    }

    /// The feed names a thumbnail and the site has the whole picture beside it: the card shows the picture.
    func testACardShowsTheLargerPictureWhenTheSiteHasOne() async throws {
        let shown = try await publishedPicture(["https://images.example.test/a-300x169.png"]) { request in
            Self.picture(width: request.url?.lastPathComponent == "a.png" ? 1280 : 300)
        }
        XCTAssertEqual(shown, 1280)
    }

    func testACardKeepsTheDeclaredPictureWhenThereIsNoLargerOne() async throws {
        let shown = try await publishedPicture(["https://images.example.test/a-300x169.png"]) { request in
            request.url?.lastPathComponent == "a.png" ? nil : Self.picture(width: 300)
        }
        XCTAssertEqual(shown, 300)
    }

    /// A site's 30-point logo was stretched over the whole card.
    func testAnIconIsNotShownAsTheCardsPicture() async throws {
        let icon = try await publishedPicture(["https://images.example.test/logo.png"]) { _ in Self.picture(width: 30) }
        XCTAssertNil(icon)
    }

    func testASmallPhotoIsStillAPhoto() async throws {
        let small = try await publishedPicture(["https://images.example.test/b.png"]) { _ in Self.picture(width: 120) }
        XCTAssertEqual(small, 120)
    }

    /// A feed that lists one photo in several sizes says how wide each is.
    func testTheWidestDeclaredPictureIsTheOneShown() async throws {
        let shown = try await publishedPicture(
            ["https://images.example.test/s.png", "https://images.example.test/l.png"], widths: [140, 1024]
        ) { Self.picture(width: $0.url?.lastPathComponent == "l.png" ? 1024 : 140) }
        XCTAssertEqual(shown, 1024)
    }

    private nonisolated static func picture(width: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: (width * 9 / 16).rounded())
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Publishes one item that declares `pictures` and answers the width of the one its card shows. The
    /// site answers a picture's address with `site`, and 404 where that is nil.
    private func publishedPicture(
        _ pictures: [String], widths: [Int] = [], clock: any EditorialClock = SystemEditorialClock(),
        site: @escaping @Sendable (URLRequest) -> Data?
    ) async throws -> Int? {
        let media: [String] = pictures.enumerated().map { index, address in
            let width = index < widths.count ? " width=\"\(widths[index])\"" : ""
            return "<media:content url=\"\(address)\" medium=\"image\"\(width)/>"
        }
        let feed = Self.rss(items: 1)
            .replacingOccurrences(of: "</item>", with: media.joined(separator: "") + "</item>")
            .replacingOccurrences(
                of: "<rss version=\"2.0\">",
                with: "<rss version=\"2.0\" xmlns:media=\"http://search.yahoo.com/mrss/\">"
            )
        StubURLProtocol.answer { request in
            let answer = site(request)
            if request.url?.pathExtension == "xml" { return (200, ["Content-Type": "application/rss+xml"], Data(feed.utf8)) }
            return (answer == nil ? 404 : 200, ["Content-Type": "image/png"], answer ?? Data())
        }
        let plan = try resolvedMainPlan(region: "", clock: clock)
        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let full = V2FullRuntime(
            database: database,
            acquisition: V2Acquisition(database: database, transport: transport, clock: clock),
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        await full.start(
            plan: FeedSurfaceContext(
                plan: plan,
                editionID: try EditionID(1)
            ),
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: UnusedUserActions(),
            onSnapshot: { _, _ in }
        )
        let source = Self.source(url: "https://feeds.example.test/pictures.xml")
        await full.watch(descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [source])) { _ in }

        let repository = PublicationRepository(database: database)
        let edition = try XCTUnwrap(try repository.activeEdition(for: plan.context))
        let card = try XCTUnwrap(try repository.cards(in: edition.editionID, fromOrdinal: 0, limit: 1).first)
        await full.teardown()
        return card.payload.media.shown?.pixelWidth
    }

    /// A background demand is served by the launch's runtime.
    ///
    /// One bounded `backgroundMaintenance` episode of the *same* acquisition owner the foreground uses,
    /// admitted by the same engine, reported in the scheduler's own terms. No second engine and no special
    /// background fetch path (contract I-9, P1.1) — and the evidence is content: the demand admits supply
    /// the foreground had not reached yet, from the sources its catalogue walk had not consulted.
    func testABackgroundDemandIsServedByTheRuntimeOwner() async throws {
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss(items: 3).utf8))
        let clock = SystemEditorialClock()
        let plan = try resolvedMainPlan(region: "", clock: clock)
        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let acquisition = V2Acquisition(database: database, transport: transport, clock: clock)
        let full = V2FullRuntime(
            database: database,
            acquisition: acquisition,
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        let surface = FeedSurfaceContext(
            plan: plan,
            editionID: try EditionID(1)
        )
        await full.start(
            plan: surface,
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: UnusedUserActions(),
            onSnapshot: { _, _ in }
        )
        // Twelve sources, so the launch's window and the background demand's window are different ones.
        let sources = (0..<12).map { index in
            Self.source(url: "https://feeds.example.test/background-\(index).xml")
        }
        await full.watch(descriptors: V2AcquisitionSourceDescriptor.descriptors(for: sources)) { _ in }
        let foreground = await acquisition.currentCounters()
        XCTAssertGreaterThan(foreground.admittedObservations, 0, "the foreground published from its window")

        let report = await full.runBackgroundMaintenance(BackgroundRefreshDemand(
            sourceLimit: 4,
            maxConcurrency: 2,
            deadline: .seconds(10),
            appliedSignals: []
        ))

        XCTAssertGreaterThan(report.committed, 0, "the runtime owner committed a batch")
        XCTAssertGreaterThan(report.newItems, 0, "and the items it fetched are canonical supply")
        XCTAssertGreaterThan(report.led, 0, "led, not shared: this owner holds no cross-demand ledger")
        XCTAssertEqual(report.shared, 0)
        XCTAssertFalse(report.cancelled)

        let counters = await acquisition.currentCounters()
        XCTAssertEqual(counters.episodes, 2, "the launch's episode and the background one")
        XCTAssertGreaterThan(
            counters.admittedObservations,
            foreground.admittedObservations,
            "the demand admitted through the same engine the foreground reads"
        )
        await full.teardown()
    }

    /// An editorial change reaches the live session.
    ///
    /// The reader's filters are inputs of one context, not a new context: `planReplaced` gives the running
    /// session a new plan, and the session composes a successor edition under the new revision. The
    /// edition the reader was on stays in the log, and exactly one edition is visible (contract P0.4, I-7;
    /// the A→B→A half of the same rule is proven where the walk state is decided, in
    /// `RuntimeFeedSessionComposerTests`).
    func testAnEditorialChangeComposesASuccessorUnderTheNewRevision() async throws {
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let clock = SystemEditorialClock()
        let planA = try resolvedMainPlan(region: "", clock: clock)
        let planB = try resolvedMainPlan(region: "br", clock: clock)
        XCTAssertEqual(planB.context, planA.context, "a filter is an input of one context")
        XCTAssertNotEqual(
            planB.editorialRevision,
            planA.editorialRevision,
            "and an editorial input, so the revision moves"
        )

        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let acquisition = V2Acquisition(database: database, transport: transport, clock: clock)
        let full = V2FullRuntime(
            database: database,
            acquisition: acquisition,
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        let surface = FeedSurfaceContext(
            plan: planA,
            editionID: try EditionID(1)
        )
        await full.start(
            plan: surface,
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: UnusedUserActions(),
            onSnapshot: { _, _ in }
        )
        // The catalogue arrives and the cold session publishes its first page. The source is in the region
        // the reader is about to choose, so the new view has something to publish.
        let source = FeedSource(
            title: "Legacy", url: "https://feeds.example.test/tech.xml", category: "News", region: "br"
        )
        await full.watch(
            descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [source]),
            sources: [source.id: source]
        ) { _ in }

        let repository = PublicationRepository(database: database)
        let first = try XCTUnwrap(try repository.activeEdition(for: planA.context))
        XCTAssertEqual(first.editorialRevision, planA.editorialRevision)
        XCTAssertFalse(try repository.cards(in: first.editionID).isEmpty, "the first page published")

        // The reader changes a filter. The session keeps its history and its position and composes the new
        // view as a successor.
        await full.planReplaced(planB)

        let second = try XCTUnwrap(try repository.activeEdition(for: planA.context))
        XCTAssertNotEqual(second.editionID, first.editionID, "the new revision is a new edition")
        XCTAssertEqual(second.editorialRevision, planB.editorialRevision)
        XCTAssertEqual(second.successorOfEditionID, first.editionID)
        XCTAssertFalse(try repository.cards(in: second.editionID).isEmpty, "the new view publishes its page")
        XCTAssertEqual(
            try repository.edition(first.editionID)?.state,
            .superseded,
            "the edition the reader left is retained, not erased"
        )
        XCTAssertEqual(try repository.activeEditions().count, 1, "one visible edition per context")
        let plan = await full.currentPlan()
        XCTAssertEqual(plan?.editorialRevision, planB.editorialRevision, "the session composes under the new plan")
        await full.teardown()
    }

    /// The Main Feed's plan for one region, from the catalogue's own vocabulary.
    private func resolvedMainPlan(region: String = "", clock: any EditorialClock) throws -> ResolvedFeedPlan {
        var inputs = MainFeedPlan.Inputs(scopeKey: "preset=latest|box=-")
        inputs.region = region
        return try FeedPlanResolver(clock: clock).resolve(MainFeedPlan.plan(inputs), projections: .empty)
    }

    /// The reader's own page comes first, and the source catalogue after it.
    ///
    /// `V2FullRuntime.start` opens the session on the plan alone: it reads the checkpoint and the stored
    /// edition and publishes them, with no catalogue, no Selection and no network (ADR-002 D8). The
    /// catalogue — the slow part of bootstrap, where OPML is parsed — arrives later through
    /// `watch(descriptors:)`, and must not replace a page the reader already has (contract I-4, P0.3).
    ///
    /// The runtime is driven directly with a hand-built surface context instead of through
    /// `MainFeedRuntime`, which needs a whole `FeedLoader` (OPML, taxonomy, the legacy store) to state
    /// its plan. What this proves is the ordering the loader path now follows, on the runtime's own
    /// boundary: the local page is on screen while the acquisition has run zero episodes, and it is still
    /// there after the watch.
    func testAStoredEditionPaintsBeforeTheCatalogueIsWatched() async throws {
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let clock = SystemEditorialClock()
        let plan = try resolvedMainPlan(clock: clock)
        let repository = PublicationRepository(database: database)
        let edition = try publishStoredEdition(count: 3, plan: plan, repository: repository)

        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let acquisition = V2Acquisition(database: database, transport: transport, clock: clock)
        let full = V2FullRuntime(
            database: database,
            acquisition: acquisition,
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        let surface = FeedSurfaceContext(
            plan: plan,
            editionID: edition.edition.editionID
        )

        var delivered: [PublicationCardID] = []
        await full.start(
            plan: surface,
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: UnusedUserActions(),
            onSnapshot: { snapshot, _ in delivered = snapshot.cards.map(\.id) }
        )

        // 1. The stored page is live before the catalogue exists. `currentSnapshot` is the session's own
        //    published state; the callback above is the delivery the screen consumes, and it is asserted
        //    at the end so this ordering proof never depends on how fast a stream task wakes up.
        let published = await full.currentSnapshot()
        XCTAssertEqual(
            published?.cards.map(\.id),
            edition.cards.map(\.payload.cardID),
            "the stored edition reached the screen"
        )
        let report = await full.startupReport
        XCTAssertEqual(report?.classification, .warmRestore, "the run is classified warm, not cold: \(report?.reason ?? "none")")
        XCTAssertEqual(report?.restoredCardCount, 3)
        let counters = await acquisition.currentCounters()
        XCTAssertEqual(counters.episodes, 0, "publishing a local page acquires nothing")
        XCTAssertTrue(StubURLProtocol.requests().isEmpty, "and it puts no request on the wire")

        // 2. The catalogue follows, and it does not replace the page the reader is on.
        let source = Self.source(url: "https://feeds.example.test/tech.xml")
        await full.watch(descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [source])) { _ in }
        let afterWatch = await full.currentSnapshot()
        XCTAssertEqual(
            afterWatch?.cards.map(\.id),
            edition.cards.map(\.payload.cardID),
            "the watch registers supply; it does not re-compose a page the reader already has"
        )

        // 3. And the app's own delivery carries it: the screen's callback saw the stored page.
        for _ in 0..<50 where delivered.isEmpty {
            await Task.yield()
        }
        XCTAssertEqual(delivered, edition.cards.map(\.payload.cardID))
        await full.teardown()
    }

    /// One edition with `count` frozen cards, published the way a launch would leave it behind.
    @discardableResult
    private func publishStoredEdition(
        count: Int,
        plan: ResolvedFeedPlan,
        repository: PublicationRepository,
        at: Date = Date()
    ) throws -> (edition: EditionSnapshot, cards: [PublishedCardRecord]) {
        let draft = try repository.beginEdition(
            context: plan.context,
            editorialRevision: plan.editorialRevision,
            epoch: 1,
            seed: Data("stored-edition-seed".utf8),
            successorOf: nil,
            at: at
        )
        let token = try repository.token(for: draft.editionID)
        let cards = try (0..<count).map { index in
            CardInsertRecord(
                frozen: try PublishedCardPayload.Frozen(
                    editionID: draft.editionID,
                    segmentOrdinal: 0,
                    absoluteOrdinal: index,
                    origin: PublishedOrigin(
                        originRecordID: try OriginRecordID(Int64(index + 1)),
                        originRevisionID: try OriginRevisionID(Int64(index + 1)),
                        sourceID: nil,
                        providerID: nil,
                        sourceDisplayName: "Stored Source",
                        providerDisplayName: nil
                    ),
                    title: "Stored \(index)",
                    primaryText: "Excerpt \(index)",
                    publishedAt: at,
                    publishedAtKind: .authored,
                    observationAt: at,
                    media: .none,
                    primaryAction: nil,
                    interactionSummary: nil,
                    renderContract: RenderContract.resolved(media: .none),
                    editorialRevision: plan.editorialRevision,
                    publicationSchemaVersion: PublicationSchema.currentVersion
                ),
                assetReferences: []
            )
        }
        _ = try repository.commit(
            SegmentCommitRequest(
                token: token,
                segmentOrdinal: 0,
                absoluteOrdinalStart: 0,
                segmentSeed: Data("stored-segment-seed".utf8),
                policyRevision: plan.editorialRevision.digest,
                committedAt: at,
                activation: .activate(successorOf: nil),
                cards: cards,
                assets: [],
                mediaPreparations: [],
                pinnedRevisions: []
            )
        )
        let stored = try XCTUnwrap(try repository.edition(draft.editionID))
        return (stored, try repository.cards(in: draft.editionID))
    }

    /// The catalogue the product can explore is not the slice it registers at launch.
    ///
    /// `V2Acquisition` shows the coordinator a bounded window of the launch's sources and moves it as
    /// demand persists, so a catalogue larger than one window is walkable instead of pinned to its first
    /// thirty-two sources (contract P0.2, I-3: "the issue is not that 32 is too small — it is that a
    /// concurrency bound became an accidental universe bound"). The evidence is durable and behavioural:
    /// a source from beyond the first window is registered *and* fetched.
    func testTheSourceUniverseAdvancesPastTheFirstRegistrationWindow() async throws {
        StubURLProtocol.answer(status: 200, headers: ["ETag": "\"v1\""], body: Data(Self.rss.utf8))
        let clock = SystemEditorialClock()
        let sources = (0..<40).map { index in
            FeedSource(
                title: "Channel \(index)",
                url: "https://feeds.example.test/channel-\(index).xml",
                category: "News",
                region: "global"
            )
        }
        let acquisition = V2Acquisition(
            database: database,
            transport: PolicyEnforcingHTTPTransport(session: stubSession),
            clock: clock
        )
        let watched = await acquisition.watch(V2AcquisitionSourceDescriptor.descriptors(for: sources))
        let windowWidth = await acquisition.windowWidth
        XCTAssertEqual(
            watched.watched,
            windowWidth,
            "the launch registers the window an episode can consult, not the whole catalogue"
        )
        XCTAssertEqual(try count("acquisition_target"), windowWidth)

        let plan = try resolvedMainPlan(clock: clock)

        // Demand persists: every episode moves the window. Bounded, so a walk that never reaches the tail
        // of the catalogue fails rather than running forever.
        let tailURL = sources[sources.count - 1].url
        var episodes = 0
        while episodes < 40 {
            episodes += 1
            _ = await acquisition.acquire(for: plan, reason: .replenishment, at: Date())
            let fetched = StubURLProtocol.requests().contains { $0.url?.absoluteString == tailURL }
            if try count("acquisition_target") == sources.count, fetched { break }
        }

        XCTAssertEqual(
            try count("acquisition_target"),
            sources.count,
            "every source of the catalogue is registered as the window walks it"
        )
        let report = await acquisition.currentReport()
        XCTAssertEqual(report.watched, windowWidth, "the window itself stays bounded")

        // And the tail of the catalogue is fetched, not merely registered: the walk reached it.
        let requested = StubURLProtocol.requests().compactMap { $0.url?.absoluteString }
        XCTAssertTrue(
            requested.contains(tailURL),
            "the last source of the catalogue is reachable: \(requested.count) requests over \(episodes) episodes"
        )
    }

    /// Every launch, and every filter, asks the sources it has not asked yet before it returns to one.
    func testAnotherLaunchAsksTheSourcesTheLastOneDidNotReach() async throws {
        StubURLProtocol.answer(status: 200, headers: [:], body: Data(Self.rss.utf8))
        let clock = SystemEditorialClock()
        let plan = try resolvedMainPlan(clock: clock)
        let urls = (0..<16).map { "https://feeds.example.test/queue\($0).xml" }
        let descriptors = V2AcquisitionSourceDescriptor.descriptors(for: urls.map { Self.source(url: $0) })
        var asked: [Set<String>] = []
        for _ in 0..<2 {
            let before = StubURLProtocol.requests().count
            let launch = V2Acquisition(
                database: database,
                transport: PolicyEnforcingHTTPTransport(session: stubSession),
                clock: clock
            )
            _ = await launch.watch(descriptors)
            _ = await launch.acquire(for: plan, reason: .cold, at: clock.now)
            asked.append(Set(StubURLProtocol.requests().dropFirst(before).compactMap { $0.url?.absoluteString }))
        }
        XCTAssertFalse(asked[0].isEmpty)
        XCTAssertFalse(asked[1].isEmpty)
        XCTAssertTrue(asked[1].isDisjoint(with: asked[0]), "asked \(asked.map { $0.map { $0.suffix(8) }.sorted() })")
    }

    /// A catalogue of channels of one site among other feeds, taking turns, and what the site answers.
    private func watchedSite(
        channels: Int, others: Int, clock: any EditorialClock, answers status: @escaping @Sendable () -> Int
    ) async throws -> (acquisition: V2Acquisition, asked: @Sendable () -> [String]) {
        let page = Data(Self.rss.utf8)
        StubURLProtocol.answer { request in
            guard request.url?.host() == "www.youtube.com" else { return (200, [:], page) }
            return (status(), [:], status() == 200 ? page : Data())
        }
        let videos = (0..<channels).map { Self.source(url: "https://www.youtube.com/feeds/videos.xml?channel_id=UC\($0)") }
        let texts = (0..<others).map { Self.source(url: "https://site\($0).example.test/feed.xml") }
        let sources = (0..<max(channels, others)).flatMap { turn in
            [videos, texts].compactMap { turn < $0.count ? $0[turn] : nil }
        }
        let acquisition = V2Acquisition(
            database: database, transport: PolicyEnforcingHTTPTransport(session: stubSession), clock: clock
        )
        _ = await acquisition.watch(V2AcquisitionSourceDescriptor.descriptors(for: sources))
        return (acquisition, {
            StubURLProtocol.requests().compactMap(\.url).filter { $0.host() == "www.youtube.com" }.map(\.absoluteString)
        })
    }

    /// A feed is one document: having just answered, it is not asked again to hear the same thing.
    func testAListThatJustAnsweredIsNotAskedAgain() async throws {
        let clock = AdvancingClock()
        let site = try await watchedSite(channels: 40, others: 0, clock: clock) { 200 }
        let plan = try resolvedMainPlan(clock: clock)
        _ = await site.acquisition.acquire(for: plan, reason: .cold, at: clock.now)
        let asked = site.asked()
        XCTAssertGreaterThan(asked.count, 0)
        XCTAssertEqual(asked.count, Set(asked).count, "one request for each channel")
    }

    /// A channel the site refused is asked again in minutes, and waits longer each time it is refused.
    func testARefusedChannelIsAskedAgainAfterAWaitThatGrows() async throws {
        let clock = AdvancingClock()
        let site = try await watchedSite(channels: 1, others: 200, clock: clock) { 503 }
        let plan = try resolvedMainPlan(clock: clock)
        var asked: [Int] = []
        for minutes in [0.0, 1, 2, 2, 3] {
            clock.advance(minutes * 60)
            _ = await site.acquisition.acquire(for: plan, reason: .replenishment, at: clock.now)
            asked.append(site.asked().count)
        }
        // At 0 min refused; 1 min is too soon; 3 min asks again; 5 min is too soon now; 8 min asks again.
        XCTAssertEqual(asked, [1, 1, 2, 2, 3])
    }

    /// When channel after channel is refused it is the site that is down: two channels find out now and then
    /// whether it is back, since it may answer one and not the other, and the rest are asked once it is.
    func testASiteThatIsDownIsProbedByTwoChannelsUntilItAnswers() async throws {
        let clock = AdvancingClock()
        let status = Mutex(503)
        let site = try await watchedSite(channels: 60, others: 400, clock: clock) { status.withLock { $0 } }
        let plan = try resolvedMainPlan(clock: clock)
        func episode() async -> Int {
            let before = site.asked().count
            _ = await site.acquisition.acquire(for: plan, reason: .replenishment, at: clock.now)
            return Set(site.asked().dropFirst(before)).count
        }
        let first = await episode()
        XCTAssertEqual(first, 4, "half of the first eight")
        for _ in 0..<3 {
            let more = await episode()
            XCTAssertEqual(more, 0, "the site is down: its channels are not asked")
        }
        clock.advance(10)
        let early = await episode()
        XCTAssertEqual(early, 0)
        clock.advance(20)
        let probe = await episode()
        XCTAssertEqual(probe, 2)
        let afterProbe = await episode()
        XCTAssertEqual(afterProbe, 0)

        status.withLock { $0 = 200 }
        clock.advance(180)
        let answered = await episode()
        XCTAssertEqual(answered, 2)
        var back = 0
        for _ in 0..<4 { back += await episode() }
        XCTAssertGreaterThanOrEqual(back, 12, "its channels take their turn again")
        XCTAssertLessThanOrEqual(back, 24, "with the refused ones, and not everybody else's")
        XCTAssertTrue(
            Set(site.asked().prefix(4)).isSubset(of: site.asked().dropFirst(4)), "the refused ones were asked again"
        )
    }

    /// With nothing to ask but a site that is down, the feed is waiting and has not ended.
    func testAFeedOfASiteThatIsDownHasNotEnded() async throws {
        let clock = AdvancingClock()
        let site = try await watchedSite(channels: 40, others: 0, clock: clock) { 503 }
        let plan = try resolvedMainPlan(clock: clock)
        _ = await site.acquisition.acquire(for: plan, reason: .cold, at: clock.now)
        let asked = site.asked().count
        let summary = await site.acquisition.acquire(for: plan, reason: .replenishment, at: clock.now)
        XCTAssertEqual(site.asked().count, asked)
        XCTAssertEqual(summary?.catalogueRemains, true)
        clock.advance(90)
        _ = await site.acquisition.acquire(for: plan, reason: .replenishment, at: clock.now)
        XCTAssertEqual(site.asked().count, asked + 2)
    }

    /// The empty page of a site that is down gets its cards when it asks again and the site answers.
    func testAnEmptyPageFillsWhenItsSiteAnswers() async throws {
        let clock = AdvancingClock()
        let status = Mutex(503)
        let page = Data(Self.rss(items: 15).utf8)
        StubURLProtocol.answer { _ in let now = status.withLock { $0 }; return (now, [:], now == 200 ? page : Data()) }
        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let full = V2FullRuntime(
            database: database,
            acquisition: V2Acquisition(database: database, transport: transport, clock: clock),
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        await full.start(
            plan: FeedSurfaceContext(plan: try resolvedMainPlan(clock: clock), editionID: try EditionID(1)),
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: UnusedUserActions(),
            onSnapshot: { _, _ in }
        )
        let channels = (0..<20).map { Self.source(url: "https://www.youtube.com/feeds/videos.xml?channel_id=UC\($0)") }
        await full.watch(descriptors: V2AcquisitionSourceDescriptor.descriptors(for: channels)) { _ in }
        let empty = await full.currentSnapshot()
        XCTAssertEqual(empty?.cards.count ?? 0, 0)
        status.withLock { $0 = 200 }
        clock.advance(25)
        await full.askUnansweredSites()
        let filled = await full.currentSnapshot()
        XCTAssertGreaterThan(filled?.cards.count ?? 0, 0)
        await full.teardown()
    }

    /// The screen is told which sites are down, and told again when they are back.
    func testTheOwnerSaysWhichSitesAreDown() async throws {
        let clock = AdvancingClock()
        let status = Mutex(503)
        let site = try await watchedSite(channels: 40, others: 0, clock: clock) { status.withLock { $0 } }
        let told = Mutex<[Set<String>]>([])
        await site.acquisition.reportSitesDown { sites in told.withLock { $0.append(sites) } }
        let plan = try resolvedMainPlan(clock: clock)
        _ = await site.acquisition.acquire(for: plan, reason: .cold, at: clock.now)
        XCTAssertEqual(told.withLock { $0 }, [["www.youtube.com"]])
        status.withLock { $0 = 200 }
        clock.advance(90)
        _ = await site.acquisition.acquire(for: plan, reason: .replenishment, at: clock.now)
        XCTAssertEqual(told.withLock { $0 }, [["www.youtube.com"], []])
    }

    /// One request brings a channel's latest fifteen videos, and all of them are kept: the feed lives on them
    /// while the site does not answer.
    func testAChannelsWholeListIsKept() async throws {
        let page = Data(Self.rss(items: 15).utf8)
        StubURLProtocol.answer { _ in (200, [:], page) }
        let clock = SystemEditorialClock()
        let acquisition = V2Acquisition(
            database: database, transport: PolicyEnforcingHTTPTransport(session: stubSession), clock: clock
        )
        let sources = (0..<8).map { Self.source(url: "https://www.youtube.com/feeds/videos.xml?channel_id=UC\($0)") }
        _ = await acquisition.watch(V2AcquisitionSourceDescriptor.descriptors(for: sources))
        _ = await acquisition.acquire(for: try resolvedMainPlan(clock: clock), reason: .cold, at: clock.now)
        XCTAssertEqual(StubURLProtocol.requests().count, 8)
        XCTAssertEqual(try count("origin_record"), 8 * 15)
    }

    /// A source the reader added stands before a catalogue of thousands, and comes round again every hour:
    /// at the end of that line it would never be asked twice.
    func testTheReadersOwnSourcesAreAskedFirst() {
        func descriptor(_ name: String, personal: Bool = false) -> V2AcquisitionSourceDescriptor {
            V2AcquisitionSourceDescriptor(
                catalogKey: name, compactID: CatalogSourceID(1),
                endpoint: URL(string: "https://feeds.example.test/\(name)")!, title: "", isPersonal: personal
            )
        }
        let hour: Int64 = 3_600_000
        let now = 100 * hour
        let line = V2Acquisition.line(
            [
                descriptor("asked"), descriptor("new"), descriptor("asked-earlier"),
                descriptor("mine-just-asked", personal: true), descriptor("mine-asked", personal: true),
                descriptor("mine-new", personal: true),
            ],
            asked: [
                "asked": now - 2 * hour, "asked-earlier": now - 3 * hour,
                "mine-just-asked": now - hour / 2, "mine-asked": now - 2 * hour,
            ],
            now: now,
            ordersNewcomers: { $0 }
        )
        XCTAssertEqual(
            line.map(\.catalogKey), ["mine-new", "mine-asked", "new", "asked-earlier", "asked", "mine-just-asked"]
        )
    }

    func testNewSourcesArriveAsAMixOfKinds() {
        func descriptors(_ kind: MediaKind, _ count: Int) -> [V2AcquisitionSourceDescriptor] {
            (0..<count).map {
                V2AcquisitionSourceDescriptor(
                    catalogKey: "\(kind)\($0)", compactID: CatalogSourceID(1),
                    endpoint: URL(string: "https://feeds.example.test/\(kind)\($0)")!, title: "", kind: kind
                )
            }
        }
        let all = descriptors(.text, 50) + descriptors(.audio, 5) + descriptors(.video, 5)
        let queue = V2Acquisition.newcomers(all)
        XCTAssertEqual(Set(queue), Set(all))
        for start in stride(from: 0, to: 15, by: 3) {
            XCTAssertEqual(Set(queue[start..<(start + 3)].map(\.kind)).count, 3)
        }
    }

    /// What is asked first is what the feed opens with: the picked sources, their subjects taking turns.
    func testThePickedSourcesAreAskedFirstAndComeRoundAgain() {
        func descriptor(_ name: String, _ lane: FeedLane, _ kind: MediaKind = .text) -> V2AcquisitionSourceDescriptor {
            V2AcquisitionSourceDescriptor(
                catalogKey: name, compactID: CatalogSourceID(1),
                endpoint: URL(string: "https://feeds.example.test/\(name)")!, title: "", kind: kind, lane: lane
            )
        }
        let other = FeedLane("other", subject: nil, every: 8)
        var all: [V2AcquisitionSourceDescriptor] = []
        for index in 0..<200 { all.append(descriptor("other\(index)", other, index % 2 == 0 ? .text : .audio)) }
        for (theme, every) in [("news", 11), ("science", 17), ("books", 23), ("music", 34)] {
            for index in 0..<10 {
                all.append(descriptor("\(theme)\(index)", FeedLane(theme, every: Int64(every)), index % 2 == 0 ? .text : .audio))
            }
        }
        let line = V2Acquisition.newcomers(all)
        XCTAssertEqual(Set(line), Set(all))
        let first = line.prefix(16)
        XCTAssertLessThanOrEqual(first.filter { $0.lane == other }.count, 7)
        XCTAssertEqual(Set(first.compactMap { $0.lane?.subject }).count, 4)
        XCTAssertEqual(first.filter { $0.kind == .audio }.count, 8)

        let hour: Int64 = 3_600_000
        let now = 100 * hour
        let asked = V2Acquisition.line(
            [descriptor("new", other), descriptor("rested", FeedLane("news", every: 11)),
             descriptor("just-asked", FeedLane("news", every: 11)), descriptor("old", other)],
            asked: ["rested": now - 7 * hour, "just-asked": now - hour, "old": now - 90 * hour],
            now: now, ordersNewcomers: { $0 }
        )
        XCTAssertEqual(asked.map(\.catalogKey), ["new", "rested", "old", "just-asked"])
    }

    private func line(
        _ recipe: FeedRecipe, _ sources: [FeedSource], asked: [String: Int64] = [:], now: Int64 = 0
    ) async -> [V2AcquisitionSourceDescriptor] {
        let compiled = await RecipeCatalogue.compile(recipe, sources: sources)
        return V2Acquisition.line(
            V2AcquisitionSourceDescriptor.descriptors(for: sources, of: compiled), asked: asked, now: now,
            ordersNewcomers: V2Acquisition.newcomers
        )
    }

    private func topical(_ name: String, _ topic: String, tags: [String] = [], region: String = "global") -> FeedSource {
        FeedSource(
            title: name, url: "https://\(name).example/feed", category: "News", region: region, language: "en", tags: tags,
            topic: topic
        )
    }

    func testDedicatedSourcesAreAskedFirst() async {
        let whale = topical("whales", "nature-animals", tags: ["whales"])
        let sources = (0..<300).map { topical("n\($0)", $0 < 40 ? "nature-animals" : "sports") } + [whale]
        let recipe = FeedRecipe(
            name: "Mine", lanes: [.init(name: "Whales", share: 1, from: .init(about: ["whales"]))],
            prefer: ["topic:nature-animals": 1]
        )
        let first = await line(recipe, sources)
        XCTAssertEqual(first.count, 301)
        XCTAssertEqual(first.first?.catalogKey, whale.id)
        let preferred = Set(sources.prefix(40).map(\.id))
        let then = first[1...40].count { preferred.contains($0.catalogKey) }
        XCTAssertGreaterThanOrEqual(then, 20, "then mostly the preferred, 13 % of the others")
        XCTAssertLessThan(then, 40, "a preference never keeps the others waiting until its own run out")
        XCTAssertEqual(Set(first.map(\.catalogKey)), Set(sources.map(\.id)))

        let hour: Int64 = 3_600_000, now = 100 * hour
        let later = await line(recipe, sources, asked: [whale.id: now - 7 * hour], now: now)
        XCTAssertEqual(later.first?.catalogKey, whale.id, "it comes round again before the hundreds that were never asked")
        let atOnce = await line(recipe, sources, asked: [whale.id: now - hour / 2], now: now)
        XCTAssertEqual(atOnce.last?.catalogKey, whale.id)
    }

    func testDiscoveryChangesTheQueueWithoutLosingAnySources() async {
        let sources = (0..<600).map { topical("p\($0)", $0 < 100 ? "nature-animals" : "sports") }
        let preferred = Set(sources.prefix(100).map(\.id))
        var recipe = FeedRecipe(
            name: "Mix", lanes: [.init(name: "All", share: 1)],
            prefer: ["topic:nature-animals": 1], discovery: 0
        )
        let focused = await line(recipe, sources)
        recipe.discovery = 1
        let open = await line(recipe, sources)
        recipe.prefer = ["topic:nature-animals": -1]
        let less = await line(recipe, sources)
        func early(_ queue: [V2AcquisitionSourceDescriptor]) -> Int {
            queue.prefix(60).count { preferred.contains($0.catalogKey) }
        }
        XCTAssertGreaterThan(early(focused), early(open))
        XCTAssertGreaterThan(early(open), early(less))
        for queue in [focused, open, less] {
            XCTAssertEqual(queue.count, sources.count)
            XCTAssertEqual(Set(queue.map(\.catalogKey)), Set(sources.map(\.id)))
        }
    }

    func testEveryLaneIsAskedAmongTheFirstSources() async {
        let topics = ["sports", "food-drink", "music-audio", "travel-transport"]
        let sources = topics.enumerated().flatMap { index, topic in
            (0..<(index == 0 ? 5_000 : 5)).map { topical("\(topic)\($0)", topic) }
        }
        let recipe = FeedRecipe(name: "Mine", lanes: zip(topics, [55.0, 15, 15, 15]).map {
            .init(name: $0, share: $1, from: .init(topic: [$0]))
        })
        let first = await line(recipe, sources)
        XCTAssertEqual(first.count, sources.count)
        XCTAssertEqual(Set(first.prefix(12).compactMap { $0.place?.lane }), [0, 1, 2, 3])
        XCTAssertEqual(first.prefix(20).filter { $0.place?.lane == 0 }.count, 11, accuracy: 1)

        // A small lane does not wait for the thousands of another.
        let hour: Int64 = 3_600_000, now = 100 * hour
        let small = Dictionary(uniqueKeysWithValues: sources.suffix(15).map { ($0.id, now - 2 * hour) })
        let again = await line(recipe, sources, asked: small, now: now)
        XCTAssertEqual(Set(again.prefix(12).compactMap { $0.place?.lane }), [0, 1, 2, 3])
    }

    /// A bridge write the schema refuses is a refusal, not silence.
    ///
    /// The value below is the catalogue's `none` — what the composition used to write — which
    /// `legacy_source_map.catalog_source_id > 0` refuses. Before the fix the `try?` swallowed it and the
    /// source was composed anyway; now the write's failure refuses the source and says which one.
    func testABridgeWriteTheSchemaRefusesRefusesTheSourceInsteadOfBeingSwallowed() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://feeds.example.test/tech.xml"))
        let acquisition = V2Acquisition(
            database: database,
            transport: PolicyEnforcingHTTPTransport(session: stubSession),
            clock: SystemEditorialClock()
        )
        let report = await acquisition.watch([
            V2AcquisitionSourceDescriptor(
                catalogKey: "https://feeds.example.test/tech.xml",
                compactID: CatalogSourceID(0),
                endpoint: endpoint,
                title: "Example Channel"
            )
        ])

        XCTAssertEqual(report.watched, 0, "a source whose bridge row cannot be written must not be composed")
        XCTAssertEqual(report.refused.count, 1, "the failed write has to be reported")
        XCTAssertTrue(
            report.refused.first?.contains("https://feeds.example.test/tech.xml") ?? false,
            "the refusal names the source it could not map: \(report.refused)"
        )
        XCTAssertEqual(try count("legacy_source_map"), 0)
    }

    // MARK: - The transport

    func testThePolicyRefusesAnEndpointAndNeverPutsTheURLInTheFailure() async throws {
        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        let url = try XCTUnwrap(URL(string: "https://user:token@feeds.example.test/tech.xml?signature=abc"))

        do {
            _ = try await transport.data(for: URLRequest(url: url))
            XCTFail("credentials embedded in a URL must be refused before the request exists")
        } catch let error as HTTPTransportError {
            guard case .transport(let description) = error else {
                return XCTFail("expected a policy refusal, got \(error)")
            }
            XCTAssertTrue(description.contains("credentials"), description)
            XCTAssertFalse(description.contains("signature"), "a query string is personal data: \(description)")
            XCTAssertFalse(description.contains("token"), description)
        }
        XCTAssertTrue(StubURLProtocol.requests().isEmpty, "a refused endpoint is never requested")
    }

    func testARedirectIsReturnedToTheCallerRatherThanFollowed() async throws {
        let transport = PolicyEnforcingHTTPTransport(session: stubSession)
        StubURLProtocol.answer(status: 302, headers: ["Location": "https://elsewhere.example.test/moved.xml"], body: Data())
        let url = try XCTUnwrap(URL(string: "https://feeds.example.test/redirect.xml"))
        let (_, response) = try await transport.data(for: URLRequest(url: url))
        XCTAssertEqual(
            response.statusCode,
            302,
            "a followed redirect would hide the hop from the connector's per-hop policy and its chain"
        )
    }

    // MARK: - The gate

    func testAClosedGateRefusesTheLegacyRequestWithoutCountingIt() async throws {
        let source = Self.source(url: "https://feeds.example.test/legacy.xml")
        let transport = RecordingFeedTransport()
        let fetcher = RSSFetcher(transport: transport, starterTransport: transport)

        LegacyAcquisitionGate.close()
        defer { LegacyAcquisitionGate.open() }
        let before = LegacyAcquisitionGate.refusedRequestCount

        let result = await fetcher.fetch(source)
        guard case .legacyProducerClosed = result.outcome else {
            return XCTFail("a closed producer must report its own outcome, got \(result.outcome)")
        }
        let attempts = await fetcher.fetchAttemptCount()
        let requested = await transport.requestedURLs()
        XCTAssertEqual(attempts, 0, "a request that was never meant to happen is not an attempt")
        XCTAssertTrue(requested.isEmpty, "no request may leave the process")
        XCTAssertEqual(LegacyAcquisitionGate.refusedRequestCount, before + 1)
    }

    /// The gate stops the old engine from feeding the page. A source the reader opened is not that: refusing it
    /// left the sheet with nothing but what the old database happened to hold.
    func testASourceTheReaderOpensIsFetchedWhileTheRuntimeOwnsTheFeed() async throws {
        let transport = RecordingFeedTransport(body: Self.rss)
        let store = try FeedStore(
            inMemory: true, fetcher: RSSFetcher(transport: transport, starterTransport: transport)
        )
        LegacyAcquisitionGate.close()
        defer { LegacyAcquisitionGate.open() }

        let opened = await store.loadSourceContent(
            SourceReference(source: Self.source(url: "https://feeds.example.test/opened.xml"))
        )
        XCTAssertEqual(opened.fetchStatus, .success)
        XCTAssertFalse(opened.items.isEmpty)

        let id = try await store.createSourceCollection(name: "Mine")
        try await store.addSource(
            SourceReference(source: Self.source(url: "https://feeds.example.test/member.xml")), toCollectionID: id
        )
        _ = try await store.loadSourceCollectionContent(collectionID: id)
        let requested = await transport.requestedURLs()
        XCTAssertEqual(
            requested, ["https://feeds.example.test/opened.xml", "https://feeds.example.test/member.xml"]
        )
    }

    func testAnOpenGateFetchesExactlyAsBefore() async throws {
        let source = Self.source(url: "https://feeds.example.test/legacy.xml")
        let transport = RecordingFeedTransport(body: Self.rss)
        let fetcher = RSSFetcher(transport: transport, starterTransport: transport)
        LegacyAcquisitionGate.open()

        let result = await fetcher.fetch(source)
        let attempts = await fetcher.fetchAttemptCount()
        let requested = await transport.requestedURLs()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(requested, [source.url])
        XCTAssertFalse(result.items.isEmpty, "the legacy path is unchanged in every mode that keeps it")
    }

    /// The batch aggregation must not report a closed producer as a refill or as a failure.
    func testAClosedGateKeepsGatedSourcesOutOfThePerSourceOutcomes() async throws {
        let sources = [
            Self.source(url: "https://feeds.example.test/a.xml"),
            Self.source(url: "https://feeds.example.test/b.xml"),
        ]
        let transport = RecordingFeedTransport(body: Self.rss)
        let fetcher = RSSFetcher(transport: transport, starterTransport: transport)
        LegacyAcquisitionGate.close()
        defer { LegacyAcquisitionGate.open() }

        let batch = await fetcher.fetchAll(sources)
        XCTAssertEqual(batch.gatedSourceCount, 2)
        XCTAssertTrue(
            batch.sourceOutcomes.isEmpty,
            "a request that was never issued is neither a success nor a failure"
        )
        XCTAssertEqual(batch.failedSourceCount, 0)
        XCTAssertTrue(batch.items.isEmpty)
    }

    // MARK: - Harness

    private nonisolated static let targetID = AcquisitionTargetID("syndication:source:test")

    private struct Harness {
        let session: FeedSession
        let coordinator: AcquisitionCoordinator
        let owner: EpisodeOwner
        let catalogue: [AcquisitionTarget]
        let contextKey: ContextKey
        let database: RuntimeDatabase
        let repository: PublicationRepository
        /// The legacy store the session's durable actions write through, so a test can read back what the
        /// app's own bookmark surface would show.
        let bookmarks: BookmarkStore
        let boxes: BookmarkBoxes
    }

    /// A `FeedCompositionAcquiring` step over the real coordinator: the same call `V2Acquisition` makes,
    /// with the catalogue handed in rather than resolved from the loader's catalogue.
    private actor EpisodeOwner: FeedCompositionAcquiring {
        private let coordinator: AcquisitionCoordinator
        private let catalogue: [AcquisitionTarget]
        private let database: RuntimeDatabase
        private(set) var episodes = 0
        private(set) var last: AcquisitionRunSummary?

        init(coordinator: AcquisitionCoordinator, catalogue: [AcquisitionTarget], database: RuntimeDatabase) {
            self.coordinator = coordinator
            self.catalogue = catalogue
            self.database = database
        }

        func acquire(
            for plan: ResolvedFeedPlan,
            reason: FeedSessionCompositionReason,
            at: Date
        ) async -> AcquisitionRunSummary? {
            episodes += 1
            let summary = await coordinator.run(
                AcquisitionDemand(
                    purpose: .bootstrap,
                    holderID: "owner-swap-test",
                    deficit: SupplyDeficit(items: 24),
                    deadline: at.addingTimeInterval(20)
                ),
                catalogue: catalogue,
                in: database
            )
            last = summary
            return summary
        }

        func state() -> (episodes: Int, last: AcquisitionRunSummary?) { (episodes, last) }
    }

    /// - Parameter bookmarks: the legacy store the session's durable actions write through. A test that
    ///   only reads the acquisition chain can leave it nil; the two durable-action tests pass the on-disk
    ///   container a legacy relaunch reopens.
    private func makeHarness(endpoint: URL, bookmarks: BookmarkStore? = nil) throws -> Harness {
        let clock = SystemEditorialClock()
        let legacyBookmarks: BookmarkStore
        if let bookmarks {
            legacyBookmarks = bookmarks
        } else {
            legacyBookmarks = try FeedStore(inMemory: true).bookmarkStore
        }
        let catalogIdentity = LegacySourceMapper.catalogIdentity(
            key: endpoint.absoluteString,
            normalizedURL: endpoint.absoluteString,
            compactID: CatalogSourceID(0)
        )
        let editorialKey = try LegacySourceMapper.editorialKey(for: catalogIdentity)
        let sourceID = try RuntimeSourceRegistry(clock: clock).sourceID(
            for: editorialKey,
            displayTitle: "Example Channel",
            kind: "syndication",
            in: database
        )
        // The alias store the durable-action projection writes through. `V2Acquisition` also writes the
        // source mapping here in production, but with the catalogue's `none` compact id — which that
        // table's `catalog_source_id > 0` check refuses — so this harness does not pretend to have one:
        // the source URL comes from the allocated `source` row, which is what exists in both places.
        let mappings = LegacyMappingStore()
        let binding = try LegacySourceMapper.binding(
            for: catalogIdentity,
            runtimeSourceID: sourceID,
            endpoint: endpoint.absoluteString
        )
        let enrollment = try SyndicationSourceEnrollment(
            sourceID: sourceID,
            binding: binding.key,
            bindingGeneration: binding.generation
        )

        let targetStore = AcquisitionTargetStore(clock: clock)
        try targetStore.register(
            Self.targetID,
            connectorKind: SyndicationNamespace.connector.rawValue,
            connectorVersion: SyndicationNamespace.connector.rawValue,
            in: database
        )
        let target = AcquisitionTarget(
            id: Self.targetID,
            connectorKind: SyndicationNamespace.connector.rawValue
        )
        let source = SyndicationAcquisitionSource(
            ingredient: SyndicationAcquisitionIngredient(
                target: SyndicationTarget(
                    targetID: Self.targetID,
                    endpoint: endpoint,
                    generation: 1,
                    scope: LegacySourceMapper.objectScope(for: catalogIdentity)
                ),
                transport: PolicyEnforcingHTTPTransport(session: stubSession),
                enrollment: enrollment,
                limits: SyndicationHTTPLimits(),
                backoff: SyndicationBackoffPolicy(),
                clock: clock
            ),
            hostGate: SyndicationHostGateStore()
        )
        let coordinator = AcquisitionCoordinator(
            resolver: AcquisitionSourceResolver { requested in
                requested.id == Self.targetID ? source : nil
            },
            clock: clock
        )
        let owner = EpisodeOwner(coordinator: coordinator, catalogue: [target], database: database)

        let repository = PublicationRepository(database: database)
        let plan = try resolvedMainPlan(clock: clock)
        let contextKey = plan.context
        let compositionPlan = FeedCompositionPlan(
            plan: plan,
            projections: .empty,
            seed: Data("seed-owner-swap-0000000000000".utf8)
        )
        let composer = RuntimeFeedSessionComposer(
            database: database,
            repository: repository,
            plans: FeedPlanSource { context in context == contextKey ? compositionPlan : nil },
            coordinator: PublicationCoordinator(repository: repository, clock: clock),
            acquisition: owner
        )
        let boxes = BookmarkBoxes()
        let session = FeedSession(
            state: FeedSessionState(
                stamp: SessionStamp(UInt64(Date().timeIntervalSince1970 * 1000)),
                context: contextKey,
                historyScope: plan.historyPolicy.scope,
                historyPolicy: plan.historyPolicy,
                renderEnvironment: try RenderEnvironmentRevision(
                    layoutWidthClass: "compact",
                    dynamicTypeSize: "large",
                    localeIdentifier: "pt_BR",
                    textDirection: "ltr",
                    displayScale: 3
                )
            ),
            repository: repository,
            checkpoints: SessionCheckpointStore(database: database),
            facts: ExposureFactStore(database: database),
            composer: composer,
            userActions: RuntimeCardUserActions(
                cards: repository,
                userState: UserStateBridge(
                    bookmarks: legacyBookmarks,
                    projections: UserStateProjectionStore(database: database)
                ),
                legacy: LegacyContentProjection(
                    bookmarks: legacyBookmarks,
                    mappings: mappings,
                    database: database
                ),
                boxes: boxes
            ),
            clock: SystemMonotonicClock(),
            editorialClock: clock
        )
        return Harness(
            session: session,
            coordinator: coordinator,
            owner: owner,
            catalogue: [target],
            contextKey: contextKey,
            database: database,
            repository: repository,
            bookmarks: legacyBookmarks,
            boxes: boxes
        )
    }

    /// Every batch row this run wrote, with the fields that distinguish a real second admission from a
    /// no-op receipt, so an unexpected count names itself instead of needing another run to explain it.
    private func describeBatches() throws -> String {
        try database.read { database in
            try String.fetchAll(database, sql: """
                SELECT batch_id || ' result=' || result
                    || ' expected=' || checkpoint_expected
                    || ' written=' || COALESCE(CAST(checkpoint_written AS TEXT), '-')
                    || ' observations=' || observation_count
                    || ' fingerprint=' || substr(fingerprint, 1, 12)
                FROM admission_batch ORDER BY batch_id
                """).joined(separator: " | ")
        }
    }

    private func count(_ table: String) throws -> Int {
        try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 }
    }

    /// Waits for the store's search task to publish, the way the search UI does.
    private func waitForSearch(_ store: FeedStore, timeout: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeout)
        while store.isSearchLoading, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private static let rss = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
          <title>Example Channel</title>
          <link>https://example.test/</link>
          <description>A channel</description>
          <item>
            <title>First post</title>
            <link>https://example.test/first</link>
            <guid isPermaLink="false">post-1</guid>
            <pubDate>Mon, 15 Sep 2026 10:00:00 GMT</pubDate>
            <description>An excerpt</description>
            <enclosure url="https://example.test/episode.mp3" length="1234" type="audio/mpeg"/>
          </item>
        </channel></rss>
        """

    private static let twoItemRSS = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
          <title>Example Channel</title>
          <link>https://example.test/</link>
          <description>A channel</description>
          <item>
            <title>Saved post</title>
            <link>https://example.test/saved</link>
            <pubDate>Mon, 15 Sep 2026 10:00:00 GMT</pubDate>
            <description>The article the reader saves</description>
          </item>
          <item>
            <title>Untouched post</title>
            <link>https://example.test/untouched</link>
            <pubDate>Sun, 14 Sep 2026 10:00:00 GMT</pubDate>
            <description>An article nobody acted on</description>
          </item>
        </channel></rss>
        """

    private static func source(url: String) -> FeedSource {
        FeedSource(title: "Legacy", url: url, category: "News", region: "global")
    }

    private static func stubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration, delegate: nil, delegateQueue: nil)
    }
}

// MARK: - The legacy container a relaunch reopens

/// The two databases the legacy reader opens, on disk.
///
/// On disk rather than in memory because the rollback half of the proof is a *relaunch*: an in-memory
/// queue cannot be reopened, and a second `BookmarkStore` over the same queue object would prove nothing
/// about what survives a process. The schema is the app's own — `FeedStore.migrate` is the legacy
/// content migrator and `UserStateStore(databaseURL:)` is the initializer the migration path itself uses
/// — and the configuration mirrors the one legacy opens with (`FeedStore.dbConfig`: WAL, foreign keys on).
@MainActor
private struct LegacyContainer {
    let userDatabaseURL: URL
    let contentDatabaseURL: URL
    /// The live reader: the same object the session's durable actions write through.
    let bookmarks: BookmarkStore

    init(under directory: URL) throws {
        let root = directory.appendingPathComponent("legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        userDatabaseURL = root.appendingPathComponent("user.sqlite")
        contentDatabaseURL = root.appendingPathComponent("feedmine.sqlite")
        let content = try DatabaseQueue(
            path: contentDatabaseURL.path,
            configuration: Self.legacyConfiguration()
        )
        try FeedStore.migrate(content)
        let user = try UserStateStore(databaseURL: userDatabaseURL)
        bookmarks = BookmarkStore(userDB: user.db, contentDB: content)
    }

    /// A reader that has just launched over the same two files: new connections, and no object — no card,
    /// no snapshot, no runtime projection — carried over from the process that wrote them.
    func relaunched() throws -> BookmarkStore {
        BookmarkStore(
            userDB: try DatabaseQueue(
                path: userDatabaseURL.path,
                configuration: Self.legacyConfiguration()
            ),
            contentDB: try DatabaseQueue(
                path: contentDatabaseURL.path,
                configuration: Self.legacyConfiguration()
            )
        )
    }

    private static func legacyConfiguration() -> Configuration {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        return config
    }
}

// MARK: - Doubles

/// The durable user-state port a restore-only test never calls: the warm path writes no user state at
/// all, which is the property the port's absence would hide.
private struct UnusedUserActions: FeedSessionUserActions {
    func setBookmarked(
        cardID: PublicationCardID,
        wanted: Bool,
        operationID: String
    ) async throws -> FeedSessionUserState {
        FeedSessionUserState(cardID: cardID, bookmarked: wanted, read: false, operationID: operationID)
    }

    func setRead(cardID: PublicationCardID, operationID: String) async throws -> FeedSessionUserState {
        FeedSessionUserState(cardID: cardID, bookmarked: false, read: true, operationID: operationID)
    }
}

/// One scripted HTTP answer, recording every request the transport actually made.
final class StubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responder: (@Sendable (URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) private static var log: [URLRequest] = []
    nonisolated(unsafe) private static var latency: TimeInterval = 0

    static func answer(status: Int, headers: [String: String], body: Data) {
        lock.lock()
        responder = { _ in (status, headers, body) }
        log = []
        lock.unlock()
    }

    /// Answers by request, for a test whose feeds differ.
    static func answer(_ respond: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)) {
        lock.lock()
        responder = respond
        log = []
        lock.unlock()
    }

    /// Holds every answer back, for a test that needs a fetch in flight. `reset()` clears it.
    static func delay(_ seconds: TimeInterval) {
        lock.lock()
        latency = seconds
        lock.unlock()
    }

    static func requests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    static func reset() {
        lock.lock()
        responder = nil
        log = []
        latency = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.responder
        let answer: (Int, [String: String], Data)
        if let current {
            Self.lock.lock()
            Self.log.append(request)
            Self.lock.unlock()
            if Self.latency > 0 { Thread.sleep(forTimeInterval: Self.latency) }
            answer = current(request)
        } else {
            answer = (500, [:], Data())
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: answer.0,
                httpVersion: "HTTP/1.1",
                headerFields: answer.1
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !answer.2.isEmpty { client?.urlProtocol(self, didLoad: answer.2) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The time a test says has passed, on top of the real one.
private final class AdvancingClock: EditorialClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ahead: TimeInterval = 0

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return Date().addingTimeInterval(ahead)
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        ahead += seconds
        lock.unlock()
    }
}

/// Counts legacy requests without reaching the network.
actor RecordingFeedTransport: FeedHTTPTransport {
    private var log: [String] = []
    private let body: String?

    init(body: String? = nil) { self.body = body }

    func requestedURLs() -> [String] { log }

    func fetch(_ source: FeedSource, validators: HTTPValidators) async -> FetchHTTPResult {
        log.append(source.url)
        guard let body else {
            return FetchHTTPResult(
                data: nil,
                outcome: .failed(URLError(.cannotConnectToHost)),
                updatedValidators: validators,
                canonicalURL: nil
            )
        }
        let data = Data(body.utf8)
        return FetchHTTPResult(
            data: data,
            outcome: .success(data),
            updatedValidators: validators,
            canonicalURL: source.url
        )
    }
}
