import FeedDomain
import XCTest

@testable import FeedRuntime

/// Subjects take turns inside the turns of the kinds, each as often as it is due.
final class FeedLaneTests: SelectionTestCase {
    private func choice(_ source: String, _ index: Int, audio: Bool = false, age: TimeInterval = 0) throws -> SelectionChoice {
        let key = stableKey("\(source)-\(index)")
        let date = SelectionInstant.offset(-age)
        let candidate = SupplyCandidate(
            stableKey: key, originRecordID: try OriginRecordID(1), originRevisionID: try OriginRevisionID(1),
            payloadDigestHex: String(repeating: "0", count: 32), sourceKey: try sourceKey(source), providerKey: nil,
            mediaRoles: audio ? [.audio] : [], filterText: source, observedAt: date, sortDate: date,
            sortDateIsFallback: false, sortDatePolicyVersion: SortDatePolicy.currentVersion
        )
        let score = SelectionScore(preferenceBonus: 0, explorationBonus: 0, matchedPreferences: [], isExploration: false)
        return SelectionChoice(
            candidate: candidate, score: score,
            orderKey: SelectionOrderKey(score: score.normalized, sortDate: date, stableKey: key),
            clusterKey: key, relaxationReasons: []
        )
    }

    /// "news-3" is the third source of the lane "news".
    private static let lanes: [String: FeedLane] = [
        "news": FeedLane("news", every: 4), "science": FeedLane("science", every: 6),
        "books": FeedLane("books", every: 6), "gem": FeedLane("gem", subject: "books", every: 6),
        "rest": FeedLane("rest", subject: nil, every: 20),
    ]
    private static let lane: @Sendable (EditorialSourceKey) -> FeedLane? = { key in
        lanes.first { key.catalogIdentity.contains($0.key + "-") }?.value
    }

    private func arrange(
        _ choices: [SelectionChoice], lastShown: [EditorialSourceKey: Int64] = [:], limit: Int = 24
    ) -> [String] {
        SourceRotation(
            lastShown: lastShown, previousKind: nil, previousSource: nil, kind: SourceRotation.declaredKind, lane: Self.lane
        )
        .arrange(choices.sorted { $0.orderKey < $1.orderKey }, limit: limit, moreSourcesMayCome: true)
        .map { String($0.candidate.filterText.split(separator: "-")[0]) }
    }

    /// The rest had the newest stories, and the first page was made of it.
    func testThePickedSourcesOpenAndTheRestComesALittleAtATime() throws {
        var pool: [SelectionChoice] = []
        for index in 0..<30 {
            pool.append(try choice("rest-\(index)", 0))
            for name in ["news", "science", "books", "gem"] { pool.append(try choice("\(name)-\(index)", 0, age: 86_400)) }
        }
        let page = arrange(pool)
        XCTAssertEqual(page.count, 24)
        XCTAssertFalse(page.prefix(8).contains("rest"))
        XCTAssertTrue((1...3).contains(page.filter { $0 == "rest" }.count), "\(page)")
        XCTAssertGreaterThan(page.filter { $0 == "news" }.count, page.filter { $0 == "science" }.count - 1)
        XCTAssertEqual(Set(page).count, 5)
        for (left, right) in zip(page, page.dropFirst()) {
            XCTAssertNotEqual(left, right)
            XCTAssertFalse(Set([left, right]) == ["books", "gem"], "two cards on books, one after the other: \(page)")
        }
    }

    /// The others were due more often than any one subject, and took every turn the missing subjects left.
    func testTheOthersDoNotTakeTheTurnsOfTheSubjectsThatHaveNothing() throws {
        let lanes = ["news": FeedLane("news", every: 11), "science": FeedLane("science", every: 17), "rest": FeedLane("rest", subject: nil, every: 8)]
        var pool: [SelectionChoice] = []
        for index in 0..<40 { for name in lanes.keys.sorted() { pool.append(try choice("\(name)-\(index)", 0)) } }
        let page = SourceRotation(
            lastShown: [:], previousKind: nil, previousSource: nil, kind: SourceRotation.declaredKind,
            lane: { key in lanes.first { key.catalogIdentity.contains($0.key + "-") }?.value }
        ).arrange(pool, limit: 24, moreSourcesMayCome: true).map { String($0.candidate.filterText.split(separator: "-")[0]) }
        XCTAssertEqual(page.first, "news")
        XCTAssertLessThanOrEqual(page.filter { $0 == "rest" }.count, 12, "\(page)")
        XCTAssertGreaterThanOrEqual(page.filter { $0 == "science" }.count, 4, "\(page)")
    }

    /// A phone in use had hundreds of the others stored and a few of the picked: the page was filled with the others.
    func testAPageEndsRatherThanFillWithTheOthers() throws {
        let shown = [try sourceKey("rest-900"): Int64(500), try sourceKey("news-900"): 499]
        var pool: [SelectionChoice] = []
        for index in 0..<60 { pool.append(try choice("rest-\(index)", 0, audio: index % 2 == 0)) }
        for index in 0..<4 {
            pool.append(try choice("science-\(index)", 0, audio: index % 2 == 0, age: 86_400))
            pool.append(try choice("books-\(index)", 0, audio: index % 2 == 0, age: 86_400))
        }
        let page = arrange(pool, lastShown: shown)
        XCTAssertGreaterThan(page.count, 4)
        XCTAssertFalse(page.contains("rest"), "\(page)")
    }

    /// Nor does it go on with one kind of content while there are others: they are asked for.
    func testAPageEndsRatherThanRepeatAKind() throws {
        let shown = [try sourceKey("rest-900"): Int64(500)]
        var pool: [SelectionChoice] = []
        for index in 0..<60 { pool.append(try choice("rest-\(index)", 0)) }
        for index in 0..<12 { pool.append(try choice("science-\(index)", 0, audio: true)) }
        for index in 0..<3 { pool.append(try choice("books-\(index)", 0)) }
        let page = arrange(pool, lastShown: shown)
        XCTAssertEqual(page.filter { $0 == "books" }.count, 3)
        XCTAssertLessThanOrEqual(page.count, 7, "\(page)")
        XCTAssertFalse(page.contains("rest"), "\(page)")
    }

    /// The feed goes on when none of the picked has anything.
    func testTheOthersFillThePageWhenThereIsNobodyElse() throws {
        let shown = [try sourceKey("rest-900"): Int64(500)]
        let pool = try (0..<30).map { try choice("rest-\($0)", 0) } + [try choice("news-1", 0)]
        XCTAssertEqual(arrange(pool, lastShown: shown).count, 24)
    }

    func testKindsStillAlternate() throws {
        var pool: [SelectionChoice] = []
        for index in 0..<12 {
            pool.append(try choice("news-\(index)", 0, audio: index < 2))
            pool.append(try choice("science-\(index)", 0, audio: true))
        }
        let ordered = SourceRotation(
            lastShown: [:], previousKind: nil, previousSource: nil, kind: SourceRotation.declaredKind, lane: Self.lane
        ).arrange(pool, limit: 20, moreSourcesMayCome: true).map { $0.candidate.mediaRoles.contains(.audio) }
        for (left, right) in zip(ordered, ordered.dropFirst()) { XCTAssertNotEqual(left, right) }
    }

    /// With thousands of the others never shown, the picked ones would have been seen once and never again.
    func testAPickedSourceComesBackWhenItsSubjectIsDueAndTheNewOnesOfItGoFirst() throws {
        var shown: [EditorialSourceKey: Int64] = [:]
        for index in 0..<10 { shown[try sourceKey("news-\(index)")] = Int64(index + 1) }
        for index in 100..<140 { shown[try sourceKey("rest-\(index)")] = Int64(index + 1) }
        var pool: [SelectionChoice] = []
        for index in 0..<11 { pool.append(try choice("news-\(index)", 1, age: Double(index))) }
        for index in 0..<20 { pool.append(try choice("rest-\(index)", 1)) }
        let page = SourceRotation(
            lastShown: shown, previousKind: nil, previousSource: nil, kind: SourceRotation.declaredKind, lane: Self.lane
        ).arrange(pool, limit: 10, moreSourcesMayCome: true).map(\.candidate.filterText)
        XCTAssertEqual(page.first, "news-10")
        XCTAssertGreaterThan(page.filter { $0.hasPrefix("news") }.count, 4, "\(page)")
    }

    func testTheTurnsGoOnFromThePageBefore() throws {
        let shown = [try sourceKey("news-1"): Int64(2), try sourceKey("science-1"): 1]
        let page = arrange(try ["news", "science", "books"].map { try choice("\($0)-7", 0) }, lastShown: shown)
        XCTAssertEqual(page.first, "books")
    }

    func testWithoutLanesNothingChanges() throws {
        let pool = try (0..<6).map { try choice("plain-\($0)", 0, age: Double($0)) }
        XCTAssertEqual(
            SourceRotation(lastShown: [:], previousKind: nil, previousSource: nil, kind: SourceRotation.declaredKind)
                .arrange(pool, limit: 6, moreSourcesMayCome: true).map(\.candidate.filterText),
            pool.map(\.candidate.filterText)
        )
    }
}
