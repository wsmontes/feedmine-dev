import XCTest
@testable import FeedDomain

final class FeedRecipeCombiningTests: XCTestCase {
    private typealias Condition = FeedRecipe.Condition
    private typealias Exclusion = FeedRecipe.Exclusion
    private typealias Lane = FeedRecipe.Lane

    private static let vocabulary: RecipeVocabulary = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let schema = try! Data(contentsOf: root.appendingPathComponent("feedmine/Resources/recipe-1.schema.json"))
        return try! RecipeVocabulary(schema: schema)
    }()

    private func fixtures() throws -> [FeedRecipe] {
        let folder = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("RecipeFixtures/valid")
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.path < $1.path }
            .map { try RecipeReader.read(Data(contentsOf: $0), vocabulary: Self.vocabulary) }
    }

    private func combine(_ parts: [(FeedRecipe, Double)]) throws -> FeedRecipe {
        try FeedRecipe.combining(parts.map { (recipe: $0.0, part: $0.1) }, name: "Mix")
    }

    private func lane(_ name: String, _ share: Double = 1, from: Condition = Condition()) -> Lane {
        Lane(name: name, share: share, from: from)
    }

    private var mine: FeedRecipe {
        FeedRecipe(
            name: "Mine", languages: ["pt"],
            lanes: [lane("News", 70, from: Condition(topic: ["news-current-affairs"])), lane("Ball", 30, from: Condition(topic: ["sports"]))]
        )
    }

    private var ana: FeedRecipe {
        FeedRecipe(
            name: "Ana", languages: ["en", "fr"],
            lanes: [lane("Art", 50, from: Condition(media: ["video"])), lane("Pets", 50, from: Condition(topic: ["nature-animals/pets"]))],
            prefer: ["media:video": -2], discovery: 0.8, exclude: Exclusion(words: ["auction"])
        )
    }

    // MARK: - Shares

    func testSixtyAndForty() throws {
        let mix = try combine([(mine, 60), (ana, 40)])
        XCTAssertEqual(mix.name, "Mix")
        XCTAssertEqual(mix.lanes.map(\.name), ["News", "Ball", "Art", "Pets"])
        XCTAssertEqual(mix.lanes.map(\.share), [42, 18, 20, 20])
        XCTAssertEqual(try combine([(mine, 6), (ana, 4)]), mix)
    }

    func testSharesHaveTwoDecimalsAndAreNeverZero() throws {
        let thirds = FeedRecipe(name: "x", lanes: [lane("a"), lane("b"), lane("c")])
        XCTAssertEqual(try combine([(thirds, 1)]).lanes.map(\.share), [33.33, 33.33, 33.33])
        let tiny = FeedRecipe(name: "x", lanes: [lane("a", 1000), lane("b", 0.001)])
        XCTAssertEqual(try combine([(tiny, 1), (mine, 1e9)]).lanes.map(\.share).suffix(2), [0.01, 0.01])
    }

    func testPartsMustBeMoreThanZero() {
        for part in [0, -1, Double.nan, .infinity] {
            XCTAssertEqual(messages([(mine, 60), (ana, part)]), ["The part of “Ana” must be more than 0."], "\(part)")
        }
        XCTAssertThrowsError(try combine([]))
    }

    func testARecipeWithoutLanesIsRefused() {
        XCTAssertEqual(messages([(mine, 1), (FeedRecipe(name: "Bare", lanes: []), 1)]), ["“Bare” has no lanes."])
    }

    // MARK: - The order of the lanes

    private func source(_ key: String, topic: String, media: String = "text") -> RecipeSource {
        RecipeSource(key: key, title: key, region: "global", media: media, topic: topic, language: "en")
    }

    private var catalogue: [RecipeSource] {
        [
            source("news", topic: "news-current-affairs"), source("sport", topic: "sports"),
            source("football", topic: "sports/football"), source("clip", topic: "arts-culture", media: "video"),
            source("cat", topic: "nature-animals/pets"), source("else", topic: "other"),
        ]
    }

    /// The sources left to each lane, by name, once the whole feed is compiled.
    private func supply(_ recipe: FeedRecipe) -> [String: Set<String>] {
        let lanes = CompiledRecipe(recipe, sources: catalogue).lanes
        return Dictionary(uniqueKeysWithValues: lanes.map { ($0.key, $0.whole.union($0.byStory)) })
    }

    func testACatchAllOfOneRecipeDoesNotSwallowTheOther() throws {
        let first = FeedRecipe(name: "Mine", lanes: [
            lane("News", 70, from: Condition(topic: ["news-current-affairs"])), lane("Rest", 30),
        ])
        let second = FeedRecipe(name: "Ana", lanes: [
            lane("Video", from: Condition(media: ["video"])),
            lane("Pets", from: Condition(topic: ["nature-animals/pets"])),
        ])
        let mix = try combine([(first, 60), (second, 40)])
        XCTAssertEqual(mix.lanes.map(\.name), ["News", "Video", "Pets", "Rest"])
        XCTAssertEqual(supply(mix)["Video"], ["clip"])
        XCTAssertEqual(supply(mix)["Pets"], ["cat"])
    }

    func testALaneNamingSourcesGoesFirstAndALanguageAloneLast() throws {
        let first = FeedRecipe(name: "a", lanes: [
            lane("Spoken", from: Condition(language: ["en"])), lane("After"),
        ])
        let second = FeedRecipe(name: "b", lanes: [
            lane("Topic", from: Condition(topic: ["sports"])), lane("Named", from: Condition(names: ["cat"])),
        ])
        XCTAssertEqual(try combine([(first, 1), (second, 1)]).lanes.map(\.name), ["Topic", "Named", "Spoken", "After"])
        let third = FeedRecipe(name: "c", lanes: [lane("Address", from: Condition(sources: ["https://a.example"]))])
        XCTAssertEqual(
            try combine([(second, 1), (third, 1)]).lanes.map(\.name), ["Address", "Topic", "Named"]
        )
    }

    func testTheNarrowerLaneGoesFirstWhenItsBreadthIsGiven() throws {
        let broad = FeedRecipe(name: "Mine", lanes: [lane("Sport", from: Condition(topic: ["sports"]))])
        let narrow = FeedRecipe(name: "Ana", lanes: [lane("Football", from: Condition(topic: ["sports/football"]))])
        // As the app counts it: the sources of each lane in its own recipe.
        let counts = [broad, narrow].map { recipe in supply(recipe).values.map(\.count) }
        let mix = try FeedRecipe.combining(
            [(recipe: broad, part: 60), (recipe: narrow, part: 40)], name: "Mix",
            breadth: { counts[$0][$1] }
        )
        XCTAssertEqual(mix.lanes.map(\.name), ["Football", "Sport"])
        XCTAssertEqual(supply(mix), ["Football": ["football"], "Sport": ["sport"]])
    }

    func testTheSameRecipeTwiceIsThatRecipe() throws {
        let once = try combine([(ana, 1)])
        XCTAssertEqual(try combine([(ana, 60), (ana, 40)]), once)
    }

    func testLanesAlikeButForTheirShareAreOne() throws {
        let other = FeedRecipe(name: "o", languages: ["pt"], lanes: [
            lane("Ball", from: Condition(topic: ["sports"])), lane("Own", from: Condition(media: ["audio"])),
        ])
        let mix = try combine([(mine, 50), (other, 50)])
        XCTAssertEqual(mix.lanes.map(\.name), ["News", "Ball", "Own"])
        XCTAssertEqual(mix.lanes.map(\.share), [35, 40, 25])
    }

    // MARK: - What goes down and what stays on top

    func testNothingLeaksIntoTheOther() throws {
        let mix = try combine([(mine, 60), (ana, 40)])
        XCTAssertEqual(mix.languages, [])
        XCTAssertEqual(mix.exclude, Exclusion())
        XCTAssertEqual(mix.prefer, [:])
        XCTAssertNil(mix.discovery)
        XCTAssertEqual(mix.lanes.map(\.languages), [["pt"], ["pt"], ["en", "fr"], ["en", "fr"]])
        XCTAssertEqual(mix.lanes.map(\.exclude.words), [[], [], ["auction"], ["auction"]])
        XCTAssertEqual(mix.lanes.map(\.prefer), [[:], [:], ["media:video": -2], ["media:video": -2]])
        XCTAssertEqual(mix.lanes.map(\.discovery), [nil, nil, 0.8, 0.8])
    }

    func testARecipeWithoutLanguagesStaysOpenToAll() throws {
        let open = FeedRecipe(name: "Open", lanes: [lane("Any")])
        let mix = try combine([(mine, 1), (open, 1)])
        XCTAssertEqual(mix.languages, [])
        XCTAssertEqual(mix.lanes.map(\.languages), [["pt"], ["pt"], []])
    }

    func testWhatIsTheSameStaysOnTop() throws {
        var first = mine, second = ana
        first.languages = ["pt", "en"]
        second.languages = ["en", "pt"]
        first.discovery = 0.8
        first.prefer = ["media:video": -2, "nature:evergreen": 1]
        first.exclude = Exclusion(matching: Condition(topic: ["religion-spirituality"]), words: ["auction", "bbb"])
        second.exclude.matching = Condition(topic: ["religion-spirituality"])
        let mix = try combine([(first, 1), (second, 1)])
        XCTAssertEqual(mix.languages, ["pt", "en"])
        XCTAssertEqual(mix.discovery, 0.8)
        XCTAssertEqual(mix.prefer, ["media:video": -2])
        XCTAssertEqual(mix.exclude, Exclusion(matching: Condition(topic: ["religion-spirituality"]), words: ["auction"]))
        XCTAssertEqual(mix.lanes.map(\.languages), [[], [], [], []])
        XCTAssertEqual(mix.lanes.map(\.discovery), [nil, nil, nil, nil])
        XCTAssertEqual(mix.lanes.map(\.exclude), [
            Exclusion(words: ["bbb"]), Exclusion(words: ["bbb"]), Exclusion(), Exclusion(),
        ])
        XCTAssertEqual(mix.lanes.map(\.prefer), [["nature:evergreen": 1], ["nature:evergreen": 1], [:], [:]])
    }

    func testLanguagesStayInTheLanesWhenOneSaysItsOwnInFrom() throws {
        var first = mine
        first.lanes[1].from.language = ["fr"]
        var second = mine
        second.lanes = [lane("x")]
        let mix = try combine([(first, 1), (second, 1)])
        XCTAssertEqual(mix.languages, [])
        XCTAssertEqual(mix.lanes.map(\.languages), [["pt"], [], ["pt"]])
    }

    func testWeightsPastThreeShrinkTogether() throws {
        var recipe = mine
        recipe.prefer = ["media:video": 3, "media:audio": -2, "media:text": 1]
        recipe.lanes = [Lane(
            name: "x", share: 1, from: Condition(),
            prefer: ["media:video": 3, "media:audio": -1, "media:text": -1]
        )]
        let mix = try combine([(recipe, 1)])
        XCTAssertEqual(mix.prefer, ["media:video": 3, "media:audio": -1.5])
        XCTAssertEqual(mix.lanes[0].prefer, [:])
    }

    func testTwoExclusionsBecomeAny() throws {
        var recipe = mine
        recipe.exclude = Exclusion(matching: Condition(any: [Condition(media: ["video"]), Condition(media: ["audio"])]))
        recipe.lanes[0].exclude = Exclusion(matching: Condition(topic: ["sports"]))
        let mix = try combine([(recipe, 1)])
        XCTAssertEqual(mix.lanes[0].exclude.matching, Condition(any: [
            Condition(media: ["video"]), Condition(media: ["audio"]), Condition(topic: ["sports"]),
        ]))
    }

    // MARK: - Limits

    private func messages(_ parts: [(FeedRecipe, Double)], line: UInt = #line) -> [String] {
        do {
            _ = try combine(parts)
            XCTFail("combined", line: line)
            return []
        } catch {
            let problems = (error as? RecipeProblems)?.all ?? []
            XCTAssertEqual(problems.map(\.path), problems.map { _ in "" }, line: line)
            return problems.map(\.message)
        }
    }

    private let copied = "What a recipe blocks for the whole feed, sources and words, is copied into each of its lanes."

    func testMoreThanTheReaderTakesIsSaid() {
        func many(_ prefix: String) -> FeedRecipe {
            FeedRecipe(name: prefix, lanes: (0..<26).map { lane("\(prefix)\($0)") })
        }
        XCTAssertEqual(messages([(many("a"), 1), (many("b"), 1)]), [
            "The mix would have 52 lanes and a feed takes at most 50.",
        ])

        var wordy = mine
        wordy.name = "Wordy"
        wordy.exclude.words = (0..<150).map { "top\($0)" }
        wordy.lanes = [lane("Long")]
        wordy.lanes[0].exclude.words = (0..<60).map { "lane\($0)" }
        XCTAssertEqual(messages([(wordy, 1), (mine, 1)]), [
            "“Long” of “Wordy” would block 210 words and the most is 200. " + copied,
        ])

        var liking = mine
        liking.name = "Liking"
        liking.prefer = Dictionary(uniqueKeysWithValues: (0..<60).map { ("topic:a\($0)", 1) })
        liking.lanes = [lane("Fond")]
        liking.lanes[0].prefer = Dictionary(uniqueKeysWithValues: (0..<60).map { ("topic:b\($0)", 1) })
        XCTAssertEqual(messages([(liking, 1), (mine, 1)]), [
            "“Fond” of “Liking” would have 120 preferences and the most is 100. "
                + "The preferences of a whole recipe are copied into each of its lanes.",
        ])

        func addressed(_ name: String) -> FeedRecipe {
            let addresses = (0..<300).map { "https://\(name).example/\($0)" }
            return FeedRecipe(name: name, lanes: [lane(name, from: Condition(sources: addresses))])
        }
        XCTAssertEqual(messages([(addressed("a"), 1), (addressed("b"), 1)]), [
            "The mix would list 600 addresses and the most is 500.",
        ])

        var blocking = mine
        blocking.lanes = [lane("a"), lane("b")]
        blocking.exclude.matching = Condition(sources: (0..<300).map { "https://no.example/\($0)" })
        XCTAssertEqual(messages([(blocking, 1), (ana, 1)]), [
            "The mix would list 600 addresses and the most is 500. " + copied,
        ])

        var deep = mine
        deep.name = "Deep"
        var condition = Condition(media: ["video"])
        for _ in 0..<4 { condition = Condition(not: condition) }
        deep.exclude.matching = condition
        deep.lanes[0].exclude.matching = Condition(media: ["audio"])
        XCTAssertEqual(messages([(deep, 1), (ana, 1)]), [
            "Too many conditions inside one another in “News” of “Deep”: what the recipe and the lane each leave "
                + "out cannot be put together.",
        ])
    }

    func testTheNameHasTheLengthTheReaderTakes() {
        for name in ["", String(repeating: "a", count: 81)] {
            XCTAssertThrowsError(try FeedRecipe.combining([(recipe: mine, part: 1)], name: name))
        }
    }

    // MARK: - The meaning is kept

    func testTheOriginalsDoNotChange() throws {
        let before = (mine.text, ana.text)
        let first = mine, second = ana
        _ = try combine([(first, 60), (second, 40)])
        XCTAssertEqual(first.text, before.0)
        XCTAssertEqual(second.text, before.1)
    }

    func testACombinedRecipeIsValid() throws {
        let all = try fixtures()
        XCTAssertGreaterThan(all.count, 1)
        for first in all {
            for second in all {
                let text = try combine([(first, 60), (second, 40)]).text
                XCTAssertNoThrow(
                    try RecipeReader.read(Data(text.utf8), vocabulary: Self.vocabulary),
                    "\(first.name) + \(second.name)"
                )
            }
        }
    }

    /// Languages written in every place a recipe can write them, and both kinds of exclusion twice.
    private var tricky: FeedRecipe {
        FeedRecipe(
            name: "Tricky", languages: ["en"],
            lanes: [
                lane("French", from: Condition(topic: ["sports"], language: ["fr"])),
                lane("Either", from: Condition(any: [Condition(language: ["fr"]), Condition(media: ["video"])])),
                lane("Both", from: Condition(all: [
                    Condition(any: [Condition(language: ["pt"]), Condition(topic: ["sports"])]),
                    Condition(media: ["text"]),
                ])),
                lane("Refused", from: Condition(not: Condition(language: ["en"]))),
                Lane(
                    name: "Own", share: 1, from: Condition(language: ["pt"]), languages: ["pt", "fr"],
                    exclude: Exclusion(matching: Condition(media: ["video"]), words: ["cup"])
                ),
                lane("Rest"),
            ],
            exclude: Exclusion(matching: Condition(about: ["whale"]), words: ["auction"])
        )
    }

    func testEveryLaneAcceptsWhatItAccepted() throws {
        let all = try fixtures() + [tricky, mine, ana]
        var pairs = all.indices.map { (all[$0], all[($0 + 1) % all.count]) }
        pairs += [(tricky, mine), (mine, tricky), (tricky, tricky), (tricky, FeedRecipe(name: "o", lanes: [lane("o")]))]
        for (first, second) in pairs {
            let mix = try FeedRecipe.combining(
                [(recipe: first, part: 7), (recipe: second, part: 3)], name: "Mix", breadth: { recipe, _ in recipe }
            )
            let originals = [first, second].flatMap { recipe in recipe.lanes.map { alone($0, of: recipe) } }
            let world = World([first, second])
            func judged(_ recipes: [FeedRecipe]) -> [Judged] {
                var seen = Set<Judged>()
                return recipes.map { Judged(name: $0.lanes[0].name, accepted: world.accepted(by: $0)) }
                    .filter { seen.insert($0).inserted }
            }
            XCTAssertEqual(
                judged(originals), judged(mix.lanes.map { alone($0, of: mix) }), "\(first.name) + \(second.name)"
            )
        }
    }

    private struct Judged: Hashable {
        let name: String
        let accepted: [Bool]
    }

    /// The feed with this lane only, so that no earlier one takes its stories.
    private func alone(_ lane: Lane, of recipe: FeedRecipe) -> FeedRecipe {
        var recipe = recipe
        recipe.lanes = [lane]
        return recipe
    }

    /// Sources and stories made of what the recipes name, and of things they do not.
    private struct World {
        let sources: [RecipeSource]
        let stories: [RecipeStory]

        init(_ recipes: [FeedRecipe]) {
            var conditions = recipes.flatMap { recipe in
                recipe.lanes.flatMap { [$0.from, $0.exclude.matching].compactMap { $0 } }
                    + [recipe.exclude.matching].compactMap { $0 }
            }
            var index = 0
            while index < conditions.count {
                let next = conditions[index]
                conditions += next.all + next.any + [next.not].compactMap { $0 }
                index += 1
            }
            func pool(_ named: (Condition) -> [String], _ others: [String]) -> [String] {
                Set(conditions.flatMap(named) + others).sorted()
            }
            let topics = pool(\.topic, ["sports", "other"])
            let regions = pool(\.region, ["global", "countries/nowhere"])
            let media = pool(\.media, ["text", "video"])
            let natures = pool(\.nature, ["evergreen"])
            let activities = pool(\.activity, ["active"])
            let tags = pool(\.tags, ["misc"])
            let titles = pool(\.names, ["Untitled", "whale"])
            let addresses = pool(\.sources, [])
            let languages = pool(\.language, ["en", "pt", "fr", "de"])
            var seed: UInt64 = 1
            func pick<Value>(_ values: [Value]) -> Value {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return values[Int((seed >> 33) % UInt64(values.count))]
            }
            sources = (0..<600).map { number in
                RecipeSource(
                    key: number < addresses.count ? addresses[number] : "source \(number)", title: pick(titles),
                    region: pick(regions), media: pick(media), topic: pick(topics),
                    language: pick([nil] + languages.map(Optional.some)), nature: pick(natures),
                    activity: pick(activities), tags: [pick(tags)],
                    styles: pick([[], ["reference"], ["specialist"]]), quality: pick([nil, 10, 60, 90]),
                    likelyLanguages: pick([[], ["pt"], ["en"]])
                )
            }
            let words = recipes.flatMap { $0.exclude.words + $0.lanes.flatMap(\.exclude.words) }
                + conditions.flatMap(\.about) + ["plain", "cup", "whale", "auction"]
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            stories = sources.flatMap { source in
                (0..<4).map { _ in
                    let language = pick([nil] + languages.map(Optional.some))
                    return RecipeStory(
                        sourceKey: source.key, text: "a \(pick(words)) story",
                        publishedAt: now.addingTimeInterval(-pick([1.0, 30, 200, 9000]) * 3600), now: now,
                        language: { language }
                    )
                }
            }
        }

        func accepted(by recipe: FeedRecipe) -> [Bool] {
            let compiled = CompiledRecipe(recipe, sources: sources)
            return stories.map { compiled.lane(of: $0) != nil }
        }
    }
}
