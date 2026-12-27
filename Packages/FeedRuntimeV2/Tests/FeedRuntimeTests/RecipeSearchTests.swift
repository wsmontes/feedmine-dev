import FeedDomain
import XCTest

@testable import FeedRuntime

/// The search for the lanes that the window everyone reads leaves short.
final class RecipeSearchTests: SelectionTestCase {
    private func ids(_ values: Int64...) throws -> Set<OriginRecordID> { Set(try values.map { try OriginRecordID($0) }) }

    /// A search from the row 1,000 that read down to 100.
    private func search(found: Set<OriginRecordID>, isShort: Bool) -> LaneSearch {
        var search = LaneSearch(lane: 0, from: 1_000)
        search.read(from: 1_000, to: 100, found: found)
        search.isShort = isShort
        return search
    }

    func testAShortLaneGoesOnFromWhereTheSearchStopped() throws {
        var short = search(found: try ids(500, 300), isShort: true)
        short.chose(try ids(300))
        short.showed(try ids(300))
        XCTAssertEqual(short.resumed(under: 1_000).next(step: 100), 100, "what it could not use does not hold it back")
        var served = search(found: try ids(500, 300), isShort: false)
        served.chose(try ids(500))
        served.showed(try ids(500))
        XCTAssertEqual(served.resumed(under: 1_000).next(step: 100), 301, "what a page left waits for the next one")
    }

    func testWhatWasChosenAndNotShownIsStillLookedFor() throws {
        for isShort in [true, false] {
            var lane = search(found: try ids(500, 300), isShort: isShort)
            lane.chose(try ids(500, 300))
            lane.showed(try ids(300))
            XCTAssertEqual(lane.resumed(under: 1_000).next(step: 100), 501)
            lane.showed(try ids(500))
            XCTAssertEqual(lane.resumed(under: 1_000).next(step: 100), 100)
        }
    }

    /// What arrived is read down to where the search began, taking turns with the way down.
    func testWhatArrivedAndTheWayDownTakeTurns() throws {
        var lane = search(found: [], isShort: true).resumed(under: 1_200)
        XCTAssertEqual(lane.next(step: 100), 1_200)
        lane.read(from: 1_200, to: 1_100, found: [])
        XCTAssertEqual(lane.next(step: 100), 100)
        lane = lane.resumed(under: 1_300)
        XCTAssertEqual(lane.next(step: 100), 100, "from page to page too")
        lane.read(from: 100, to: 50, found: [])
        XCTAssertEqual(lane.next(step: 100), 1_300)
        lane.read(from: 1_300, to: 1_150, found: [])
        XCTAssertEqual(lane.stretches.map(\.depth), [1_150, 1_100, 50])
        lane = lane.resumed(under: 1_300)
        XCTAssertEqual(lane.stretches.map(\.depth), [1_100, 50], "what was read down to where it began is closed")
    }

    /// A few rows do not take a window from the way down, and are not forgotten either.
    func testAFewRowsWaitForMoreOrForTheEndOfTheSearch() {
        var lane = search(found: [], isShort: true).resumed(under: 1_040).resumed(under: 1_080)
        XCTAssertEqual(lane.stretches.map(\.depth), [1_080, 100])
        XCTAssertEqual(lane.next(step: 100), 100)
        XCTAssertEqual(lane.resumed(under: 1_100).next(step: 100), 1_100)
        lane.read(from: 100, to: 0, found: [])
        XCTAssertEqual(lane.next(step: 100), 1_080)
    }

    /// A story found in what arrived, and not shown, keeps its place there when all of it was read.
    func testWhatArrivedAndWasNotShownWaits() throws {
        var lane = search(found: [], isShort: false).resumed(under: 1_200)
        lane.read(from: 1_200, to: 900, found: try ids(1_100))
        XCTAssertEqual(lane.resumed(under: 1_200).stretches.map(\.depth), [1_101, 100])
        lane.showed(try ids(1_100))
        XCTAssertEqual(lane.resumed(under: 1_200).stretches.map(\.depth), [100])
    }

    /// However many times news arrive, what is still to be read is kept in a few stretches, and nothing is skipped.
    func testTheStretchesDoNotGrowWithoutEnd() {
        var lane = search(found: [], isShort: true)
        for page in 1...30 {
            let end = 1_000 + Int64(page) * 100
            lane = lane.resumed(under: end)
            lane.read(from: end, to: end - 50, found: [])
        }
        lane = lane.resumed(under: 4_000)
        XCTAssertEqual(lane.stretches.count, 8)
        XCTAssertEqual(lane.stretches.first?.depth, 3_950)
        XCTAssertEqual(lane.stretches.dropLast().last?.bottom, 1_000)
        XCTAssertEqual(lane.stretches.last?.depth, 100)
        for (newer, older) in zip(lane.stretches.dropLast(), lane.stretches.dropLast().dropFirst()) {
            XCTAssertLessThanOrEqual(newer.bottom - older.depth, 50, "only what was read is left out")
        }
    }

    private func choice(_ source: String, _ record: Int64, lane: String) throws -> SelectionChoice {
        let key = stableKey("\(source)-\(record)"), date = SelectionInstant.offset(0)
        let candidate = SupplyCandidate(
            stableKey: key, originRecordID: try OriginRecordID(record), originRevisionID: try OriginRevisionID(record),
            payloadDigestHex: String(repeating: "0", count: 32), sourceKey: try sourceKey(source), providerKey: nil,
            mediaRoles: [], filterText: lane, observedAt: date, sortDate: date, sortDateIsFallback: false,
            sortDatePolicyVersion: SortDatePolicy.currentVersion
        )
        let score = SelectionScore(preferenceBonus: 0, explorationBonus: 0, matchedPreferences: [], isExploration: false)
        return SelectionChoice(
            candidate: candidate, score: score,
            orderKey: SelectionOrderKey(score: score.normalized, sortDate: date, stableKey: key),
            clusterKey: key, relaxationReasons: [], lane: lane
        )
    }

    private func draft(_ choices: [SelectionChoice], next: Int64?) throws -> SelectionDraft {
        SelectionDraft(
            context: try ContextKey(surface: .main, scopeKey: "main", planIdentity: "MainFeedPlan"),
            editorialRevision: try EditorialRevision(
                schemeVersion: EditorialRevision.currentSchemeVersion, digest: String(repeating: "a", count: 64)
            ),
            algorithmVersion: SelectionContract.algorithmVersion, selectionSchemaVersion: SelectionContract.schemaVersion,
            supplyGeneration: 1, seed: Data(), choices: choices, clusters: [],
            readReport: SelectionReadReport(
                poolLimit: 96, pages: 1, steps: 1, examinedRows: 1, stepWindowRows: [1], supplyExhausted: false,
                scanBudgetReached: true, queryPlan: [], nextCursor: next
            ),
            strictChoiceCount: choices.count, supplyExhausted: false
        )
    }

    /// One lane has every story of its turns from one source, the other has no story. They stopped at different
    /// places, so one window serves only one of them.
    func testStoriesAreLookedForBeforeVoices() throws {
        let shares = [90.0, 10]
        let recipe = CompiledRecipe(
            FeedRecipe(
                name: "x",
                lanes: shares.enumerated().map { .init(name: "\($0)", share: $1, from: .init(topic: ["lane\($0)"])) }
            ),
            // Too many sources to be read by them.
            sources: try (0..<2).flatMap { lane in
                try (0...LaneDemand.narrowLimit).map {
                    RecipeSource(
                        key: try sourceKey("l\(lane)-\($0)").catalogIdentity, title: "s", region: "global",
                        media: "text", topic: "lane\(lane)"
                    )
                }
            }
        )
        let work = RecipeAtWork(recipe, poolLimit: 96) { [keys = recipe.lanes.map(\.key)] in
            keys.firstIndex(of: $0.filterText)
        }
        let keys = recipe.lanes.map(\.key)
        let first = try draft(try (0..<18).map { try choice("one", 1_000 + $0, lane: keys[0]) }, next: 900)
        // Its need of a source is as big as a need can be, short of having none; it was looked for first, too.
        let search = RecipeSearch(recipe: work, cards: 20, step: 10, publishable: { $0 })
        var starts: [Int64] = []
        func read(_ lane: Int, to end: Int64) -> LaneSearch {
            var search = LaneSearch(lane: lane, from: 900)
            search.read(from: 900, to: end, found: [])
            return search
        }
        let result = try search.look(
            beyond: first, from: 900,
            after: [0: read(0, to: 800), 1: read(1, to: 700)], windows: 2
        ) { start, _, before in
            starts.append(start)
            return try draft(before.choices, next: start - 10)
        }
        XCTAssertEqual(starts, [700, 690])
        XCTAssertTrue(result.stoppedEarly)
        XCTAssertEqual(result.lanes.first { $0.lane == 0 }?.stretches.last?.depth, 800, "it goes on from where it was")
    }
}
