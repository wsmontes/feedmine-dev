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

    private func reread(_ recipe: FeedRecipe) throws -> FeedRecipe {
        do {
            return try RecipeReader.read(Data(recipe.text.utf8), vocabulary: Self.vocabulary)
        } catch let problems as RecipeProblems {
            XCTFail(problems.text)
            throw problems
        }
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
                let mix = try combine([(first, 60), (second, 40)])
                XCTAssertEqual(try reread(mix), mix, "\(first.name) + \(second.name)")
            }
        }
    }

    // MARK: - The look

    /// Two lanes of their own, so that nothing is alike by accident.
    private func drawn(_ name: String, _ look: FeedLook?, lanes: [FeedLook?] = [nil]) -> FeedRecipe {
        FeedRecipe(
            name: name,
            lanes: lanes.enumerated().map { Lane(name: "\(name) \($0.offset)", share: 1, look: $0.element) }, look: look
        )
    }

    private func form(_ count: Int) -> CustomForm { CustomForm(count: count) }

    private func rule(_ uses: String..., over: Int = 9) -> FeedLook.Rule { .init(when: .init(titleOver: over), use: uses) }

    /// How a lane is drawn: its look over its feed's, without what belongs to the whole feed.
    private func effective(_ index: Int, of recipe: FeedRecipe) -> FeedLook {
        (recipe.lanes[index].look ?? FeedLook()).filledAsLane(over: recipe.look ?? FeedLook()).ofALane
    }

    func testEachLaneKeepsTheLookItHad() throws {
        let calm = drawn("a", FeedLook(
            base: .magazine, image: 0.2, density: 0.5, forms: ["plates": 1.5, "mural": 1], never: ["comic"],
            rules: [rule("voice")], prefer: ["tone:bold": 1]
        ), lanes: [
            nil,
            FeedLook(base: .cards, image: 0.9, forms: ["plates": 0], never: ["poem"], rules: [rule("mine")],
                     custom: ["mine": form(2)], prefer: ["tone:bold": 0]),
        ])
        let plain = drawn("b", nil)
        let mix = try combine([(calm, 60), (plain, 40)])
        XCTAssertNil(mix.look)
        XCTAssertEqual(mix.lanes.map(\.name), ["a 0", "a 1", "b 0"])
        XCTAssertEqual(effective(0, of: mix), effective(0, of: calm))
        XCTAssertEqual(effective(1, of: mix), effective(1, of: calm))
        XCTAssertEqual(mix.lanes[1].look?.forms["plates"], 0)
        XCTAssertEqual(mix.lanes[1].look?.never, ["poem"])
        XCTAssertNil(mix.lanes[2].look)
        XCTAssertEqual(try reread(mix), mix)
    }

    func testCardsMixedWithAMagazineStayCards() throws {
        let mix = try combine([(drawn("a", .magazine), 60), (drawn("b", .cards), 40)])
        XCTAssertEqual(mix.lanes.map(\.look?.base), [.magazine, .cards])
        XCTAssertNil(mix.look?.base)
    }

    func testWhatEveryLaneSaysOfTheLookGoesBackToTheTop() throws {
        let look = FeedLook(
            base: .magazine, image: 0.3, forms: ["mine": 1, "mural": 2], never: ["comic"], rules: [rule("mine")],
            custom: ["mine": form(2)], prefer: ["tone:bold": 1]
        )
        var other = look
        other.forms["mural"] = 1
        other.density = 0.5
        let mix = try combine([(drawn("a", look), 1), (drawn("b", other), 1)])
        var top = look
        top.forms["mural"] = nil
        XCTAssertEqual(mix.look, top)
        XCTAssertEqual(mix.lanes.map(\.look), [
            FeedLook(forms: ["mural": 2]), FeedLook(density: 0.5, forms: ["mural": 1]),
        ])
    }

    /// At the top a weight of 0 is not written, and would be lost.
    func testAZeroThatEveryLaneSaysStaysInTheLanes() throws {
        let zero = FeedLook(forms: ["plates": 0], prefer: ["tone:bold": 0])
        let mix = try combine([(drawn("a", nil, lanes: [zero, zero]), 1)])
        XCTAssertNil(mix.look)
        XCTAssertEqual(mix.lanes.map(\.look), [zero, zero])
        XCTAssertEqual(try reread(mix), mix)
    }

    func testTheTopLookComesFromTheLargestPart() throws {
        let first = drawn("a", FeedLook(variety: 0.1, rhythm: .init(opening: 0.2, peakEvery: 3), reach: 20))
        let second = drawn("b", FeedLook(variety: 0.9, rhythm: .init(rest: 0.7), reach: 90))
        XCTAssertEqual(try combine([(first, 60), (second, 40)]).look, first.look)
        XCTAssertEqual(try combine([(first, 40), (second, 60)]).look, second.look)
        XCTAssertEqual(try combine([(first, 1), (second, 1)]).look, first.look)
        XCTAssertNil(try combine([(first, 40), (drawn("c", nil), 60)]).look)
        XCTAssertEqual(try combine([(first, 40), (drawn("c", FeedLook(reach: 5)), 60)]).look, FeedLook(reach: 5))
    }

    func testTwoFormsWithOneNameAreBothKept() throws {
        let look = FeedLook(forms: ["faces": 1], never: ["comic"], rules: [rule("faces", "mural")], custom: ["faces": form(3)])
        var other = look
        other.custom = ["faces": form(4)]
        other.never = ["faces"]
        let mix = try combine([(drawn("a", look), 60), (drawn("b", other), 40)])
        XCTAssertNil(mix.look)
        XCTAssertEqual(mix.lanes.map(\.look), [look, FeedLook(
            forms: ["faces-2": 1], never: ["faces-2"], rules: [rule("faces-2", "mural")], custom: ["faces-2": form(4)]
        )])
        XCTAssertEqual(try reread(mix), mix)
        // Mixed once more, the next number.
        let third = try combine([(mix, 60), (drawn("c", FeedLook(custom: ["faces": form(5)])), 40)])
        XCTAssertEqual(third.lanes.map { $0.look?.custom.keys.sorted() }, [["faces"], ["faces-2"], ["faces-3"]])
    }

    func testANewNameIsShortAndFree() throws {
        let long = String(repeating: "a", count: 40)
        func names(_ first: [String: CustomForm], _ second: [String: CustomForm]) throws -> [String]? {
            try combine([(drawn("a", FeedLook(custom: first)), 1), (drawn("b", FeedLook(custom: second)), 1)])
                .lanes[1].look?.custom.keys.sorted()
        }
        XCTAssertEqual(try names([long: form(1)], [long: form(2)]), [String(repeating: "a", count: 38) + "-2"])
        // Taken by the same recipe.
        XCTAssertEqual(try names(["x1": form(1)], ["x1": form(2), "x1-2": form(3)]), ["x1-2", "x1-3"])
        // Two that are cut to the same letters.
        let ends = [long.dropLast() + "b", long.dropLast() + "c"].map(String.init)
        XCTAssertEqual(
            try names([ends[0]: form(1), ends[1]: form(1)], [ends[0]: form(2), ends[1]: form(3)]),
            ["-2", "-3"].map { String(repeating: "a", count: 38) + $0 }
        )
    }

    func testFormsAlikeAreOne() throws {
        let look = FeedLook(custom: ["faces": form(3)])
        var other = look
        other.custom["dogs"] = form(1)
        let mix = try combine([(drawn("a", look), 1), (drawn("b", other), 1)])
        XCTAssertEqual(mix.look, look)
        XCTAssertEqual(mix.lanes.map(\.look), [nil, FeedLook(custom: ["dogs": form(1)])])
        // The second and the third agree: one new name for both.
        let changed = drawn("c", FeedLook(custom: ["faces": form(5)])), again = drawn("d", FeedLook(custom: ["faces": form(5)]))
        XCTAssertEqual(
            try combine([(drawn("a", look), 1), (changed, 1), (again, 1)]).lanes.map { $0.look?.custom.keys.sorted() },
            [["faces"], ["faces-2"], ["faces-2"]]
        )
    }

    func testARuleWhoseFormsAreAllBannedIsLeftOut() throws {
        let rules = [rule("comic", "poem"), rule("comic", "mural", over: 5)]
        let recipe = drawn("a", FeedLook(never: ["comic", "poem"]), lanes: [FeedLook(rules: rules), nil])
        XCTAssertEqual(try reread(recipe), recipe)
        let mix = try combine([(recipe, 1), (drawn("b", nil), 1)])
        XCTAssertEqual(mix.lanes[0].look, FeedLook(never: ["comic", "poem"], rules: [rules[1]]))
        XCTAssertEqual(try reread(mix), mix)
        // The other way about, and with nothing left the lane still does not take a rule of the feed's.
        let inverse = drawn("a", FeedLook(rules: [rules[0]]), lanes: [FeedLook(never: ["comic", "poem"]), nil])
        let other = try combine([(inverse, 1)])
        XCTAssertNil(other.look)
        XCTAssertEqual(other.lanes.map(\.look), [FeedLook(never: ["comic", "poem"]), FeedLook(rules: [rules[0]])])
    }

    private func forms(_ prefix: String, _ count: Int) -> [String: CustomForm] {
        Dictionary(uniqueKeysWithValues: (0..<count).map { ("\(prefix)-\($0)", form(1)) })
    }

    func testTooManyFormsSaysSo() throws {
        let full = drawn("Full", FeedLook(custom: forms("top", 10)), lanes: [FeedLook(custom: forms("lane", 11)), nil])
        XCTAssertEqual(try reread(full), full)
        XCTAssertEqual(messages([(full, 1), (drawn("b", nil), 1)]), [
            "“Full 0” of “Full” would have 21 own forms and the most is 20. "
                + "The own forms of a whole recipe are copied into each of its lanes.",
        ])
    }

    /// The limits are those of one look, as the reader has them, and not of the whole mix.
    func testManyFormsAndRulesInDifferentRecipesFit() throws {
        let mix = try combine([(drawn("a", FeedLook(custom: forms("mine", 11))), 1), (drawn("b", FeedLook(custom: forms("ana", 10))), 1)])
        XCTAssertEqual(mix.lanes.map { $0.look?.custom.count }, [11, 10])
        XCTAssertEqual(try reread(mix), mix)

        func rules(_ lengths: Range<Int>) -> FeedLook { FeedLook(rules: lengths.map { rule("mural", over: $0) }) }
        let ruled = try combine([(drawn("a", rules(1..<21)), 1), (drawn("b", rules(21..<32)), 1)])
        XCTAssertEqual(ruled.lanes.map { $0.look?.rules.count }, [20, 11])
        XCTAssertEqual(try reread(ruled), ruled)
    }

    /// With one lane all of it is alike, and the top alone could not hold it.
    func testWhatFitsBetweenAFeedAndItsLaneStillFits() throws {
        let own = forms("lane", 15), names = own.keys.sorted()
        let lane = FeedLook(
            forms: ["lane-9": 2, "top-1": 1], never: ["lane-14", "comic"], rules: [rule(names[0], names[14], "top-0")], custom: own
        )
        for lanes in [[lane], [lane, nil]] {
            let recipe = drawn("a", FeedLook(custom: forms("top", 15)), lanes: lanes)
            let mix = try combine([(recipe, 1)])
            XCTAssertEqual(try reread(mix), mix)
            for index in lanes.indices { XCTAssertEqual(effective(index, of: mix), effective(index, of: recipe)) }
        }
    }

    func testAMixAndOneOfItsPartsShareTheirForms() throws {
        let ana = drawn("b", FeedLook(rules: [rule("faces")], custom: ["faces": form(4)]))
        let mix = try combine([(drawn("a", FeedLook(custom: ["faces": form(3)])), 60), (ana, 40)])
        let again = try combine([(mix, 50), (ana, 50)])
        XCTAssertEqual(again.lanes.map(\.look), mix.lanes.map(\.look))
        XCTAssertEqual(again.lanes.map(\.share), [30, 70])
    }

    /// One look may have equal forms under two names, each with a weight of its own.
    func testAnEqualFormIsNotSharedInsideOneLook() throws {
        let first = drawn("a", FeedLook(custom: ["cats": form(1), "dogs": form(1), "faces": form(4)]))
        for other in [
            FeedLook(forms: ["cats": 1, "dogs": 2], custom: ["cats": form(4), "dogs": form(4)]),
            FeedLook(forms: ["cats": 1, "faces": 2], custom: ["cats": form(4), "faces": form(4)]),
        ] {
            let mix = try combine([(first, 1), (drawn("b", other), 1), (drawn("c", other), 1)])
            for index in 1...2 {
                XCTAssertEqual(effective(index, of: mix).custom.values.filter { $0 == form(4) }.count, 2)
                XCTAssertEqual(effective(index, of: mix).forms.values.sorted(), [1, 2])
            }
            XCTAssertEqual(mix.lanes[1].look, mix.lanes[2].look)
            XCTAssertEqual(try reread(mix), mix)
        }
    }

    func testANumberedNameGetsTheNextNumber() throws {
        let mix = try combine([
            (drawn("a", FeedLook(custom: ["faces-2": form(1)])), 1), (drawn("b", FeedLook(custom: ["faces-2": form(2)])), 1),
        ])
        XCTAssertEqual(mix.lanes.map { $0.look?.custom.keys.sorted() }, [["faces-2"], ["faces-3"]])
    }

    func testLanesAlikeWhoseFormsAreRenamedAreStillOne() throws {
        let look = FeedLook(rules: [rule("faces")], custom: ["faces": form(4)])
        var twins = drawn("b", nil, lanes: [look, look, nil])
        twins.lanes[1].name = twins.lanes[0].name
        let mix = try combine([(drawn("a", FeedLook(custom: ["faces": form(3)])), 1), (twins, 1)])
        XCTAssertEqual(mix.lanes.map(\.name), ["a 0", "b 0", "b 2"])
        XCTAssertEqual(mix.lanes.map(\.share), [50, 33.33, 16.67])
        XCTAssertEqual(mix.lanes[1].look, FeedLook(rules: [rule("faces-2")], custom: ["faces-2": form(4)]))
    }

    func testTheMixDoesNotDependOnTheOrderTheFormsWereAddedIn() throws {
        // Cut to the same letters, so that the numbers depend on who is asked first.
        let names = (0..<12).map { String(repeating: "a", count: 38) + String(UnicodeScalar(UInt8(97 + $0))) + "b" }
        func mix(_ names: [String]) throws -> String {
            var first: [String: CustomForm] = [:], second: [String: CustomForm] = [:]
            for name in names {
                first[name] = form(1)
                second[name] = CustomForm(count: 2, why: name)
            }
            return try combine([(drawn("a", FeedLook(custom: first)), 1), (drawn("b", FeedLook(custom: second)), 1)]).text
        }
        XCTAssertEqual(try mix(names), try mix(names.reversed()))
    }

    func testTheConditionsOfALookCountInTheMix() {
        let rules = (1...20).map { rule("mural", over: $0) }
        let busy = drawn("a", FeedLook(rules: rules), lanes: Array(repeating: nil, count: 15))
        XCTAssertEqual(messages([(busy, 1), (drawn("b", nil), 1)]), [
            "The mix would need 316 conditions and the most is 300. The look of a whole recipe is copied into each of "
                + "its lanes: fewer rules or forms in it would do.",
        ])
        XCTAssertNoThrow(try combine([(busy, 1)]))
    }

    /// Two lanes are drawn alike when this is the same, whatever their own forms are called.
    private struct Drawn: Hashable {
        enum Form: Hashable { case house(String), own(CustomForm) }
        struct Rule: Hashable { let when: StoryCondition; let use: [Form] }

        let lane: String
        /// What names no form.
        let plain: FeedLook
        /// How many times each: two own forms may differ in nothing but the name.
        var forms: [[Form: Double]: Int] = [:]
        let never: [Form]
        let rules: [Rule]
        var custom: [CustomForm: Int] = [:]

        init(_ name: String, _ look: FeedLook) {
            func form(_ name: String) -> Form { look.custom[name].map(Form.own) ?? .house(name) }
            lane = name
            plain = FeedLook(
                base: look.base, image: look.image, density: look.density, boldness: look.boldness,
                variety: look.variety, rhythm: look.rhythm, reach: look.reach, prefer: look.prefer
            )
            for (key, weight) in look.forms { forms[[form(key): weight], default: 0] += 1 }
            never = look.never.map(form)
            rules = look.rules.map { Rule(when: $0.when, use: $0.use.map(form)) }
            for form in look.custom.values { custom[form, default: 0] += 1 }
        }
    }

    /// Recipes made by chance, always the same ones, from few enough values that they often agree and often clash.
    private struct Maker {
        var seed: UInt64

        mutating func below(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(count))
        }
        mutating func pick<Value>(_ values: [Value]) -> Value { values[below(values.count)] }
        mutating func some<Value>(_ values: [Value]) -> [Value] { values.filter { _ in below(3) == 0 } }

        mutating func look(_ known: [String: CustomForm], isLane: Bool) -> FeedLook? {
            guard below(4) > 0 else { return nil }
            var look = FeedLook()
            look.base = pick([nil, nil, .cards, .magazine])
            look.image = pick([nil, 0, 0.5])
            look.density = pick([nil, nil, 1])
            look.boldness = pick([nil, 0.3])
            if !isLane {
                look.variety = pick([nil, 0.1, 0.9])
                look.rhythm = pick([.init(), .init(opening: 1), .init(rest: 0.5, peakEvery: 2)])
                look.reach = pick([nil, 10, 60])
            }
            for name in some(["faces", "faces-2", "dogs"]) {
                look.custom[name] = CustomForm(count: 1 + below(2), needs: pick([nil, .init(shows: ["face"])]))
            }
            let names = ["comic", "poem"] + Set(known.keys).union(look.custom.keys).sorted()
            let weights: [Double] = isLane ? [0, 1, 2] : [1, 2]
            for name in some(names) { look.forms[name] = pick(weights) }
            for name in some(["tone:bold", "lead:type"]) { look.prefer[name] = pick(weights) }
            if below(2) == 0 { look.never = some(names) }
            for _ in 0..<pick([0, 0, 1, 2]) {
                let use = some(names + ["card"])
                // One look may not contradict itself; a lane and its feed may.
                if !Set(use).isSubset(of: look.never) {
                    look.rules.append(.init(when: .init(titleOver: 1 + below(2)), use: use))
                }
            }
            return look
        }

        mutating func recipe(_ name: String) -> FeedRecipe {
            let top = look([:], isLane: false)
            let lanes = (0...below(3)).map { index in
                FeedRecipe.Lane(
                    name: "\(name) \(index)", share: 1, look: look(top?.custom ?? [:], isLane: true)
                )
            }
            return FeedRecipe(name: name, lanes: lanes, look: top)
        }
    }

    func testEveryLaneOfManyMixesIsDrawnAsBefore() throws {
        var maker = Maker(seed: 7)
        var renamed = 0, dropped = 0, raised = 0, zeros = 0
        for round in 0..<1_500 {
            let recipes = (0..<(2 + maker.below(2))).map { maker.recipe("r\($0)") }
            let parts = recipes.map { _ in Double(1 + maker.below(3)) }
            let mix = try combine(Array(zip(recipes, parts)))
            let place = "round \(round)"
            for recipe in recipes { XCTAssertEqual(try reread(recipe), recipe, place) }
            XCTAssertEqual(try reread(mix), mix, place)

            var before = Set<Drawn>(), after = Set<Drawn>()
            for recipe in recipes {
                for index in recipe.lanes.indices {
                    var look = effective(index, of: recipe)
                    let acting = look.rules.filter { !Set($0.use).isSubset(of: look.never) }
                    dropped += look.rules.count - acting.count
                    zeros += look.forms.values.filter { $0 == 0 }.count
                    look.rules = acting
                    before.insert(Drawn(recipe.lanes[index].name, look))
                }
            }
            for index in mix.lanes.indices { after.insert(Drawn(mix.lanes[index].name, effective(index, of: mix))) }
            XCTAssertEqual(before, after, place)

            // The first of the largest, and all of it or nothing.
            let largest = recipes[parts.firstIndex(of: parts.max()!)!].look
            XCTAssertEqual(mix.look?.variety, largest?.variety, place)
            XCTAssertEqual(mix.look?.rhythm ?? .init(), largest?.rhythm ?? .init(), place)
            XCTAssertEqual(mix.look?.reach, largest?.reach, place)

            // One name is one form in the whole mix.
            let looks = [mix.look].compactMap { $0 } + mix.lanes.compactMap(\.look)
            var forms: [String: CustomForm] = [:]
            for (name, form) in looks.flatMap({ $0.custom.map { ($0.key, $0.value) } }) {
                XCTAssertEqual(forms.updateValue(form, forKey: name) ?? form, form, "\(place): \(name)")
            }
            renamed += forms.keys.contains("faces-3") ? 1 : 0
            raised += mix.look.map { $0.ofALane != FeedLook() } == true ? 1 : 0
        }
        // Otherwise the recipes were too tame to prove anything.
        for count in [renamed, dropped, raised, zeros] { XCTAssertGreaterThan(count, 50) }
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
