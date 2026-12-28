import FeedDomain
import XCTest

@testable import FeedRuntime

/// The lanes of a recipe take turns by their share, and inside a lane the sources rest and follow the preferences.
final class RecipeRotationTests: SelectionTestCase {
    /// A source of the lane that its topic names.
    private struct Source {
        var name: String
        var lane: Int
        var media = "text"
        var stories = 3
        var days: Double = 0
    }

    private struct Card {
        let source: String
        let lane: Int
        let media: String
        let key: SupplyStableKey
    }

    private let lanes45 = [45.0, 30, 15, 10]

    private func many(_ count: Int, lane: Int, media: String = "text", days: Double = 0) -> [Source] {
        (0..<count).map { Source(name: "l\(lane)-\(media)-\(Int(days))-\($0)", lane: lane, media: media, days: days) }
    }

    private func choice(_ source: Source, _ index: Int) throws -> SelectionChoice {
        let key = stableKey("\(source.name)-\(index)")
        let date = SelectionInstant.offset(-source.days * 86_400 - Double(index))
        let candidate = SupplyCandidate(
            stableKey: key, originRecordID: try OriginRecordID(1), originRevisionID: try OriginRevisionID(1),
            payloadDigestHex: String(repeating: "0", count: 32), sourceKey: try sourceKey(source.name), providerKey: nil,
            mediaRoles: source.media == "video" ? [.video] : [], filterText: source.name, observedAt: date, sortDate: date,
            sortDateIsFallback: false, sortDatePolicyVersion: SortDatePolicy.currentVersion
        )
        let score = SelectionScore(preferenceBonus: 0, explorationBonus: 0, matchedPreferences: [], isExploration: false)
        return SelectionChoice(
            candidate: candidate, score: score,
            orderKey: SelectionOrderKey(score: score.normalized, sortDate: date, stableKey: key),
            clusterKey: key, relaxationReasons: []
        )
    }

    /// Scrolls through a feed in pages of 24, each of them made as after a relaunch: from what was published alone.
    /// A page also ends at the card `cut`.
    private func scroll(
        _ shares: [Double], _ sources: [Source], cards: Int = 100, prefer: [String: Double] = [:],
        discovery: Double? = nil, seed: String = "seed", cut: Int = .max, unread: [Source] = [],
        stocked: (Int, Source) -> Bool = { _, _ in true }
    ) throws -> [Card] {
        let recipe = CompiledRecipe(
            FeedRecipe(
                name: "x",
                lanes: shares.enumerated().map { .init(name: "\($0)", share: $1, from: .init(topic: ["lane\($0)"])) },
                prefer: prefer, discovery: discovery
            ),
            sources: try (sources + unread).map {
                RecipeSource(
                    key: try sourceKey($0.name).catalogIdentity, title: $0.name, region: "global", media: $0.media,
                    topic: "lane\($0.lane)"
                )
            }
        )
        let byKey = Dictionary(uniqueKeysWithValues: try sources.map { (try sourceKey($0.name), $0) })
        let pool = try sources.flatMap { source in try (0..<source.stories).map { try choice(source, $0) } }
        var log: [Card] = [], lastShown: [EditorialSourceKey: Int64] = [:], previous: EditorialSourceKey?
        while log.count < cards {
            let used = Set(log.map(\.key))
            let end = log.count < cut ? min(cut, cards) : cards
            let limit = min(24, end - log.count)
            let page = RecipeRotation(
                recipe: recipe, seed: Data("\(seed)-\(log.count)".utf8), lastShown: lastShown, previousSource: previous,
                published: log.map(\.lane), kind: SourceRotation.declaredKind
            ).arrange(
                pool.filter { !used.contains($0.stableKey) && stocked(log.count, byKey[$0.candidate.sourceKey]!) },
                lane: { byKey[$0.candidate.sourceKey]?.lane }, limit: limit,
                at: SelectionInstant.epoch, previousKinds: log.suffix(3).map(\.media)
            )
            if page.isEmpty { break }
            for choice in page {
                let source = byKey[choice.candidate.sourceKey]!
                log.append(Card(source: source.name, lane: source.lane, media: source.media, key: choice.stableKey))
                lastShown[choice.candidate.sourceKey] = Int64(log.count)
                previous = choice.candidate.sourceKey
            }
        }
        return log
    }

    private func counts(_ log: some Collection<Card>, _ lanes: Int) -> [Int] {
        (0..<lanes).map { lane in log.filter { $0.lane == lane }.count }
    }

    private func assertShares(
        _ counts: [Int], _ shares: [Double], file: StaticString = #filePath, line: UInt = #line
    ) {
        let cards = Double(counts.reduce(0, +)), total = shares.reduce(0, +)
        for (count, share) in zip(counts, shares) {
            XCTAssertEqual(
                100 * Double(count) / cards, 100 * share / total, accuracy: 5, "\(counts) for \(shares)", file: file, line: line
            )
        }
    }

    private func assertNoneFollowsItself(_ log: [Card], file: StaticString = #filePath, line: UInt = #line) {
        for (left, right) in zip(log, log.dropFirst()) {
            XCTAssertNotEqual(left.source, right.source, file: file, line: line)
        }
    }

    // MARK: - The shares

    func testEveryLaneKeepsItsShare() throws {
        for shares in [lanes45, [90, 10]] {
            let log = try scroll(shares, shares.indices.flatMap { many(120, lane: $0) })
            XCTAssertEqual(log.count, 100)
            assertShares(counts(log, shares.count), shares)
        }
    }

    /// The turns alone, rebuilt from what was published at each page of 24 and wherever the stocked lanes change.
    private func turns(_ shares: [Double], _ parts: [(cards: Int, stocked: Set<Int>)]) -> [Int] {
        var published: [Int] = []
        for part in parts {
            var turns = RecipeTurns(shares: shares, published: published)
            for card in 0..<part.cards {
                if card % 24 == 0 { turns = RecipeTurns(shares: shares, published: published) }
                published.append(turns.next(stocked: part.stocked, free: part.stocked)!)
            }
        }
        return published
    }

    private func counts(_ turns: some Collection<Int>, _ lanes: Int) -> [Int] {
        turns.reduce(into: [Int](repeating: 0, count: lanes)) { $0[$1] += 1 }
    }

    func testARandomRecipeKeepsItsShares() {
        var state: UInt64 = 1
        func random(_ range: ClosedRange<Int>) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int((state >> 33) % UInt64(range.count))
        }
        for _ in 0..<200 {
            let shares = (0..<random(2...12)).map { _ in Double(random(1...100)) }
            let published = turns(shares, [(300, Set(shares.indices))])
            for start in stride(from: 0, through: 200, by: 20) {
                assertShares(counts(published[start..<start + 100], shares.count), shares)
            }
        }
    }

    /// With a memory of 100 cards, a lane under one card in 250 never spoke, nor did the last four of these fifty.
    func testATinyLaneStillSpeaks() {
        for (shares, least) in [([300.0, 1], 7), ([1_000, 1], 2), ((1...50).reversed().map(Double.init), 1)] {
            let counts = counts(turns(shares, [(2_400, Set(shares.indices))]), shares.count)
            XCTAssertGreaterThanOrEqual(counts.min()!, least, "\(counts)")
            assertShares(counts, shares)
        }
    }

    /// Forty-nine lanes that speak once in 149 cards fall due together, so a stretch of 100 may be 6 points off.
    func testManySmallLanesBesideALargeOneKeepTheirSharesInTheLongRun() {
        let shares = [100] + [Double](repeating: 1, count: 49)
        let published = turns(shares, [(2_400, Set(shares.indices))])
        let all = counts(published, 50)
        XCTAssertEqual(100 * Double(all[0]) / 2_400, 100 * 100 / 149, accuracy: 2)
        XCTAssertGreaterThanOrEqual(all.min()!, 14, "\(all)")
        for start in 0...2_300 {
            let large = published[start..<start + 100].reduce(0) { $1 == 0 ? $0 + 1 : $0 }
            XCTAssertEqual(Double(large), 100 * 100 / 149, accuracy: 7, "from \(start)")
        }
    }

    func testAnEmptyLaneGivesItsTurnsInProportion() throws {
        let log = try scroll(lanes45, [0, 1, 3].flatMap { many(120, lane: $0) })
        XCTAssertEqual(log.count, 100)
        let counts = self.counts(log, 4)
        XCTAssertEqual(counts[2], 0)
        assertShares([counts[0], counts[1], counts[3]], [45, 30, 10])
    }

    func testALaneThatComesBackDoesNotPour() throws {
        let sources = (0..<4).flatMap { many(120, lane: $0) }
        let log = try scroll(lanes45, sources, cards: 200, cut: 100) { card, source in card >= 100 || source.lane != 2 }
        XCTAssertEqual(log.count, 200)
        XCTAssertEqual(counts(log.prefix(100), 4)[2], 0)
        assertShares(counts(log.suffix(100), 4), lanes45)
        for (left, right) in zip(log, log.dropFirst()) { XCTAssertFalse(left.lane == 2 && right.lane == 2) }
    }

    /// The others may all owe a card when it comes back, so it can speak twice in a row, but no more than that.
    func testALaneThatComesBackAtAnyCardSpeaksTwiceInARowAtMost() {
        let others: Set = [0, 1, 3]
        for empty in Array(100..<200) + Array(300..<324) + Array(1_000..<1_024) {
            let published = turns(lanes45, [(empty, others), (100, Set(0..<4))])
            let runs = published.split { $0 != 2 }.map(\.count)
            XCTAssertLessThanOrEqual(runs.max() ?? 0, 2, "empty for \(empty)")
            XCTAssertLessThanOrEqual(runs.filter { $0 == 2 }.count, 1, "empty for \(empty)")
            let during = counts(published[(empty - 100)..<empty], 4)
            XCTAssertEqual(during[2], 0)
            assertShares([during[0], during[1], during[3]], [45, 30, 10])
            assertShares(counts(published.suffix(100), 4), lanes45)
        }
    }

    /// Nobody may speak: that is no turn, and it earns nothing.
    func testWithNobodyFreeThereIsNoTurn() {
        var turns = RecipeTurns(shares: [3, 1], published: [])
        XCTAssertNil(turns.next(stocked: [], free: []))
        for _ in 0..<5 { XCTAssertNil(turns.next(stocked: [1], free: [])) }
        XCTAssertEqual(turns.next(stocked: [0, 1], free: [0, 1]), 0)
    }

    // MARK: - Few sources

    func testOneSourceWithAThirdOfTheFeed() throws {
        let shares = [35.0, 20, 20, 15, 10]
        let single = Source(name: "single", lane: 0, stories: 120)
        let log = try scroll(shares, [single] + (1..<5).flatMap { many(120, lane: $0) })
        XCTAssertEqual(log.count, 100)
        XCTAssertEqual(Double(counts(log, 5)[0]), 35, accuracy: 5)
        assertNoneFollowsItself(log)
    }

    func testOneSourceWithMostOfTheFeed() throws {
        let single = Source(name: "single", lane: 0, stories: 120)
        let log = try scroll([70, 30], [single] + many(120, lane: 1), cards: 96)
        XCTAssertEqual(log.count, 96)
        XCTAssertTrue((46...48).contains(counts(log, 2)[0]), "\(counts(log, 2))")
        assertNoneFollowsItself(log)

        let page = try scroll([70, 30], [single] + many(120, lane: 1), cards: 24)
        XCTAssertEqual(page.count, 24)
    }

    func testAFeedOfOneSourceStillFills() throws {
        let log = try scroll([1], [Source(name: "single", lane: 0, stories: 60)], cards: 48)
        XCTAssertEqual(log.count, 48)
        XCTAssertEqual(Set(log.map(\.key)).count, 48)
    }

    /// The others ran out in the middle of the page: they are asked for more before the one left goes on alone.
    func testAPageEndsRatherThanRepeatItsLastSource() throws {
        let single = Source(name: "single", lane: 0, stories: 60)
        let log = try scroll([70, 30], [single, Source(name: "other", lane: 1, stories: 3)], cards: 7)
        XCTAssertEqual(log.map(\.source), ["single", "other", "single", "other", "single", "other", "single"])
        let recipe = CompiledRecipe(FeedRecipe(name: "x", lanes: [.init(name: "a", share: 1)]), sources: [])
        let page = RecipeRotation(
            recipe: recipe, seed: Data(), lastShown: [:], previousSource: nil, published: [],
            kind: SourceRotation.declaredKind
        ).arrange(
            try (0..<60).map { try choice(single, $0) } + [try choice(Source(name: "other", lane: 0), 0)],
            lane: { _ in 0 }, limit: 24, at: SelectionInstant.epoch
        )
        XCTAssertTrue((2...3).contains(page.count), "\(page.count)")
    }

    func testASourceRestsWhileThereAreOthers() throws {
        let log = try scroll([1], many(130, lane: 0), cards: 130)
        XCTAssertEqual(Set(log.prefix(100).map(\.source)).count, 100)
        // With fewer than that, none comes back before half of the others spoke.
        let few = try scroll([1], (0..<10).map { Source(name: "few-\($0)", lane: 0, stories: 20) })
        XCTAssertEqual(few.count, 100)
        for start in 0..<(few.count - 5) { XCTAssertEqual(Set(few[start..<start + 5].map(\.source)).count, 5) }
    }

    // MARK: - Inside a lane

    func testKindsAlternateUnlessTheReaderSaysHowMuch() throws {
        let sources = many(200, lane: 0) + many(30, lane: 0, media: "video")
        let page = try scroll([1], sources, cards: 24).map(\.media)
        for start in 0..<(page.count - 3) { XCTAssertEqual(Set(page[start..<start + 4]).count, 2, "\(page)") }
        XCTAssertFalse(try scroll([1], sources, cards: 24, prefer: ["media:video": -3]).contains { $0.media == "video" })
    }

    func testARunOfOneKindIsSeenAcrossPages() throws {
        let recipe = CompiledRecipe(FeedRecipe(name: "x", lanes: [.init(name: "x", share: 1)]), sources: [])
        let pool = try (many(50, lane: 0) + many(1, lane: 0, media: "video")).map { try choice($0, 0) }
        func videosFirst(after previousKinds: [String]) -> Int {
            (0..<20).filter { seed in
                RecipeRotation(
                    recipe: recipe, seed: Data([seed]), lastShown: [:], previousSource: nil, published: [],
                    kind: SourceRotation.declaredKind
                ).arrange(pool, lane: { _ in 0 }, limit: 1, at: SelectionInstant.epoch, previousKinds: previousKinds)[0]
                    .candidate.mediaRoles == [.video]
            }.count
        }
        XCTAssertEqual(videosFirst(after: ["video", "text", "text", "text"]), 20)
        XCTAssertLessThan(videosFirst(after: ["text", "text"]), 5)
        XCTAssertLessThan(videosFirst(after: ["text", "text", "video"]), 5)
    }

    func testPreferenceDoesNotMoveTheShares() throws {
        let sources = lanes45.indices.flatMap { many(60, lane: $0) + many(60, lane: $0, media: "video") }
        let plain = try scroll(lanes45, sources), weighed = try scroll(lanes45, sources, prefer: ["media:video": -3])
        XCTAssertEqual(counts(plain, 4), counts(weighed, 4))
        XCTAssertNotEqual(plain.map(\.source), weighed.map(\.source))
    }

    func testLessVideoShowsLessVideo() throws {
        let sources = many(150, lane: 0) + many(150, lane: 0, media: "video")
        let log = try scroll([1], sources, prefer: ["media:video": -1.5])
        XCTAssertEqual(log.count, 100)
        XCTAssertLessThan(log.filter { $0.media == "video" }.count, 20)
    }

    func testFullDiscoveryAlmostIgnoresPreference() throws {
        let sources = many(300, lane: 0) + many(300, lane: 0, media: "video")
        // Weighed by nothing that a source answers to, so that kinds do not alternate in either.
        func video(_ weight: Double) throws -> Double {
            let logs = try (0..<10).map {
                try scroll([1], sources, prefer: ["media:video": weight, "media:none": 1], discovery: 1, seed: "\($0)")
            }
            return Double(logs.joined().filter { $0.media == "video" }.count) / 10
        }
        let plain = try video(0), weighed = try video(1.5)
        XCTAssertEqual(weighed, plain, accuracy: 10)
        XCTAssertGreaterThan(weighed, plain)
    }

    /// The preferred sources were asked first, so there are more of them than in the lane. That is their push already.
    func testAPoolThatAlreadyLeansIsNotPushedAgain() throws {
        let sources = many(150, lane: 0) + many(150, lane: 0, media: "video")
        func video(besides unread: [Source], of sources: [Source]) throws -> Int {
            let logs = try (0..<5).map {
                try scroll([1], sources, prefer: ["media:video": 1.5], seed: "\($0)", unread: unread)
            }
            return logs.joined().count { $0.media == "video" } / 5
        }
        // e to the 4.05 times 1 in 50 is about as much as the rest: half of a draw among all of them, and of the pool.
        let unread = many(8_850, lane: 0, days: 1) + many(34, lane: 0, media: "video", days: 1)
        XCTAssertEqual(try video(besides: unread, of: sources), 50, accuracy: 12)
        // The same lane, with a pool that came from elsewhere: here the page does what asking did not.
        let plain = many(1_000, lane: 0) + many(100, lane: 0, media: "video")
        XCTAssertGreaterThan(try video(besides: unread, of: plain), 25, "1 in 11 of the pool")
        XCTAssertGreaterThan(try video(besides: [], of: sources), 90)
    }

    func testNewsComesBeforeOldNews() throws {
        let log = try scroll([1], many(100, lane: 0, days: 60) + many(100, lane: 0), cards: 24)
        XCTAssertGreaterThan(log.filter { $0.source.contains("-0-") }.count, 18)
        // One source's own stories come newest first.
        let single = try scroll([1], [Source(name: "single", lane: 0, stories: 5)], cards: 5)
        XCTAssertEqual(single.map(\.key), (0..<5).map { stableKey("single-\($0)") })
    }

    /// A wrong clock at the publisher: a date to come is as new as now, and no newer.
    func testADateToComeIsAsNewAsNow() throws {
        func page(_ days: Double) throws -> [String] {
            let sources = (0..<40).map {
                Source(name: "s\($0)", lane: 0, stories: 1, days: $0.isMultiple(of: 2) ? days : 0)
            }
            return try scroll([1], sources, cards: 40).map(\.source)
        }
        let now = try page(0)
        XCTAssertEqual(now.count, 40)
        XCTAssertEqual(try page(-30), now)
        XCTAssertNotEqual(try page(30), now)
    }

    func testTheSameSeedGivesTheSamePage() throws {
        let sources = lanes45.indices.flatMap { many(40, lane: $0) }
        let page = try scroll(lanes45, sources, cards: 24).map(\.key)
        XCTAssertEqual(page, try scroll(lanes45, sources.reversed(), cards: 24).map(\.key))
        XCTAssertNotEqual(page, try scroll(lanes45, sources, cards: 24, seed: "another").map(\.key))
        // Not the hash of one run of the app.
        XCTAssertEqual(RecipeRotation.chance(of: "source", seed: Data("seed".utf8)), expectedChance, accuracy: 1e-12)
    }

    private let expectedChance = 0.06853109264928724
}
