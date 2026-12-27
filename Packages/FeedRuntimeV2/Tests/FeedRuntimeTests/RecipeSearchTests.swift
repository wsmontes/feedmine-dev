import FeedDomain
import XCTest

@testable import FeedRuntime

/// The search for the lanes that the window everyone reads leaves short.
final class RecipeSearchTests: SelectionTestCase {
    private func ids(_ values: Int64...) throws -> Set<OriginRecordID> { Set(try values.map { try OriginRecordID($0) }) }

    func testAShortLaneGoesOnFromWhereTheSearchStopped() throws {
        var short = LaneSearch(lane: 0, reached: 100, found: try ids(500, 300), isShort: true)
        short.chose(try ids(300))
        short.showed(try ids(300))
        XCTAssertEqual(short.depth, 100, "what it could not use does not hold it back")
        var served = LaneSearch(lane: 0, reached: 100, found: try ids(500, 300), isShort: false)
        served.chose(try ids(500))
        served.showed(try ids(500))
        XCTAssertEqual(served.depth, 301, "what a page left waits for the next one")
    }

    func testWhatWasChosenAndNotShownIsStillLookedFor() throws {
        for isShort in [true, false] {
            var lane = LaneSearch(lane: 0, reached: 100, found: try ids(500, 300), isShort: isShort)
            lane.chose(try ids(500, 300))
            lane.showed(try ids(300))
            XCTAssertEqual(lane.depth, 501)
            lane.showed(try ids(500))
            XCTAssertEqual(lane.depth, 100)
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
        let search = RecipeSearch(recipe: work, cards: 20, publishable: { $0 })
        var starts: [Int64] = []
        let result = try search.look(beyond: first, from: 900, depths: [0: 800, 1: 700], windows: 2) { start, _, before in
            starts.append(start)
            return try draft(before.choices, next: start - 10)
        }
        XCTAssertEqual(starts, [700, 690])
        XCTAssertTrue(result.stoppedEarly)
        XCTAssertEqual(result.lanes.first { $0.lane == 0 }?.reached, 800, "it goes on from where it was")
    }
}
