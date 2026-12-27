import FeedDomain
import XCTest
@testable import feedmine

final class RecipeConversionTests: XCTestCase {
    private var vocabulary: RecipeVocabulary { get throws { try XCTUnwrap(OPMLParser.recipeVocabulary) } }

    // MARK: - Curated feeds

    func testTheOrderOfSourcesIsTheSameAfterConversion() throws {
        let profile = CuratedProfileDefinition(
            weights: [
                "topic:technology-science": 0.61, "topic:sports": -0.42, "topic:arts-culture": 0.27,
                "media:audio": 0.33, "media:video": -0.38, "nature:evergreen": 0.47, "nature:current-sensitive": -0.21,
                "region:countries/brazil": 0.52, "region:global": 0.18, "scope:global": 0.4, "scope:regional": -0.25,
                "editorial:reference": 0.29, "editorial:distinctive": -0.31,
            ],
            evidenceCounts: [
                "topic:technology-science": 6, "topic:sports": 2, "media:audio": 1, "media:video": 4,
                "nature:evergreen": 3, "region:countries/brazil": 5, "region:global": 2, "scope:global": 7,
                "scope:regional": 3, "editorial:reference": 9,
            ]
        )
        let recipe = RecipeConversion.recipe(name: "Mine", from: profile, vocabulary: try vocabulary)
        XCTAssertFalse(recipe.prefer.values.contains { abs($0) == 3 })
        assertSameOrder(profile, recipe, scale: 1, atLeast: 15_000)
    }

    func testTheOrderIsKeptWhenTheWeightsGoFarPastThree() throws {
        let profile = CuratedProfileDefinition(
            weights: [
                "topic:technology-science": 2.75, "topic:sports": 0.77, "topic:arts-culture": 1.9, "topic:food-drink": -2.2,
                "media:audio": 1.6, "media:video": -2.4, "nature:evergreen": 2.1, "nature:current-sensitive": 1.2,
                "region:countries/brazil": 2.6, "region:global": 1.1, "scope:global": 0.6, "scope:regional": 1.4,
            ],
            evidenceCounts: [
                "topic:technology-science": 50, "topic:sports": 14, "topic:arts-culture": 35, "topic:food-drink": 30,
                "media:audio": 29, "media:video": 40, "nature:evergreen": 38, "nature:current-sensitive": 22,
                "region:countries/brazil": 47, "region:global": 20, "scope:global": 20, "scope:regional": 47,
            ]
        )
        let recipe = RecipeConversion.recipe(name: "Mine", from: profile, vocabulary: try vocabulary)
        XCTAssertEqual(recipe.prefer.values.map(abs).max(), 3)
        let science = try XCTUnwrap(recipe.prefer["topic:technology-science"])
        XCTAssertGreaterThan(science, try XCTUnwrap(recipe.prefer["topic:sports"]) * 3)
        let scale = 3 / (2.75 * (1 + 3 * profile.confidence(for: "topic:technology-science")))
        assertSameOrder(profile, recipe, scale: scale, atLeast: 15_000)
    }

    private func assertSameOrder(
        _ profile: CuratedProfileDefinition, _ recipe: FeedRecipe, scale: Double, atLeast: Int
    ) {
        let sources = catalogue(200)
        let old = sources.map { CuratedPreferenceEngine.preference(for: $0, profile: profile) }
        let new = scores(sources, recipe)
        // A weight is written with two decimals, and at most seven of them meet in a source.
        let rounding = 2 * 7 * 0.005
        var compared = 0
        for first in sources.indices {
            for second in sources.indices where 4 * scale * (old[first] - old[second]) > rounding {
                compared += 1
                XCTAssertGreaterThan(new[first], new[second], "\(sources[first].url) \(sources[second].url)")
            }
        }
        XCTAssertGreaterThan(compared, atLeast)

        // The bridge gives the old engine the same order.
        let bridge = RecipeConversion.profile(from: recipe)
        for (source, score) in zip(sources, new) {
            XCTAssertEqual(4 * CuratedPreferenceEngine.preference(for: source, profile: bridge), score, accuracy: 1e-9)
        }
    }

    func testAFormatTurnedOffBecomesNot() throws {
        let profile = CuratedProfileDefinition(
            weights: ["media:video": -3, "media:audio": -0.9], evidenceCounts: ["media:audio": 40]
        )
        let recipe = RecipeConversion.recipe(name: "Quiet", from: profile, vocabulary: try vocabulary)
        XCTAssertEqual(recipe.lanes.count, 1)
        XCTAssertEqual(recipe.lanes[0].name, "Quiet")
        XCTAssertEqual(recipe.lanes[0].share, 100)
        XCTAssertEqual(recipe.lanes[0].from, .init(not: .init(media: ["video"])))
        // As strong as a preference gets, and still not turned off.
        XCTAssertEqual(recipe.prefer, ["media:audio": -3])

        let bridge = RecipeConversion.profile(from: recipe)
        XCTAssertTrue(CuratedPreferenceEngine.leavesOut(source(1, media: .video), profile: bridge))
        XCTAssertFalse(CuratedPreferenceEngine.leavesOut(source(1, media: .audio), profile: bridge))
    }

    func testAFormatTurnedOffInTheComposerStaysOff() throws {
        // What the openings added lifts it above the weight that turns a format off.
        let profile = CuratedProfileDefinition(weights: ["media:video": -2.4, "media:audio": 0.5, "topic:sports": 0.5])
        let recipe = RecipeConversion.recipe(
            name: "A", from: profile, vocabulary: try vocabulary, mediaTypes: [.article, .podcast]
        )
        XCTAssertEqual(recipe.lanes[0].from, .init(not: .init(media: ["video"])))
        XCTAssertEqual(recipe.prefer, ["media:audio": 0.5, "topic:sports": 0.5])
        XCTAssertNil(OpenHistory(from: profile, mediaTypes: [.article, .podcast]).weights[0]["media:video"])
        let all = RecipeConversion.recipe(
            name: "A", from: profile, vocabulary: try vocabulary, mediaTypes: Set(MediaType.allCases)
        )
        XCTAssertNil(all.lanes[0].from.not)
    }

    /// It is taken out before the others are measured.
    func testAFormatTurnedOffDoesNotShrinkTheRest() throws {
        let profile = CuratedProfileDefinition(
            weights: ["media:video": -3, "topic:sports": 1], evidenceCounts: ["media:video": 40]
        )
        XCTAssertEqual(
            RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary).prefer, ["topic:sports": 1]
        )
    }

    func testDiscoveryStaysWithinItsLimits() throws {
        var profile = CuratedProfileDefinition()
        for (level, expected) in [(1.7, 1.0), (-0.2, 0), (0.333, 0.33)] {
            profile.discoveryLevel = level
            XCTAssertEqual(RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary).discovery, expected)
        }
    }

    func testAWeightSaysNotWhereItCameFrom() throws {
        let learned = CuratedProfileDefinition(
            weights: ["topic:sports": 0.4], evidenceCounts: ["topic:sports": 5],
            evidence: [CuratedEvidence(
                leftTitle: "A secret", leftSource: "S", rightTitle: "", rightSource: "", outcome: .opened,
                affectedKeys: ["topic:sports"]
            )]
        )
        let p = 0.4 * (1 + 3 * learned.confidence(for: "topic:sports"))
        let byHand = CuratedProfileDefinition(weights: ["topic:sports": p], learningEnabled: false)
        XCTAssertEqual(
            RecipeConversion.recipe(name: "A", from: learned, vocabulary: try vocabulary).text,
            RecipeConversion.recipe(name: "A", from: byHand, vocabulary: try vocabulary).text
        )
    }

    func testScopeBecomesTheGlobalRegion() throws {
        let profile = CuratedProfileDefinition(weights: ["scope:global": 1, "scope:regional": -0.5, "region:global": 0.2])
        let recipe = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary)
        XCTAssertEqual(recipe.prefer, ["region:global": 0.95])
    }

    func testWhatTheVocabularyDoesNotHaveIsLeftOut() throws {
        let profile = CuratedProfileDefinition(weights: [
            "topic:general-interests": 2, "topic:astrology": 2, "region:countries/atlantis": 2, "nature:weekly": 2,
            "prominence:recognized": 2, "media:text": 0.04, "topic:sports": 0.05,
        ])
        let recipe = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary)
        XCTAssertEqual(recipe.prefer, ["topic:sports": 0.05])
    }

    func testOnlyTheHundredStrongestWeightsStay() throws {
        let regions = try vocabulary.values(of: .region).filter { $0 != "global" }
        XCTAssertGreaterThan(regions.count, 100)
        var weights = Dictionary(uniqueKeysWithValues: regions.map { ("region:\($0)", 1.0) })
        weights["topic:sports"] = 0.1
        weights["media:video"] = -2
        let recipe = RecipeConversion.recipe(name: "A", from: .init(weights: weights), vocabulary: try vocabulary)
        XCTAssertEqual(recipe.prefer.count, 100)
        XCTAssertNil(recipe.prefer["topic:sports"])
        XCTAssertEqual(recipe.prefer["media:video"], -2)
    }

    func testEveryConvertedRecipeIsValid() throws {
        let vocabulary = try vocabulary
        var random = Seeded(state: 20_261_226)
        let keys = vocabulary.values(of: .topic).map { "topic:\($0)" } + vocabulary.values(of: .region).map { "region:\($0)" }
            + vocabulary.values(of: .media).map { "media:\($0)" } + vocabulary.values(of: .nature).map { "nature:\($0)" }
            + ["editorial:reference", "editorial:specialist", "editorial:distinctive", "scope:global", "scope:regional",
               "scope:other", "topic:", "nature:??", "region:countries/nowhere", "", "depth:specialist"]
        let codes = (0..<60).map { "\(Character(UnicodeScalar(97 + UInt8($0 % 26))))\(Character(UnicodeScalar(97 + UInt8($0 / 26))))" }
        for round in 0..<50 {
            let chosen = keys.shuffled(using: &random).prefix(Int.random(in: 0...keys.count, using: &random))
            let profile = CuratedProfileDefinition(
                languages: Array(codes.shuffled(using: &random).prefix(Int.random(in: 0...60, using: &random)))
                    + (round % 5 == 0 ? ["pt-BR", "1", "PT"] : []),
                weights: Dictionary(uniqueKeysWithValues: chosen.map { ($0, Double.random(in: -4...4, using: &random)) }),
                evidenceCounts: Dictionary(uniqueKeysWithValues: chosen.map { ($0, Int.random(in: 0...30, using: &random)) }),
                discoveryLevel: Double.random(in: 0...1, using: &random)
            )
            let name = String(repeating: "Manhã \"\(round)\" ", count: round)
            let recipe = RecipeConversion.recipe(name: name, from: profile, vocabulary: vocabulary)
            XCTAssertEqual(try read(recipe), recipe, "round \(round)")
        }
    }

    // MARK: - Smart Feeds

    func testARequiredTermIsRequired() throws {
        let (recipe, leftOut) = try converted(definition(["nerd", "cast"]))
        XCTAssertEqual(recipe.lanes.map(\.from), [.init(all: [.init(about: ["nerd"]), .init(about: ["cast"])])])
        XCTAssertEqual(leftOut, [])
        XCTAssertEqual(try read(recipe), recipe)
    }

    func testTheFiltersOfASmartFeedAreFields() throws {
        let (recipe, leftOut) = try converted(
            SmartFeedDefinition(
                query: "", requiredSearchTerms: ["whales"], excludedSearchTerms: ["Trump"], includeSources: false,
                includeContents: true, region: "countries/brazil", taxonomyNodeIDs: ["nature"], languages: ["pt", "en"],
                contentType: "Podcasts", excludedKeywords: ["trump", "crypto"]
            ),
            topics: ["nature-animals", "nature-animals/pets", "sports/football"]
        )
        XCTAssertEqual(recipe.languages, ["en", "pt"])
        XCTAssertEqual(recipe.lanes[0].from, .init(
            topic: ["nature-animals", "sports/football"], region: ["countries/brazil"], media: ["audio"],
            all: [.init(about: ["whales"])]
        ))
        XCTAssertEqual(recipe.exclude, .init(words: ["Trump", "crypto"]))
        XCTAssertEqual(leftOut, [])
        XCTAssertEqual(try read(recipe), recipe)
    }

    func testASearchAmongSourcesLooksAtNamesAndTags() throws {
        let one = try converted(definition(["chess"], sources: true, contents: false)).recipe
        XCTAssertEqual(one.lanes[0].from, .init(any: [.init(names: ["chess"]), .init(tags: ["chess"])]))

        let two = try converted(definition(["nerd", "cast"], ["trump"], sources: true, contents: false)).recipe
        XCTAssertEqual(two.lanes[0].from, .init(any: [
            .init(names: ["nerd cast", "nerdcast"]), .init(all: [.init(tags: ["nerd"]), .init(tags: ["cast"])]),
        ]))
        // The excluded term was looked for in the sources too.
        XCTAssertEqual(two.exclude, .init(
            matching: .init(any: [.init(names: ["trump"]), .init(tags: ["trump"])]), words: ["trump"]
        ))
        XCTAssertEqual(try read(two), two)
    }

    func testACollectionGoesAsItsAddresses() throws {
        let addresses = ["https://a.example/feed", "http://b.example/rss?x=1&y=2"]
        let (recipe, leftOut) = try converted(definition(["whale"], collection: 7), collection: addresses)
        XCTAssertEqual(recipe.lanes[0].from.sources, addresses)
        XCTAssertEqual(leftOut, [])
        XCTAssertFalse(recipe.text.contains("7"))
    }

    func testACollectionThatDoesNotFitSaysHowManyStayed() throws {
        let addresses = (0..<520).map { "https://a.example/\($0)" } + ["feed://b.example", "https://a.example/0"]
        let (recipe, leftOut) = try converted(definition(["whale"], collection: 7), collection: addresses)
        XCTAssertEqual(recipe.lanes[0].from.sources.count, 500)
        XCTAssertEqual(leftOut, [.sources(21)])
        XCTAssertEqual(try read(recipe), recipe)
    }

    func testAnAddressWithAPasswordStaysOnThePhone() throws {
        let (recipe, leftOut) = try converted(definition(["whale"], collection: 7), collection: [
            "https://ana:secret@a.example/feed", "https://token@b.example/feed", "https://c.example/@ana/feed",
        ])
        XCTAssertEqual(recipe.lanes[0].from.sources, ["https://c.example/@ana/feed"])
        XCTAssertEqual(leftOut, [.sources(2)])
        XCTAssertFalse(recipe.text.contains("secret"))
    }

    func testAPartOfACountryBecomesTheCountry() throws {
        let definition = SmartFeedDefinition(
            query: "whale", includeSources: false, includeContents: true, region: "countries/brazil/acre"
        )
        let (recipe, leftOut) = try converted(definition)
        XCTAssertEqual(recipe.lanes[0].from.region, ["countries/brazil"])
        XCTAssertEqual(leftOut, [])
    }

    func testEveryExcludedWordStillExcludes() throws {
        let words = (0..<950).map { "word\($0)" }
        let (recipe, leftOut) = try converted(definition(["whale"], excluded: words))
        XCTAssertEqual(leftOut, [])
        XCTAssertEqual(try read(recipe), recipe)

        let known = source(1, media: .text)
        let compiled = CompiledRecipe(recipe, sources: [recipeSource(known)])
        func lane(_ text: String) -> Int? {
            compiled.lane(of: RecipeStory(sourceKey: known.id, text: text, publishedAt: .now, now: .now) { "en" })
        }
        XCTAssertEqual(lane("A whale"), 0)
        for word in words { XCTAssertNil(lane("A whale and \(word)"), word) }
    }

    func testWhatCannotBeSaidIsReported() throws {
        let long = String(repeating: "a", count: 81)
        let definition = SmartFeedDefinition(
            query: "", requiredSearchTerms: ["whale", "猫"], excludedSearchTerms: [], includeSources: true,
            includeContents: true, region: "countries/atlantis", taxonomyNodeIDs: ["old_node"], excludedKeywords: ["x", long]
        )
        let (recipe, leftOut) = try converted(definition)
        XCTAssertEqual(Set(leftOut), [
            .requiredTerms(["猫"]), .region("countries/atlantis"), .topics(["old_node"]), .excludedWords([long, "x"]),
        ])
        XCTAssertEqual(try read(recipe), recipe)
    }

    /// Without its only term or its collection, the condition would accept the whole catalogue.
    func testASmartFeedWithNothingLeftToFollowIsEmpty() throws {
        let known = recipeSource(source(1, media: .text))
        for (recipe, _) in [
            try converted(definition(["猫"])), try converted(definition(["whale"], collection: 7)),
        ] {
            let compiled = CompiledRecipe(recipe, sources: [known])
            XCTAssertEqual(compiled.lanes[0].whole.count + compiled.lanes[0].byStory.count, 0)
            XCTAssertEqual(try read(recipe), recipe)
        }
    }

    func testASmartFeedFullOfTermsIsValid() throws {
        let many = (0..<150).map { "term\($0)" }
        for contents in [true, false] {
            let (recipe, leftOut) = try converted(definition(many, many.map { "no\($0)" }, sources: true, contents: contents))
            XCTAssertEqual(leftOut, [.requiredTerms(Array(many.dropFirst(100)))])
            XCTAssertEqual(try read(recipe), recipe)
        }
    }

    // MARK: - Learning

    func testOpeningAddsWhatTheOldEngineWouldGive() throws {
        for region in ["global", "countries/brazil"] {
            for times in [1, 10, 40] {
                let opened = source(1, topic: "technology-science/space-astronomy", region: region, media: .audio)
                var profile = CuratedProfileDefinition()
                var recipe = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary)
                var history = OpenHistory()
                for _ in 0..<times {
                    profile = CuratedPreferenceEngine.applyingExplicitOpen(item: item, source: opened, to: profile)
                    (recipe, history) = RecipeLearning.opened(opened, title: "A story", recipe: recipe, history: history)
                }
                let old = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary).prefer
                // The conversion drops what is under 0.05, and one opening of a country moves "global" by less. Learning
                // keeps it, for the next ones to add to.
                let accuracy = times == 1 ? 0.05 : 0.01
                for key in Set(old.keys).union(recipe.prefer.keys) {
                    XCTAssertEqual(
                        recipe.prefer[key, default: 0], old[key, default: 0], accuracy: accuracy, "\(key) \(times)"
                    )
                }
                XCTAssertGreaterThan(recipe.prefer["topic:technology-science", default: 0], times == 1 ? 0.09 : 2)
                XCTAssertEqual(history.counts["topic:technology-science"], times)
                XCTAssertEqual(history.evidence.count, times)
                XCTAssertEqual(history.evidence.last?.leftTitle, "A story")
                XCTAssertTrue(recipe.prefer.values.allSatisfy { abs($0) <= 3 })
                XCTAssertEqual(try read(recipe), recipe)
            }
        }
    }

    /// The two sides of the world pull "global" by a little each: no step may be lost to rounding.
    func testSmallStepsAddUp() throws {
        let brazil = source(1, region: "countries/brazil", media: .text), japan = source(2, region: "countries/japan", media: .text)
        var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)])
        var history = OpenHistory()
        for turn in 0..<40 {
            (recipe, history) = RecipeLearning.opened(turn % 2 == 0 ? brazil : japan, title: "", recipe: recipe, history: history)
        }
        let whole = -0.5 * 0.03 * 40 * (1 + 3 * (1 - exp(-40 / 3.5)))
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["region:global"]), whole * history.scale, accuracy: 0.0051)
    }

    func testAWeightChangedByHandIsKept() throws {
        let opened = source(1, topic: "sports", media: .text)
        var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)], prefer: ["media:video": 1.234])
        var history = OpenHistory()
        for _ in 0..<3 { (recipe, history) = RecipeLearning.opened(opened, title: "", recipe: recipe, history: history) }
        recipe.prefer["topic:sports"] = 2
        (recipe, history) = RecipeLearning.opened(opened, title: "", recipe: recipe, history: history)

        func f(_ n: Double) -> Double { 0.055 * n * (1 + 3 * (1 - exp(-n / 3.5))) }
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["topic:sports"]), 2 + f(4) - f(3), accuracy: 0.011)
        XCTAssertEqual(recipe.prefer["media:video"], 1.234)
    }

    /// Topics, formats, natures and places in fixed measure, opened by chance: twelve readers of eighty openings.
    func testAReaderOfEightyOpeningsKeepsTheOldOrder() throws {
        let topics = ["technology-science", "sports", "arts-culture", "food-drink", "music-audio", "health-wellness",
                      "business-industry", "travel-transport", "home-living", "games-hobbies"]
        let media: [MediaKind] = [.text, .audio, .video], natures = ["evergreen", "current-sensitive", "periodic"]
        let regions = ["global", "countries/brazil", "countries/japan", "countries/france"]
        var kinds: [FeedSource] = []
        for topic in topics { for kind in media { for nature in natures { for region in regions {
            kinds.append(source(kinds.count, topic: topic, region: region, media: kind, nature: nature))
        } } } }
        var reversed: [Int: [Double]] = [:]
        for reader in 0..<12 {
            var random = Seeded(state: UInt64(reader))
            let tastes = [topics.count, media.count, natures.count, regions.count].map { count in
                (0..<count).map { _ in pow(Double.random(in: 0...1, using: &random), 3) }
            }
            func pick(_ taste: [Double]) -> Int {
                var left = Double.random(in: 0..<taste.reduce(0, +), using: &random)
                return taste.firstIndex { left -= $0; return left < 0 } ?? taste.count - 1
            }
            var profile = CuratedProfileDefinition(), history = OpenHistory()
            var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)])
            for opening in 1...80 {
                let opened = kinds[tastes.map(pick).enumerated().reduce(0) { $0 * [10, 3, 3, 4][$1.offset] + $1.element }]
                profile = CuratedPreferenceEngine.applyingExplicitOpen(item: item, source: opened, to: profile)
                (recipe, history) = RecipeLearning.opened(opened, title: "", recipe: recipe, history: history)
                guard [20, 40, 80].contains(opening) else { continue }
                let old = kinds.map { CuratedPreferenceEngine.preference(for: $0, profile: profile) }
                let new = scores(kinds, recipe)
                var pairs = 0, wrong = 0
                for first in kinds.indices { for second in 0..<first where abs(old[first] - old[second]) > 1e-9 {
                    pairs += 1
                    if (old[first] - old[second]) * (new[first] - new[second]) < 0 { wrong += 1 }
                } }
                reversed[opening, default: []].append(100 * Double(wrong) / Double(pairs))
            }
        }
        for (opening, shares) in reversed.sorted(by: { $0.key < $1.key }) {
            let most = try XCTUnwrap(shares.max())
            print("REVERSED \(opening) mean \(shares.reduce(0, +) / 12) most \(most)")
            XCTAssertLessThan(most, 5, "after \(opening) openings")
        }
    }

    func testOpeningsOfBothSidesOfTheWorldAtTheLimit() throws {
        let places = ["global", "countries/brazil", "countries/japan"].enumerated().map {
            source($0.offset, region: $0.element, media: .text)
        }
        var profile = CuratedProfileDefinition(), history = OpenHistory()
        var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)])
        for opening in 0..<54 {
            profile = CuratedPreferenceEngine.applyingExplicitOpen(item: item, source: places[opening % 3], to: profile)
            (recipe, history) = RecipeLearning.opened(places[opening % 3], title: "", recipe: recipe, history: history)
        }
        XCTAssertEqual(recipe.prefer["topic:sports"], 3)
        let old = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary).prefer
        XCTAssertEqual(Set(old.keys), Set(recipe.prefer.keys))
        for (key, weight) in old { XCTAssertEqual(try XCTUnwrap(recipe.prefer[key]), weight, accuracy: 0.011, key) }
    }

    func testAWeightChangedByHandIsKeptAfterShrinking() throws {
        let sports = source(1, topic: "sports", media: .text), food = source(2, topic: "food-drink", media: .video)
        var recipe = FeedRecipe(
            name: "A", lanes: [.init(name: "A", share: 100, prefer: ["nature:evergreen": 2])], prefer: ["media:audio": 2]
        )
        var history = OpenHistory()
        for _ in 0..<40 { (recipe, history) = RecipeLearning.opened(sports, title: "", recipe: recipe, history: history) }
        XCTAssertLessThan(history.scale, 0.5)
        // All of them shrink together, also those of a lane.
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["media:audio"]), 2 * history.scale, accuracy: 0.0051)
        XCTAssertEqual(try XCTUnwrap(recipe.lanes[0].prefer["nature:evergreen"]), 2 * history.scale, accuracy: 0.0051)

        recipe.prefer["media:audio"] = -1.5
        recipe.prefer["topic:sports"] = 1
        (recipe, history) = RecipeLearning.opened(food, title: "", recipe: recipe, history: history)
        // "Global" was at 3 and grew, so all shrink a little, from the numbers the reader wrote. The scale is only
        // that: what it was before the edit is forgotten.
        let shrink = history.scale
        XCTAssertGreaterThan(shrink, 0.9)
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["media:audio"]), -1.5 * shrink, accuracy: 0.0051)
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["topic:sports"]), shrink, accuracy: 0.0051)
        XCTAssertEqual(try read(recipe), recipe)

        // Taken out by hand is not "too small to write".
        recipe.prefer["media:audio"] = nil
        (recipe, history) = RecipeLearning.opened(food, title: "", recipe: recipe, history: history)
        XCTAssertNil(recipe.prefer["media:audio"])

        // Begun again: an opening counts in full.
        recipe.prefer = [:]
        recipe.lanes[0].prefer = [:]
        let count = Double(history.counts["topic:food-drink", default: 0])
        (recipe, history) = RecipeLearning.opened(food, title: "", recipe: recipe, history: history)
        func f(_ n: Double) -> Double { 0.055 * n * (1 + 3 * (1 - exp(-n / 3.5))) }
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["topic:food-drink"]), f(count + 1) - f(count), accuracy: 0.0051)
        XCTAssertEqual(history.scale, 1)
    }

    /// Many openings, then the strongest weights lowered: the feed must still follow what is opened next.
    func testAnEditedFeedAdaptsAgain() throws {
        let sports = source(1, topic: "sports", media: .text), food = source(2, topic: "food-drink", media: .video)
        var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)]), history = OpenHistory()
        for _ in 0..<300 { (recipe, history) = RecipeLearning.opened(sports, title: "", recipe: recipe, history: history) }
        XCTAssertLessThan(history.scale, 0.1)
        // Left as it is, the scale stays.
        let scale = history.scale
        (recipe, history) = RecipeLearning.opened(sports, title: "", recipe: recipe, history: history)
        XCTAssertLessThanOrEqual(history.scale, scale)

        for key in recipe.prefer.keys { recipe.prefer[key] = 0.5 }
        (recipe, history) = RecipeLearning.opened(food, title: "", recipe: recipe, history: history)
        XCTAssertEqual(history.scale, 1)
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["topic:food-drink"]), 0.055 * (1 + 3 * (1 - exp(-1 / 3.5))), accuracy: 0.0051)
    }

    func testAnOldFeedGoesOnLearningFromWhereItWas() throws {
        let sports = source(1, media: .text), food = source(2, topic: "food-drink", media: .audio)
        var profile = CuratedProfileDefinition()
        func open(_ source: FeedSource) {
            profile = CuratedPreferenceEngine.applyingExplicitOpen(item: item, source: source, to: profile)
        }
        for turn in 0..<40 { open(turn % 4 == 0 ? food : sports) }
        var recipe = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary)
        var history = OpenHistory(from: profile)
        XCTAssertEqual(history.counts, profile.evidenceCounts)
        XCTAssertEqual(history.evidence, profile.evidence)
        for turn in 0..<10 {
            open(turn % 4 == 0 ? food : sports)
            (recipe, history) = RecipeLearning.opened(turn % 4 == 0 ? food : sports, title: "", recipe: recipe, history: history)
        }
        let old = RecipeConversion.recipe(name: "A", from: profile, vocabulary: try vocabulary).prefer
        for (key, weight) in old { XCTAssertEqual(try XCTUnwrap(recipe.prefer[key]), weight, accuracy: 0.011, key) }

        let saved = try JSONDecoder().decode(OpenHistory.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(saved.counts, history.counts)
        XCTAssertEqual(saved.weights, history.weights)
        XCTAssertEqual(try JSONDecoder().decode(OpenHistory.self, from: Data("{}".utf8)), OpenHistory())
    }

    func testGeneralInterestsAreNotLearned() throws {
        let opened = source(1, topic: "general-interests", media: .video)
        let recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)])
        let (next, history) = RecipeLearning.opened(opened, title: "", recipe: recipe, history: OpenHistory())
        XCTAssertNil(next.prefer["topic:general-interests"])
        XCTAssertNil(history.counts["topic:general-interests"])
        XCTAssertEqual(try XCTUnwrap(next.prefer["media:video"]), 0.1, accuracy: 0.001)
    }

    func testAFullRecipeStaysValidAndStillLearns() throws {
        let regions = try vocabulary.values(of: .region).filter { $0 != "global" && $0 != "countries/brazil" }.prefix(100)
        var recipe = FeedRecipe(
            name: "A", lanes: [.init(name: "A", share: 100)],
            prefer: Dictionary(uniqueKeysWithValues: regions.map { ("region:\($0)", 1.5) })
        )
        recipe = RecipeLearning.opened(
            source(1, topic: "sports", region: "countries/brazil", media: .text), title: "", recipe: recipe, history: OpenHistory()
        ).0
        XCTAssertEqual(recipe.prefer.count, 100)
        XCTAssertNotNil(recipe.prefer["topic:sports"])
        XCTAssertEqual(try read(recipe), recipe)
    }

    // MARK: - Helpers

    private func read(_ recipe: FeedRecipe) throws -> FeedRecipe {
        do {
            return try RecipeReader.read(Data(recipe.text.utf8), vocabulary: try vocabulary)
        } catch let problems as RecipeProblems {
            XCTFail(problems.text)
            throw problems
        }
    }

    private func converted(
        _ definition: SmartFeedDefinition, collection: [String] = [], topics: [String] = []
    ) throws -> (recipe: FeedRecipe, leftOut: [RecipeConversion.LeftOut]) {
        let smart = SmartFeed(id: 1, name: "Followed", definition: definition, createdAt: .now, cachedItemCount: 0)
        return RecipeConversion.recipe(from: smart, collection: collection, topics: topics, vocabulary: try vocabulary)
    }

    private func definition(
        _ required: [String], _ excludedTerms: [String] = [], sources: Bool = false, contents: Bool = true,
        collection: Int64? = nil, excluded: [String] = []
    ) -> SmartFeedDefinition {
        SmartFeedDefinition(
            query: "", requiredSearchTerms: required, excludedSearchTerms: excludedTerms, includeSources: sources,
            includeContents: contents, sourceCollectionID: collection, excludedKeywords: excluded
        )
    }

    private func source(
        _ number: Int, topic: String? = "sports", region: String = "global", media: MediaKind, nature: String? = nil,
        tags: [String] = [], quality: Int = 80
    ) -> FeedSource {
        FeedSource(
            title: "Source \(number)", url: "https://s\(number).example/feed", category: "Other", region: region,
            mediaKind: media, language: "en", tags: tags, nature: nature, qualityScore: quality, topic: topic
        )
    }

    /// Every mix of values, in numbers that share no divisor.
    private func catalogue(_ count: Int) -> [FeedSource] {
        let topics = ["technology-science/space-astronomy", "sports", "arts-culture/history", "food-drink", "technology-science"]
        let regions = ["global", "countries/brazil", "countries/japan"]
        let natures = ["evergreen", "current-sensitive", nil, "personal", nil, "periodic", "evergreen"]
        let media: [MediaKind] = [.text, .audio, .video, .text]
        return (0..<count).map {
            source(
                $0, topic: topics[$0 % 5], region: regions[$0 % 3], media: media[$0 % 4], nature: natures[$0 % 7],
                tags: $0 % 11 < 4 ? ["research", "physics", "academic"] : [], quality: 60 + $0 % 40
            )
        }
    }

    private func recipeSource(_ source: FeedSource) -> RecipeSource {
        RecipeSource(
            key: source.id, title: source.title, region: source.region, media: source.mediaKind.rawValue,
            topic: source.topic, language: source.language, nature: source.nature, activity: source.activity,
            tags: source.tags,
            styles: Set(CuratedPreferenceEngine.editorialAssessment(for: source).featureKeys.map {
                String($0.dropFirst("editorial:".count))
            }),
            quality: source.qualityScore
        )
    }

    private func scores(_ sources: [FeedSource], _ recipe: FeedRecipe) -> [Double] {
        let compiled = CompiledRecipe(recipe, sources: sources.map(recipeSource))
        return sources.map { compiled.preference(of: $0.id, in: 0) }
    }

    private var item: FeedItem {
        FeedItem(
            id: "a", sourceTitle: "S", sourceURL: "https://s1.example/feed", category: "Other", title: "A story",
            excerpt: "", url: "https://s1.example/a", imageURL: nil, publishedAt: .now, region: "global"
        )
    }
}

private struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
