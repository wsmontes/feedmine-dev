import XCTest
@testable import FeedDomain

final class CompiledRecipeTests: XCTestCase {
    private typealias Condition = FeedRecipe.Condition
    private typealias Exclusion = FeedRecipe.Exclusion

    func testReadingPicturesNeedsALookThatComposes() {
        func reads(_ top: FeedLook?, _ lane: FeedLook?, app: FeedLook = .cards) -> Bool {
            let recipe = FeedRecipe(name: "x", lanes: [.init(name: "A", share: 1, look: lane)], look: top)
            return CompiledRecipe(recipe, sources: []).composes(over: app)
        }
        XCTAssertFalse(reads(nil, nil))
        XCTAssertTrue(reads(nil, nil, app: .magazine))
        XCTAssertFalse(reads(.cards, nil, app: .magazine))
        XCTAssertTrue(reads(.cards, .magazine))
        XCTAssertFalse(reads(.magazine, .cards))
        XCTAssertTrue(reads(.cards, FeedLook(rules: [.init(when: .init(media: ["audio"]), use: ["voice"])])))
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func source(
        _ key: String, title: String = "Untitled", topic: String? = nil, region: String = "global",
        language: String? = "en", media: String = "text", nature: String? = nil, activity: String? = nil,
        tags: [String] = [], styles: Set<String> = [], quality: Int? = nil, likely: Set<String> = []
    ) -> RecipeSource {
        RecipeSource(
            key: key, title: title, region: region, media: media, topic: topic, language: language, nature: nature,
            activity: activity, tags: tags, styles: styles, quality: quality, likelyLanguages: likely
        )
    }

    private func story(
        _ key: String, _ text: String = "", hoursAgo: Double = 1,
        language: @escaping @Sendable () -> String? = { XCTFail("asked for the language"); return nil }
    ) -> RecipeStory {
        RecipeStory(
            sourceKey: key, text: text, publishedAt: now.addingTimeInterval(-hoursAgo * 3600), now: now,
            language: language
        )
    }

    /// A recipe of one lane.
    private func compile(_ from: Condition, exclude: Exclusion = Exclusion(), _ sources: [RecipeSource]) -> CompiledRecipe {
        CompiledRecipe(
            FeedRecipe(name: "x", lanes: [.init(name: "x", share: 1, from: from, exclude: exclude)]), sources: sources
        )
    }

    /// The sources a single lane takes whole.
    private func whole(_ from: Condition, _ sources: [RecipeSource]) -> Set<String> {
        compile(from, sources).lanes[0].whole
    }

    // MARK: - Conditions

    func testATopicIncludesItsSubtopics() {
        let sources = [
            source("all", topic: "sports"), source("football", topic: "sports/football"),
            source("other", topic: "sportswear"), source("none"),
        ]
        XCTAssertEqual(whole(Condition(topic: ["sports"]), sources), ["all", "football"])
        XCTAssertEqual(whole(Condition(topic: ["sports/football"]), sources), ["football"])
    }

    func testARegionIncludesWhatIsInsideItAndGlobalIsEverythingOutsideCountries() {
        let sources = [
            source("br", region: "countries/brazil"), source("sp", region: "countries/brazil/sao_paulo"),
            source("other", region: "countries/brazil_island"), source("global"), source("added", region: "imported"),
        ]
        XCTAssertEqual(whole(Condition(region: ["countries/brazil"]), sources), ["br", "sp"])
        XCTAssertEqual(whole(Condition(region: ["global"]), sources), ["global", "added"])
    }

    func testFieldsTogetherMeanAllAndListsMeanAny() {
        let sources = [
            source("a", topic: "sports", media: "text"), source("b", topic: "food-drink", media: "text"),
            source("c", topic: "sports", media: "video"), source("d", topic: "home-living", media: "text"),
        ]
        XCTAssertEqual(whole(Condition(topic: ["sports", "food-drink"], media: ["text"]), sources), ["a", "b"])
        XCTAssertEqual(
            whole(Condition(any: [Condition(topic: ["home-living"]), Condition(media: ["video"])]), sources), ["c", "d"]
        )
        XCTAssertEqual(
            whole(Condition(all: [Condition(topic: ["sports"]), Condition(media: ["video"])]), sources), ["c"]
        )
    }

    func testNotWithTwoFieldsRefusesOnlyWhenBothMatch() {
        let sources = [
            source("a", topic: "sports", media: "video"), source("b", topic: "sports"), source("c", media: "video"),
        ]
        XCTAssertEqual(whole(Condition(not: Condition(topic: ["sports"], media: ["video"])), sources), ["b", "c"])
    }

    func testAnEmptyConditionTakesTheWholeCatalogue() {
        XCTAssertEqual(whole(Condition(), [source("a"), source("b", media: "video")]), ["a", "b"])
    }

    func testTheRemainingFieldsOfASource() {
        let sources = [
            source("a", nature: "evergreen", activity: "active", tags: ["Café Culture"], quality: 70),
            source("b", nature: "personal", tags: ["cafe"], quality: 69),
            source("c"),
        ]
        XCTAssertEqual(whole(Condition(nature: ["evergreen"]), sources), ["a"])
        XCTAssertEqual(whole(Condition(activity: ["unknown"]), sources), ["b", "c"], "not said is not known")
        XCTAssertEqual(whole(Condition(tags: ["cafe culture"]), sources), ["a"], "the whole tag")
        XCTAssertEqual(whole(Condition(minQuality: 70), sources), ["a"], "no grade is no guarantee")
    }

    // MARK: - Lanes and exclusions

    func testAStoryGoesToTheFirstLaneThatTakesIt() {
        let recipe = CompiledRecipe(FeedRecipe(name: "x", lanes: [
            .init(name: "Whales", share: 1, from: Condition(about: ["whales"])),
            .init(name: "Science", share: 1, from: Condition(topic: ["technology-science"])),
            .init(name: "Everything", share: 1, exclude: Exclusion(words: ["gossip"])),
        ]), sources: [source("science", topic: "technology-science"), source("other")])

        XCTAssertEqual(recipe.lane(of: story("science", "The whales return")), 0)
        XCTAssertEqual(recipe.lane(of: story("science", "A new telescope")), 1)
        XCTAssertEqual(recipe.lane(of: story("other", "A new telescope")), 2)
        XCTAssertNil(recipe.lane(of: story("other", "Gossip")))
        XCTAssertNil(recipe.lane(of: story("unheard of", "whales")))
        XCTAssertEqual(recipe.lanes[2].whole, ["other"], "a source whose stories all go to an earlier lane")
    }

    func testAStoryRefusedByAWordOfOneLaneGoesToTheNext() {
        let recipe = CompiledRecipe(FeedRecipe(name: "x", lanes: [
            .init(name: "Calm", share: 1, exclude: Exclusion(words: ["war"])), .init(name: "Rest", share: 1),
        ]), sources: [source("a")])
        XCTAssertEqual(recipe.lane(of: story("a", "Star Wars")), 0)
        XCTAssertEqual(recipe.lane(of: story("a", "The war")), 1)
        XCTAssertEqual(recipe.lanes[1].whole, ["a"])
    }

    func testALaneThatRefusesTheSameWordsGetsNothingFromAnEarlierOne() {
        func second(_ words: [String], feed: [String] = []) -> Set<String> {
            CompiledRecipe(FeedRecipe(name: "x", lanes: [
                .init(name: "a", share: 1, exclude: Exclusion(words: ["war", "crime"])),
                .init(name: "b", share: 1, exclude: Exclusion(words: words)),
            ], exclude: Exclusion(words: feed)), sources: [source("a")]).lanes[1].whole
        }
        XCTAssertEqual(second(["Crime", "WAR", "gossip"]), [])
        XCTAssertEqual(second(["war"], feed: ["crime"]), [])
        XCTAssertEqual(second(["war"]), ["a"])
    }

    func testRepeatedNamesGetKeysOfTheirOwn() {
        let names = ["A", "A", "A#2", "B", "A"]
        let recipe = CompiledRecipe(
            FeedRecipe(name: "x", lanes: names.map { .init(name: $0, share: 1) }), sources: []
        )
        XCTAssertEqual(recipe.lanes.map(\.name), names)
        XCTAssertEqual(recipe.lanes.prefix(2).map(\.key), ["A", "A#2"])
        XCTAssertEqual(Set(recipe.lanes.map(\.key)).count, names.count)
    }

    func testExclusionOfTheFeedReachesEveryLane() {
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x",
            lanes: [
                .init(name: "a", share: 1, from: Condition(media: ["text"])),
                .init(name: "b", share: 1, exclude: Exclusion(matching: Condition(topic: ["sports"]))),
            ],
            exclude: Exclusion(matching: Condition(topic: ["religion-spirituality"]), words: ["horóscopo"])
        ), sources: [
            source("text", media: "text"), source("audio", media: "audio"),
            source("faith", topic: "religion-spirituality"), source("faith video", topic: "religion-spirituality", media: "video"),
            source("sports audio", topic: "sports", media: "audio"), source("sports", topic: "sports"),
        ])
        XCTAssertEqual(recipe.lanes[0].whole, ["text", "sports"])
        XCTAssertEqual(recipe.lanes[1].whole, ["audio"])
        for key in ["text", "audio"] { XCTAssertNil(recipe.lane(of: story(key, "O horoscopo de hoje"))) }
    }

    func testExclusionByWhatTheStoryIsAbout() {
        let recipe = compile(Condition(), exclude: Exclusion(matching: Condition(about: ["chess"])), [
            source("a"), source("club", title: "Chess"),
        ])
        XCTAssertEqual(recipe.lanes[0].byStory, ["a"])
        XCTAssertNil(recipe.lane(of: story("a", "Chess tonight")))
        XCTAssertEqual(recipe.lane(of: story("a", "Rain tonight")), 0)
        XCTAssertNil(recipe.lane(of: story("club", "Rain tonight")))
        XCTAssertEqual(recipe.lanes[0].dedicated, [])
    }

    func testExcludedWordsAlsoDropStoriesOfNamedSources() {
        let recipe = compile(Condition(names: ["Aeon"]), exclude: Exclusion(words: ["promo code"]), [
            source("aeon", title: "Aeon"),
        ])
        XCTAssertEqual(recipe.lanes[0].whole, ["aeon"])
        XCTAssertNil(recipe.lane(of: story("aeon", "A Promo Code for you")))
        XCTAssertEqual(recipe.lane(of: story("aeon", "A code for you")), 0)
    }

    func testExcludedWordsAreNotLookedForInTheSourcesName() {
        let recipe = compile(Condition(), exclude: Exclusion(words: ["crime"]), [source("a", title: "Crime")])
        XCTAssertEqual(recipe.lane(of: story("a", "A quiet day")), 0)
    }

    // MARK: - Languages

    func testALaneLanguageReplacesTheFeeds() {
        let recipe = CompiledRecipe(FeedRecipe(name: "x", languages: ["en"], lanes: [
            .init(name: "French", share: 1, languages: ["fr"]), .init(name: "Rest", share: 1),
        ]), sources: [source("en"), source("fr", language: "fr"), source("de", language: "de")])
        XCTAssertEqual(recipe.lanes[0].whole, ["fr"])
        XCTAssertEqual(recipe.lanes[1].whole, ["en"])
    }

    func testTheLanguageOfAConditionAlsoReplacesTheFeeds() {
        let sources = [
            source("en", topic: "sports"), source("fr", topic: "sports", language: "fr"),
            source("fr food", topic: "food-drink", language: "fr"), source("en food", topic: "food-drink"),
        ]
        func whole(_ from: Condition) -> Set<String> {
            CompiledRecipe(
                FeedRecipe(name: "x", languages: ["en"], lanes: [.init(name: "x", share: 1, from: from)]), sources: sources
            ).lanes[0].whole
        }
        XCTAssertEqual(whole(Condition(topic: ["sports"], language: ["fr"])), ["fr"])
        XCTAssertEqual(
            whole(Condition(any: [Condition(topic: ["sports"], language: ["fr"]), Condition(topic: ["food-drink"])])),
            ["fr", "en food"], "only the part that says a language leaves the feed's"
        )
        XCTAssertEqual(whole(Condition(not: Condition(language: ["fr"]))), ["en", "en food"])
    }

    func testAStatedLanguageIsNotAskedOfTheStory() {
        let recipe = compile(Condition(language: ["pt", "nb"]), [
            source("pt", language: "pt-BR"), source("no", language: "no"), source("en"),
        ])
        XCTAssertEqual(recipe.lanes[0].whole, ["pt", "no"])
        XCTAssertEqual(recipe.lane(of: story("pt", "The day")), 0)
        XCTAssertNil(recipe.lane(of: story("en", "O dia")))
    }

    func testAnUnstatedLanguageIsJudgedByCountryAndStory() {
        let recipe = CompiledRecipe(FeedRecipe(name: "x", languages: ["pt"], lanes: [
            .init(name: "news", share: 1, from: Condition(media: ["text"])), .init(name: "rest", share: 1),
        ]), sources: [
            source("br", language: nil, likely: ["pt"]), source("de", language: nil, likely: ["de"]),
            source("nowhere", language: nil), source("br audio", language: nil, media: "audio", likely: ["pt"]),
        ])
        XCTAssertEqual(recipe.lanes[0].byStory, ["br", "nowhere"])
        XCTAssertEqual(recipe.lanes[0].whole, [])
        XCTAssertEqual(recipe.lane(of: story("br", language: { "pt-PT" })), 0)
        XCTAssertNil(recipe.lane(of: story("br", language: { "en" })))
        XCTAssertEqual(recipe.lane(of: story("br", language: { nil })), 0, "the text does not say; the country does")
        XCTAssertNil(recipe.lane(of: story("nowhere", language: { nil })))
        XCTAssertNil(recipe.lane(of: story("de")))

        let asked = Counter()
        XCTAssertNil(recipe.lane(of: story("br audio", language: { asked.add(); return "en" })))
        XCTAssertNil(recipe.lane(of: story("br", language: { asked.add(); return "en" })))
        XCTAssertEqual(asked.count, 2, "once for each story, whatever the number of lanes")
    }

    func testAnUndeterminedLanguageIsNoLanguage() {
        for unknown in ["und", "", "UND"] {
            let recipe = compile(Condition(language: ["pt"]), [
                source("a", language: unknown), source("br", language: unknown, likely: ["pt"]),
            ])
            XCTAssertEqual(recipe.lanes[0].byStory, ["a", "br"], unknown)
            XCTAssertEqual(recipe.lane(of: story("a", language: { "pt" })), 0)
            XCTAssertNil(recipe.lane(of: story("a", language: { unknown })))
            XCTAssertEqual(recipe.lane(of: story("br", language: { unknown })), 0)
        }
        XCTAssertEqual(whole(Condition(language: ["und"]), [source("a")]), [], "not the same as leaving it out")
    }

    // MARK: - Names and addresses

    func testANameIsFoundBeforeASeparator() {
        let titles = [
            "Aeon", "AÉON | a world of ideas", "Aeon - Essays", "Aeon – Essays", "Aeon — Essays", "Aeon: Essays",
            "Aeon : Essays", "Aeon Flux", "The Aeon", "Aeon-Flux", "Essays | Aeon",
        ]
        let sources = titles.map { source($0, title: $0) }
        XCTAssertEqual(whole(Condition(names: ["Aeon"]), sources), Set(titles.prefix(7)))
        XCTAssertEqual(whole(Condition(names: ["aeon | A World of Ideas"]), sources), [titles[1]])
        XCTAssertEqual(
            whole(Condition(names: ["A - B"]), [source("ab", title: "A - B | C"), source("a", title: "A")]), ["ab"]
        )
        XCTAssertEqual(whole(Condition(names: ["The World's"]), [source("w", title: "The World’s")]), ["w"])
    }

    func testANameNotInTheCatalogueIsReported() {
        let recipe = compile(
            Condition(any: [Condition(names: ["Aeon", "Só Notícia Boa"]), Condition(names: ["só notícia boa"])]),
            [source("a", title: "Aeon")]
        )
        XCTAssertEqual(recipe.missingNames, ["Só Notícia Boa"])
        XCTAssertEqual(recipe.lanes[0].whole, ["a"])
    }

    func testAnAddressIsComparedAsTheCatalogueWritesIt() {
        let recipe = CompiledRecipe(
            FeedRecipe(
                name: "x",
                lanes: [.init(
                    name: "x", share: 1,
                    from: Condition(sources: ["https://A.com/feed", "https://new.com/feed", "https://NEW.com/feed"])
                )],
                exclude: Exclusion(matching: Condition(sources: ["https://refused.com/feed"]))
            ),
            sources: [source("https://a.com/feed"), source("https://b.com/feed")], address: { $0.lowercased() }
        )
        XCTAssertEqual(recipe.lanes[0].whole, ["https://a.com/feed"])
        XCTAssertEqual(recipe.unknownSources, ["https://new.com/feed"], "never offers to add what the recipe refuses")
    }

    func testASourceGivenTwiceCountsOnce() {
        let recipe = compile(Condition(media: ["text"]), [source("a"), source("a", media: "video")])
        XCTAssertEqual(recipe.lanes[0].whole, ["a"])
        XCTAssertEqual(recipe.lane(of: story("a")), 0)
    }

    // MARK: - What a story is about

    func testADedicatedSourcePassesWhole() {
        let recipe = compile(Condition(about: ["chess"]), [
            source("life", title: "Chess Life", tags: ["games", "Chess"]), source("whole", title: "CHESS"),
            source("untagged", title: "Chess Life"), source("tagged", title: "Games", tags: ["chess"]),
        ])
        XCTAssertEqual(recipe.lanes[0].whole, ["life", "whole"])
        XCTAssertEqual(recipe.lanes[0].dedicated, ["life", "whole"])
        XCTAssertEqual(recipe.lanes[0].byStory, ["untagged", "tagged"])
        XCTAssertEqual(recipe.lane(of: story("life", "A long interview")), 0)
        XCTAssertNil(recipe.lane(of: story("untagged", "A long interview")))
        XCTAssertEqual(recipe.lane(of: story("tagged", "A night of chess")), 0)
    }

    func testBeingDedicatedDoesNotAnswerTheOtherAbout() {
        let recipe = compile(
            Condition(all: [Condition(about: ["climate", "clima"]), Condition(about: ["Amazon rainforest", "Amazônia"])]),
            [source("clima", title: "Clima")]
        )
        XCTAssertEqual(recipe.lanes[0].byStory, ["clima"])
        XCTAssertEqual(recipe.lanes[0].dedicated, ["clima"])
        XCTAssertNil(recipe.lane(of: story("clima", "Chove no sul")))
        XCTAssertEqual(recipe.lane(of: story("clima", "Chove na Amazonia")), 0)
    }

    func testWholeWordsOnly() {
        func contains(_ term: String, _ text: String) -> Bool {
            RecipeWords.contains(term, in: RecipeWords.normalized(text))
        }
        XCTAssertTrue(contains("gol", "Um GOL no fim"))
        XCTAssertFalse(contains("gol", "Um golpe no fim"))
        XCTAssertTrue(contains("Japan", "Japan's new train"))
        XCTAssertTrue(contains("Japan", "Japan’s new train"))
        XCTAssertFalse(contains("Japan", "A Japanese train"))
        XCTAssertFalse(contains("AI", "A.I. arrives"))
        XCTAssertTrue(contains("A.I.", "A.I. arrives"))
        XCTAssertTrue(contains("Amazônia", "a amazonia arde"))
        XCTAssertTrue(contains("Amazon rainforest", "The Amazon\n rainforest burns"))
        XCTAssertFalse(contains("Amazon rainforest", "The Amazon, rainforest or not"))
        XCTAssertFalse(contains("nerd cast", "micknerd podcast"))
        XCTAssertTrue(contains("C++", "Learn C++ now"))
        XCTAssertFalse(contains("C++", "Vitamin C now"))
        XCTAssertTrue(contains("Москва", "Погода: Москва."))
        XCTAssertFalse(contains("Москва", "Москвабад"))
        XCTAssertFalse(contains(" ", "a b"))
    }

    func testALatinWordEndsWhereAnotherScriptBegins() {
        func contains(_ term: String, _ text: String) -> Bool {
            RecipeWords.contains(term, in: RecipeWords.normalized(text))
        }
        XCTAssertTrue(contains("iPhone", "新型iPhoneを発表"))
        XCTAssertTrue(contains("AI", "生成AIの未来"))
        XCTAssertTrue(contains("NBA", "NBA总决赛"))
        XCTAssertTrue(contains("BTS", "BTS가 돌아왔다"))
        XCTAssertTrue(contains("2026", "2026年の予算"))
        XCTAssertTrue(contains("world cup", "速報World Cup開幕"))
        XCTAssertFalse(contains("AI", "生成AIRの未来"))
        XCTAssertFalse(contains("202", "2026年の予算"))
        XCTAssertFalse(contains("Phone", "新型iPhoneを発表"))
        XCTAssertFalse(contains("G7", "BMWG7年"), "letters, digits and the scripts of Europe run together")
    }

    func testATermThatStartsWithASignIsNotFoundInsideAWord() {
        XCTAssertFalse(RecipeWords.contains(".NET", in: "see site.net today"))
        XCTAssertTrue(RecipeWords.contains(".NET", in: "the .net runtime"))
        XCTAssertTrue(RecipeWords.contains(".NET", in: ".net"))
        XCTAssertTrue(RecipeWords.contains("C++", in: "c++20 is here"))
        XCTAssertTrue(RecipeWords.contains(".NET", in: "site.net and .net"), "a later place may still do")
    }

    func testScriptsWithoutSpacesMatchByText() {
        XCTAssertTrue(RecipeWords.contains("日本", in: RecipeWords.normalized("海外から見た日本の今")))
        XCTAssertFalse(RecipeWords.contains("韓国", in: RecipeWords.normalized("海外から見た日本の今")))
        XCTAssertTrue(RecipeWords.contains("⚽️", in: RecipeWords.normalized("Hoje tem⚽️!")))
        XCTAssertTrue(RecipeWords.contains("⚽️", in: RecipeWords.normalized("Hoje tem ⚽")), "drawn in colour or not")
        let recipe = compile(Condition(about: ["日本"]), [source("a", language: "ja")])
        XCTAssertEqual(recipe.lane(of: story("a", "海外から見た日本の今")), 0)
    }

    func testMaxAgeIsCountedFromNow() {
        let recipe = compile(Condition(maxAgeHours: 24), [source("a")])
        XCTAssertEqual(recipe.lanes[0].byStory, ["a"])
        XCTAssertEqual(recipe.lane(of: story("a", hoursAgo: 24)), 0)
        XCTAssertNil(recipe.lane(of: story("a", hoursAgo: 24.1)))
        let older = compile(Condition(not: Condition(maxAgeHours: 24)), [source("a")])
        XCTAssertNil(older.lane(of: story("a", hoursAgo: 23)))
        XCTAssertEqual(older.lane(of: story("a", hoursAgo: 25)), 0)
    }

    // MARK: - Shares and preferences

    func testSharesAreFractionsOfOne() {
        func shares(_ values: [Double]) -> [Double] {
            CompiledRecipe(
                FeedRecipe(name: "x", lanes: values.map { .init(name: "x", share: $0) }), sources: []
            ).lanes.map(\.share)
        }
        XCTAssertEqual(shares([45, 30, 15, 10]), [0.45, 0.3, 0.15, 0.1])
        XCTAssertEqual(shares([3, 1]), [0.75, 0.25])
    }

    func testWeightsOfFeedAndLaneAreAdded() {
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x",
            lanes: [
                .init(name: "a", share: 1, prefer: ["nature:evergreen": 2.5, "editorial:specialist": 1]),
                .init(name: "b", share: 1, prefer: ["region:global": -1, "topic:sports": 1, "topic:sports/football": 0.5]),
            ],
            prefer: ["nature:evergreen": 2]
        ), sources: [
            source("a", topic: "sports/football", nature: "evergreen", styles: ["specialist", "reference"]),
            source("b", region: "countries/brazil"),
        ])
        XCTAssertEqual(recipe.preference(of: "a", in: 0), 5.5)
        XCTAssertEqual(recipe.preference(of: "a", in: 1), 2.5)
        XCTAssertEqual(recipe.preference(of: "b", in: 1), 0)
        XCTAssertEqual(recipe.preference(of: "unheard of", in: 0), 0)
        XCTAssertEqual(recipe.unknownPreferences, [])
    }

    func testAPreferenceNoSourceAnswersToIsReported() {
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x", lanes: [.init(name: "x", share: 1, prefer: ["topic:gone": 1, "media:text": 1])],
            prefer: ["editorial:reference": 1, "topic:gone": 2]
        ), sources: [source("a")])
        XCTAssertEqual(recipe.unknownPreferences, ["editorial:reference", "topic:gone"])
    }

    func testDiscoveryAndKindsOfALane() {
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x",
            lanes: [
                .init(name: "a", share: 1),
                .init(name: "b", share: 1, prefer: ["media:video": 1.5], discovery: 1),
                .init(name: "c", share: 1, prefer: ["media:audio": 1], discovery: 0),
            ],
            prefer: ["media:video": -1.5], discovery: 0.5
        ), sources: [])
        XCTAssertEqual(recipe.lanes.map(\.strength), [2.7, 0.2, 5.2])
        XCTAssertEqual(recipe.lanes.map(\.alternatesKinds), [false, true, false], "weights that cancel out are none")
    }

    // MARK: - Cost

    /// A guard against work that grows out of hand, not a measure: unoptimised, on a busy machine.
    func testAWholeCatalogueAndAPageOfStoriesAreCheap() {
        let topics = ["sports/football", "technology-science", "food-drink", "arts-culture/visual-arts"]
        let sources = (0..<64_000).map { index in
            source(
                "https://site\(index).com/feed", title: "Publication \(index) of Chess | Daily news", topic: topics[index % 4],
                region: index % 3 == 0 ? "global" : "countries/c\(index % 100)", language: index % 3 == 0 ? nil : "en",
                tags: ["news", "tag \(index % 900)", index % 50 == 0 ? "chess" : "culture"], quality: index % 100
            )
        }
        let start = ContinuousClock.now
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x", languages: ["en"],
            lanes: [
                .init(name: "a", share: 1, from: Condition(names: ["Publication 7 of Chess", "Nobody"])),
                .init(name: "b", share: 1, from: Condition(about: ["chess", "world cup", "Carlsen"])),
                .init(name: "c", share: 1, from: Condition(tags: ["tag 5", "tag 6"], minQuality: 50)),
                .init(name: "d", share: 1, from: Condition(topic: ["sports", "food-drink"])),
            ],
            exclude: Exclusion(matching: Condition(region: ["countries/c7"]), words: ["horoscope", "promo code"])
        ), sources: sources)
        let text = String(repeating: "A summary of an ordinary length about nothing. ", count: 6)
        let taken = (0..<4_600).filter { recipe.lane(of: story(sources[$0].key, text, language: { "en" })) != nil }
        XCTAssertFalse(taken.isEmpty)
        XCTAssertEqual(recipe.missingNames, ["Nobody"])
        XCTAssertLessThan(start.duration(to: .now), .seconds(30))
    }

    /// The feed's exclusion is judged once and not again for each lane.
    func testALargeExclusionDoesNotCostOnceForEachLane() {
        let sources = (0..<20_000).map { source("\($0)", topic: "topic/\($0 % 60)", tags: ["podcast"]) }
        let refused = (0..<249).map { Condition(topic: ["none/\($0)"], tags: ["podcast"]) }
        let start = ContinuousClock.now
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x", lanes: (0..<50).map { .init(name: "\($0)", share: 1, from: Condition(topic: ["topic/\($0)"])) },
            exclude: Exclusion(matching: Condition(any: refused + [Condition(topic: ["topic/3"])]))
        ), sources: sources)
        XCTAssertTrue(recipe.lanes[3].whole.isEmpty)
        XCTAssertFalse(recipe.lanes[4].whole.isEmpty)
        XCTAssertLessThan(start.duration(to: .now), .seconds(30))
    }

    func testTheFeedsExclusionAsksForTheLanguageOnce() {
        let recipe = CompiledRecipe(FeedRecipe(
            name: "x", lanes: (0..<3).map { .init(name: "\($0)", share: 1) },
            exclude: Exclusion(matching: Condition(language: ["en"]))
        ), sources: [source("a", language: nil)])
        let asked = Counter()
        XCTAssertNil(recipe.lane(of: story("a", language: { asked.add(); return "en" })))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(recipe.lane(of: story("a", language: { "pt" })), 0)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
