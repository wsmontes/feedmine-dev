import XCTest
import GRDB
import UIKit
@testable import feedmine

/// Tests for CardPreparationCoordinator: deduplication, commit validation,
/// context guards, peek correctness, and readiness-driven promotion.
@MainActor
final class CardPreparationCoordinatorTests: XCTestCase {

    // MARK: - Helpers

    private func makeItem(id: String, title: String = "Title") -> FeedItem {
        FeedItem(
            id: id, sourceTitle: "Source", sourceURL: "https://example.com",
            category: "news", title: title, excerpt: "Excerpt",
            url: "https://example.com/\(id)", imageURL: nil,
            publishedAt: Date()
        )
    }

    private func makeContext(epoch: UInt64 = 1) -> FeedPresentationContext {
        FeedPresentationContext(
            epoch: epoch, mode: .main,
            filterGeneration: 0, presetGeneration: 0
        )
    }

    private func makeCoordinator() -> CardPreparationCoordinator {
        // A migração real, não uma `image_resolution` forjada: o schema falso tinha
        // colunas diferentes das do record e escondia o defeito de mapeamento do GRDB
        // (revisão S25).
        let db = try! DatabaseQueue()
        try! FeedStore.migrate(db)
        let store = MediaAssetStore(db: db)
        let policy = RunwayPolicy.forDevice()
        return CardPreparationCoordinator(mediaStore: store, policy: policy)
    }

    // MARK: - Deduplication: replaceEditorialSequence

    func test_replaceEditorialSequence_deduplicatesIntraBatchDuplicates() async {
        let coordinator = makeCoordinator()
        let items = [
            makeItem(id: "A"), makeItem(id: "B"),
            makeItem(id: "A"), makeItem(id: "C"),
            makeItem(id: "B")
        ]
        let ctx = makeContext()

        await coordinator.replaceEditorialSequence(items, context: ctx)

        let count = await coordinator.editorialCount
        XCTAssertEqual(count, 3, "Duplicate IDs within batch should be filtered to unique")
    }

    func test_replaceEditorialSequence_preservesFirstOccurrence() async {
        let coordinator = makeCoordinator()
        let items = [
            makeItem(id: "A", title: "First"),
            makeItem(id: "A", title: "Second")
        ]
        let ctx = makeContext()

        await coordinator.replaceEditorialSequence(items, context: ctx)

        // First occurrence of "A" is kept; second is dropped.
        // Since items have no images, they won't be render-ready yet.
        // But the editorial sequence should have only 1 item.
        let count = await coordinator.editorialCount
        XCTAssertEqual(count, 1, "Only first occurrence should be kept")

        // `count == 1` alone accepted a silent inversion of the winner — a card
        // holding "Second" passed, because both duplicates have the same ID and the
        // same count. The prepared card carries the item, so it names the survivor.
        await coordinator.fillRunway(targetRenderReady: 1, context: ctx)
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 1, maximumCount: 1,
            deadline: ContinuousClock().now.advanced(by: .seconds(30)), context: ctx
        )
        XCTAssertEqual(
            ready.first?.item.title, "First",
            "the surviving card must be the first occurrence, not the last one seen"
        )
    }

    // MARK: - Deduplication: appendEditorialSequence

    func test_appendEditorialSequence_filtersExistingIDs() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A"), makeItem(id: "B")],
            context: ctx
        )

        await coordinator.appendEditorialSequence(
            [makeItem(id: "B"), makeItem(id: "C")],
            context: ctx
        )

        let count = await coordinator.editorialCount
        XCTAssertEqual(count, 3, "Only C should be added; B already exists")
    }

    func test_appendEditorialSequence_deduplicatesIntraBatch() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A")], context: ctx
        )

        await coordinator.appendEditorialSequence(
            [makeItem(id: "B"), makeItem(id: "B"), makeItem(id: "C"), makeItem(id: "B")],
            context: ctx
        )

        let count = await coordinator.editorialCount
        XCTAssertEqual(count, 3, "Intra-batch duplicates in append should be filtered")
    }

    func test_appendEditorialSequence_rejectsWrongContext() async {
        let coordinator = makeCoordinator()
        let ctx1 = makeContext(epoch: 1)
        let ctx2 = makeContext(epoch: 2)

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A")], context: ctx1
        )

        await coordinator.appendEditorialSequence(
            [makeItem(id: "B")], context: ctx2
        )

        let count = await coordinator.editorialCount
        XCTAssertEqual(count, 1, "Append with wrong context should be ignored")
    }

    // MARK: - commitPublished validation

    func test_commitPublished_rejectsStaleContext() async {
        let coordinator = makeCoordinator()
        let ctx1 = makeContext(epoch: 1)
        let ctx2 = makeContext(epoch: 2)

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A")], context: ctx1
        )
        await coordinator.replaceEditorialSequence(
            [makeItem(id: "B")], context: ctx2
        )

        // Try to commit with the stale context (ctx1).
        let result = await coordinator.commitPublished(
            expectedIDs: ["A"], context: ctx1
        )
        XCTAssertFalse(result, "Commit with stale context should be rejected")
    }

    func test_commitPublished_rejectsMismatchedPrefix() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()
        // Items without images — none will be render-ready.
        // commitPublished should reject because the peek returns empty prefix,
        // not the expected IDs.
        let items = (0..<5).map { makeItem(id: "\($0)") }
        await coordinator.replaceEditorialSequence(items, context: ctx)

        let result = await coordinator.commitPublished(
            expectedIDs: ["0", "1", "2"], context: ctx
        )
        XCTAssertFalse(
            result,
            "Commit with IDs not matching render-ready prefix should be rejected"
        )
    }

    func test_commitPublished_acceptsValidPrefix() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        // Since items have imageURL: nil, the coordinator will resolve them
        // as .none immediately (no image to fetch). Let's verify by
        // preparing them and then committing.
        let items = (0..<3).map { makeItem(id: "\($0)") }
        await coordinator.replaceEditorialSequence(items, context: ctx)

        // fillRunway should prepare items. Since imageURL is nil, they'll
        // resolve to .none and become render-ready quickly.
        await coordinator.fillRunway(targetRenderReady: 3, context: ctx)

        // Wait for the condition the assertions are about — the contiguous prefix reaching
        // three render-ready cards — instead of a fixed 500ms. The old sleep turned a slow
        // preparation into a silent pass: the `guard` below returned without asserting anything.
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 3,
            maximumCount: 3,
            deadline: ContinuousClock().now.advanced(by: .seconds(30)),
            context: ctx
        )
        XCTAssertEqual(ready.count, 3, "all three image-less items must become render-ready within 30s")

        let peeked = await coordinator.peekRenderReadyPrefix(
            maximumCount: 3, context: ctx
        )
        XCTAssertEqual(peeked.count, 3, "the render-ready prefix must hold all three items")

        let result = await coordinator.commitPublished(
            expectedIDs: peeked.map(\.id), context: ctx
        )
        XCTAssertTrue(result, "Commit with matching prefix should succeed")
    }

    // MARK: - peekRenderReadyPrefix

    func test_peekRenderReadyPrefix_rejectsWrongContext() async {
        let coordinator = makeCoordinator()
        let ctx1 = makeContext(epoch: 1)
        let ctx2 = makeContext(epoch: 2)

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A")], context: ctx1
        )

        let cards = await coordinator.peekRenderReadyPrefix(
            maximumCount: 10, context: ctx2
        )
        XCTAssertTrue(cards.isEmpty, "Peek with wrong context should return empty")
    }

    func test_peekRenderReadyPrefix_isNonDestructive() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        let items = (0..<3).map { makeItem(id: "\($0)") }
        await coordinator.replaceEditorialSequence(items, context: ctx)
        await coordinator.fillRunway(targetRenderReady: 3, context: ctx)
        // Readiness signal instead of a fixed 500ms: without three ready cards the
        // "same IDs on repeated calls" assertion could pass on two peeks that both saw nothing.
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 3,
            maximumCount: 3,
            deadline: ContinuousClock().now.advanced(by: .seconds(30)),
            context: ctx
        )
        XCTAssertEqual(ready.count, 3, "all three image-less items must become render-ready within 30s")

        let first = await coordinator.peekRenderReadyPrefix(
            maximumCount: 3, context: ctx
        )
        let second = await coordinator.peekRenderReadyPrefix(
            maximumCount: 3, context: ctx
        )

        XCTAssertEqual(
            first.map(\.id), second.map(\.id),
            "Peek must be non-destructive — same IDs on repeated calls"
        )
    }

    // MARK: - waitForContiguousPrefix

    func test_waitForContiguousPrefix_returnsImmediatelyWhenReady() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        let items = (0..<5).map { makeItem(id: "\($0)") }
        await coordinator.replaceEditorialSequence(items, context: ctx)
        await coordinator.fillRunway(targetRenderReady: 5, context: ctx)
        // Establish the precondition by signal — five ready cards — before starting the clock:
        // the old 500ms sleep left it to luck whether anything was ready, and the test then
        // skipped its only assertion.
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 5, maximumCount: 5,
            deadline: ContinuousClock().now.advanced(by: .seconds(30)), context: ctx
        )
        XCTAssertEqual(ready.count, 5, "all five image-less items must become render-ready within 30s")

        let start = ContinuousClock().now
        let cards = await coordinator.waitForContiguousPrefix(
            minimumCount: 1, maximumCount: 5,
            deadline: ContinuousClock().now.advanced(by: .seconds(5)), context: ctx
        )
        let elapsed = start.duration(to: .now)

        XCTAssertEqual(cards.count, 5, "an already-ready prefix must be returned whole")
        XCTAssertLessThan(
            elapsed, .seconds(1),
            "Should return near-instantly when cards are already ready"
        )
    }

    func test_waitForContiguousPrefix_returnsEmptyOnWrongContext() async {
        let coordinator = makeCoordinator()
        let ctx1 = makeContext(epoch: 1)
        let ctx2 = makeContext(epoch: 2)

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A")], context: ctx1
        )

        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        let cards = await coordinator.waitForContiguousPrefix(
            minimumCount: 1, maximumCount: 5, deadline: deadline, context: ctx2
        )
        XCTAssertTrue(cards.isEmpty, "Should return empty for wrong context")
    }

    // MARK: - editorialAheadCount

    func test_editorialAheadCount_decreasesAfterCommit() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        let items = (0..<5).map { makeItem(id: "\($0)") }
        await coordinator.replaceEditorialSequence(items, context: ctx)
        await coordinator.fillRunway(targetRenderReady: 5, context: ctx)
        // Signal first: the commit below must act on a prefix that is actually ready, so wait
        // for it instead of sleeping a fixed 500ms and skipping the assertions when it was not.
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 5, maximumCount: 5,
            deadline: ContinuousClock().now.advanced(by: .seconds(30)), context: ctx
        )
        XCTAssertEqual(ready.count, 5, "all five image-less items must become render-ready within 30s")

        let before = await coordinator.editorialAheadCount
        XCTAssertEqual(before, 5, "All 5 items ahead of publish index")

        let peeked = await coordinator.peekRenderReadyPrefix(
            maximumCount: 5, context: ctx
        )
        XCTAssertEqual(peeked.count, 5, "the render-ready prefix must hold all five items")
        _ = await coordinator.commitPublished(
            expectedIDs: peeked.map(\.id), context: ctx
        )
        let after = await coordinator.editorialAheadCount
        XCTAssertEqual(
            after, 5 - peeked.count,
            "Ahead count should decrease by committed count"
        )
    }

    // MARK: - epoch guard

    func test_replaceEditorialSequence_rejectsOlderEpoch() async {
        let coordinator = makeCoordinator()
        let ctxNew = makeContext(epoch: 5)
        let ctxOld = makeContext(epoch: 3)

        await coordinator.replaceEditorialSequence(
            [makeItem(id: "A")], context: ctxNew
        )
        // Try to install older epoch — should be rejected.
        await coordinator.replaceEditorialSequence(
            [makeItem(id: "B")], context: ctxOld
        )

        let count = await coordinator.editorialCount
        XCTAssertEqual(count, 1, "Older epoch should not replace newer one")
    }

    // MARK: - commitPublished O(1) advance

    func test_commitPublished_advancesByExactCount() async {
        let coordinator = makeCoordinator()
        let ctx = makeContext()

        let items = (0..<10).map { makeItem(id: "\($0)") }
        await coordinator.replaceEditorialSequence(items, context: ctx)
        await coordinator.fillRunway(targetRenderReady: 10, context: ctx)
        // Wait for three render-ready cards — the precondition the commit below is about —
        // rather than sleeping 500ms and silently returning when they were not ready yet.
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 3, maximumCount: 3,
            deadline: ContinuousClock().now.advanced(by: .seconds(30)), context: ctx
        )
        XCTAssertEqual(ready.count, 3, "three image-less items must become render-ready within 30s")

        let peeked = await coordinator.peekRenderReadyPrefix(
            maximumCount: 3, context: ctx
        )
        XCTAssertEqual(peeked.count, 3, "the render-ready prefix must hold three items")

        let committed = await coordinator.commitPublished(
            expectedIDs: peeked.map(\.id), context: ctx
        )
        XCTAssertTrue(committed)

        let remaining = await coordinator.editorialAheadCount
        XCTAssertEqual(remaining, 7, "Should have 7 items remaining after committing 3")
    }

    // MARK: - An article's picture is looked up once

    private func insertFeedItem(id: String, url: String, into db: DatabaseQueue) throws {
        try db.write { db in
            try db.execute(
                sql: """
                    INSERT INTO feed_item
                      (id, source_url, source_title, region, category, title, excerpt, url,
                       published_at, fetched_at)
                    VALUES (?, 'https://example.com/feed', 'Source', 'world', 'news', 'Title',
                            'Excerpt', ?, 0, 0)
                    """,
                arguments: [id, url]
            )
        }
    }

    private func articleItem(id: String, url: String) -> FeedItem {
        FeedItem(
            id: id, sourceTitle: "Source", sourceURL: "https://example.com",
            category: "news", title: "Title", excerpt: "Excerpt",
            url: url, imageURL: nil, publishedAt: Date()
        )
    }

    private func articlePNG(width: Int = 120, height: Int = 80) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }.pngData()!
    }

    private func articleSession(timeout: TimeInterval = 6) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CardPreparationArticleProtocol.self]
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration)
    }

    private func imageSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func articleResponse(for request: URLRequest, image: URL) -> (HTTPURLResponse, Data) {
        articlePageResponse(for: request, image: image)
    }

    private func seedStoredArticleResolution(
        itemID: String, imageURL: URL, into db: DatabaseQueue
    ) async throws {
        let key = ImageCacheKey.forURL(imageURL)
        let now = Int64(Date().timeIntervalSince1970)
        let record = ImageResolutionRecord(
            itemID: itemID, candidateFingerprint: imageURL.absoluteString,
            state: ImageResolutionOutcome.resolved.rawValue, cacheKey: key,
            resolvedURL: imageURL.absoluteString, pixelWidth: 120, pixelHeight: 80, byteCount: 600,
            attemptCount: 1, lastAttemptAt: now, nextRetryAt: nil,
            failureClass: ImageResolutionSource.articleOpenGraph.rawValue, failureCode: nil, updatedAt: now
        )
        try await db.write { db in try record.save(db) }
    }

    private func prepare(
        _ items: [FeedItem], db: DatabaseQueue, epoch: UInt64, policy: RunwayPolicy = RunwayPolicy(),
        articleTimeout: TimeInterval = 6
    ) async -> (coordinator: CardPreparationCoordinator, context: FeedPresentationContext) {
        let store = MediaAssetStore(db: db, session: imageSession())
        let resolver = ArticleImageResolver(session: articleSession(timeout: articleTimeout))
        let coordinator = CardPreparationCoordinator(mediaStore: store, policy: policy, articleResolver: resolver)
        let context = makeContext(epoch: epoch)
        await coordinator.replaceEditorialSequence(items, context: context)
        await coordinator.fillRunway(targetRenderReady: items.count, context: context)
        return (coordinator, context)
    }

    private func waitReady(
        _ coordinator: CardPreparationCoordinator, count: Int, context: FeedPresentationContext, timeout: TimeInterval = 4
    ) async -> [PreparedFeedCard] {
        await coordinator.waitForContiguousPrefix(
            minimumCount: count, maximumCount: count,
            deadline: ContinuousClock().now.advanced(by: .seconds(timeout)), context: context
        )
    }

    /// The picture an article page gave this item before is still on disk: the card gets it and no page is asked.
    func testStoredArticleResolutionUsesCachedBytesWithoutRequestingThePage() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let id = "stored-\(UUID().uuidString)"
        let page = "https://article.test/stored-\(UUID().uuidString)"
        let imageURL = URL(string: "https://cdn.example.test/stored-\(UUID().uuidString).png")!
        let key = ImageCacheKey.forURL(imageURL)
        let data = articlePNG()
        try await DiskImageCache().store(data, key: key)
        defer { Task { await DiskImageCache().remove(key: key) } }
        try insertFeedItem(id: id, url: page, into: db)
        try await seedStoredArticleResolution(itemID: id, imageURL: imageURL, into: db)

        CardPreparationArticleProtocol.reset { request in
            articlePageResponse(for: request, image: imageURL)
        }
        StubURLProtocol.reset()
        StubURLProtocol.answer { _ in (200, ["Content-Type": "image/png"], data) }
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }

        let (coordinator, context) = await prepare([articleItem(id: id, url: page)], db: db, epoch: 1)
        let ready = await waitReady(coordinator, count: 1, context: context)
        XCTAssertEqual(ready.count, 1)
        if case .image = ready.first?.media {} else { XCTFail("the card must show the stored picture") }
        XCTAssertTrue(CardPreparationArticleProtocol.requested.isEmpty, "the article page must not be requested")
        XCTAssertTrue(StubURLProtocol.requests().isEmpty, "no network at all")
    }

    /// Two articles share one cover: both keep the resolution, and a fresh store and coordinator ask no page.
    func testTwoArticlesWithOneCoverKeepTheirResolution() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let pageOne = "https://article.test/one-\(suffix)", pageTwo = "https://article.test/two-\(suffix)"
        let idOne = "one-\(suffix)", idTwo = "two-\(suffix)"
        let cover = URL(string: "https://cdn.example.test/cover-\(suffix).png")!
        let coverKey = ImageCacheKey.forURL(cover)
        let data = articlePNG()
        defer { Task { await DiskImageCache().remove(key: coverKey) } }
        try insertFeedItem(id: idOne, url: pageOne, into: db)
        try insertFeedItem(id: idTwo, url: pageTwo, into: db)

        CardPreparationArticleProtocol.reset { request in
            articlePageResponse(for: request, image: cover)
        }
        StubURLProtocol.reset()
        StubURLProtocol.answer { _ in (200, ["Content-Type": "image/png"], data) }
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }

        let items = [articleItem(id: idOne, url: pageOne), articleItem(id: idTwo, url: pageTwo)]
        let (first, firstContext) = await prepare(items, db: db, epoch: 1)
        let firstReady = await waitReady(first, count: 2, context: firstContext, timeout: 6)
        XCTAssertEqual(firstReady.count, 2)
        XCTAssertTrue(firstReady.allSatisfy { if case .image = $0.media { return true } else { return false } })
        XCTAssertEqual(CardPreparationArticleProtocol.requested.count, 2)
        XCTAssertEqual(StubURLProtocol.requests().count, 1, "the cover is downloaded once")

        let pagesBefore = CardPreparationArticleProtocol.requested.count
        let downloadsBefore = StubURLProtocol.requests().count
        // A new store (cold memory) and coordinator, same database and disk cache.
        let (second, secondContext) = await prepare(items, db: db, epoch: 2)
        let secondReady = await waitReady(second, count: 2, context: secondContext, timeout: 3)
        XCTAssertEqual(secondReady.count, 2)
        XCTAssertTrue(secondReady.allSatisfy { if case .image = $0.media { return true } else { return false } })
        XCTAssertEqual(CardPreparationArticleProtocol.requested.count, pagesBefore, "no article page is asked again")
        XCTAssertEqual(StubURLProtocol.requests().count, downloadsBefore, "no download at all")
    }

    /// The article page never answers in time: the card goes out with its stand-in at the deadline, and the cards
    /// after it are published.
    func testAnArticlePageThatNeverAnswersDoesNotHoldTheDeadline() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let slowPage = "https://article.test/slow-\(suffix)", fastPage = "https://article.test/fast-\(suffix)"
        let slowID = "slow-\(suffix)", fastID = "fast-\(suffix)"
        let slowCover = URL(string: "https://cdn.example.test/slow-\(suffix).png")!
        let fastImage = URL(string: "https://cdn.example.test/fast-\(suffix).png")!
        let slowKey = ImageCacheKey.forURL(slowCover), fastKey = ImageCacheKey.forURL(fastImage)
        let data = articlePNG()
        defer {
            Task {
                await DiskImageCache().remove(key: slowKey)
                await DiskImageCache().remove(key: fastKey)
            }
        }
        try insertFeedItem(id: slowID, url: slowPage, into: db)
        try insertFeedItem(id: fastID, url: fastPage, into: db)

        CardPreparationArticleProtocol.reset { request in
            if request.url?.absoluteString.contains("/slow-") == true { return nil }
            return articlePageResponse(for: request, image: slowCover)
        }
        StubURLProtocol.reset()
        StubURLProtocol.answer { _ in (200, ["Content-Type": "image/png"], data) }
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }

        var policy = RunwayPolicy()
        policy.initialPublishedCount = 1
        policy.initialViewportDeadline = .milliseconds(150)
        policy.nearRunwayDeadline = .seconds(3)
        let slow = articleItem(id: slowID, url: slowPage)
        let fast = FeedItem(
            id: fastID, sourceTitle: "Source", sourceURL: "https://example.com", category: "news",
            title: "Title", excerpt: "Excerpt", url: fastPage, imageURL: fastImage.absoluteString, publishedAt: Date()
        )
        let started = ContinuousClock().now
        let (coordinator, context) = await prepare(
            [slow, fast], db: db, epoch: 1, policy: policy, articleTimeout: 1.5
        )
        let ready = await waitReady(coordinator, count: 2, context: context, timeout: 0.9)
        let elapsed = ContinuousClock().now - started
        XCTAssertEqual(ready.count, 2, "the slow article page must not hold the cards after it")
        XCTAssertLessThan(elapsed, .milliseconds(800))
        XCTAssertEqual(ready.first?.layout, .textOnly, "the slow card goes out with its stand-in")
        if case .image = ready.last?.media {} else { XCTFail("the next card is published with its picture") }
        // Let the unanswered page time out so it does not linger into another test.
        try? await Task.sleep(for: .milliseconds(1_600))
    }

    /// The stored resolution's bytes were evicted: the article page is asked again, as before.
    func testStoredArticleResolutionWithEvictedBytesAsksThePageAgain() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let page = "https://article.test/evicted-\(suffix)"
        let id = "evicted-\(suffix)"
        let cover = URL(string: "https://cdn.example.test/evicted-\(suffix).png")!
        let key = ImageCacheKey.forURL(cover)
        let data = articlePNG()
        await DiskImageCache().remove(key: key)
        defer { Task { await DiskImageCache().remove(key: key) } }
        try insertFeedItem(id: id, url: page, into: db)
        try await seedStoredArticleResolution(itemID: id, imageURL: cover, into: db)

        CardPreparationArticleProtocol.reset { request in
            articlePageResponse(for: request, image: cover)
        }
        StubURLProtocol.reset()
        StubURLProtocol.answer { _ in (200, ["Content-Type": "image/png"], data) }
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }

        let (coordinator, context) = await prepare([articleItem(id: id, url: page)], db: db, epoch: 1)
        let ready = await waitReady(coordinator, count: 1, context: context)
        XCTAssertEqual(ready.count, 1)
        if case .image = ready.first?.media {} else { XCTFail("the page is asked again and gives the picture") }
        XCTAssertEqual(CardPreparationArticleProtocol.requested.count, 1, "the page is asked when the bytes are gone")
    }

    /// The opening's stored rows are read together, in one query, so a feed of twenty cards does not make twenty reads.
    func testOpeningStoredResolutionRowsAreReadInOneQuery() async throws {
        let recorder = SQLTraceRecorder()
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { event in
                if case .statement(let statement) = event { recorder.record(statement.sql) }
            }
        }
        let db = try DatabaseQueue(configuration: configuration)
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let data = articlePNG()
        var items: [FeedItem] = []
        var keys: [String] = []
        for index in 0..<3 {
            let id = "opening-\(index)-\(suffix)"
            let page = "https://article.test/opening-\(index)-\(suffix)"
            let cover = URL(string: "https://cdn.example.test/opening-\(index)-\(suffix).png")!
            let key = ImageCacheKey.forURL(cover)
            keys.append(key)
            try await DiskImageCache().store(data, key: key)
            try insertFeedItem(id: id, url: page, into: db)
            try await seedStoredArticleResolution(itemID: id, imageURL: cover, into: db)
            items.append(articleItem(id: id, url: page))
        }
        defer { Task { for key in keys { await DiskImageCache().remove(key: key) } } }
        CardPreparationArticleProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html; charset=utf-8"]
            )!
            return (response, Data("<html></html>".utf8))
        }
        StubURLProtocol.reset()
        StubURLProtocol.answer { _ in (200, ["Content-Type": "image/png"], data) }
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }
        recorder.reset()
        let (coordinator, context) = await prepare(items, db: db, epoch: 1)
        let ready = await waitReady(coordinator, count: 3, context: context)
        XCTAssertEqual(ready.count, 3)
        XCTAssertTrue(ready.allSatisfy { if case .image = $0.media { return true } else { return false } })
        XCTAssertTrue(CardPreparationArticleProtocol.requested.isEmpty, "stored pictures ask no page")
        XCTAssertEqual(recorder.count, 1, "the opening's stored rows are read in one query")
    }

    /// With the shipped numbers the first page's article search gives up after one second, not six, and the card
    /// goes out with its stand-in.
    func testFirstPageArticleSearchGetsOneSecondWithShippedNumbers() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let id = "one-second-\(suffix)"
        let page = "https://article.test/one-second-\(suffix)"
        try insertFeedItem(id: id, url: page, into: db)
        CardPreparationArticleProtocol.reset { _ in nil }
        StubURLProtocol.reset()
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }
        let started = ContinuousClock().now
        let (coordinator, context) = await prepare(
            [articleItem(id: id, url: page)], db: db, epoch: 1, policy: RunwayPolicy(), articleTimeout: 6
        )
        let ready = await waitReady(coordinator, count: 1, context: context, timeout: 3)
        let elapsed = ContinuousClock().now - started
        XCTAssertEqual(ready.count, 1)
        XCTAssertEqual(ready.first?.layout, .textOnly)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(900), "shipped search budget is one second")
        XCTAssertLessThan(elapsed, .milliseconds(2200), "the card does not wait the six-second viewport budget")
        await coordinator.replaceEditorialSequence([], context: makeContext(epoch: 2))
    }

    /// A page that answered with no picture is remembered for seven days: a fresh coordinator asks no page again.
    func testAPageWithNoPictureIsStoredForSevenDays() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let id = "no-picture-\(suffix)"
        let page = "https://article.test/no-picture-\(suffix)"
        try insertFeedItem(id: id, url: page, into: db)
        CardPreparationArticleProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html; charset=utf-8"]
            )!
            return (response, Data("<html><head></head><body>No image here</body></html>".utf8))
        }
        StubURLProtocol.reset()
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }
        let item = articleItem(id: id, url: page)
        let (first, firstContext) = await prepare([item], db: db, epoch: 1)
        let firstReady = await waitReady(first, count: 1, context: firstContext)
        XCTAssertEqual(firstReady.count, 1)
        XCTAssertEqual(firstReady.first?.layout, .textOnly)
        XCTAssertEqual(CardPreparationArticleProtocol.requested.count, 1)

        let row = try await db.read { db in
            try ImageResolutionRecord.fetchOne(db, key: id)
        }
        XCTAssertEqual(row?.state, ImageResolutionOutcome.noImageConfirmed.rawValue)
        XCTAssertEqual((row?.nextRetryAt ?? 0) - (row?.updatedAt ?? 0), 7 * 86_400)
        await first.replaceEditorialSequence([], context: makeContext(epoch: 2))

        let (second, secondContext) = await prepare([item], db: db, epoch: 3)
        let secondReady = await waitReady(second, count: 1, context: secondContext)
        XCTAssertEqual(secondReady.count, 1)
        XCTAssertEqual(secondReady.first?.layout, .textOnly)
        XCTAssertEqual(CardPreparationArticleProtocol.requested.count, 1, "the page is not asked again within seven days")
    }

    /// A late page answer reaches the deferred retry of the same card, without a second page request.
    func testALateArticleAnswerReachesTheDeferredRetry() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let id = "late-\(suffix)"
        let page = "https://article.test/late-\(suffix)"
        let cover = URL(string: "https://cdn.example.test/late-\(suffix).png")!
        let key = ImageCacheKey.forURL(cover)
        let data = articlePNG()
        await DiskImageCache().remove(key: key)
        defer { Task { await DiskImageCache().remove(key: key) } }
        try insertFeedItem(id: id, url: page, into: db)
        CardPreparationArticleProtocol.reset { request in
            Thread.sleep(forTimeInterval: 1.4)
            return articlePageResponse(for: request, image: cover)
        }
        StubURLProtocol.reset()
        StubURLProtocol.answer { _ in (200, ["Content-Type": "image/png"], data) }
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }
        let store = MediaAssetStore(db: db, session: imageSession())
        let resolver = ArticleImageResolver(session: articleSession(timeout: 6))
        let coordinator = CardPreparationCoordinator(
            mediaStore: store, policy: RunwayPolicy(), articleResolver: resolver
        )
        let upgrades = MediaUpgradeRecorderBox()
        await coordinator.setMediaUpgradeHandler { _ in upgrades.record() }
        let context = makeContext(epoch: 1)
        let item = articleItem(id: id, url: page)
        await coordinator.replaceEditorialSequence([item], context: context)
        await coordinator.fillRunway(targetRenderReady: 1, context: context)
        let ready = await waitReady(coordinator, count: 1, context: context, timeout: 3)
        guard let card = ready.first else { return XCTFail("the card must go out with its stand-in") }
        XCTAssertEqual(card.layout, .textOnly)
        _ = await coordinator.commitPublished(expectedIDs: [card.id], context: context)
        let deadline = ContinuousClock().now.advanced(by: .seconds(4))
        while upgrades.count == 0, ContinuousClock().now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(upgrades.count, 0, "the late answer must reach the deferred retry")
        XCTAssertEqual(CardPreparationArticleProtocol.requested.count, 1, "the late answer reuses the one search")
        XCTAssertEqual(StubURLProtocol.requests().count, 1)
        await coordinator.replaceEditorialSequence([], context: makeContext(epoch: 2))
    }

    /// When the deferred retry is gone and nobody waits for the page any more, its request is cancelled.
    func testAnArticleSearchIsCancelledWhenNobodyWaits() async throws {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let suffix = UUID().uuidString
        let id = "cancelled-\(suffix)"
        let page = "https://article.test/cancelled-\(suffix)"
        try insertFeedItem(id: id, url: page, into: db)
        CardPreparationArticleProtocol.reset { _ in nil }
        StubURLProtocol.reset()
        defer {
            CardPreparationArticleProtocol.reset()
            StubURLProtocol.reset()
        }
        var policy = RunwayPolicy()
        policy.initialPublishedCount = 1
        policy.initialArticleSearchDeadline = .milliseconds(120)
        policy.initialViewportDeadline = .milliseconds(120)
        let (coordinator, context) = await prepare(
            [articleItem(id: id, url: page)], db: db, epoch: 1, policy: policy, articleTimeout: 6
        )
        let ready = await waitReady(coordinator, count: 1, context: context, timeout: 2)
        XCTAssertEqual(ready.count, 1)
        await coordinator.replaceEditorialSequence([], context: makeContext(epoch: 2))
        let deadline = ContinuousClock().now.advanced(by: .seconds(2))
        while !CardPreparationArticleProtocol.cancelled.contains(page), ContinuousClock().now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(CardPreparationArticleProtocol.cancelled.contains(page), "nobody waits: the page request stops")
    }
}

private final class SQLTraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statements = 0

    func record(_ sql: String) {
        guard sql.contains("FROM image_resolution") else { return }
        lock.lock()
        statements += 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        statements = 0
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return statements
    }
}

// MARK: - MediaAssetStore single-flight under cancellation

/// Lives in this file because the test target's project is not generated by XcodeGen: a new file
/// would need project.pbxproj surgery, and `xcodegen generate` rewrites hand-maintained keys in
/// `Info.plist` (it dropped `BGTaskSchedulerPermittedIdentifiers` and reset the build number when
/// tried). The class below is unrelated to the coordinator tests above it.
private actor WaitGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            if isOpen { continuation.resume(); return }
            waiter = continuation
        }
    }

    func open() {
        isOpen = true
        let pending = waiter
        waiter = nil
        pending?.resume()
    }

    var opened: Bool { isOpen }
}

private func articlePageResponse(for request: URLRequest, image: URL) -> (HTTPURLResponse, Data) {
    let html = #"<html><head><meta property="og:image" content="\#(image.absoluteString)"></head></html>"#
    let response = HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "text/html; charset=utf-8"]
    )!
    return (response, Data(html.utf8))
}

private final class CardPreparationArticleProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data)?)?
    nonisolated(unsafe) private static var urls: [String] = []
    nonisolated(unsafe) private static var cancelledURLs: [String] = []
    private static let lock = NSLock()

    static var cancelled: [String] {
        lock.lock()
        defer { lock.unlock() }
        return cancelledURLs
    }

    static var requested: [String] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }

    static func reset(_ handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data)?)? = nil) {
        lock.lock()
        Self.handler = handler
        urls = []
        cancelledURLs = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.urls.append(request.url?.absoluteString ?? "")
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler, request.url != nil, let (response, data) = handler(request) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.lock()
        if let url = request.url?.absoluteString { Self.cancelledURLs.append(url) }
        Self.lock.unlock()
    }
}

final class MediaAssetStoreSharedWaitTests: XCTestCase {

    /// The property that makes the single-flight usable under cancellation: the caller that leaves
    /// gets its answer **now**, while the work it was waiting for continues for the callers that
    /// stayed. `Task.value` does neither — it ignores cancellation, so the caller waited for the
    /// shared resolution (here: until the gate opens, i.e. for the safety timer) and the answer
    /// arrived late, with the limiter slot held until then.
    func test_cancelledWaiterReturnsBeforeSharedResolutionAndDoesNotCancelIt() async throws {
        let gate = WaitGate()
        let shared = Task<String, Error> {
            await gate.wait()
            return "resolved"
        }

        let stayer = Task { try await awaitSharedTaskRespectingCancellation(shared) }

        let leaverReturned = WaitGate()
        let leaver = Task<String, Error> {
            do {
                let value = try await awaitSharedTaskRespectingCancellation(shared)
                await leaverReturned.open()
                return value
            } catch {
                await leaverReturned.open()
                throw error
            }
        }

        // Let both waiters attach to the shared task before the cancellation lands.
        await Task.yield()

        // Whoever loses the race below must still end the test rather than stall the suite:
        // the target runs without test timeouts, so a hang here would hang the whole run.
        let safety = Task {
            try? await Task.sleep(for: .seconds(5))
            await gate.open()
        }

        leaver.cancel()
        await leaverReturned.wait()

        let waitedForSharedWork = await gate.opened
        XCTAssertFalse(
            waitedForSharedWork,
            "o waiter cancelado só voltou depois de a resolução compartilhada terminar"
        )

        await gate.open()
        let stayerValue = try await stayer.value
        XCTAssertEqual(stayerValue, "resolved", "quem espera deve receber o resultado")
        XCTAssertFalse(shared.isCancelled, "quem desiste não pode cancelar o trabalho dos outros")

        _ = try? await leaver.value
        safety.cancel()
    }
}

/// Contratos de persistência de imagem que a suíte não cobria: o round-trip do
/// `ImageResolutionRecord` contra o schema **real** (não uma tabela forjada) e a
/// regra de que um bitmap já em memória nunca é reportado como miss.
@MainActor
final class ImageResolutionPersistenceTests: XCTestCase {

    private func makeMigratedQueue() throws -> DatabaseQueue {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        return db
    }

    private func insertFeedItem(id: String, into db: DatabaseQueue) throws {
        try db.write { db in
            try db.execute(
                sql: """
                    INSERT INTO feed_item
                      (id, source_url, source_title, region, category, title, excerpt, url,
                       published_at, fetched_at)
                    VALUES (?, 'https://example.com/feed', 'Source', 'world', 'news', 'Title',
                            'Excerpt', 'https://example.com/a', 0, 0)
                    """,
                arguments: [id]
            )
        }
    }

    private func makeRecord(cacheKey: String, width: Int, height: Int, bytes: Int) -> ImageResolutionRecord {
        ImageResolutionRecord(
            itemID: "item-1",
            candidateFingerprint: "fp",
            state: ImageResolutionOutcome.resolved.rawValue,
            cacheKey: cacheKey,
            resolvedURL: "https://example.com/i.png",
            pixelWidth: width,
            pixelHeight: height,
            byteCount: bytes,
            attemptCount: 1,
            lastAttemptAt: 1,
            nextRetryAt: nil,
            failureClass: ImageResolutionSource.directImageURL.rawValue,
            failureCode: nil,
            updatedAt: 1
        )
    }

    private func makePNG(width: Int, height: Int) -> Data {
        // Escala 1: sem isso o renderer desenha em 3× no simulador e o PNG sai
        // com o triplo dos pixels pedidos.
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return image.pngData()!
    }

    /// O record é gravado pelo caminho Codable do GRDB contra a tabela criada pela
    /// migração real. Se o mapeamento de tabela/colunas divergir do schema, `save`
    /// falha — e nada na suíte atual percebe, porque o único harness de
    /// MediaAssetStore forja uma `image_resolution` com outras colunas.
    func testImageResolutionRecordRoundTripsAgainstTheRealSchema() async throws {
        let db = try makeMigratedQueue()
        try insertFeedItem(id: "item-1", into: db)

        let cacheKey = "img_\(UUID().uuidString)"
        let record = makeRecord(cacheKey: cacheKey, width: 120, height: 60, bytes: 4096)
        try await db.write { db in
            try record.save(db)
        }

        let fetched = try await db.read { db in
            try ImageResolutionRecord
                .filter(ImageResolutionRecord.Columns.cacheKey == cacheKey)
                .fetchOne(db)
        }

        XCTAssertEqual(fetched?.itemID, "item-1")
        XCTAssertEqual(fetched?.pixelWidth, 120)
        XCTAssertEqual(fetched?.pixelHeight, 60)
        XCTAssertEqual(fetched?.byteCount, 4096)
        XCTAssertEqual(fetched?.state, ImageResolutionOutcome.resolved.rawValue)
    }

    /// O irmão `ImageRetryQueueRecord` é gravado por SQL cru hoje, mas o mapeamento
    /// tem de existir para o dia em que passe a usar as APIs de record do GRDB.
    func testImageRetryQueueRecordRoundTripsAgainstTheRealSchema() async throws {
        let db = try makeMigratedQueue()
        try insertFeedItem(id: "item-2", into: db)

        let record = ImageRetryQueueRecord(
            itemID: "item-2",
            state: "pending",
            retryCount: 0,
            nextRetryAt: 60,
            lastError: nil,
            createdAt: 1,
            updatedAt: 1
        )
        try await db.write { db in
            try record.save(db)
        }

        let fetched = try await db.read { db in
            try ImageRetryQueueRecord.fetchOne(db, key: "item-2")
        }
        XCTAssertEqual(fetched?.state, "pending")
        XCTAssertEqual(fetched?.nextRetryAt, 60)
    }

    /// A blog declares a picture 72 pixels wide, and the card of a followed term showed it blurred.
    func testTheLargerPictureIsTriedBeforeTheThumbnail() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let store = MediaAssetStore(db: try makeMigratedQueue(), session: URLSession(configuration: configuration))
        let small = makePNG(width: 72, height: 72), large = makePNG(width: 700, height: 700)
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        StubURLProtocol.answer { request in
            let address = request.url!.absoluteString
            if address.contains("/s1600/") { return address.contains("gone") ? (404, [:], Data()) : (200, [:], large) }
            return (200, [:], small)
        }
        func width(_ name: String) async -> Int? {
            let url = URL(string: "https://1.bp.blogspot.com/a/\(UUID().uuidString)/s72-w400-h400-c/\(name).png")!
            defer { Task { await DiskImageCache().remove(key: ImageCacheKey.forURL(url)) } }
            return await store.resolve(
                request: ImageResolutionRequest(itemID: "x", url: url, cacheKey: nil, source: .directImageURL)
            )?.pixelWidth
        }
        let found = await width("photo"), missing = await width("gone")
        XCTAssertEqual(found, 700)
        XCTAssertEqual(missing, 72, "a site without the larger one still gives what it declared")
    }

    /// `resolve` com o bitmap já em memória devolvia `nil` quando a leitura do
    /// metadado falhava — o card virava placeholder apesar da imagem pronta.
    func testResolveKeepsABitmapThatIsAlreadyInMemory() async throws {
        let db = try makeMigratedQueue()
        let store = MediaAssetStore(db: db)

        let cacheKey = "img_\(UUID().uuidString)"
        let data = makePNG(width: 64, height: 32)
        try await DiskImageCache().store(data, key: cacheKey)

        let decoded = await store.decodedImage(for: cacheKey)
        XCTAssertNotNil(decoded, "a imagem semeada precisa decodificar, senão o teste não prova nada")

        // (1) Sem linha de metadado: o bitmap em memória continua sendo um asset resolvido.
        let withoutRow = await store.resolve(
            request: ImageResolutionRequest(itemID: "item-1", url: nil, cacheKey: cacheKey, source: .directImageURL)
        )
        XCTAssertNotNil(withoutRow, "bitmap já em memória não pode ser reportado como miss")
        XCTAssertEqual(withoutRow?.pixelWidth, 64)
        XCTAssertEqual(withoutRow?.pixelHeight, 32)
        XCTAssertEqual(withoutRow?.byteCount, data.count)

        // (2) Com a linha gravada, o metadado persistido manda (não a reconstrução).
        try insertFeedItem(id: "item-1", into: db)
        let persisted = makeRecord(cacheKey: cacheKey, width: 7, height: 9, bytes: 11)
        try await db.write { db in
            try persisted.save(db)
        }

        let withRow = await store.resolve(
            request: ImageResolutionRequest(itemID: "item-1", url: nil, cacheKey: cacheKey, source: .directImageURL)
        )
        XCTAssertEqual(withRow?.pixelWidth, 7, "a linha persistida deve vencer a reconstrução")
        XCTAssertEqual(withRow?.pixelHeight, 9)
        XCTAssertEqual(withRow?.byteCount, 11)

        await DiskImageCache().remove(key: cacheKey)
    }
}

// MARK: - ImageResolutionQueue: retry scheduling and lease recovery

/// Records what the queue reports. Only used as a `configure(delegate:)`
/// argument here — none of these tests depend on a callback.
@MainActor
private final class RecordingImageResolutionDelegate: ImageResolutionQueueDelegate {
    private(set) var resolvedIDs: [String] = []
    private(set) var exhaustedIDs: [String] = []

    func imageResolutionQueue(didResolveImageFor itemID: String) { resolvedIDs.append(itemID) }
    func imageResolutionQueue(didExhaustRetriesFor itemID: String) { exhaustedIDs.append(itemID) }
}

/// S01. The queue's poll loop asked "is anything eligible *right now*" and, on
/// `no`, stopped — so the row it had just rescheduled 30 s (up to 6 h) into the
/// future sat in the table with nobody to wake up for it, and a row left
/// `in_progress` by a run that died mid-resolution was selected by no query at
/// all. Both tests reach the row only if the loop gets to it, and neither
/// touches the network: the item exists but offers no artwork path, so a
/// completed attempt always ends in a terminal write (`failed`).
@MainActor
final class ImageResolutionQueueSchedulingTests: XCTestCase {

    private func makeMigratedQueue() throws -> DatabaseQueue {
        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        return db
    }

    /// An item with no artwork source at all: `url` is not an http(s) URL, so
    /// `canResolveArticleImage` is false, and `image_url` is absent. `resolve`
    /// therefore finishes with `markFailed` — the state change these tests watch.
    private func insertArtworklessItem(id: String, into db: DatabaseQueue) throws {
        try db.write { db in
            try db.execute(
                sql: """
                    INSERT INTO feed_item
                      (id, source_url, source_title, region, category, title, excerpt, url,
                       published_at, fetched_at)
                    VALUES (?, 'https://example.com/feed', 'Source', 'world', 'news', 'Title',
                            'Excerpt', '', 0, 0)
                    """,
                arguments: [id]
            )
        }
    }

    private func insertQueueRow(
        id: String, state: String, nextRetryAt: Int, updatedAt: Int, into db: DatabaseQueue
    ) throws {
        try db.write { db in
            try db.execute(
                sql: """
                    INSERT INTO image_retry_queue
                      (item_id, state, retry_count, next_retry_at, created_at, updated_at)
                    VALUES (?, ?, 3, ?, ?, ?)
                    """,
                arguments: [id, state, nextRetryAt, updatedAt, updatedAt]
            )
        }
    }

    private func state(of id: String, in db: DatabaseQueue) async throws -> String? {
        try await db.read { db in
            try String.fetchOne(
                db, sql: "SELECT state FROM image_retry_queue WHERE item_id = ?",
                arguments: [id]
            )
        }
    }

    /// Bounded wait: this target runs without `-test-timeouts-enabled`, so a wait
    /// without a deadline would hang the whole run instead of failing one test.
    private func waitForState(
        _ expected: String, of id: String, in db: DatabaseQueue, timeout: TimeInterval = 15
    ) async throws -> String? {
        let deadline = ContinuousClock().now.advanced(by: .seconds(timeout))
        var current = try await state(of: id, in: db)
        while current != expected, ContinuousClock().now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            current = try await state(of: id, in: db)
        }
        return current
    }

    /// The retry date is a second away: the loop has to wait for it and come
    /// back. The old loop found nothing eligible, cleared its task and left the
    /// row `pending` forever.
    func test_wakesAtTheScheduledRetryDateInsteadOfAbandoningTheRow() async throws {
        let db = try makeMigratedQueue()
        let itemID = "ghost-\(UUID().uuidString)"
        try insertArtworklessItem(id: itemID, into: db)
        let now = Int(Date().timeIntervalSince1970)
        try insertQueueRow(id: itemID, state: "pending", nextRetryAt: now + 1, updatedAt: now, into: db)

        let queue = ImageResolutionQueue(db: db)
        await queue.configure(delegate: RecordingImageResolutionDelegate())
        defer { Task { await queue.stop() } }

        let finalState = try await waitForState("failed", of: itemID, in: db)
        XCTAssertEqual(
            finalState, "failed",
            "a linha pendente com data futura nunca foi acordada pelo poll"
        )
    }

    /// A run that died between writing `in_progress` and writing the outcome
    /// leaves a row no query selects: reopening the app must put it back in the
    /// queue instead of losing the item's retry.
    func test_recoversAnInProgressRowLeftBehindAtStartup() async throws {
        let db = try makeMigratedQueue()
        let itemID = "orphan-\(UUID().uuidString)"
        try insertArtworklessItem(id: itemID, into: db)
        let now = Int(Date().timeIntervalSince1970)
        try insertQueueRow(id: itemID, state: "in_progress", nextRetryAt: now, updatedAt: now, into: db)

        let queue = ImageResolutionQueue(db: db)
        await queue.configure(delegate: RecordingImageResolutionDelegate())
        defer { Task { await queue.stop() } }

        let finalState = try await waitForState("failed", of: itemID, in: db)
        XCTAssertEqual(
            finalState, "failed",
            "a linha in_progress órfã nunca voltou para a fila"
        )
    }
}

// MARK: - S06: retry of an already published card must not re-enter the runway

/// Records that the coordinator asked the store to heal a published card.
private final class MediaUpgradeRecorderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var upgrades = 0

    func record() {
        lock.lock()
        upgrades += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return upgrades
    }
}

/// S06 with the order controlled: the card is published **first**, and only then
/// does the retry for that same item finish.
///
/// `storeResolved`/`storeRenderReady` accepted that late write unconditionally,
/// so an ID that `commitPublished` had already removed from `orderedItems` —
/// and that `trimToPublishedIndex()` had removed from the maps — came back into
/// `resolvedByID`/`renderReadyByID`. `fillRunway` reads
/// `renderReadyByID.count` as its ready depth, so an orphan entry counted as
/// runway that no composition could ever publish.
///
/// The order does not depend on timing luck: the item's deadline (2 ms) is far
/// shorter than the disk resolution of the 9 MP image seeded for its URL, so the
/// placeholder card is ready — and published — while that resolution is still
/// running. The retry is what must *not* be lost: it still reaches
/// `mediaUpgradeHandler` (the recorder proves it ran), which is the path that
/// heals a published card in place. Only the runway write is refused.
@MainActor
final class CardPreparationPublishedRetryTests: XCTestCase {

    private func makePNG(side: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side), format: format
        )
        let image = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        return image.pngData()!
    }

    func test_lateRetryForAPublishedCardDoesNotReenterTheRunway() async throws {
        // 9 MP on disk, no network anywhere in this test: the image is served by
        // the same disk cache the resolution path reads first.
        let imageURL = URL(string: "https://cdn.example.com/slow-\(UUID().uuidString).png")!
        let cacheKey = ImageCacheKey.forURL(imageURL)
        try await DiskImageCache().store(makePNG(side: 3000), key: cacheKey)
        defer { Task { await DiskImageCache().remove(key: cacheKey) } }

        let db = try DatabaseQueue()
        try FeedStore.migrate(db)
        let store = MediaAssetStore(db: db)
        var policy = RunwayPolicy()
        // Short enough that a 9 MP disk resolution cannot win the race.
        policy.initialViewportDeadline = .milliseconds(2)
        let coordinator = CardPreparationCoordinator(mediaStore: store, policy: policy)

        let upgrades = MediaUpgradeRecorderBox()
        await coordinator.setMediaUpgradeHandler { _ in upgrades.record() }

        let item = FeedItem(
            id: "card-1", sourceTitle: "Source", sourceURL: "https://example.com",
            category: "news", title: "Title", excerpt: "Excerpt",
            url: "https://example.com/card-1", imageURL: imageURL.absoluteString,
            publishedAt: Date()
        )
        let ctx = FeedPresentationContext(
            epoch: 1, mode: .main, filterGeneration: 0, presetGeneration: 0
        )

        await coordinator.replaceEditorialSequence([item], context: ctx)
        await coordinator.fillRunway(targetRenderReady: 1, context: ctx)

        // 1. The card exists and goes out without artwork — the state the retry
        //    then works on.
        let ready = await coordinator.waitForContiguousPrefix(
            minimumCount: 1, maximumCount: 1,
            deadline: ContinuousClock().now.advanced(by: .seconds(15)), context: ctx
        )
        guard let card = ready.first else {
            return XCTFail("o card precisa existir antes de o retry terminar")
        }
        if case .image = card.media {
            XCTFail("o card saiu com a imagem: o deadline curto não foi exercido e o retry não é o caminho testado")
        }

        // 2. Publish it. From here on the ID is out of `orderedItems`.
        let committed = await coordinator.commitPublished(expectedIDs: [card.id], context: ctx)
        XCTAssertTrue(committed, "o placeholder precisa ser publicado antes do retry")

        // 3. Let the late retry finish (bounded wait: the target runs without test timeouts).
        let waitDeadline = ContinuousClock().now.advanced(by: .seconds(15))
        while upgrades.count == 0, ContinuousClock().now < waitDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(
            upgrades.count, 0,
            "o retry tardio precisa ter resolvido e pedido o heal do card publicado"
        )

        // 4. What the fix is about: no runway entry for a card that is already out.
        let diagnostics = await coordinator.editorialDiagnostics
        XCTAssertTrue(
            diagnostics.contains("ready=0 "),
            "o retry tardio recriou uma entrada de runway para um card publicado: \(diagnostics)"
        )
        XCTAssertTrue(
            diagnostics.contains("resolved=0 "),
            "o retry tardio recriou uma entrada resolvida para um card publicado: \(diagnostics)"
        )
    }
}
