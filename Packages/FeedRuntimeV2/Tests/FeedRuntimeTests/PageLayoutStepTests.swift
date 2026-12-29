import FeedDomain
import XCTest
@testable import FeedRuntime

final class PageLayoutStepTests: XCTestCase {
    private func stories(_ count: Int) -> [StoryFacts] {
        (0..<count).map { i in
            StoryFacts(id: Int64(i), source: "source-\(i % 7)", media: "text", title: "Item \(i)",
                       picture: i.isMultiple(of: 2) ? PictureFacts(width: 1200, height: 800) : nil, look: .magazine)
        }
    }

    func testStoriesLeftOutComeBackLater() {
        var pool = stories(200)
        var used = Set<Int64>()
        for i in 0..<5 {
            let pages = PageLayoutStep.compose(Array(pool.prefix(60)), lanes: [:], after: [], screensRead: 0,
                                               limit: 24, seed: UInt64(i))
            let ids = pages.flatMap(\.stories)
            XCTAssertEqual(ids.count, 24)
            for id in ids { XCTAssertTrue(used.insert(id).inserted) }
            pool.removeAll { used.contains($0.id) }
        }
        XCTAssertTrue(Set<Int64>(0..<60).isSubset(of: used))
    }

    func testLaneSharesHold() {
        var pool = stories(180)
        let lanes = Dictionary(uniqueKeysWithValues: pool.map { ($0.id, $0.id.isMultiple(of: 2) ? "a" : "b") })
        var shown = [Int64]()
        for i in 0..<5 {
            let pages = PageLayoutStep.compose(Array(pool.prefix(60)), lanes: lanes, after: [], screensRead: 0,
                                               limit: 20, seed: UInt64(i))
            let ids = pages.flatMap(\.stories)
            XCTAssertEqual(ids.filter { lanes[$0] == "a" }.count, pool.prefix(20).filter { lanes[$0.id] == "a" }.count)
            shown += ids
            pool.removeAll { ids.contains($0.id) }
            pool = pool.sorted { $0.id < $1.id }
        }
        XCTAssertEqual(shown.count, 100)
        XCTAssertEqual(Double(shown.filter { lanes[$0] == "a" }.count), 50, accuracy: 5)
    }

    func testRevisionIgnoresOnlyLookPreferences() throws {
        func revision(_ plan: FeedPlan) throws -> EditorialRevision {
            try EditorialRevision(inputs: EditorialInputs(plan: plan, relevantCatalogDigest: "a", relevantUserStateDigest: "b", editorialClockBucket: 1))
        }
        var input = MainFeedPlan.Inputs(scopeKey: "test")
        let plain = try MainFeedPlan.plan(input)
        input.look = .magazine
        let magazine = try MainFeedPlan.plan(input)
        XCTAssertNotEqual(try revision(plain), try revision(magazine))
        input.look.prefer = ["tone:bold": 1]
        XCTAssertEqual(try revision(MainFeedPlan.plan(input)), try revision(magazine))
    }
}

