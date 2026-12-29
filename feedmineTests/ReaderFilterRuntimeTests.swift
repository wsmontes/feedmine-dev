import FeedConnectorSyndication
import FeedDomain
@testable import FeedRuntime
import FeedUIBridge
import FeedStorage
import Foundation
import GRDB
import XCTest
@testable import feedmine

/// The reader's filters constrain what Runtime V2 fetches and what it publishes.
@MainActor
final class ReaderFilterRuntimeTests: XCTestCase {
    // MARK: - The rule

    func testLanguageUsesTheSourceAndLetsClearTextOverrideIt() throws {
        let rule = try rule(languages: ["en"])
        let english = source("https://a.test/en.xml", language: "en-US")
        let spanish = source("https://a.test/es.xml", language: "es")

        XCTAssertTrue(rule.admits(try candidate(english, headline: "Post"), source: english))
        XCTAssertFalse(rule.admits(try candidate(spanish, headline: "Post"), source: spanish))
        let mislabelled = "El gobierno anunció esta mañana nuevas medidas económicas para ayudar a las familias más afectadas"
        XCTAssertFalse(
            rule.admits(try candidate(english, headline: mislabelled), source: english),
            "clearly Spanish text from a feed labelled English is Spanish, as in the legacy feed"
        )
    }

    func testRegionIncludesItsSubregionsOnly() throws {
        let rule = try rule(region: "countries/brazil")
        for (region, expected) in [
            ("countries/brazil", true), ("countries/brazil/sao-paulo", true),
            ("countries/brazilia", false), ("global", false),
        ] {
            let source = source("https://a.test/r.xml", region: region)
            XCTAssertEqual(rule.admits(try candidate(source), source: source), expected, region)
        }
        let unknown = source("https://a.test/unknown.xml")
        XCTAssertFalse(rule.admits(try candidate(unknown), source: nil), "an unknown region is not a match")
    }

    func testContentTypeSeparatesTheFourKinds() throws {
        let article = source("https://a.test/feed.xml")
        let video = source("https://www.youtube.com/feeds/videos.xml?channel_id=UC1")
        let forum = source("https://www.reddit.com/r/swift/.rss")
        let candidates: [(String, SupplyCandidate, FeedSource)] = [
            ("Articles", try candidate(article), article),
            ("Videos", try candidate(video), video),
            ("Podcasts", try candidate(article, media: [.audio]), article),
            ("Forums", try candidate(forum), forum),
        ]
        for type in ["Articles", "Videos", "Podcasts", "Forums"] {
            let rule = try rule(contentType: type)
            let admitted = candidates.filter { rule.admits($0.1, source: $0.2) }.map(\.0)
            XCTAssertEqual(admitted, [type])
        }
    }

    /// The moods are gone. A plan or a followed search that was saved under one shows everything again.
    func testAMoodSavedByAnEarlierVersionNarrowsNothing() throws {
        var inputs = MainFeedPlan.Inputs(scopeKey: "moods")
        inputs.mood = "Technical"
        let rule = ReaderFilterRule(plan: try MainFeedPlan.plan(inputs))
        XCTAssertFalse(rule.isActive)
        let source = source("https://a.test/feed.xml")
        XCTAssertTrue(rule.admits(try candidate(source, headline: "News"), source: source))

        let saved = Data(#"{"query":"madonna","includeSources":false,"includeContents":true,"mood":"Technical"}"#.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode(SmartFeedDefinition.self, from: saved),
            SmartFeedDefinition(query: "madonna", includeSources: false, includeContents: true)
        )
    }

    func testTopicsAdmitOnlyTheirSources() throws {
        let inside = source("https://a.test/inside.xml")
        let outside = source("https://a.test/outside.xml")
        let rule = try rule(taxonomyURLs: [inside.id])
        XCTAssertTrue(rule.admits(try candidate(inside), source: inside))
        XCTAssertFalse(rule.admits(try candidate(outside), source: outside))
    }

    func testABookmarkBoxIsNotFiltered() throws {
        let spanish = source("https://a.test/es.xml", language: "es")
        let rule = ReaderFilterRule(plan: try plan(
            languages: ["en"],
            subject: .savedSubjects(kind: .bookmark, listKey: "1")
        ).plan)
        XCTAssertTrue(rule.admits(try candidate(spanish), source: spanish), "a box holds what was saved")
    }

    // MARK: - What is fetched

    func testTheAcquisitionScopeFollowsTheFilters() async throws {
        let registry = FeedStore.empty().registry
        let en = source("https://a.test/en.xml", language: "en")
        let es = source("https://a.test/es.xml", language: "es")
        let untagged = source("https://a.test/untagged.xml")
        let offTopic = source("https://a.test/off.xml", category: "Off", language: "en")
        let optedOut = source("https://a.test/opted-out.xml", category: "Off", language: "en")
        registry.sources = [en, es, untagged, offTopic, optedOut]
        registry.toggleSource(optedOut.url)
        registry.setCategoryEnabled("Off", enabled: false)

        func scope(_ plan: ResolvedFeedPlan) async -> [String] {
            await ReaderFilterRule.scope(for: plan.plan, registry: registry).map(\.url)
        }
        let all = await scope(try plan())
        XCTAssertEqual(all, [en.url, es.url, untagged.url], "no filter reads the enabled sources")
        let english = await scope(try plan(languages: ["en"]))
        XCTAssertEqual(english, [en.url, untagged.url], "an untagged source is decided per item")
        let topic = await scope(try plan(taxonomyURLs: [offTopic.id, optedOut.id]))
        XCTAssertEqual(topic, [offTopic.url], "a chosen topic overrides its category, never an explicit opt-out")
    }

    func testACollectionFetchesExactlyItsSourcesUnderTheFilters() async throws {
        let registry = FeedStore.empty().registry
        registry.sources = [source("https://a.test/other.xml", language: "en")]
        let mine = source("https://mine.test/en.xml", language: "en")
        let spanish = source("https://mine.test/es.xml", language: "es")
        let plan = try plan(languages: ["en"], preset: "collection:1")
        let scoped = await ReaderFilterRule.scope(for: plan.plan, registry: registry, preset: .members([mine, spanish]))
        XCTAssertEqual(scoped.map(\.url), [mine.url])
        let none = await ReaderFilterRule.scope(for: plan.plan, registry: registry, preset: .members([]))
        XCTAssertTrue(none.isEmpty, "an empty collection is empty, not everything")
        let rule = ReaderFilterRule(plan: plan.plan)
        XCTAssertTrue(rule.admits(try candidate(mine), source: mine))
        XCTAssertFalse(rule.admits(try candidate(spanish), source: nil), "stored posts of other sources stay out")
    }

    func testAScoringPresetFetchesTheSourcesItPutsFirst() async throws {
        let registry = FeedStore.empty().registry
        let plain = (0..<960).map { source("https://a.test/plain-\($0).xml", language: "en") }
        let science = (0..<40).map { source("https://a.test/science-\($0).xml", category: "Science", language: "en") }
        let portuguese = (0..<250).map { source("https://a.test/pt-\($0).xml", language: "pt") }
        registry.sources = plain + science + portuguese
        let preset = PresetSources.preferred(by: .editorial(.techAndScience))
        let few = await ReaderFilterRule.scope(
            for: try plan(preset: "editorial:Tech & Science").plan, registry: registry, preset: preset
        )
        XCTAssertEqual(few.count, 200, "a preset few sources fit is filled with the next best")
        XCTAssertEqual(Set(few.map(\.url)).intersection(science.map(\.url)).count, 40, "and has all that do")
        let everything = await ReaderFilterRule.scope(for: try plan().plan, registry: registry, preset: nil)
        XCTAssertEqual(everything.count, 1_250)

        let many = (0..<300).map { source("https://b.test/science-\($0).xml", category: "Science", language: "en") }
        registry.sources = (0..<20_000).map { source("https://b.test/plain-\($0).xml", language: "en") } + many
        let enough = await ReaderFilterRule.scope(
            for: try plan(preset: "editorial:Tech & Science").plan, registry: registry, preset: preset
        )
        XCTAssertEqual(Set(enough.map(\.url)), Set(many.map(\.url)), "with enough of its own it takes nothing else")
    }

    /// A source that does not say its language is taken to speak its country's, or English when it has no country.
    /// Fetched under every language, thousands of them held the places of the ones the reader can read.
    func testASourceWithoutALanguageIsFetchedForTheOneItLikelySpeaks() async throws {
        func many(_ n: Int, _ name: String, _ region: String, _ language: String?) -> [FeedSource] {
            (0..<n).map { source("https://a.test/\(name)-\($0).xml", region: region, language: language) }
        }
        let brazil = many(250, "br", "countries/brazil", "pt-BR") + many(30, "br-en", "countries/brazil", "en")
        let brazilUnsaid = many(100, "br-unsaid", "countries/brazil", nil)
        let globalUnsaid = many(500, "unsaid", "global", nil)
        let mine = many(1, "mine", "imported", nil)
        let registry = FeedStore.empty().registry
        registry.sources = globalUnsaid + brazil + brazilUnsaid + mine
        let portuguese = await ReaderFilterRule.scope(for: try plan(languages: ["pt"]).plan, registry: registry)
        XCTAssertEqual(Set(portuguese.map(\.url)), Set((brazil.prefix(250) + brazilUnsaid + mine).map(\.url)))
        let english = await ReaderFilterRule.scope(for: try plan(languages: ["en"]).plan, registry: registry)
        XCTAssertEqual(english.count, 30 + 500 + 1)

        registry.sources = globalUnsaid + Array(brazil.prefix(50))
        let few = await ReaderFilterRule.scope(for: try plan(languages: ["pt"]).plan, registry: registry)
        XCTAssertEqual(few.count, 550, "with few sources that surely speak it, the others are tried too")
    }

    /// "Start with everything" prefers nothing, so it must leave nothing out.
    func testACuratedFeedThatPrefersNothingHasEverySource() {
        let sources = (0..<900).map { source("https://a.test/plain-\($0).xml", category: "Science", language: "en") }
        XCTAssertEqual(curated(FeedRecipeDefinition.neutral(languages: ["en"]), from: sources).count, 900)
    }

    /// A kind of content switched off in the composer stays out, however well its topic is liked.
    func testACuratedFeedLeavesOutTheMediaTheReaderSwitchedOff() {
        let articles = (0..<500).map { source("https://a.test/science-\($0).xml", category: "Science", language: "en") }
        let videos = (0..<500).map {
            source("https://www.youtube.com/feeds/videos.xml?channel_id=UC\($0)", category: "Science", language: "en")
        }
        var recipe = FeedRecipeDefinition.neutral(languages: ["en"])
        recipe.mediaTypes = [.article, .podcast]
        XCTAssertEqual(Set(curated(recipe, from: articles + videos)), Set(articles.map(\.url)))
        recipe.topicPreferences = [CuratedTopic.technologyScience.featureKey: .more]
        let liked = curated(recipe, from: articles + videos)
        XCTAssertFalse(liked.isEmpty)
        XCTAssertTrue(Set(liked).isDisjoint(with: videos.map(\.url)))
        XCTAssertTrue(curated(recipe, from: Array(videos.prefix(50))).isEmpty, "even when there is little else")
    }

    /// High Quality in Portuguese was 200 sources, with 582 graded 85 or more.
    func testHighQualityIsEverySourceGraded85OrMore() {
        func source(_ index: Int, _ language: String, quality: Int) -> FeedSource {
            FeedSource(title: "\(index)", url: "https://\(language)\(index).example/feed", category: "News",
                       region: "global", language: language, qualityScore: quality)
        }
        let portuguese = (0..<4_000).map { source($0, "pt", quality: 60 + $0 % 40) }
        let english = (0..<8_000).map { source($0, "en", quality: 97) }
        func best(_ sources: [FeedSource], _ preset: FeedPreset) -> [FeedSource] {
            PresetScorer.preferred(sources, of: portuguese + english, by: .editorial(preset), profile: nil)
        }
        XCTAssertEqual(
            Set(best(portuguese, .highQuality).map(\.url)),
            Set(portuguese.filter { $0.qualityScore! >= 85 }.map(\.url)), "all 1,500 of them, and no other"
        )
        XCTAssertEqual(best(english, .highQuality).count, 8_000)

        let few = best(Array(portuguese.prefix(300)), .highQuality)
        XCTAssertEqual(few.count, 105, "a small language keeps the grade: 200 was a number nobody chose")
        let topic = best(Array(portuguese.filter { $0.qualityScore! < 85 }.prefix(100)) + portuguese.filter { $0.qualityScore! >= 85 }.prefix(3), .highQuality)
        XCTAssertEqual(topic.count, 60, "the feed opens in it, so a topic with three good sources is not three sources")
        XCTAssertEqual(topic.filter { $0.qualityScore! >= 85 }.count, 3)
        XCTAssertTrue(few.allSatisfy { $0.qualityScore! >= 85 })
        XCTAssertEqual(best(Array(portuguese.prefix(20)), .highQuality).count, 20, "with none of the grade, its best")
        XCTAssertEqual(best(portuguese, .evergreen).count, 200)
    }

    private func marked(_ name: String, _ tags: [String], quality: Int = 90, kind: MediaKind = .text) -> FeedSource {
        FeedSource(title: name, url: "https://\(name).example/feed", category: "News", region: "global",
                   mediaKind: kind, language: "en", tags: tags, qualityScore: quality)
    }

    /// The grade measures how well a feed is kept: Aeon has 82, and the first page was sermons and local news.
    func testAPickedSourceIsInWhateverItsGradeAndTakesItsSubjectsTurn() {
        let picked = marked("aeon", ["philosophy", "showcase:ideas"], quality: 82)
        let gem = marked("small", ["radio", "gem:music"], quality: 60)
        let sermon = marked("sermon", ["Podcast", "Sermons"])
        let other = marked("other", ["podcast"])
        let rest = (0..<80).map { marked("bad\($0)", [], quality: 70) } + (0..<80).map { marked("good\($0)", []) }
        let own = FeedSource(title: "mine", url: "https://mine.example/feed", category: "Mine", region: "imported")
        let all = [picked, gem, sermon, other, own] + rest
        let best = PresetScorer.preferred(all, of: all, by: .opening, profile: nil).map(\.title)
        XCTAssertEqual(best.count, 85)
        XCTAssertTrue(Set(best).isSuperset(of: ["aeon", "small", "sermon", "other", "mine"]))

        XCTAssertLessThan(Showcase.lane(of: own).every, 6, "added by the reader")
        XCTAssertEqual(Showcase.lane(of: picked).name, "ideas")
        XCTAssertEqual(Showcase.lane(of: gem).subject, "music")
        XCTAssertGreaterThan(Showcase.lane(of: sermon).every, Showcase.lane(of: other).every)
        XCTAssertGreaterThan(Showcase.lane(of: other).every, 6)
        XCTAssertEqual(Showcase.lane(of: marked("channel", ["politics"], kind: .video)), Showcase.lane(of: sermon))
        XCTAssertEqual(picked.subjects, ["philosophy"], "the mark is ours, not something to show")
    }

    /// Every theme of the lists is one the app knows, and the catalogue it opens with has them all.
    func testTheCatalogueCarriesTheShowcase() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "catalog", ofType: "sqlite"))

        var configuration = Configuration()
        configuration.readonly = true
        let (marks, found) = try DatabaseQueue(path: path, configuration: configuration).read { db in
            (try String.fetchAll(db, sql: "SELECT tags FROM catalog_source WHERE tags LIKE '%showcase:%' OR tags LIKE '%gem:%'"),
             try Int.fetchOne(db, sql: "SELECT count(*) FROM catalog_source_fts WHERE catalog_source_fts MATCH 'tags:showcase'"))
        }
        XCTAssertGreaterThan(marks.count, 600)
        XCTAssertLessThan(try XCTUnwrap(found), 10, "a search for showcases would have found them all")
    }

    func testANoticeAboutAPostIsNotAPostWhenTheFeedOpens() throws {
        let plan = { (preset: PresetSelector) in try self.plan(preset: preset.cacheKey) }
        let source = marked("a", [])
        let opening = ReaderFilterRule(plan: try plan(.opening).plan)
        let everything = ReaderFilterRule(plan: try plan(.everything).plan)
        for notice in [
            "Trailer: The Lost City", "Season 3 Trailer", "The Lost City (Trailer)", "Introducing: Another Show",
            "Coming Soon", "Encore: The Whale", "The Whale (Rerun)", "[REPRISE] A baleia", "Holiday Giveaway", "Save 40% off now",
            "Mega-Sena: resultado do concurso", "Horóscopo do dia", "Para a numerologia, 2027 é o ano do recomeço", "Use the promo code FEED", "Test",
        ] {
            XCTAssertFalse(opening.admits(try candidate(source, headline: notice), source: source), notice)
            XCTAssertTrue(everything.admits(try candidate(source, headline: notice), source: source), notice)
        }
        for post in [
            "Trailer parks and the housing crisis", "Introducing the octopus to its reflection", "The first trailer for Dune is here",
            "An encore for the ages", "Testing the limits of memory", "O horizonte de eventos", "Why reruns comfort us",
        ] {
            XCTAssertTrue(opening.admits(try candidate(source, headline: post), source: source), post)
        }
    }

    /// Everything was what the feed opened with, so having it stored says nothing; another preset was chosen.
    func testTheFeedOpensInHigherQualityUnlessTheReaderChoseOtherwise() throws {
        let defaults = UserDefaults.standard
        let keys = ["activePreset", "activePreset.2"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        keys.forEach(defaults.removeObject)
        XCTAssertEqual(Settings.activePreset, .editorial(.highQuality))
        defaults.set(try JSONEncoder().encode(PresetSelector.everything), forKey: "activePreset")
        XCTAssertEqual(Settings.activePreset, .editorial(.highQuality))
        defaults.set(try JSONEncoder().encode(PresetSelector.editorial(.evergreen)), forKey: "activePreset")
        XCTAssertEqual(Settings.activePreset, .editorial(.evergreen))
        Settings.activePreset = .everything
        XCTAssertEqual(Settings.activePreset, .everything, "turned off, it stays off")
        XCTAssertFalse(PresetSelector.everything.isFilter)
        XCTAssertFalse(PresetSelector.opening.isFilter)
        XCTAssertTrue(PresetSelector.editorial(.evergreen).isFilter)
    }

    /// A link that opens the app adds its source before the catalogue is read: the reader's others were written over.
    func testASourceAddedBeforeTheCatalogueIsReadDoesNotTakeThePlaceOfTheOthers() async throws {
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        try store.userRepo.saveImportedSources([
            FeedSource(title: "Mine", url: "https://mine.example/feed", category: "Mine", region: "imported"),
        ])
        let opml = Data("""
        <opml version="2.0"><body><outline text="New" type="rss" xmlUrl="https://new.example/feed"/></body></opml>
        """.utf8)
        let result = await loader.importOPML(data: opml, fileName: "link")
        XCTAssertEqual(result.importedCount, 1)
        XCTAssertEqual(
            Set(try store.userRepo.loadImportedSources().map(\.url)), ["https://mine.example/feed", "https://new.example/feed"]
        )
        await loader.removeAddedSource("https://new.example/feed")
        XCTAssertEqual(try store.userRepo.loadImportedSources().map(\.url), ["https://mine.example/feed"])
    }

    func testAReportSaysWhichSourceAndWhichStory() throws {
        let item = FeedItem(
            id: "a", sourceTitle: "Cats & Dogs + Co", sourceURL: "https://a.example/feed?x=1&y=2", category: "News",
            title: "A story", excerpt: "", url: "https://a.example/story", imageURL: nil, publishedAt: .now
        )
        let report = try XCTUnwrap(URLComponents(url: try XCTUnwrap(item.reportOfSource), resolvingAgainstBaseURL: false))
        XCTAssertEqual(report.path, "wawasoftbc@gmail.com")
        XCTAssertEqual(report.queryItems?.first?.value, "FeedMine: report of Cats & Dogs + Co")
        let body = try XCTUnwrap(report.queryItems?.last?.value)
        for part in ["https://a.example/feed?x=1&y=2", "A story", "https://a.example/story"] { XCTAssertTrue(body.contains(part), body) }
    }

    /// "1 imported", and it was in no list until the app was opened again.
    func testASourceAddedWhileTheCatalogueIsReadIsStillThereAfterwards() async {
        let registry = SourceRegistry()
        let new = FeedSource(title: "New", url: "https://new.example/feed", category: "Mine", region: "imported")
        let reading = Task { await registry.loadCatalogue(adding: []) }
        await Task.yield()
        registry.append([new])
        await reading.value
        XCTAssertGreaterThan(registry.sources.count, 70_000)
        XCTAssertEqual(registry.addedSources.map(\.url), [new.url])
        XCTAssertTrue(registry.isSourceEnabled(new.url))
    }

    /// Every country is off at first except the device's own, so a reader of Portuguese in Canada had neither
    /// Brazil nor Portugal: 435 of the 586 good sources of the language.
    func testChoosingALanguageTurnsOnItsCountriesOnce() throws {
        let key = "languagesWithCountriesOn"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        func many(_ n: Int, _ name: String, _ region: String, _ language: String) -> [FeedSource] {
            (0..<n).map { source("https://a.test/\(name)-\($0).xml", region: region, language: language) }
        }
        let brazil = many(6, "br", "countries/brazil", "pt-BR") + many(4, "br-en", "countries/brazil", "en")
        let portugal = many(5, "pt", "countries/portugal", "pt")
        let canada = many(8, "ca", "countries/canada", "en") + many(3, "ca-pt", "countries/canada", "pt")
        let store = FeedStore.empty()
        let registry = store.registry
        registry.sources = brazil + portugal + canada
        XCTAssertEqual(
            SourceRegistry.countries(speaking: "pt", in: registry.sources), ["countries/brazil", "countries/portugal"]
        )
        registry.setAllCountriesEnabled(false)

        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])
        XCTAssertEqual(Set(registry.enabledSources.map(\.url)), Set((brazil + portugal).map(\.url)))

        // The reader's own switches are the last word.
        registry.setAllCountriesEnabled(false)
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: [])
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])
        XCTAssertTrue(registry.enabledSources.isEmpty, "a country turned off after that stays off")

        UserDefaults.standard.removeObject(forKey: key)
        registry.setRegionEnabled("countries/portugal", enabled: true)
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: [])
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])
        XCTAssertEqual(Set(registry.enabledSources.map(\.url)), Set(portugal.map(\.url)), "one the reader has on is enough")
    }

    private func curated(_ recipe: FeedRecipeDefinition, from sources: [FeedSource]) -> [String] {
        PresetScorer.preferred(
            sources, of: sources, by: .curatedFeed(curatedFeedID: 1, curatedFeedName: "Mine"),
            profile: FeedRecipeResolver.effectiveProfile(recipe: recipe, evidence: CuratedProfileDefinition())
        ).map(\.url)
    }

    // MARK: - A feed made by a recipe

    private func lane(_ name: String, _ share: Double = 1, _ from: FeedRecipe.Condition) -> FeedRecipe.Lane {
        FeedRecipe.Lane(name: name, share: share, from: from)
    }

    private func identity(_ recipe: FeedRecipe) -> String {
        PresetSelector.curatedFeed(curatedFeedID: 1, curatedFeedName: recipe.name).identity(digest: recipe.digest)
    }

    private func recipeScope(
        _ recipe: FeedRecipe, _ registry: SourceRegistry, languages: [String] = [], contentType: String = "All"
    ) async throws -> Set<String> {
        let plan = try plan(contentType: contentType, languages: languages, preset: identity(recipe))
        return Set(await ReaderFilterRule.scope(for: plan.plan, registry: registry, preset: .recipe(recipe)).map(\.url))
    }

    func testARecipeReachesSourcesOfCountriesTurnedOff() async throws {
        let registry = FeedStore.empty().registry
        let brazil = source("https://a.test/br.xml", region: "countries/brazil", language: "pt")
        let off = source("https://a.test/off.xml", category: "Off", language: "en")
        let france = source("https://a.test/fr.xml", region: "countries/france", language: "fr")
        registry.sources = [brazil, off, france]
        registry.setAllCountriesEnabled(false)
        registry.setCategoryEnabled("Off", enabled: false)
        XCTAssertTrue(registry.enabledSources.isEmpty)
        let recipe = FeedRecipe(name: "Mine", lanes: [
            lane("Brazil", 1, .init(region: ["countries/brazil"])), lane("World", 1, .init(region: ["global"])),
        ])
        let scope = try await recipeScope(recipe, registry)
        XCTAssertEqual(scope, [brazil.url, off.url])
    }

    func testASourceTurnedOffByTheReaderStaysOut() async throws {
        let registry = FeedStore.empty().registry
        let on = source("https://a.test/on.xml"), off = source("https://a.test/off.xml")
        let mine = source("https://mine.test/feed", region: "imported")
        registry.sources = [on, off, mine]
        registry.toggleSource(off.url)
        // Even when the recipe names it.
        let recipe = FeedRecipe(name: "Mine", lanes: [lane("Named", 1, .init(sources: [off.url, on.url, mine.url]))])
        let scope = try await recipeScope(recipe, registry)
        XCTAssertEqual(scope, [on.url, mine.url])
    }

    func testTheReadersOtherFiltersStillApplyToARecipe() async throws {
        let registry = FeedStore.empty().registry
        let article = source("https://a.test/a.xml", language: "en")
        let spanish = source("https://a.test/es.xml", language: "es")
        let podcast = FeedSource(
            title: "P", url: "https://a.test/p.xml", category: "News", region: "global", mediaKind: .audio, language: "en"
        )
        registry.sources = [article, spanish, podcast]
        let recipe = FeedRecipe(name: "Mine", lanes: [lane("All", 1, .init())])
        let podcasts = try await recipeScope(recipe, registry, contentType: "Podcasts")
        XCTAssertEqual(podcasts, [podcast.url])
        let english = try await recipeScope(recipe, registry, languages: ["en"])
        XCTAssertEqual(english, [article.url, podcast.url])
    }

    func testTheReadersWordFiltersStillApply() async throws {
        let recipe = FeedRecipe(name: "Mine", lanes: [lane("All", 1, .init())])
        let word = try FeedDomain.ContentFilter(filterID: "noticia", keywords: ["noticia"], isMandatory: true)
        let titles = try await published(recipe, filters: [word])
        XCTAssertEqual(titles, ["Example post in English"])
    }

    func testAStoryOutsideEveryLaneIsNotShown() async throws {
        let recipe = FeedRecipe(name: "Mine", lanes: [lane("Notícias", 1, .init(about: ["noticia"]))])
        let titles = try await published(recipe)
        XCTAssertEqual(titles, ["Una noticia de ejemplo en español"])
    }

    /// What the running session shows of the two sources of the fixture.
    private func published(_ recipe: FeedRecipe, filters: [FeedDomain.ContentFilter] = []) async throws -> [String] {
        let plan = try plan(preset: identity(recipe), filters: filters)
        let fixture = try await RunningFixture(plan: plan)
        defer { fixture.close() }
        let compiled = await RecipeCatalogue.compile(recipe, sources: [fixture.english, fixture.spanish])
        await fixture.full.watch(
            descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [fixture.english, fixture.spanish], of: compiled),
            sources: fixture.sources, recipe: RecipeOfFeed(identity: identity(recipe), compiled: compiled)
        ) { _ in }
        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: plan.context))
        let titles = try fixture.repository.cards(in: edition.editionID).compactMap(\.payload.title)
        await fixture.full.teardown()
        return titles
    }

    /// The sources of the feed before are still there when the next one opens, and its recipe is not: a page made then
    /// would be of no feed at all.
    func testAFeedWaitsForItsOwnRecipe() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        let recipe = FeedRecipe(name: "Mine", lanes: [lane("Notícias", 1, .init(about: ["noticia"]))])
        let mine = try plan(preset: identity(recipe))
        await fixture.full.planReplaced(mine)
        XCTAssertNotEqual(
            try fixture.repository.activeEdition(for: mine.context)?.editorialRevision, mine.editorialRevision
        )

        let compiled = await RecipeCatalogue.compile(recipe, sources: [fixture.english, fixture.spanish])
        await fixture.full.watch(
            descriptors: fixture.descriptors, sources: fixture.sources,
            recipe: RecipeOfFeed(identity: identity(recipe), compiled: compiled)
        ) { _ in }
        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: mine.context))
        XCTAssertEqual(edition.editorialRevision, mine.editorialRevision)
        XCTAssertEqual(
            try fixture.repository.cards(in: edition.editionID).map(\.payload.title), ["Una noticia de ejemplo en español"]
        )
        await fixture.full.teardown()
    }

    /// Back in a feed, what is at hand is still of the one left: a page made then would lack whole lanes.
    func testAFeedReopenedWaitsForItsOwnSources() async throws {
        let everything = FeedRecipe(name: "All", lanes: [lane("All", 1, .init())])
        let english = FeedRecipe(name: "English", lanes: [lane("English", 1, .init(sources: ["https://feeds.example.test/en.xml"]))])
        let both = try plan(preset: identity(everything))
        let fixture = try await RunningFixture(plan: both)
        defer { fixture.close() }
        let sources = [fixture.english, fixture.spanish]
        let first = RecipeOfFeed(
            identity: identity(everything), compiled: await RecipeCatalogue.compile(everything, sources: sources)
        )
        let second = RecipeOfFeed(
            identity: identity(english), compiled: await RecipeCatalogue.compile(english, sources: sources)
        )
        func openEnglish() async throws {
            await fixture.full.planReplaced(
                try plan(preset: identity(english)), descriptors: fixture.descriptors,
                sources: [fixture.english.id: fixture.english], recipe: second
            )
        }
        func shown() throws -> EditorialRevision? {
            try fixture.repository.activeEdition(for: both.context)?.editorialRevision
        }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources, recipe: first) { _ in }
        XCTAssertEqual(try shown(), both.editorialRevision)

        try await openEnglish()
        fixture.publishNews()
        await fixture.full.planReplaced(both)
        XCTAssertNotEqual(try shown(), both.editorialRevision, "a page of this feed from the sources of the other")
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources, recipe: first) { _ in }
        XCTAssertEqual(try shown(), both.editorialRevision)

        // Its own, but worked out for another choice of filters.
        try await openEnglish()
        let spanish = try plan(languages: ["es"], preset: identity(everything))
        await fixture.full.planReplaced(
            spanish, descriptors: fixture.descriptors, sources: [fixture.spanish.id: fixture.spanish], recipe: first
        )
        XCTAssertEqual(try shown(), spanish.editorialRevision)
        await fixture.full.planReplaced(both)
        XCTAssertEqual(try shown(), spanish.editorialRevision, "only the Spanish sources are at hand")
        await fixture.full.teardown()
    }

    func testTheMainFeedReopenedWaitsForItsOwnSources() async throws {
        let main = try plan()
        let fixture = try await RunningFixture(plan: main)
        defer { fixture.close() }
        func shown() throws -> EditorialRevision? {
            try fixture.repository.activeEdition(for: main.context)?.editorialRevision
        }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        XCTAssertEqual(try shown(), main.editorialRevision)
        let recipe = FeedRecipe(name: "Mine", lanes: [lane("All", 1, .init())])
        let mine = try plan(preset: identity(recipe))
        await fixture.full.planReplaced(
            mine, descriptors: fixture.descriptors, sources: [fixture.english.id: fixture.english],
            recipe: RecipeOfFeed(
                identity: identity(recipe), compiled: await RecipeCatalogue.compile(recipe, sources: [fixture.english])
            )
        )
        XCTAssertEqual(try shown(), mine.editorialRevision)

        fixture.publishNews()
        await fixture.full.planReplaced(main)
        XCTAssertEqual(try shown(), mine.editorialRevision, "only the sources of the recipe are at hand")
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        XCTAssertEqual(try shown(), main.editorialRevision)
        await fixture.full.teardown()
    }

    /// A box draws the reader's own posts, and the feed left behind goes on without them.
    func testAFeedKeepsItsSourcesAfterAVisitToABox() async throws {
        try await visitBeforeTheCatalogue(leaving: { open in
            open.loader.selectedBookmarkListID = open.store.bookmarkStore.defaultListID()
        }, returning: { $0.loader.selectedBookmarkListID = nil })
    }

    func testAFeedKeepsItsSourcesAfterAVisitToASmartFeed() async throws {
        var mine = PresetSelector.everything
        try await visitBeforeTheCatalogue(leaving: { open in
            mine = open.store.activePreset
            let smart = try await open.store.createSmartFeed(
                name: "Goals", query: "goals", includeSources: true, includeContents: true
            )
            open.store.setPreset(.smartFeed(smartFeedID: smart.id, smartFeedName: smart.name))
        }, returning: { $0.store.setPreset(mine) })
    }

    /// The catalogue arrives while the reader is away from the feed whose session is open.
    private func visitBeforeTheCatalogue(
        leaving: (OpenFeed) async throws -> Void, returning: (OpenFeed) -> Void
    ) async throws {
        let open = try await openFeed(FeedRecipe(name: "Mine", lanes: [lane("All", 1, .init())]))
        open.store.registry.sources = []
        let context = open.plan.context
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        let runtime = MainFeedRuntime(full: fixture.full, openingFailure: nil, router: MainFeedIntentRouter())
        LegacyAcquisitionGate.close()
        defer { runtime.stop() }
        runtime.attach(loader: open.loader)
        try await leaving(open)
        XCTAssertNotEqual(open.plan.context, context)

        open.store.registry.sources = [fixture.english, fixture.spanish]
        func isWatching() -> Bool { if case .acquiring = runtime.sessionState { true } else { false } }
        let deadline = Date().addingTimeInterval(10)
        while !isWatching(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isWatching())

        returning(open)
        XCTAssertEqual(open.plan.context, context)
        func titles() throws -> [String] {
            guard let edition = try fixture.repository.activeEdition(for: context) else { return [] }
            return try fixture.repository.cards(in: edition.editionID).compactMap(\.payload.title)
        }
        let first = Date().addingTimeInterval(5)
        while try titles().isEmpty, Date() < first { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try titles().count, 2)

        fixture.publishNews()
        await fixture.full.refresh()
        XCTAssertEqual(
            Set(try titles()), ["Another example post in English", "Otra noticia de ejemplo en español"]
        )
        await fixture.full.teardown()
    }

    /// The sources of the filters before arrive last: the page of the new ones stays owed until its own do.
    func testSourcesThatArriveLateDoNotPayTheOwedPage() async throws {
        let recipe = FeedRecipe(name: "All", lanes: [lane("All", 1, .init())])
        let all = try plan(preset: identity(recipe)), spanish = try plan(languages: ["es"], preset: identity(recipe))
        let fixture = try await RunningFixture(plan: all)
        defer { fixture.close() }
        let compiled = RecipeOfFeed(
            identity: identity(recipe),
            compiled: await RecipeCatalogue.compile(recipe, sources: [fixture.english, fixture.spanish])
        )
        await fixture.full.planReplaced(spanish)
        await fixture.full.watch(
            descriptors: fixture.descriptors, sources: fixture.sources, recipe: compiled, for: ReaderFilterRule(plan: all.plan)
        ) { _ in }
        XCTAssertTrue(fixture.full.owesPageForPlan)

        await fixture.full.planReplaced(
            spanish, descriptors: fixture.descriptors, sources: [fixture.spanish.id: fixture.spanish], recipe: compiled
        )
        XCTAssertFalse(fixture.full.owesPageForPlan)
        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: all.context))
        XCTAssertEqual(edition.editorialRevision, spanish.editorialRevision)
        await fixture.full.teardown()
    }

    private final class ReadCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    @MainActor private struct OpenFeed {
        let store: FeedStore
        let loader: FeedLoader
        let feed: CuratedFeed
        let contexts = SurfaceContextAdapters(clock: FixedSurfaceClock(milliseconds: 1_760_000_000_000))

        var plan: ResolvedFeedPlan { contexts.mainFeed(loader: loader).plan }
    }

    /// A feed of the reader's, open. What it writes in the settings is put back at the end of the test.
    private func openFeed(
        _ recipe: FeedRecipe, adjustsFromOpens: Bool = false, userState: UserStateStore? = nil
    ) async throws -> OpenFeed {
        let preset = Settings.activePreset, languages = Settings.filterLanguages, date = Settings.filterSetAt
        let countries = Settings.languagesWithCountriesOn, used = Settings.usedFilters
        addTeardownBlock { @MainActor in
            Settings.activePreset = preset
            Settings.filterLanguages = languages
            Settings.filterSetAt = date
            Settings.languagesWithCountriesOn = countries
            Settings.usedFilters = used
        }
        let store = try FeedStore(inMemory: true, userState: userState)
        store.registry.sources = [
            FeedSource(
                title: "Goals", url: "https://goals.example/feed", category: "Sports", region: "global", language: "en",
                topic: "sports"
            ),
        ]
        let feed = try await store.createCuratedFeed(recipe, adjustsFromOpens: adjustsFromOpens)
        store.setPreset(.curatedFeed(curatedFeedID: feed.id, curatedFeedName: feed.name))
        return OpenFeed(store: store, loader: FeedLoader(store: store), feed: feed)
    }

    private var twoLanes: FeedRecipe {
        FeedRecipe(name: "Mine", languages: ["en"], lanes: [
            lane("Sports", 60, .init(topic: ["sports"])), lane("Rest", 40, .init(not: .init(topic: ["sports"]))),
        ])
    }

    func testEditingTheRecipeOwesANewPage() async throws {
        let open = try await openFeed(twoLanes)
        let before = open.plan
        XCTAssertEqual(open.store.activeRecipe, open.feed.recipe)
        var edited = open.feed.recipe
        edited.lanes[0].share = 30
        _ = try await open.store.updateCuratedFeed(
            id: open.feed.id, from: open.feed.recipe, to: edited, adjustsFromOpens: false
        )
        XCTAssertEqual(open.store.activeRecipe, edited)
        XCTAssertNotEqual(open.plan.editorialRevision, before.editorialRevision)
        XCTAssertEqual(open.plan.context, before.context, "the reader keeps their place")
    }

    func testLearningDoesNotTouchTheOpenPage() async throws {
        let open = try await openFeed(twoLanes, adjustsFromOpens: true)
        let before = open.plan
        await open.store.learnCuratedPreference(from: FeedItem(
            id: "card:1", sourceTitle: "Goals", sourceURL: "https://goals.example/feed", category: "Sports", title: "A",
            excerpt: "", url: "https://goals.example/1", imageURL: nil, publishedAt: .now, region: "global", language: "en"
        ))
        let learned = try await open.store.curatedFeed(id: open.feed.id)
        XCTAssertNotEqual(learned?.recipe.digest, open.feed.recipe.digest)
        XCTAssertEqual(open.plan.editorialRevision, before.editorialRevision)

        open.store.setPreset(.everything)
        open.store.setPreset(.curatedFeed(curatedFeedID: open.feed.id, curatedFeedName: "Mine"))
        XCTAssertEqual(open.store.activeRecipe, learned?.recipe)
        XCTAssertNotEqual(open.plan.editorialRevision, before.editorialRevision)
        XCTAssertEqual(open.plan.context, before.context)
    }

    func testRenamingTheFeedKeepsThePage() async throws {
        let open = try await openFeed(twoLanes)
        // What the reader filters by on top of the feed is theirs.
        open.store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])
        let before = open.plan
        var renamed = open.feed.recipe
        renamed.name = "Morning"
        _ = try await open.store.updateCuratedFeed(
            id: open.feed.id, from: open.feed.recipe, to: renamed, adjustsFromOpens: false
        )
        XCTAssertEqual(open.store.activePreset.displayName, "Morning")
        XCTAssertEqual(open.plan.editorialRevision, before.editorialRevision)
    }

    func testTwoFeedsWithTheSameRecipeAreTwoPlaces() async throws {
        let open = try await openFeed(twoLanes)
        let first = open.plan
        let second = try await open.store.createCuratedFeed(twoLanes)
        open.store.setPreset(.curatedFeed(curatedFeedID: second.id, curatedFeedName: second.name))
        XCTAssertNotEqual(open.plan.context, first.context)
    }

    /// At once with the feed: a moment later it would be another plan, and another page.
    func testTheLanguagesAreThoseOfTheLanes() async throws {
        var recipe = twoLanes
        recipe.lanes[1].languages = ["pt"]
        let both = try await openFeed(recipe)
        XCTAssertEqual(both.store.activeLanguages, ["en", "pt"])
        recipe.languages = []
        let any = try await openFeed(recipe)
        XCTAssertEqual(any.store.activeLanguages, [], "one lane takes every language")
    }

    /// The app opened again with the feed active: its first plan is the plan of the stored page.
    func testTheRecipeIsKnownBeforeTheFirstPlan() async throws {
        let user = try UserStateStore(inMemory: true)
        let open = try await openFeed(twoLanes, userState: user)
        let reopened = FeedLoader(store: try FeedStore(inMemory: true, userState: user))
        XCTAssertEqual(reopened.activeRecipe, open.feed.recipe)
        reopened.restoreFiltersForOpening()
        let plan = open.contexts.mainFeed(loader: reopened).plan
        XCTAssertEqual(plan.editorialRevision, open.plan.editorialRevision)
        XCTAssertTrue(plan.plan.presetIdentity.hasSuffix("|" + open.feed.recipe.digest))
    }

    /// Another page under the name of the feed would pass for the feed.
    func testAFeedThatCannotBeReadIsNotOpenUnderItsName() async throws {
        let user = try UserStateStore(inMemory: true)
        let open = try await openFeed(twoLanes, userState: user)
        let mine = open.store.activePreset
        try await user.db.write { try $0.execute(sql: "ALTER TABLE curated_feed RENAME TO kept") }
        await open.store.rebuildPresetMultipliers()
        XCTAssertEqual(open.store.activePreset, mine, "a feed that could not be read is not one that is gone")
        XCTAssertEqual(Settings.activePreset, mine)

        let reopened = FeedLoader(store: try FeedStore(inMemory: true, userState: user))
        XCTAssertEqual(reopened.activePreset, .opening)
        XCTAssertNil(reopened.activeRecipe)
        XCTAssertEqual(open.contexts.mainFeed(loader: reopened).plan.plan.presetIdentity, PresetSelector.opening.cacheKey)
        XCTAssertEqual(Settings.activePreset, mine, "the reader did not leave it")

        reopened.setActivePreset(mine)
        XCTAssertEqual(reopened.activePreset, .opening)

        try await user.db.write { try $0.execute(sql: "ALTER TABLE kept RENAME TO curated_feed") }
        reopened.setActivePreset(mine)
        XCTAssertEqual(reopened.activePreset, mine)
        XCTAssertEqual(reopened.activeRecipe, open.feed.recipe)
    }

    /// Written by a newer version, for example. It is still in the database, and may be read again one day.
    func testAFeedOfANewerVersionIsNotForgotten() async throws {
        let user = try UserStateStore(inMemory: true)
        let open = try await openFeed(twoLanes, userState: user)
        let mine = open.store.activePreset
        let newer = open.feed.recipe.text.replacingOccurrences(of: "\"version\": 1", with: "\"version\": 99")
        XCTAssertNotEqual(newer, open.feed.recipe.text)
        try await user.db.write { try $0.execute(sql: "UPDATE curated_feed SET open_recipe = ?", arguments: [newer]) }

        await open.store.rebuildPresetMultipliers()
        XCTAssertEqual(open.store.activePreset, mine)
        let reopened = FeedLoader(store: try FeedStore(inMemory: true, userState: user))
        XCTAssertEqual(reopened.activePreset, .opening)
        XCTAssertNil(reopened.activeRecipe)
        XCTAssertEqual(Settings.activePreset, mine)

        // One that was deleted is gone.
        try await user.db.write { try $0.execute(sql: "DELETE FROM curated_feed") }
        await open.store.rebuildPresetMultipliers()
        XCTAssertEqual(open.store.activePreset, .everything)
    }

    func testAFeedIsReadOnceMoreWhenTheFirstReadFails() async throws {
        // Puts the settings back at the end. Its own store reads another database.
        _ = try await openFeed(twoLanes)
        let user = try UserStateStore(inMemory: true)
        let id = try await CuratedFeedStore(db: user.db).create(twoLanes)
        let mine = PresetSelector.curatedFeed(curatedFeedID: id, curatedFeedName: "Mine")
        Settings.activePreset = mine
        let reads = ReadCount()
        try await user.db.write { db in
            db.add(function: DatabaseFunction("answers", argumentCount: 0) { _ in
                if reads.next() == 1 { throw DatabaseError(resultCode: .SQLITE_IOERR) }
                return true
            })
            try db.execute(sql: """
                ALTER TABLE curated_feed RENAME TO kept;
                CREATE VIEW curated_feed AS SELECT * FROM kept WHERE answers();
                """)
        }
        let reopened = FeedLoader(store: try FeedStore(inMemory: true, userState: user))
        XCTAssertGreaterThan(reads.next(), 2)
        XCTAssertEqual(reopened.activePreset, mine)
        XCTAssertEqual(reopened.activeRecipe, twoLanes)
    }

    /// The same as when the app is opened again after that time.
    func testExpiredFiltersLeaveTheFeedItsLanguages() async throws {
        let expires = Settings.filterAutoExpire, kind = Settings.filterContentType
        defer { Settings.filterAutoExpire = expires; Settings.filterContentType = kind }
        Settings.filterAutoExpire = true
        let open = try await openFeed(twoLanes)
        let page = open.plan, epoch = open.store.presentationEpoch, left = Date()

        open.loader.readerLeft(at: left)
        open.loader.readerCameBack(at: left.addingTimeInterval(5 * 3600))
        XCTAssertEqual(open.store.activeLanguages, ["en"])
        XCTAssertEqual(open.plan.editorialRevision, page.editorialRevision)
        XCTAssertEqual(open.store.presentationEpoch, epoch, "nothing of the reader's had to go")

        open.store.setFilter(region: nil, nodeIDs: [], type: .video, languages: ["pt"])
        XCTAssertNotEqual(open.plan.editorialRevision, page.editorialRevision)
        open.loader.readerLeft(at: left)
        open.loader.readerCameBack(at: left.addingTimeInterval(5 * 3600))
        XCTAssertEqual(open.store.activeContentType, .all)
        XCTAssertEqual(open.store.activeLanguages, ["en"])
        XCTAssertFalse(open.store.hasUserClearedLanguageFilter)
        XCTAssertEqual(open.plan.editorialRevision, page.editorialRevision)
    }

    func testUndeterminedLanguageIsNotALanguageOfTheRecipe() {
        let unknown = source("https://example.test/missing", language: "und")
        let stated = source("https://example.test/known", language: "pt-BR")
        let converted = RecipeCatalogue.sources([unknown, stated], withStyles: false)
        XCTAssertNil(converted[0].language)
        XCTAssertEqual(converted[1].language, "pt")
    }

    /// A feed of the Composer against what it was before recipes: how much of the theme there is among the sources the
    /// old engine chose, and how much in a hundred cards of the recipe.
    func testAConvertedFeedStillLeansTheSameWay() async throws {
        let loaded = SourceRegistry()
        await loaded.loadCatalogue(adding: [])
        XCTAssertGreaterThan(loaded.sources.count, 70_000)
        for (name, topics, language) in [
            ("Technology", [CuratedTopic.technologyScience], "en"), ("Food", [.foodDrink], "en"),
            ("Culture and Nature", [.artsCulture, .natureAnimals], "pt"),
        ] {
            let chosen = FeedRecipeDefinition(
                languages: [language],
                topicPreferences: Dictionary(uniqueKeysWithValues: topics.map { ($0.featureKey, .more) })
            )
            let isTheme = { (source: FeedSource) in
                topics.contains { source.topic == $0.rawValue || source.topic?.hasPrefix($0.rawValue + "/") == true }
            }
            func share(_ sources: [FeedSource]) -> Double {
                100 * Double(sources.count(where: isTheme)) / Double(max(1, sources.count))
            }

            // The countries a reader of the language has on, the device's among them.
            let countries = SourceRegistry.countries(speaking: language, in: loaded.sources)
                .union(["countries/united-states"])
            let registry = FeedStore.empty().registry
            registry.sources = loaded.sources.filter { source in
                source.defaultEnabled && (!source.region.hasPrefix("countries/") || countries.contains {
                    source.region == $0 || source.region.hasPrefix($0 + "/")
                })
            }
            let scoped = await ReaderFilterRule.scope(for: try plan(languages: [language]).plan, registry: registry)
            let before = PresetScorer.preferred(
                scoped, of: registry.sources, by: .curatedFeed(curatedFeedID: 1, curatedFeedName: name),
                profile: FeedRecipeResolver.effectiveProfile(recipe: chosen, evidence: CuratedProfileDefinition())
            )

            let recipe = chosen.recipe(named: name)
            let known = Dictionary(uniqueKeysWithValues: loaded.sources.map { ($0.id, $0) })
            let compiled = await RecipeCatalogue.compile(recipe, sources: loaded.sources)
            let asked = await ReaderFilterRule.scope(
                for: try plan(languages: [language], preset: identity(recipe)).plan, registry: loaded,
                preset: .recipe(recipe), compiled: compiled
            )
            let line = V2Acquisition.line(
                V2AcquisitionSourceDescriptor.descriptors(for: asked, of: compiled), asked: [:], now: 0,
                ordersNewcomers: V2Acquisition.newcomers
            )
            // What a hundred cards take: some 30 rounds of eight sources, each with a page of its last weeks.
            let answered = line.prefix(240).compactMap { known[$0.catalogKey] }
            let cards = try hundredCards(of: compiled, from: answered).compactMap { known[$0] }
            XCTAssertEqual(cards.count, 100)
            print("\(name): \(share(before)) % of the \(before.count) sources before, \(share(cards)) % of the cards now")
            XCTAssertEqual(share(cards), share(before), accuracy: 25, name)
        }
    }

    /// What is asked and what is shown both follow the preferences, and neither may flatten them.
    func testAStrongPreferenceStillLeansTheFeed() async throws {
        let sources = catalogue(of: 3_000, theme: 300)
        let recipe = FeedRecipe(
            name: "Mine", lanes: [.init(name: "All", share: 1)], prefer: ["topic:food-drink": 3]
        )
        let compiled = await RecipeCatalogue.compile(recipe, sources: sources)
        let line = V2Acquisition.line(
            V2AcquisitionSourceDescriptor.descriptors(for: sources, of: compiled), asked: [:], now: 0,
            ordersNewcomers: V2Acquisition.newcomers
        )
        // Whether the stories come from what this feed asked or were all there already.
        for (name, count) in [("asked", 240), ("all", 3_000)] {
            let known = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
            let cards = try hundredCards(of: compiled, from: line.prefix(count).compactMap { known[$0.catalogKey] })
            XCTAssertEqual(cards.count, 100)
            XCTAssertGreaterThanOrEqual(cards.count { known[$0]?.topic == "food-drink" }, 80, "\(name): 10 % of the sources")
        }
    }

    /// The preferred sources are few. Once each was asked, they come round again and do not wait for all the others.
    func testTheMixLastsLongerThanTheNewSources() async {
        let sources = catalogue(of: 5_000, theme: 100)
        let recipe = FeedRecipe(
            name: "Mine", lanes: [.init(name: "All", share: 1)], prefer: ["topic:food-drink": 1.5]
        )
        let compiled = await RecipeCatalogue.compile(recipe, sources: sources)
        let descriptors = V2AcquisitionSourceDescriptor.descriptors(for: sources, of: compiled)
        let theme = Set(sources.prefix(100).map(\.id)), day: Int64 = 86_400_000
        var asked: [String: Int64] = [:], shares: [Int] = []
        for today in 1...12 {
            let now = Int64(today) * day
            let line = V2Acquisition.line(descriptors, asked: asked, now: now, ordersNewcomers: V2Acquisition.newcomers)
            XCTAssertEqual(line.count, sources.count)
            for one in line.prefix(100) { asked[one.catalogKey] = now }
            shares.append(line.prefix(100).count { theme.contains($0.catalogKey) })
        }
        XCTAssertGreaterThan(shares.min() ?? 0, 20, "2 % of the sources: \(shares)")
        XCTAssertEqual(Set(asked.keys).intersection(theme).count, 100, "the ones never asked go before the others")
    }

    private func catalogue(of count: Int, theme: Int) -> [FeedSource] {
        (0..<count).map {
            FeedSource(
                title: "s\($0)", url: "https://s\($0).example/feed", category: "News", region: "global", language: "en",
                topic: $0 < theme ? "food-drink" : "sports"
            )
        }
    }

    /// Page after page, each made from what was published before it.
    private func hundredCards(of recipe: CompiledRecipe, from sources: [FeedSource]) throws -> [String] {
        var pool = try sources.enumerated().flatMap { index, source in
            try (0..<10).map { try choice(source, "\(index)-\($0)", hoursOld: Double($0 * 36 + index % 36)) }
        }
        var published: [String] = [], lanes: [Int] = [], lastShown: [EditorialSourceKey: Int64] = [:]
        while published.count < 100 {
            let page = RecipeRotation(
                recipe: recipe, seed: Data("\(published.count)".utf8), lastShown: lastShown,
                previousSource: nil, published: lanes, kind: { $0.mediaRoles.first?.rawValue ?? "text" }
            ).arrange(pool, lane: { _ in 0 }, limit: min(24, 100 - published.count), at: .now)
            if page.isEmpty { break }
            for card in page {
                published.append(card.candidate.sourceKey.catalogIdentity)
                lanes.append(0)
                lastShown[card.candidate.sourceKey] = Int64(published.count)
            }
            let used = Set(page.map(\.stableKey))
            pool.removeAll { used.contains($0.stableKey) }
        }
        return published
    }

    private func choice(_ source: FeedSource, _ name: String, hoursOld: Double) throws -> SelectionChoice {
        let date = Date().addingTimeInterval(-hoursOld * 3_600)
        let key = SupplyStableKey(namespace: ConnectorNamespace("test"), scopeKey: "s", objectKeyBytes: Data(name.utf8))
        let score = SelectionScore(preferenceBonus: 0, explorationBonus: 0, matchedPreferences: [], isExploration: false)
        return SelectionChoice(
            candidate: SupplyCandidate(
                stableKey: key, originRecordID: try OriginRecordID(1), originRevisionID: try OriginRevisionID(1),
                payloadDigestHex: "00", sourceKey: try EditorialSourceKey(catalogIdentity: source.id, canonicalizationVersion: 1),
                providerKey: nil, mediaRoles: source.mediaKind == .audio ? [.audio] : source.mediaKind == .video ? [.video] : [],
                filterText: name, observedAt: date, sortDate: date, sortDateIsFallback: false, sortDatePolicyVersion: 1
            ),
            score: score, orderKey: SelectionOrderKey(score: score.normalized, sortDate: date, stableKey: key),
            clusterKey: key, relaxationReasons: []
        )
    }

    // MARK: - The running session

    /// The defect as the reader saw it: English selected, Spanish cards on screen.
    func testChangingTheLanguageFetchesAndPublishesOnlyThatLanguage() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }

        let english = try plan(languages: ["en"])
        await fixture.full.planReplaced(
            english,
            descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [fixture.english])
        )

        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: english.context))
        XCTAssertEqual(edition.editorialRevision, english.editorialRevision)
        XCTAssertEqual(
            try fixture.repository.cards(in: edition.editionID).map(\.payload.title),
            ["Example post in English"]
        )
        await fixture.full.teardown()
    }

    /// A filter tapped while a page is being composed is not lost: the session ends on the new plan.
    func testAFilterChangedDuringACompositionIsStillApplied() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        StubURLProtocol.delay(0.4)
        async let watching: Void = fixture.full.watch(
            descriptors: fixture.descriptors, sources: fixture.sources
        ) { _ in }
        let deadline = Date().addingTimeInterval(5)
        while StubURLProtocol.requests().isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        let english = try plan(languages: ["en"])
        let descriptors = V2AcquisitionSourceDescriptor.descriptors(for: [fixture.english])
        let first = Task { await fixture.full.planReplaced(english, descriptors: descriptors) }
        while fixture.full.currentPlan()?.editorialRevision != english.editorialRevision, Date() < deadline {
            await Task.yield()
        }
        // One tap can state the same filters more than once, and no statement of them ends before the page.
        await fixture.full.planReplaced(english, descriptors: descriptors)
        XCTAssertEqual(
            try fixture.repository.activeEdition(for: english.context)?.editorialRevision,
            english.editorialRevision,
            "the change is over when its page is there: the screen covers the old one until then"
        )
        XCTAssertEqual(
            fixture.delivered.last?.snapshot.editorialRevision,
            english.editorialRevision,
            "and there means on the screen: stored but not handed over, the old page would show again"
        )
        await first.value
        await watching

        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: english.context))
        XCTAssertEqual(edition.editorialRevision, english.editorialRevision)
        XCTAssertEqual(
            try fixture.repository.cards(in: edition.editionID).map(\.payload.title),
            ["Example post in English"]
        )
        await fixture.full.teardown()
    }

    /// Back to the filters of the page before the others were in place: the others do not arrive afterwards.
    func testFiltersChangedBackAtOnceStayAsTheyWere() async throws {
        let everything = try plan()
        let fixture = try await RunningFixture(plan: everything)
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        let before = try XCTUnwrap(fixture.full.currentPlan()).editorialRevision

        let english = try plan(languages: ["en"])
        let descriptors = V2AcquisitionSourceDescriptor.descriptors(for: [fixture.english])
        let away = Task { await fixture.full.planReplaced(english, descriptors: descriptors) }
        await Task.yield()
        let current = try XCTUnwrap(fixture.full.currentPlan())
        XCTAssertEqual(current.editorialRevision, before, "the others are on their way")
        await fixture.full.planReplaced(current, descriptors: fixture.descriptors)
        await away.value
        XCTAssertEqual(fixture.full.currentPlan()?.editorialRevision, before)
        await fixture.full.teardown()
    }

    /// Images are kept up to a limit, and leaving the app is when it is applied, not every single time.
    func testLeavingTheAppReleasesImagesOverTheLimit() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        let account = RetentionCoordinator(database: fixture.database, clock: SystemEditorialClock())
        XCTAssertNil(try account.lastRun())

        await fixture.full.lifecycleChanged(.background)
        let first = try XCTUnwrap(try account.lastRun())
        XCTAssertEqual(
            try RetentionPolicyStore(database: fixture.database).policy(.publishedAssetBytes)?.maxBytes,
            256 * 1024 * 1024
        )
        XCTAssertNil(
            try RetentionPolicyStore(database: fixture.database).policy(.publication),
            "no page is ever purged: its cards say what was already seen"
        )
        await fixture.full.lifecycleChanged(.active)
        await fixture.full.lifecycleChanged(.background)
        XCTAssertEqual(try account.lastRun()?.runID, first.runID)
        await fixture.full.teardown()
    }

    /// Filters are restored before the catalogue is. The page waits for it instead of guessing.
    func testAFilterChosenBeforeTheCatalogueAppliesWhenItArrives() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        let english = try plan(languages: ["en"])
        await fixture.full.planReplaced(english)
        XCTAssertNil(try fixture.repository.activeEdition(for: english.context))

        await fixture.full.watch(
            descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [fixture.english]),
            sources: fixture.sources
        ) { _ in }

        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: english.context))
        XCTAssertEqual(edition.editorialRevision, english.editorialRevision)
        XCTAssertEqual(try fixture.repository.cards(in: edition.editionID).count, 1)
        await fixture.full.teardown()
    }

    /// A relaunch reads the saved filters before it decides what to fetch, and the count on screen follows a
    /// filter changed later.
    func testALaunchWithASavedLanguageNeverWatchesTheUnfilteredCatalogue() async throws {
        // Every saved filter is stated, not only the one under test: the host app's own are read otherwise.
        let keys = [
            "filterRegion", "filterTaxonomyNodes", "filterContentType", "filterSetAt",
            "filterAutoExpire", "filterLanguages", "hasInitializedLanguageDefault", "activePreset.2",
        ]
        let saved = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        Settings.activePreset = .everything
        Settings.filterRegion = nil
        Settings.filterTaxonomyNodes = []
        Settings.filterContentType = "All"
        Settings.filterAutoExpire = false
        Settings.filterLanguages = ["pt"]
        Settings.hasInitializedLanguageDefault = true
        Settings.filterSetAt = Date().timeIntervalSince1970

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-filter-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MainFeedRuntime.launch(
            applicationSupportDirectory: directory
        )
        defer { runtime.stop() }
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher())
        let loader = FeedLoader(store: store)
        runtime.attach(loader: loader)
        XCTAssertEqual(loader.selectedLanguages, ["pt"], "the page opens under the reader's filters, not before them")
        var covered = false
        let starting = Task { await loader.start() }
        defer { starting.cancel() }

        func watched(where accepts: (Int) -> Bool) async throws -> Int? {
            let deadline = Date().addingTimeInterval(40)
            while Date() < deadline {
                covered = covered || runtime.isTurningPage
                if case .acquiring(let count) = runtime.sessionState, accepts(count) { return count }
                try await Task.sleep(for: .milliseconds(5))
            }
            return nil
        }
        let first = try await watched { _ in true }
        let saying = loader.enabledSources.filter { FeedStore.normalizedLanguageCode($0.language) == "pt" }.count
        let mayBe = loader.enabledSources.filter { ["pt", nil].contains(FeedStore.normalizedLanguageCode($0.language)) }.count
        let count = try XCTUnwrap(first)
        XCTAssertFalse(covered, "filters read again are not filters chosen: the page under them stays")
        XCTAssertGreaterThanOrEqual(count, saying)
        XCTAssertLessThan(count, mayBe, "of \(loader.enabledSources.count) enabled sources")

        await starting.value
        store.activeLanguages = []
        let all = try await watched { $0 != first }
        XCTAssertEqual(all, loader.enabledSources.count)
    }

    /// Sources with nothing to offer are not the end of the feed: it ends when the whole catalogue has been
    /// asked, and then it stops asking.
    func testQuietSourcesDoNotEndTheFeedBeforeTheCatalogueDoes() async throws {
        let plan = try plan(languages: ["en"])
        let fixture = try await RunningFixture(plan: plan)
        defer { fixture.close() }
        let late = FeedSource(
            title: "Late", url: "https://feeds.example.test/late.xml", category: "News", language: "en"
        )
        let quiet = (0..<16).map {
            FeedSource(title: "Q\($0)", url: "https://feeds.example.test/quiet-\($0).xml", category: "News", language: "en")
        }
        StubURLProtocol.answer { request in
            switch request.url?.lastPathComponent {
            case "en.xml": (200, [:], Data(RunningFixture.rss(title: "Example post in English").utf8))
            case "late.xml": (200, [:], Data(RunningFixture.rss(title: "A later post in English").utf8))
            default: (200, [:], Data(RunningFixture.rss(title: nil).utf8))
            }
        }
        let sources = [fixture.english] + quiet + [late]
        await fixture.full.watch(
            descriptors: V2AcquisitionSourceDescriptor.descriptors(for: sources),
            sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        ) { _ in }

        func titles() throws -> [String?] {
            guard let edition = try fixture.repository.activeEdition(for: plan.context) else { return [] }
            return try fixture.repository.cards(in: edition.editionID, fromOrdinal: 0, limit: 50).map(\.payload.title)
        }
        XCTAssertEqual(try titles(), ["Example post in English"])

        // The reader stays at the end of the page and keeps touching it.
        func pullAtTheTail(until done: (RunwayTailState?) throws -> Bool) async throws {
            for _ in 0..<60 {
                let tail = await fixture.full.runwayStatus()?.tail
                if try done(tail) { return }
                let last = await fixture.full.currentSnapshot()?.cards.last?.absoluteOrdinal ?? 0
                await fixture.full.viewportChanged(firstVisibleOrdinal: last, lastVisibleOrdinal: last, anchor: nil)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await pullAtTheTail { _ in try titles().count == 2 }
        XCTAssertEqual(try titles(), ["Example post in English", "A later post in English"])

        try await pullAtTheTail { if case .exhausted = $0 { true } else { false } }
        let tail = await fixture.full.runwayStatus()?.tail
        guard case .exhausted = tail else { return XCTFail("the feed never ended: \(String(describing: tail))") }
    }

    /// Reopened hours later, the stored page goes on: its revision carries the clock it was written under,
    /// and appending under today's was refused until the feed gave up for good.
    func testAPageReopenedLaterKeepsGrowing() async throws {
        let now = Date()
        let fixture = try await RunningFixture(plan: try plan(at: now.addingTimeInterval(-2 * 3_600)))
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        let later = try plan(at: now)
        let stored = try XCTUnwrap(try fixture.repository.activeEdition(for: later.context))
        let count = try fixture.repository.cards(in: stored.editionID).count
        await fixture.full.teardown()

        StubURLProtocol.answer { request in
            let title = request.url?.lastPathComponent == "en.xml" ? "A later post in English" : "Otra noticia nueva"
            return (200, [:], Data(RunningFixture.rss(title: title).utf8))
        }
        try await fixture.open(later)
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        for _ in 0..<40 where try fixture.repository.cards(in: stored.editionID).count == count {
            await fixture.full.viewportChanged(firstVisibleOrdinal: count - 1, lastVisibleOrdinal: count - 1, anchor: nil)
            try await Task.sleep(for: .milliseconds(100))
        }

        XCTAssertEqual(try fixture.repository.activeEdition(for: later.context)?.editionID, stored.editionID)
        XCTAssertGreaterThan(try fixture.repository.cards(in: stored.editionID).count, count)
        await fixture.full.teardown()
    }

    /// A stored page the reader's filters no longer ask for is known to be on its way out before it is drawn.
    func testAStoredPageOfAnotherViewIsAnnouncedBeforeItIsShown() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        await fixture.full.teardown()

        var shownBefore: Int?
        let before = fixture.delivered.count
        try await fixture.open(try plan(languages: ["en"])) { shownBefore = fixture.delivered.count - before }
        XCTAssertEqual(shownBefore, 0)
        await fixture.full.teardown()

        var owed = false
        try await fixture.open(try plan()) { owed = true }
        XCTAssertFalse(owed, "the page of these filters is simply the page")
        await fixture.full.teardown()
    }

    /// A chosen language turns countries on, so the catalogue moves while its page is being composed. The second
    /// watch ended first and the page of the old filters was uncovered, to be taken away seconds later.
    func testACatalogueThatMovesWhileAnOwedPageIsComposedWaitsForThatPage() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        await fixture.full.teardown()

        let asked = expectation(description: "the owed page is being fetched")
        asked.assertForOverFulfill = false
        StubURLProtocol.answer { _ in
            asked.fulfill()
            Thread.sleep(forTimeInterval: 1)
            return (200, [:], Data(RunningFixture.rss(title: "A later post in English").utf8))
        }
        let english = try plan(languages: ["en"])
        var owed = false
        try await fixture.open(english) { owed = true }
        XCTAssertTrue(owed)
        let first = Task {
            await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        }
        await fulfillment(of: [asked], timeout: 10)
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }

        XCTAssertEqual(
            try fixture.repository.activeEdition(for: english.context)?.editorialRevision, english.editorialRevision,
            "the page is the one these filters asked for"
        )
        await first.value
        await fixture.full.teardown()
    }

    /// A refresh is over when its page is on screen: ended before, the old page came back for an instant.
    func testARefreshEndsWithItsPageOnScreen() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        await fixture.full.waitForDelivery()
        var early = 0
        for round in 0..<25 {
            StubURLProtocol.answer { request in
                let english = request.url?.lastPathComponent == "en.xml"
                return (200, [:], Data(RunningFixture.rss(
                    title: (english ? "A later post in English, number " : "Otra noticia nueva, la número ") + "\(round)"
                ).utf8))
            }
            await fixture.full.refresh()
            let shown = fixture.delivered.last?.snapshot.sequence
            let held = await fixture.full.currentSnapshot()?.sequence
            XCTAssertNotNil(held)
            if shown != held { early += 1 }
        }
        XCTAssertEqual(early, 0, "refreshes that ended before their page was shown")
        await fixture.full.teardown()
    }

    /// Pulled down, the feed is about to be replaced: a wait worth noticing covers the page instead of letting the
    /// reader into cards that are then taken away.
    func testARefreshThatTakesAWhileCoversThePageItReplaces() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MainFeedRuntime.launch(applicationSupportDirectory: directory)
        defer { runtime.stop() }
        var covered = false
        await runtime.coverWhileRefreshing { covered = runtime.isTurningPage }
        XCTAssertFalse(covered, "one that is ready at once does not flash")
        await runtime.coverWhileRefreshing {
            try? await Task.sleep(for: .seconds(1.2))
            covered = runtime.isTurningPage
        }
        XCTAssertTrue(covered)
        XCTAssertFalse(runtime.isTurningPage, "and the page comes back when it ends")
    }

    /// A post stored from a source the reader does not let in is not shown.
    func testAStoredPostOfASourceTheReaderTurnedOffIsNotShown() async throws {
        let plan = try plan()
        let fixture = try await RunningFixture(plan: plan)
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: [fixture.english.id: fixture.english]) { _ in }
        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: plan.context)).editionID
        XCTAssertEqual(
            try fixture.repository.cards(in: edition).map(\.payload.title), ["Example post in English"]
        )
        await fixture.full.teardown()
    }

    /// Turning a source off takes its cards off the page at once, and turning it on brings them back.
    func testASourceTurnedOffLeavesThePageOnScreen() async throws {
        let plan = try plan()
        let fixture = try await RunningFixture(plan: plan)
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        for _ in 0..<40 where fixture.delivered.last?.snapshot.cards.count ?? 0 < 2 {
            try await Task.sleep(for: .milliseconds(100))
        }
        let (snapshot, media) = try XCTUnwrap(fixture.delivered.last)
        let presentation = MainFeedPresentation(store: FeedScreenStore(intentHandler: { _ in }))
        presentation.beginSession(contextKey: snapshot.contextKey)
        presentation.applySnapshot(snapshot, localMedia: media.images, audio: media.audio, sources: media.sources)
        func titles() -> [String] { presentation.sections.flatMap(\.rows).map(\.item.title).sorted() }
        XCTAssertEqual(titles().count, 2)

        var off: Set<String> = [fixture.spanish.id]
        presentation.turnedOff = { off.contains(OPMLParser.normalizeURL($0)) }
        presentation.sourcesChanged()
        XCTAssertEqual(titles(), ["Example post in English"])
        XCTAssertFalse(presentation.hidesEveryCard)

        off.insert(fixture.english.id)
        presentation.sourcesChanged()
        XCTAssertEqual(titles(), [])
        XCTAssertTrue(presentation.hidesEveryCard)

        off = []
        presentation.sourcesChanged()
        XCTAssertEqual(titles().count, 2)
        await fixture.full.teardown()
    }

    /// A feed that ended is asked again when the reader comes back or the network does.
    func testAFeedThatEndedGoesOnWhenTheReaderReturns() async throws {
        let plan = try plan()
        let fixture = try await RunningFixture(plan: plan)
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        let edition = try XCTUnwrap(try fixture.repository.activeEdition(for: plan.context)).editionID
        func count() throws -> Int { try fixture.repository.cards(in: edition).count }
        let before = try count()
        for _ in 0..<60 {
            await fixture.full.viewportChanged(firstVisibleOrdinal: before - 1, lastVisibleOrdinal: before - 1, anchor: nil)
            if case .exhausted = await fixture.full.runwayStatus()?.tail { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard case .exhausted = await fixture.full.runwayStatus()?.tail else { return XCTFail("it never ended") }

        StubURLProtocol.answer { _ in (200, [:], Data(RunningFixture.rss(title: "Posted meanwhile").utf8)) }
        await fixture.full.readerReturned()
        for _ in 0..<40 where try count() == before { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThan(try count(), before)
        await fixture.full.teardown()
    }

    /// The episode's address was stored with the post and never left the database: the card had no headphones,
    /// and a tap opened a page instead of playing.
    func testAnEpisodeReachesTheScreenReadyToPlay() async throws {
        let plan = try plan()
        let fixture = try await RunningFixture(plan: plan)
        defer { fixture.close() }
        StubURLProtocol.answer { _ in
            (200, [:], Data(RunningFixture.rss(title: "An episode", audio: "https://cdn.example.test/one.mp3").utf8))
        }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        for _ in 0..<40 where fixture.delivered.last?.snapshot.cards.isEmpty != false {
            try await Task.sleep(for: .milliseconds(100))
        }
        let (snapshot, media) = try XCTUnwrap(fixture.delivered.last)
        let presentation = MainFeedPresentation(store: FeedScreenStore(intentHandler: { _ in }))
        presentation.beginSession(contextKey: snapshot.contextKey)
        presentation.catalogued = { url in
            fixture.sources.values.first { $0.id == OPMLParser.normalizeURL(url) }
        }
        XCTAssertNotNil(presentation.applySnapshot(
            snapshot, localMedia: media.images, audio: media.audio, sources: media.sources
        ))
        let row = try XCTUnwrap(presentation.sections.first?.rows.first)
        XCTAssertEqual(row.item.audioPlaybackURL?.absoluteString, "https://cdn.example.test/one.mp3")
        // "View Source" and "Add Source to Collection" find the source by this address.
        XCTAssertTrue(fixture.sources.values.map { OPMLParser.normalizeURL($0.url) }
            .contains(OPMLParser.normalizeURL(row.item.sourceURL)), row.item.sourceURL)
        XCTAssertEqual(row.item.category, "News")
        XCTAssertEqual(row.item.language, presentation.catalogued(row.item.sourceURL)?.language)
        XCTAssertNotNil(row.item.language)
        XCTAssertEqual(row.card.affordances.badges, [.podcast])
        XCTAssertEqual(row.card.affordances.overlay, .headphones)
        let offer = try CardActionBridge.offer(
            item: row.item, card: row.card, editionID: try XCTUnwrap(snapshot.editionID), capabilityGeneration: 1
        )
        XCTAssertEqual(offer?.action.kind, .mediaPlayback)
        await fixture.full.teardown()
    }

    /// The old engine's drip has nothing to do while its fetches are refused, and each refusal was written
    /// down as a failure of a healthy source.
    func testTheOldEngineDoesNotDripWhileTheRuntimeOwnsAcquisition() {
        defer { LegacyAcquisitionGate.open() }
        let store = FeedStore.empty()
        LegacyAcquisitionGate.close()
        store.startBackgroundRefresh()
        XCTAssertNil(store.backgroundRefreshTask)
        LegacyAcquisitionGate.open()
        store.startBackgroundRefresh()
        XCTAssertNotNil(store.backgroundRefreshTask)
        store.stopBackgroundRefresh()
    }

    /// The runtime draws the page: composing another one from the old store for each filter only held the screen up.
    func testTheOldEngineComposesNoPageForAFilterWhileTheRuntimeDrawsIt() async throws {
        defer { LegacyAcquisitionGate.open() }
        let store = FeedStore.empty()
        store.registry.sources = [FeedSource(
            title: "Source", url: "https://stored.test/feed", category: "News", region: "global", language: "en"
        )]
        _ = await store.persistFetchedItems([FeedItem(
            id: "stored", sourceTitle: "Source", sourceURL: "https://stored.test/feed", category: "News",
            title: "A stored story", excerpt: "", url: "https://stored.test/1", imageURL: nil, publishedAt: .now,
            audioURL: nil, region: "global", language: "en"
        )])
        LegacyAcquisitionGate.close()
        store.setFilter(region: nil, nodeIDs: [], type: .text)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(store.loadingState, .idle)
        XCTAssertTrue(store.visibleItems.isEmpty)

        LegacyAcquisitionGate.open()
        store.setFilter(region: nil, nodeIDs: [], type: .all)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(store.visibleItems.map(\.id), ["stored"], "without the runtime the store still draws it")
    }

    /// A page stored under other filters cannot go on: the reader gets one under theirs.
    func testAPageStoredUnderAnotherFilterIsReplacedOnReopening() async throws {
        let fixture = try await RunningFixture(plan: try plan())
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        await fixture.full.teardown()

        let english = try plan(languages: ["en"])
        try await fixture.open(english)
        await fixture.full.watch(
            descriptors: V2AcquisitionSourceDescriptor.descriptors(for: [fixture.english]), sources: fixture.sources
        ) { _ in }

        XCTAssertEqual(
            try fixture.repository.activeEdition(for: english.context)?.editorialRevision, english.editorialRevision
        )
        await fixture.full.teardown()
    }

    // MARK: - Fixtures

    /// The sources are chosen by the kind the catalogue gives them. Judging the posts by address instead refused
    /// every forum outside Reddit and every video outside YouTube: fetched, admitted, and never shown.
    func testAPostHasTheKindTheCatalogueGivesItsSource() throws {
        for (kind, type) in [(MediaKind.forum, "Forums"), (.video, "Videos")] {
            let source = FeedSource(
                title: "Source", url: "https://\(kind).test/feed", category: "News", region: "global", mediaKind: kind
            )
            let post = try candidate(source)
            for asked in ["Articles", "Videos", "Podcasts", "Forums"] {
                XCTAssertEqual(try rule(contentType: asked).admits(post, source: source), asked == type, "\(kind) under \(asked)")
            }
        }
        XCTAssertTrue(try rule(contentType: "Forums").needsCatalogue, "only the catalogue knows a forum")
    }

    private func rule(
        region: String = "", contentType: String = "All", languages: [String] = [],
        taxonomyURLs: [String] = []
    ) throws -> ReaderFilterRule {
        ReaderFilterRule(plan: try plan(
            region: region, contentType: contentType, languages: languages, taxonomyURLs: taxonomyURLs
        ).plan)
    }

    private func plan(
        region: String = "", contentType: String = "All", languages: [String] = [],
        taxonomyURLs: [String] = [], subject: SubjectSelection? = nil,
        preset: String = "", filters: [FeedDomain.ContentFilter] = [], at date: Date = Date()
    ) throws -> ResolvedFeedPlan {
        var inputs = MainFeedPlan.Inputs(scopeKey: "preset=latest|box=-")
        inputs.presetIdentity = preset
        inputs.region = region
        inputs.contentType = contentType
        inputs.languages = languages
        inputs.taxonomyURLs = taxonomyURLs
        inputs.subjectSelection = subject
        inputs.contentFilters = filters
        return try FeedPlanResolver(clock: FixedSurfaceClock(milliseconds: Int64(date.timeIntervalSince1970 * 1000)))
            .resolve(MainFeedPlan.plan(inputs), projections: .empty)
    }

    private func source(
        _ url: String, category: String = "News", region: String = "global", language: String? = nil
    ) -> FeedSource {
        FeedSource(title: "Source", url: url, category: category, region: region, language: language)
    }

    private func candidate(
        _ source: FeedSource, headline: String = "Post", summary: String = "", media: [MediaRole] = []
    ) throws -> SupplyCandidate {
        SupplyCandidate(
            stableKey: SupplyStableKey(
                namespace: ConnectorNamespace("test"), scopeKey: "s", objectKeyBytes: Data(headline.utf8)
            ),
            originRecordID: try OriginRecordID(1),
            originRevisionID: try OriginRevisionID(1),
            payloadDigestHex: "00",
            sourceKey: try EditorialSourceKey(catalogIdentity: source.id, canonicalizationVersion: 1),
            providerKey: nil,
            mediaRoles: media,
            headline: headline,
            filterText: headline + "\n" + summary,
            observedAt: Date(),
            sortDate: Date(),
            sortDateIsFallback: false,
            sortDatePolicyVersion: 1
        )
    }
}

/// A live `v2Full` runtime over two stubbed feeds, one English and one Spanish.
@MainActor
final class RunningFixture {
    let english = FeedSource(
        title: "EN", url: "https://feeds.example.test/en.xml", category: "News", language: "en"
    )
    let spanish = FeedSource(
        title: "ES", url: "https://feeds.example.test/es.xml", category: "News", language: "es"
    )
    let full: V2FullRuntime
    let database: RuntimeDatabase
    let repository: PublicationRepository
    private(set) var delivered: [(snapshot: FeedPresentationSnapshot, media: SnapshotMedia)] = []
    private let directory: URL
    private let session: URLSession

    var descriptors: [V2AcquisitionSourceDescriptor] { V2AcquisitionSourceDescriptor.descriptors(for: [spanish, english]) }
    var sources: [String: FeedSource] { [english.id: english, spanish.id: spanish] }

    init(
        plan: ResolvedFeedPlan, englishDate: String = statedDate, spanishDate: String = statedDate
    ) async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-filter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StubURLProtocol.reset()
        StubURLProtocol.answer { request in
            let isEnglish = request.url?.lastPathComponent == "en.xml"
            return (200, ["ETag": "\"v1\""], Data(Self.rss(
                title: isEnglish ? "Example post in English" : "Una noticia de ejemplo en español",
                date: isEnglish ? englishDate : spanishDate
            ).utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)

        database = try RuntimeDatabase(location: RuntimeDatabaseLocation(directory: directory))
        let transport = PolicyEnforcingHTTPTransport(session: session)
        let clock = SystemEditorialClock()
        full = V2FullRuntime(
            database: database,
            acquisition: V2Acquisition(database: database, transport: transport, clock: clock),
            transport: transport,
            assetRoot: directory.appendingPathComponent("assets", isDirectory: true),
            clock: clock
        )
        repository = PublicationRepository(database: database)
        try await open(plan)
    }

    /// Opens the reader's session, and again after a teardown: a relaunch over the same stored page.
    func open(_ plan: ResolvedFeedPlan, onPageOwed: @MainActor () -> Void = {}) async throws {
        await full.start(
            plan: FeedSurfaceContext(
                plan: plan,
                editionID: try EditionID(1)
            ),
            renderEnvironment: MainFeedPresentation.renderEnvironment(),
            userActions: NoUserActions(),
            onPageOwed: onPageOwed,
            onSnapshot: { [weak self] in self?.delivered.append(($0, $1)) }
        )
    }

    /// A story of each source that no page had before.
    func publishNews() {
        StubURLProtocol.answer { request in
            let isEnglish = request.url?.lastPathComponent == "en.xml"
            return (200, ["ETag": "\"v2\""], Data(Self.rss(
                title: isEnglish ? "Another example post in English" : "Otra noticia de ejemplo en español"
            ).utf8))
        }
    }

    func close() {
        StubURLProtocol.reset()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
    }

    nonisolated static let statedDate = "Mon, 15 Sep 2026 10:00:00 GMT"

    nonisolated static func rss(title: String?, audio: String? = nil, date: String = statedDate) -> String {
        let item = title.map {
            """
            <item><title>\($0)</title>
            <link>https://example.test/\($0.count)</link><guid isPermaLink="false">\($0)</guid>
            \(date.isEmpty ? "" : "<pubDate>\(date)</pubDate>")\(audio.map {
                "<enclosure url=\"\($0)\" type=\"audio/mpeg\" length=\"1\"/>"
            } ?? "")</item>
            """
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Channel</title><link>https://example.test/</link>
        <description>A channel</description>\(item ?? "")</channel></rss>
        """
    }
}

private struct NoUserActions: FeedSessionUserActions {
    struct Unused: Error {}
    func setBookmarked(cardID: PublicationCardID, wanted: Bool, operationID: String) async throws -> FeedSessionUserState {
        throw Unused()
    }
    func setRead(cardID: PublicationCardID, operationID: String) async throws -> FeedSessionUserState {
        throw Unused()
    }
}

/// What the pages know of the pictures of stories nobody published yet, down to the network.
final class PicturesOfPagesTests: XCTestCase {
    /// One picture for each address, and the first ones asked may be slow.
    private actor Site: HTTPTransport {
        private(set) var asked: [String] = []
        private let pictures: [String: Data]
        private let delay: Duration
        /// How many of the first answers are failures.
        private var failures: Int

        init(_ pictures: [String: Data], delay: Duration = .zero, failures: Int = 0) {
            self.pictures = pictures
            self.delay = delay
            self.failures = failures
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try XCTUnwrap(request.url)
            asked.append(url.lastPathComponent)
            if delay > .zero { try await Task.sleep(for: delay) }
            if failures > 0 {
                failures -= 1
                throw URLError(.networkConnectionLost)
            }
            let body = pictures[url.lastPathComponent]
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/png"]
            ))
            return (body ?? Data(), response)
        }
    }

    private var directory: URL!
    private var database: RuntimeDatabase!

    override func setUpWithError() throws {
        directory = URL.temporaryDirectory.appending(path: "pictures-\(UUID().uuidString)")
        database = try RuntimeDatabase(location: RuntimeDatabaseLocation(directory: directory.appending(path: "db")))
    }

    override func tearDown() {
        database = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// A strip too thin for Vision, which has no model to run in the simulator: it is measured without it.
    private func picture(_ width: CGFloat, _ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: 8), format: format).pngData {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: width, height: 8))
        }
    }

    /// Stories that say they have the picture of their name.
    private func story(_ name: String) throws -> OriginRevisionID {
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO external_identity (connector_namespace, scope_key, key_kind, external_key, key_digest,
                    identity_confidence, first_observed_at, last_observed_at)
                VALUES ('test', 's', 'object', ?, zeroblob(16), 'high', 1, 1)
                """, arguments: [Data(name.utf8)])
            try db.execute(sql: """
                INSERT INTO origin_record (connector_namespace, scope_key, primary_identity_id, availability,
                    first_observed_at, last_observed_at) VALUES ('test', 's', ?, 'available', 1, 1)
                """, arguments: [db.lastInsertedRowID])
            let record = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO origin_revision (origin_record_id, payload_digest, headline, observed_at, created_at,
                    identity_confidence) VALUES (?, ?, ?, 1, 0, 'high')
                """, arguments: [record, Data(name.utf8), name])
            let revision = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO media_candidate (origin_record_id, origin_revision_id, role, resource_url, position, created_at)
                VALUES (?, ?, 'image', ?, 0, 0)
                """, arguments: [record, revision, "https://site.example/\(name)"])
            return try OriginRevisionID(revision)
        }
    }

    private func pipeline(
        _ site: Site, reads: Bool = true, ahead: @escaping @Sendable () -> Bool = { true }
    ) -> V2MediaPipeline {
        V2MediaPipeline(
            database: database, transport: site, rootDirectory: directory.appending(path: "media"),
            clock: SystemEditorialClock(), readsPictures: { reads }, getsPicturesAhead: ahead
        )
    }

    private func sequence(_ stories: [OriginRevisionID], isOpening: Bool = false) throws -> EditorialSequence {
        EditorialSequence(
            context: try MainFeedPlan.plan(MainFeedPlan.Inputs(scopeKey: "test")).context,
            editorialRevision: try EditorialRevision(
                schemeVersion: EditorialRevision.currentSchemeVersion, digest: String(repeating: "a", count: 64)
            ),
            seed: Data([1]), status: .complete,
            cards: try stories.enumerated().map { index, story in
                let key = SupplyStableKey(
                    namespace: ConnectorNamespace("test"), scopeKey: "s", objectKeyBytes: Data("\(index)".utf8)
                )
                let score = SelectionScore(
                    preferenceBonus: 0, explorationBonus: 0, matchedPreferences: [], isExploration: false
                )
                return PlannedCard(
                    ordinal: index,
                    choice: SelectionChoice(
                        candidate: SupplyCandidate(
                            stableKey: key, originRecordID: try OriginRecordID(story.rawValue), originRevisionID: story,
                            payloadDigestHex: "00",
                            sourceKey: try EditorialSourceKey(catalogIdentity: "s", canonicalizationVersion: 1),
                            providerKey: nil, mediaRoles: [.image], filterText: "", observedAt: .now, sortDate: .now,
                            sortDateIsFallback: false, sortDatePolicyVersion: 1
                        ),
                        score: score, orderKey: SelectionOrderKey(score: score.normalized, sortDate: .now, stableKey: key),
                        clusterKey: key, relaxationReasons: []
                    ),
                    isRepeatOccurrence: false, previousOccurrenceEdition: nil
                )
            },
            counts: EditorialSequenceCounts(
                clustersCollapsed: 0, repetitionsSuppressed: 0, unseenSuppressed: 0, quotaDeferred: 0, quotaAdmitted: 0
            ),
            relaxations: [], isOpening: isOpening
        )
    }

    /// The picture measured for a page is the one its card is published with, and it is downloaded once.
    func testAPictureReadForAPageIsKeptForItsCard() async throws {
        let site = Site(["photo": picture(900, .red), "icon": picture(60, .blue)])
        let media = pipeline(site)
        let photo = try story("photo"), icon = try story("icon"), lost = try story("lost")
        let read = await media.preparer.readPictures(for: [photo, icon, lost], until: .now + .seconds(20))
        XCTAssertEqual(read[photo]?.width, 900)
        XCTAssertNil(read[icon])

        let store = PictureFactsStore(database: database)
        // The icon is noted beside the queue that reads.
        for _ in 0..<100 where try store.pictures(for: [icon]).without.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let known = try store.pictures(for: [photo, icon, lost])
        XCTAssertEqual(known.facts, [photo: try XCTUnwrap(read[photo])], "for the next page, though it was not published")
        XCTAssertEqual(known.without, [icon])

        let plans = await media.preparer.prepareMedia(for: try sequence([photo]), at: .now)
        guard case .prepared(let asset)? = plans.first?.entries.first else { return XCTFail("no picture") }
        XCTAssertEqual(try store.facts(for: [asset.contentDigest])[asset.contentDigest], read[photo])
        let asked = await site.asked
        XCTAssertEqual(asked.count { $0 == "photo" }, 1)
    }

    /// The site takes longer than a page waits. The page goes, and the pictures are there for the next one.
    func testPicturesThatComeLateAreThereForTheNextPage() async throws {
        let names = (0..<7).map { "slow\($0)" }
        let site = Site(
            Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, picture(600 + CGFloat($0) * 10, .green)) }),
            delay: .milliseconds(500)
        )
        let media = pipeline(site)
        let stories = try names.map(story)
        let started = ContinuousClock.now
        let read = await media.preparer.readPictures(for: stories, until: started + .milliseconds(300))
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(450))
        XCTAssertTrue(read.isEmpty)
        let first = await site.asked
        XCTAssertEqual(first.sorted(), Array(names.prefix(4)), "the nearest, several at a time")
        let store = PictureFactsStore(database: database)
        for _ in 0..<500 where try store.pictures(for: stories).facts.count < 7 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try store.pictures(for: stories).facts.count, 7)
        _ = await media.preparer.prepareMedia(for: try sequence(stories), at: .now)
        let asked = await site.asked
        XCTAssertEqual(asked.count, 7)
    }

    /// The page did not wait, and its own cards want pictures that are on their way or still in the queue.
    func testThePicturesOfThePageItselfAreAskedForOnce() async throws {
        let names = (0..<12).map { "own\($0)" }
        let site = Site(
            Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, picture(600 + CGFloat($0) * 10, .green)) }),
            delay: .milliseconds(200)
        )
        let media = pipeline(site)
        let stories = try names.map(story)
        _ = await media.preparer.readPictures(for: stories, until: .now + .milliseconds(60))
        // From the end of the queue, too.
        let plans = await media.preparer.prepareMedia(for: try sequence(stories.reversed()), at: .now)
        XCTAssertEqual(plans.count { if case .prepared? = $0.entries.first { true } else { false } }, 12)
        try await Task.sleep(for: .milliseconds(500))
        let asked = await site.asked
        XCTAssertEqual(asked.sorted(), names.sorted())
    }

    /// A site that fails once may answer the next time.
    func testAFailureIsNotRemembered() async throws {
        let site = Site(["photo": picture(900, .red)], failures: 1)
        let media = pipeline(site)
        let photo = try story("photo")
        let first = await media.preparer.readPictures(for: [photo], until: .now + .seconds(20))
        XCTAssertTrue(first.isEmpty)
        let second = await media.preparer.readPictures(for: [photo], until: .now + .seconds(20))
        XCTAssertEqual(second[photo]?.width, 900)
        let asked = await site.asked
        XCTAssertEqual(asked.count, 2)
    }

    /// The opening gets its own pictures and no other, and they are measured when its pages are made.
    func testTheOpeningGetsOnlyItsOwnPictures() async throws {
        let names = (0..<12).map { "first\($0)" }
        let site = Site(
            Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, picture(600 + CGFloat($0) * 10, .green)) }),
            delay: .milliseconds(100)
        )
        let media = pipeline(site)
        let stories = try names.map(story)
        // Another feed left these in the queue.
        await media.preparer.startReading(Array(stories[5...]))
        let opening = Array(stories[..<5])
        _ = await media.preparer.prepareMedia(for: try sequence(opening, isOpening: true), at: .now)
        await media.preparer.finishReading(until: .now + .seconds(20))
        XCTAssertEqual(try PictureFactsStore(database: database).pictures(for: opening).facts.count, 5)
        try await Task.sleep(for: .milliseconds(300))
        let asked = await site.asked
        XCTAssertEqual(Set(asked), Set(names[..<9]), "the four on their way, and none after them")
        XCTAssertEqual(asked.count, 9)
    }

    private struct Path: PricedPath {
        var isConstrained = false
        var isExpensive = false
    }

    func testPicturesAheadDependOnWhatTheNetworkCosts() async throws {
        let price = NetworkPrice()
        let media = pipeline(Site([:]), ahead: { price.allowsGettingAhead })
        var allowed = await media.preparer.getsPicturesAhead()
        XCTAssertFalse(allowed, "nobody knows yet")
        for (path, expected) in [
            (Path(), true), (Path(isConstrained: true), false), (Path(isExpensive: true), false), (Path(), true),
        ] {
            price.update(path)
            allowed = await media.preparer.getsPicturesAhead()
            XCTAssertEqual(allowed, expected, "\(path)")
        }
    }

    /// Cards have nothing to choose, so nothing is downloaded, measured or written down for them.
    func testAFeedOfCardsReadsNoPicture() async throws {
        let site = Site(["photo": picture(900, .red)])
        let media = pipeline(site, reads: false)
        let photo = try story("photo")
        let read = await media.preparer.readPictures(for: [photo], until: .now + .seconds(5))
        XCTAssertTrue(read.isEmpty)
        var asked = await site.asked
        XCTAssertTrue(asked.isEmpty)
        _ = await media.preparer.prepareMedia(for: try sequence([photo]), at: .now)
        asked = await site.asked
        XCTAssertEqual(asked.count, 1, "the card still has its picture")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM story_picture") }, 0)
        XCTAssertEqual(try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM picture_facts") }, 0)
    }
}
