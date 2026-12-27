import FeedDomain
import XCTest
@testable import feedmine

final class FeedRecipeDefinitionTests: XCTestCase {
    func testNeutralRecipeHasNoTopicBias() {
        let recipe = FeedRecipeDefinition.neutral(languages: ["en"])
        XCTAssertTrue(recipe.topicPreferences.isEmpty)
        XCTAssertTrue(recipe.editorialPreferences.isEmpty)
        XCTAssertEqual(recipe.discoveryLevel, 0.55)
        XCTAssertFalse(recipe.adjustFromOpens)
    }

    func testNeutralRecipeIncludesDefaultMediaTypes() {
        let recipe = FeedRecipeDefinition.neutral(languages: ["en"])
        XCTAssertEqual(recipe.mediaTypes, [.article, .podcast, .video])
    }

    func testEmptyMediaTypesFallBackToDefaults() {
        let recipe = FeedRecipeDefinition(languages: ["en"], mediaTypes: [])
        XCTAssertEqual(recipe.mediaTypes, [.article, .podcast, .video])
    }

    func testDiscoveryLevelClamped() {
        let low = FeedRecipeDefinition(languages: ["en"], discoveryLevel: -0.5)
        XCTAssertEqual(low.discoveryLevel, 0.0)
        let high = FeedRecipeDefinition(languages: ["en"], discoveryLevel: 1.5)
        XCTAssertEqual(high.discoveryLevel, 1.0)
    }

    func testLanguagesNormalizedToRootCodes() {
        let recipe = FeedRecipeDefinition(languages: ["en-US", "pt-BR", "en-GB"])
        XCTAssertEqual(recipe.languages, ["en", "pt"])
    }

    func testPreferenceLevelCycle() {
        XCTAssertEqual(PreferenceLevel.neutral.next(), .more)
        XCTAssertEqual(PreferenceLevel.more.next(), .less)
        XCTAssertEqual(PreferenceLevel.less.next(), .neutral)
    }

    func testPreferenceLevelProfileWeight() {
        XCTAssertEqual(PreferenceLevel.less.profileWeight, -1.5)
        XCTAssertEqual(PreferenceLevel.neutral.profileWeight, 0)
        XCTAssertEqual(PreferenceLevel.more.profileWeight, 1.5)
    }

    func testRoundTripJSON() throws {
        let recipe = FeedRecipeDefinition(
            languages: ["en", "pt"],
            discoveryLevel: 0.7,
            topicPreferences: ["topic:technology-science": .more],
            editorialPreferences: ["editorial:specialist": .more],
            mediaTypes: [.article, .video]  // podcasts excluded
        )
        let data = try JSONEncoder().encode(recipe)
        let decoded = try JSONDecoder().decode(FeedRecipeDefinition.self, from: data)
        XCTAssertEqual(decoded.languages, recipe.languages)
        XCTAssertEqual(decoded.discoveryLevel, recipe.discoveryLevel)
        XCTAssertEqual(decoded.topicPreferences, recipe.topicPreferences)
        XCTAssertEqual(decoded.editorialPreferences, recipe.editorialPreferences)
        XCTAssertEqual(decoded.mediaTypes, recipe.mediaTypes)
    }

    // MARK: - The recipe behind the screen

    /// A new feed is what it was when the Composer saved a profile.
    func testANewFeedIsTheSameAsBefore() throws {
        let vocabulary = try XCTUnwrap(OPMLParser.recipeVocabulary)
        for chosen in [
            FeedRecipeDefinition.neutral(languages: ["pt"]),
            FeedRecipeDefinition(
                languages: ["en", "pt"], discoveryLevel: 0.7,
                topicPreferences: ["topic:technology-science": .more, "topic:sports": .less],
                editorialPreferences: ["editorial:specialist": .more], mediaTypes: [.article, .video]
            ),
        ] {
            let before = FeedRecipeResolver.effectiveProfile(
                recipe: chosen, evidence: CuratedProfileDefinition(languages: chosen.languages)
            )
            XCTAssertEqual(chosen.recipe(named: "Mine"), RecipeConversion.recipe(name: "Mine", from: before, vocabulary: vocabulary))
            var read = try XCTUnwrap(FeedRecipeDefinition(recipe: chosen.recipe(named: "Mine")))
            read.adjustFromOpens = chosen.adjustFromOpens
            XCTAssertEqual(read, chosen)
        }
    }

    func testTheComposerDoesNotFlattenLearnedNumbers() throws {
        var recipe = FeedRecipeDefinition.neutral(languages: ["en"]).recipe(named: "Mine")
        recipe.prefer = [
            "topic:technology-science": 0.9, "topic:sports": 0.3, "region:countries/brazil": 0.42, "media:video": -0.7,
        ]
        recipe.exclude.words = ["crypto"]
        var shown = try XCTUnwrap(FeedRecipeDefinition(recipe: recipe))
        XCTAssertEqual(shown.applying(to: recipe), recipe, "looking changes nothing")
        XCTAssertEqual(shown.topicPreferences, ["topic:technology-science": .more])

        shown.topicPreferences["topic:arts-culture"] = .less
        shown.mediaTypes = [.article, .video]
        let changed = shown.applying(to: recipe)
        XCTAssertEqual(changed.prefer, recipe.prefer.merging(["topic:arts-culture": -1.5]) { $1 })
        XCTAssertEqual(changed.lanes[0].from, .init(not: .init(media: ["audio"])))
        XCTAssertEqual(changed.exclude, recipe.exclude)

        shown.topicPreferences["topic:technology-science"] = nil
        XCTAssertNil(shown.applying(to: recipe).prefer["topic:technology-science"])
    }

    func testTheComposerDoesNotOpenWhatItCannotShow() {
        func recipe(_ lanes: [FeedRecipe.Lane]) -> FeedRecipe { FeedRecipe(name: "A", lanes: lanes) }
        XCTAssertNil(FeedRecipeDefinition(recipe: recipe([.init(name: "A", share: 1), .init(name: "B", share: 1)])))
        XCTAssertNil(FeedRecipeDefinition(recipe: recipe([.init(name: "A", share: 1, from: .init(about: ["whale"]))])))
        XCTAssertNil(FeedRecipeDefinition(recipe: recipe([.init(name: "A", share: 1, from: .init(not: .init()))])))
        XCTAssertNil(FeedRecipeDefinition(recipe: recipe([.init(name: "A", share: 1, from: .init(media: ["forum"]))])))
        XCTAssertEqual(
            FeedRecipeDefinition(recipe: recipe([.init(name: "A", share: 1, from: .init(media: ["text", "video"]))]))?.mediaTypes,
            [.article, .video]
        )
    }

    /// A feed's own list of languages holds thirty.
    func testAnyNumberOfLanguagesIsKept() throws {
        let vocabulary = try XCTUnwrap(OPMLParser.recipeVocabulary)
        let codes = (0..<60).map { "\(Character(UnicodeScalar(97 + UInt8($0 % 26))))\(Character(UnicodeScalar(97 + UInt8($0 / 26))))" }
        var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)])
        for count in [1, 30, 31, 50, 51, 60, 40, 2, 0] {
            recipe.setLanguages(Array(codes.prefix(count)))
            XCTAssertEqual(recipe.allLanguages, codes.prefix(count).sorted())
            XCTAssertEqual(try RecipeReader.read(Data(recipe.text.utf8), vocabulary: vocabulary), recipe)
            XCTAssertNotNil(FeedRecipeDefinition(recipe: recipe))
        }
    }

    /// One list for all would give each lane the languages of the others.
    func testTheLanguagesOfSeveralLanesAreNotMixed() {
        var recipe = FeedRecipe(name: "A", languages: ["en"], lanes: [
            .init(name: "A", share: 1, languages: ["pt"]), .init(name: "B", share: 1),
        ])
        let before = recipe
        XCTAssertFalse(recipe.canSetLanguages)
        XCTAssertEqual(recipe.allLanguages, ["en", "pt"])
        recipe.setLanguages(["en", "fr", "pt"])
        XCTAssertEqual(recipe, before)
    }

    func testAnEditKeepsWhatWasLearnedMeanwhile() {
        func recipe(_ prefer: [String: Double], _ lane: [String: Double] = [:]) -> FeedRecipe {
            FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100, prefer: lane)], prefer: prefer)
        }
        let loaded = recipe(["topic:sports": 1, "topic:food-drink": 1, "media:video": 1], ["media:audio": 1])
        let stored = recipe(["topic:sports": 1.2, "topic:food-drink": 1.2, "media:video": 1.2, "media:text": 0.1], ["media:audio": 0.9])
        var edited = loaded
        edited.name = "B"
        edited.prefer["topic:sports"] = -1
        edited.prefer["media:video"] = nil
        let merged = edited.keepingLearned(in: stored, since: loaded)
        XCTAssertEqual(merged.name, "B")
        XCTAssertEqual(merged.prefer, ["topic:sports": -1, "topic:food-drink": 1.2, "media:text": 0.1])
        XCTAssertEqual(merged.lanes[0].prefer, ["media:audio": 0.9])
    }

    // MARK: - Taking a recipe out

    func testTheFileIsNamedAfterTheFeed() throws {
        XCTAssertEqual(RecipeExport.fileName("Manhã & café"), "Manhã & café")
        XCTAssertEqual(RecipeExport.fileName("../a/b:c\n"), "-a-b-c-")
        XCTAssertEqual(RecipeExport.fileName("///"), "FeedMine")
        XCTAssertEqual(RecipeExport.fileName(" . "), "FeedMine")
        XCTAssertLessThanOrEqual(RecipeExport.fileName(String(repeating: "日本", count: 80)).utf8.count, 200)

        let recipe = FeedRecipeDefinition.neutral(languages: ["en"]).recipe(named: "Manhã")
        let file = try RecipeExport.file(recipe)
        XCTAssertEqual(file.lastPathComponent, "Manhã.feedmine")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), recipe.text)
    }

    /// An address the reader added may hold a private key.
    @MainActor
    func testTheReaderIsToldOfAddressesTheyAdded() throws {
        let store = try FeedStore(inMemory: true)
        store.registry.sources = [
            FeedSource(title: "Known", url: "https://a.example/feed", category: "News", region: "global"),
            FeedSource(title: "Mine", url: "https://b.example/feed?key=1", category: "News", region: "imported"),
        ]
        var recipe = FeedRecipe(name: "A", lanes: [.init(name: "A", share: 100)])
        recipe.lanes[0].from.sources = ["https://a.example/feed"]
        XCTAssertEqual(store.addedAddresses(in: recipe), 0)
        recipe.lanes[0].from.sources.append("https://b.example/feed?key=1")
        recipe.exclude.matching = .init(not: .init(any: [.init(sources: ["https://unknown.example/feed"])]))
        XCTAssertEqual(store.addedAddresses(in: recipe), 2)
        // The catalogue's source, by an address that is not the catalogue's.
        let withKey = "https://a.example/feed?token=1"
        XCTAssertNotNil(store.registry.source(forURL: withKey))
        recipe.lanes[0].from.sources = [withKey]
        recipe.exclude.matching = .init()
        XCTAssertEqual(store.addedAddresses(in: recipe), 1)

        XCTAssertEqual(RecipeExport.notes(leftOut: [], added: 0), [])
        XCTAssertEqual(RecipeExport.notes(leftOut: [.sources(3)], added: 2).count, 2)
        XCTAssertTrue(RecipeExport.notes(leftOut: [], added: 2)[0].contains("2"))
    }

    func testTheFoldersOfASmartFeedAreTopicsAndCountries() throws {
        let vocabulary = try XCTUnwrap(OPMLParser.recipeVocabulary)
        let filed = [
            "07-sports": ["sports/football", "sports/general-sports"],
            "07-sports/football": ["sports/football"],
            "countries/brazil/arts-culture": ["arts-culture/visual-arts", "arts-culture/books-literature"],
            "mixed": ["sports/football", "arts-culture/visual-arts"],
        ]
        func converted(_ nodes: [String], terms: [String] = ["whale"], sources: Bool = false) throws -> (FeedRecipe, [RecipeConversion.LeftOut]) {
            let smart = SmartFeed(
                id: 1, name: "Followed", definition: SmartFeedDefinition(
                    query: "", requiredSearchTerms: terms, excludedSearchTerms: [], includeSources: sources,
                    includeContents: !sources, taxonomyNodeIDs: nodes
                ), createdAt: .now, cachedItemCount: 0
            )
            let places = SmartFeedPlaces(nodes: nodes, vocabulary: vocabulary) { filed[$0] ?? [] }
            let result = places.recipe(from: smart, collection: [], vocabulary: vocabulary) { "folder \($0)" }
            XCTAssertEqual(try RecipeReader.read(Data(result.recipe.text.utf8), vocabulary: vocabulary), result.recipe)
            return (result.recipe, result.leftOut)
        }
        let about = FeedRecipe.Condition(about: ["whale"])
        var (recipe, leftOut) = try converted(["07-sports"])
        XCTAssertEqual(recipe.lanes[0].from, .init(topic: ["sports"], all: [about]))
        XCTAssertEqual(leftOut, [])

        (recipe, leftOut) = try converted(["countries/brazil", "countries/japan"])
        XCTAssertEqual(recipe.lanes[0].from, .init(region: ["countries/brazil", "countries/japan"], all: [about]))
        XCTAssertEqual(leftOut, [])

        (recipe, leftOut) = try converted(["07-sports/football", "countries/brazil/arts-culture", "countries/japan", "mixed"])
        XCTAssertEqual(recipe.lanes[0].from, .init(all: [about], any: [
            .init(topic: ["sports/football"]), .init(region: ["countries/japan"]),
            .init(topic: ["arts-culture"], region: ["countries/brazil"]),
        ]))
        XCTAssertEqual(leftOut, [.topics(["folder mixed"])])

        // A search among sources already uses `any`.
        (recipe, _) = try converted(["countries"], terms: ["chess"], sources: true)
        XCTAssertEqual(recipe.lanes[0].from, .init(
            all: [.init(any: [.init(not: .init(region: ["global"]))])], any: [.init(names: ["chess"]), .init(tags: ["chess"])]
        ))
    }
}
