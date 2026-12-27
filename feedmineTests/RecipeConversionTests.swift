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
        let sources = catalogue(200)
        let recipe = RecipeConversion.recipe(name: "Mine", from: profile, vocabulary: try vocabulary)
        XCTAssertFalse(recipe.prefer.values.contains { abs($0) == 3 })

        let old = sources.map { CuratedPreferenceEngine.preference(for: $0, profile: profile) }
        let new = scores(sources, recipe)
        // A weight is written with two decimals, and at most seven of them meet in a source.
        let rounding = 2 * 7 * 0.005
        var compared = 0
        for first in sources.indices {
            for second in sources.indices where 4 * (old[first] - old[second]) > rounding {
                compared += 1
                XCTAssertGreaterThan(new[first], new[second], "\(sources[first].url) \(sources[second].url)")
            }
        }
        XCTAssertGreaterThan(compared, 15_000)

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
                for key in Set(old.keys).union(recipe.prefer.keys) where times > 1 {
                    XCTAssertEqual(recipe.prefer[key, default: 0], old[key, default: 0], accuracy: 0.01, "\(key) \(times)")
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
        XCTAssertEqual(try XCTUnwrap(recipe.prefer["region:global"]), whole, accuracy: 0.0051)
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
