import XCTest
@testable import feedmine

/// The feed's self-report calls the defects a reader would, and stays quiet about a healthy feed.
@MainActor
final class FeedHealthTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 0)
    private lazy var health = FeedHealth(clock: { [unowned self] in now })

    func testAHealthyFeedPassesAndUnusedPartsClaimNothing() {
        page(0..<12)
        read(0, points: 0)
        read(2, points: 800)
        XCTAssertEqual(verdict("photos"), .ok)
        XCTAssertEqual(verdict("photosReadyBeforeShown"), .ok)
        XCTAssertEqual(verdict("scrollWithoutJumps"), .ok)
        XCTAssertEqual(verdict("endlessScroll"), .ok)
        XCTAssertEqual(verdict("noRepeats"), .ok)
        XCTAssertEqual(verdict("sourcesMixed"), .ok)
        XCTAssertEqual(verdict("cardsOpen"), .noData)
        XCTAssertEqual(verdict("backgroundRefresh"), .noData)
    }

    /// Measured: in one swipe the offset barely moved while the rows above were released, the scroll view
    /// then corrected itself by 800 points, and the reader went from card 21 to card 46.
    func testAGestureThatRunsThroughCardsItDidNotScrollIsAJump() {
        page(0..<60)
        read(21, points: 4_000)
        for step in 1...25 {
            advance(0.1)
            health.scrolled(to: 4_000 + Double(step) * 40 - (step > 20 ? 800 : 0))
            health.viewportChanged(["\(21 + step)"])
            // The report is written while the finger is still moving.
            _ = health.checks
        }
        XCTAssertEqual(verdict("scrollWithoutJumps"), .failed)
        XCTAssertEqual(health.checks.first { $0.name == "scrollWithoutJumps" }?.detail,
                       "1 of 1 gestures skipped content, largest 25 cards")
    }

    func testAFastFlingOverEveryCardIsNotAJump() {
        page(0..<60)
        read(0, points: 0)
        for step in 1...20 {
            advance(0.05)
            health.scrolled(to: Double(step) * 290)
            health.viewportChanged(["\(step * 290 / 380)"])
        }
        XCTAssertEqual(verdict("scrollWithoutJumps"), .ok)
    }

    func testEmptyFramesAndLatePhotosAreDifferentAnswers() {
        page(0..<3, image: .missing)
        for id in ["0", "1", "2"] { health.cardBecameVisible(id) }
        XCTAssertEqual(verdict("photos"), .failed)
        XCTAssertEqual(verdict("photosReadyBeforeShown"), .noData)

        page(0..<3, image: .notDrawn)
        health.cardBecameVisible("0")
        page(0..<3)
        XCTAssertEqual(verdict("photosReadyBeforeShown"), .failed)
    }

    /// A card that scrolled by lets go of its photo. The reader saw it with one.
    func testAPassedCardThatReleasedItsPhotoWasStillSeenWithIt() {
        page(0..<3)
        for id in ["0", "1", "2"] { health.cardBecameVisible(id) }
        page(0..<3, image: .notDrawn)
        XCTAssertEqual(verdict("photos"), .ok)
        XCTAssertEqual(verdict("photosReadyBeforeShown"), .ok)
    }

    func testRepeatsAndRunsOfOneSourceAreSeenAcrossReleasedCards() {
        page(0..<5)
        page(5..<10, content: { "c\($0 - 5)" })
        XCTAssertEqual(verdict("noRepeats"), .failed)
        XCTAssertEqual(verdict("sourcesMixed"), .ok)
        page(10..<12, source: { _ in "same" })
        XCTAssertEqual(verdict("sourcesMixed"), .failed, "two in a row is what a reader notices")
    }

    /// "Portugueses no Mundo - programa" is the title of every episode of that show.
    func testTwoEpisodesWithTheSameTitleAreNotARepeat() {
        let monday = Date(timeIntervalSince1970: 1_797_066_900), next = monday.addingTimeInterval(604_800)
        func content(_ date: Date) -> String { FeedHealth.content(source: "Show", title: "Programme", published: date) }
        XCTAssertNotEqual(content(monday), content(next))
        XCTAssertEqual(content(monday), content(monday))
    }

    /// Measured on the phone: no post came back and no source stood next to itself, yet the same few names
    /// returned every thirteen cards, and to the reader that is a feed that repeats itself.
    func testTheSameFewSourcesTakingTurnsIsNotAMix() {
        page(0..<60, source: { "s\($0 % 13)" })
        XCTAssertEqual(verdict("sourcesMixed"), .ok)
        XCTAssertEqual(verdict("sourcesWaitTheirTurn"), .failed)
    }

    func testSourcesThatWaitTheirTurnPass() {
        page(0..<120, source: { "s\($0 % 50)" })
        XCTAssertEqual(verdict("sourcesWaitTheirTurn"), .ok)
    }

    func testWaitingAtTheEndIsMeasuredUntilMoreArrives() {
        page(0..<3)
        read(2, points: 0)
        advance(0.5)
        page(3..<6)
        XCTAssertEqual(verdict("endlessScroll"), .ok)
        read(5, points: 900)
        advance(5)
        XCTAssertEqual(verdict("endlessScroll"), .failed, "still waiting counts")
    }

    /// A reader stuck at the end causes no event at all, so the file has to learn about it by itself.
    func testTheReportOnDiskSaysTheReaderIsStuck() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let health = FeedHealth(file: file)
        health.pageChanged([FeedHealth.Card(
            id: "0", ordinal: 0, content: "c", source: "s",
            hasPublishedImage: true, drawsImage: true, reservesFrame: true
        )], isNewEdition: true)
        health.viewportChanged(["0"])
        try await Task.sleep(for: .seconds(4))
        let written = try JSONDecoder().decode([FeedHealth.Check].self, from: Data(contentsOf: file))
        XCTAssertEqual(written.first { $0.name == "endlessScroll" }?.verdict, .failed)
    }

    func testOpeningsAndBackgroundReportWhatHappened() {
        health.opened(.page, succeeded: true)
        XCTAssertEqual(verdict("cardsOpen"), .ok)
        health.opened(.audio, succeeded: false)
        XCTAssertEqual(verdict("cardsOpen"), .failed)
        health.backgroundFinished(committed: 0, failed: 2)
        XCTAssertEqual(verdict("backgroundRefresh"), .failed)
    }

    // MARK: - Fixtures

    private enum Image { case drawn, notDrawn, missing }

    private func page(
        _ ordinals: Range<Int>, image: Image = .drawn,
        content: (Int) -> String = { "c\($0)" }, source: (Int) -> String = { "s\($0 % 4)" }
    ) {
        health.pageChanged(ordinals.map {
            FeedHealth.Card(
                id: "\($0)", ordinal: $0, content: content($0), source: source($0),
                hasPublishedImage: image != .missing, drawsImage: image == .drawn, reservesFrame: true
            )
        }, isNewEdition: false)
    }

    /// Settles on one card, a second after the last gesture.
    private func read(_ ordinal: Int, points: Double) {
        advance(1)
        health.scrolled(to: points)
        health.viewportChanged(["\(ordinal)"])
        health.cardBecameVisible("\(ordinal)")
    }

    private func advance(_ seconds: TimeInterval) { now += seconds }

    private func verdict(_ name: String) -> FeedHealth.Check.Verdict? {
        health.checks.first { $0.name == name }?.verdict
    }
}
