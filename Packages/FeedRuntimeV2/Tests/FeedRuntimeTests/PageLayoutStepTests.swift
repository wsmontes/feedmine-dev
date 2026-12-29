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
                                               limit: 24, seed: UInt64(i)).pages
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
        var shown = [Int64](), lead: PageLayoutStep.Lead = [:]
        for i in 0..<5 {
            let laid = PageLayoutStep.compose(Array(pool.prefix(60)), lanes: lanes, after: [], screensRead: 0,
                                              limit: 20, seed: UInt64(i), lead: lead)
            let ids = laid.pages.flatMap(\.stories)
            XCTAssertEqual(ids.count, 20)
            shown += ids
            lead = laid.lead ?? [:]
            for lane in ["a", "b"] { XCTAssertLessThanOrEqual(abs(lead[lane, default: 0]), PageLayoutStep.slack) }
            pool.removeAll { ids.contains($0.id) }
        }
        XCTAssertEqual(shown.count, 100)
        XCTAssertEqual(Double(shown.filter { lanes[$0] == "a" }.count), 50, accuracy: 5)
    }

    /// A lane that comes back after a long silence is owed nothing, and the turns it has are still its own.
    func testTheLeadIsReadFromTheLastCards() {
        let recipe = CompiledRecipe(
            FeedRecipe(name: "x", lanes: [.init(name: "a", share: 60), .init(name: "b", share: 40), .init(name: "c", share: 20)]),
            sources: []
        )
        let even = (0..<100).map { $0 % 5 < 3 ? 0 : 1 }
        XCTAssertEqual(PageLayoutStep.lead(of: recipe, published: even), ["a": 0, "b": 0])
        XCTAssertEqual(PageLayoutStep.lead(of: recipe, published: even + Array(repeating: 1, count: 10)), ["a": -1, "b": 1])
        XCTAssertEqual(PageLayoutStep.lead(of: recipe, published: []), [:])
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

