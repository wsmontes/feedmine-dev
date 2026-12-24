import XCTest
import GRDB
import FeedDomain
import FeedRuntime
import FeedStorage
@testable import feedmine

/// The Main Feed's selection as a plan, and the search: local and online, on the runtime's index.
@MainActor
final class SurfacePlanMigrationTests: XCTestCase {

    private let fixedClock = FixedSurfaceClock(milliseconds: 1_700_000_000_000)

    override func setUp() {
        super.setUp()
        normalizeSharedFilterStateForTests()
    }

    override func tearDown() async throws {
        TaxonomyStore.shared.clearSelection()
        try await super.tearDown()
    }

    // MARK: - Registration

    /// One slow publisher holds up its own group of the online search, not the ones after it.
    func testASlowGroupDoesNotHoldTheRestOfTheSearch() async {
        var finished: [Int] = []
        await FeedStore.sweep([0, 1, 2, 3, 4], lanes: 2) { group in
            if group == 0 { try? await Task.sleep(for: .milliseconds(400)) }
            finished.append(group)
            return true
        }
        XCTAssertEqual(finished, [1, 2, 3, 4, 0])
    }

    /// A search the reader changed or closed starts no further group.
    func testASearchThatEndedStartsNoFurtherGroup() async {
        var started: [Int] = []
        await FeedStore.sweep(Array(0..<10), lanes: 2) { group in
            started.append(group)
            return false
        }
        XCTAssertEqual(started.sorted(), [0, 1])
    }

    // MARK: - The Main Feed's context is the runtime's context

    func testMainFeedContextKeyIsTheResolvedContextSerialized() {
        let loader = FeedLoader(store: .empty())
        let adapters = SurfaceContextAdapters(editionSeed: 1_000, clock: fixedClock)

        let key = MainFeedPresentation.contextKey(for: loader, contexts: adapters)

        XCTAssertEqual(key, adapters.mainFeed(loader: loader).contextKeyText)
        XCTAssertEqual(adapters.mainFeed(loader: loader).plan.context.surface, .main)
        XCTAssertTrue(key.contains("preset=everything"), key)
        XCTAssertTrue(key.contains("box=-"), key)
    }

    // MARK: - The search split (item 2)

    /// A local content search with the online demand switched off is not an acquisition: the store
    /// states the demand it was given and issues none — and the index it answered from is the legacy
    /// `feed_item_fts`, because this launch composes no acquiring runtime.
    ///
    /// Scope, stated so the evidence is not read for more than it is: the *content* half of the legacy
    /// search (which rows the legacy index returns) is pinned by `FeedStoreTests`
    /// (`testUnifiedSearchPrioritizesSourcesThenSavedThenOldLocalContent`); what this test adds is that
    /// the search path takes the online demand as an input, that the input's value is what gates it, and
    /// which index the mode reads. The gate's positive direction — demand on *and* persistent storage
    /// *and* the sweep running — is not reachable from an in-memory store, so it is stated here as a
    /// coverage gap rather than implied by a green run: the app suite cannot demonstrate it until
    /// `FeedStore`'s storage is injectable.
    func testLocalContentSearchIssuesNoOnlineDemand() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://example.com/legacy.xml"
        store.registry.sources = [Self.exampleSource(url: sourceURL)]
        try await Self.insertLegacyItem(
            into: store,
            id: "legacy-row",
            sourceURL: sourceURL,
            title: "A canonical item admitted before any runtime owned acquisition"
        )

        store.search("canonical", includeSources: false, includeContents: true, demandOnlineContent: false)
        await waitUntilSearchSettles(store)

        XCTAssertEqual(
            store.unifiedSearchResults.localItems.map(\.id),
            ["legacy-row"],
            "a launch that composes no acquiring runtime reads the legacy content index"
        )
        XCTAssertFalse(store.activeSearchDemandsOnlineContent)
        XCTAssertEqual(
            store.sourceDemandCounters.demands,
            0,
            "a local content search must not demand a single endpoint"
        )
        XCTAssertEqual(store.sourcesInFlight, 0, "and it must not leave a claim behind")
    }

    /// The same surface with the demand switched on records it, so the difference between "the reader
    /// asked for live content" and "the local index answered" is a readable fact — and it is a fact
    /// about the demand, not about which index answers it: the local read is the same either way.
    func testContentSearchStatesWhetherItDemandsTheNetwork() async throws {
        let store = try FeedStore(inMemory: true)
        store.search("anything", includeSources: false, includeContents: true, demandOnlineContent: true)
        XCTAssertTrue(store.activeSearchDemandsOnlineContent)
        store.search("anything", includeSources: false, includeContents: true, demandOnlineContent: false)
        XCTAssertFalse(store.activeSearchDemandsOnlineContent)
    }

    /// The feed keeps its stories in one database, and the reader's own searches, sources and collections keep
    /// theirs in the other. A search shows what is on the device, so it reads both.
    func testASearchFindsWhatEitherDatabaseHolds() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://example.com/canonical.xml"
        store.registry.sources = [Self.exampleSource(url: sourceURL)]
        try await Self.insertLegacyItem(
            into: store,
            id: "legacy-row",
            sourceURL: sourceURL,
            title: "An earlier search brought this about telescopes"
        )

        let (database, directory) = try Self.canonicalRuntimeDatabase(
            headline: "Canonical headline about telescopes",
            summary: "The admitted summary",
            link: "https://example.com/feed-article",
            sourceKey: sourceURL,
            sourceTitle: "Canonical Source"
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        store.useCanonicalContentSearch(
            CanonicalContentSearch(database: database, registry: store.registry)
        )

        store.search("telescopes", includeSources: false, includeContents: true, demandOnlineContent: false)
        await waitUntilSearchSettles(store)

        let items = store.unifiedSearchResults.localItems
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.contains { $0.id == "legacy-row" })
        let item = try XCTUnwrap(items.first { $0.id != "legacy-row" })
        XCTAssertEqual(item.title, "Canonical headline about telescopes")
        XCTAssertEqual(item.excerpt, "The admitted summary")
        XCTAssertEqual(item.url, "https://example.com/feed-article")
        XCTAssertEqual(item.id, CanonicalContentSearch.canonicalItemIDPrefix + "1")
        XCTAssertEqual(item.sourceURL, sourceURL)
        XCTAssertEqual(item.sourceTitle, "Example Source")
        XCTAssertEqual(item.language, "en")
        XCTAssertFalse(store.activeSearchDemandsOnlineContent)
        XCTAssertEqual(store.sourceDemandCounters.demands, 0)
        XCTAssertEqual(store.sourcesInFlight, 0)
    }

    /// Canonical search is a view of the same durable subject the runtime's card actions update.
    /// A bookmark/read projection therefore has to be visible on the search row without consulting the
    /// legacy content index or rewriting canonical content.
    func testCanonicalSearchAppliesRuntimeUserStateOverlay() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://example.com/canonical.xml"
        store.registry.sources = [Self.exampleSource(url: sourceURL)]
        let (database, directory) = try Self.canonicalRuntimeDatabase(
            headline: "Canonical overlay telescope",
            summary: "Overlay summary",
            link: "https://example.com/overlay",
            sourceKey: sourceURL,
            sourceTitle: "Canonical Source"
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let publishedAt = try database.read { db -> Date in
            let milliseconds = try XCTUnwrap(
                Int64.fetchOne(db, sql: "SELECT authored_at FROM origin_revision WHERE id = 1")
            )
            return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        }
        let subjectID = FeedItem.generateID(
            sourceURL: sourceURL,
            guid: nil,
            link: "https://example.com/overlay",
            title: "Canonical overlay telescope",
            publishedAt: publishedAt
        )
        let projections = UserStateProjectionStore(database: database)
        try projections.apply(
            kind: .bookmark,
            subjectID: subjectID,
            wanted: true,
            operationID: "search-bookmark",
            at: Date()
        )
        try projections.apply(
            kind: .read,
            subjectID: subjectID,
            wanted: true,
            operationID: "search-read",
            at: Date()
        )

        store.useCanonicalContentSearch(
            CanonicalContentSearch(database: database, registry: store.registry)
        )
        store.search("telescope", includeSources: false, includeContents: true, demandOnlineContent: false)
        await waitUntilSearchSettles(store)

        let item = try XCTUnwrap(store.unifiedSearchResults.localItems.first)
        XCTAssertTrue(item.isBookmarked)
        XCTAssertTrue(item.isRead)
        XCTAssertTrue(
            item.id.hasPrefix(CanonicalContentSearch.canonicalItemIDPrefix),
            "overlay does not require manufacturing a legacy alias for a read-only search result"
        )
        XCTAssertEqual(store.sourceDemandCounters.demands, 0, "the overlay is a local read")
    }

    func testASearchShowsWhatItFindsOnline() async throws {
        let transport = RecordingFeedTransport(body: Self.feed(titles: ["Climate report", "Football results"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = [Self.exampleSource(url: "https://example.com/online.xml")]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("online-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try RuntimeDatabase(location: RuntimeDatabaseLocation(directory: directory))
        store.useCanonicalContentSearch(CanonicalContentSearch(database: database, registry: store.registry))

        store.search("climate", includeSources: false, includeContents: true, demandOnlineContent: true)
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.unifiedSearchResults.localItems.map(\.title), ["Climate report"])

        store.search("tennis", includeSources: false, includeContents: true, demandOnlineContent: false)
        await waitUntilSearchSettles(store)
        XCTAssertTrue(store.unifiedSearchResults.localItems.isEmpty, "a finding belongs to the search that made it")
    }

    /// "Madonna" found fifteen videos on the phone and showed none: their channel states no language.
    func testTheLanguageOrdersTheResultsAndHidesNone() async throws {
        let store = try FeedStore(inMemory: true)
        store.activeLanguages = ["pt"]
        let now = Date()
        _ = await store.persistFetchedItems([("en", 0.0), (nil, 60.0), ("pt", 120.0)].enumerated().map { index, story in
            FeedItem(
                id: "story-\(index)", sourceTitle: "Channel", sourceURL: "https://example.com/\(index).xml", category: "",
                title: "Madonna", excerpt: "", url: "https://example.com/story-\(index)", imageURL: nil,
                publishedAt: now.addingTimeInterval(-story.1), language: story.0
            )
        })
        store.search("madonna", demandOnlineContent: false)
        await waitUntilSearchSettles(store)
        let found = store.unifiedSearchResults.localItems.map(\.id)
        XCTAssertEqual(Set(found), ["story-0", "story-1", "story-2"])
        XCTAssertEqual(found.last, "story-0", "the one known to be in another language goes last")
    }

    /// Whatever the sources bring goes below what is listed: a row under the reader's finger never moves.
    func testWhatArrivesOnlineGoesBelowWhatIsListed() async throws {
        let transport = RecordingFeedTransport(body: Self.feed(titles: ["Climate now", "Climate today"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = [Self.exampleSource(url: "https://example.com/online.xml")]
        try await store.db.write { db in
            try db.execute(sql: """
                INSERT INTO feed_item (id, source_url, source_title, region, category, title, excerpt, url,
                    published_at, fetched_at, is_read, language)
                VALUES ('old', 'https://example.com/online.xml', 'Example', 'global', 'News', 'Climate last year', '',
                    'https://example.com/old', 1000000000, ?, 0, 'en')
                """, arguments: [Int(Date().timeIntervalSince1970)])
        }
        store.search("climate", includeSources: false, demandOnlineContent: true)
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.unifiedSearchResults.localItems.map(\.title).first, "Climate last year")
        XCTAssertEqual(store.unifiedSearchResults.localItems.count, 3)
    }

    /// The first sources listed have their posts downloaded while the reader looks at the list.
    func testTheSourcesListedGetTheirPostsReady() async throws {
        let transport = RecordingFeedTransport(body: Self.feed(titles: ["One", "Two"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let podcast = "https://podcast.example.com/feed.xml"
        store.registry.sources = [Self.exampleSource(url: podcast)]
        let catalogue = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalogue-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogue) }
        try Self.writeCatalogue(at: catalogue, title: "NerdCast", feedURL: podcast)
        store.searchEngine.replaceCatalog(at: catalogue)

        store.search("nerd cast", includeContents: false, demandOnlineContent: true)
        await waitUntilSweepEnds(store)

        XCTAssertEqual(store.unifiedSearchResults.sources.map(\.title), ["NerdCast"], "a name written as two words")
        XCTAssertEqual(store.searchSourcePosts[OPMLParser.normalizeURL(podcast)], .ready(2))
        let stored = try await store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM feed_item") }
        XCTAssertEqual(stored, 2)
    }

    /// A followed term also gathers what only the feed has downloaded.
    func testAFollowedTermGathersTheFeedsStories() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://example.com/canonical.xml"
        store.registry.sources = [Self.exampleSource(url: sourceURL)]
        let (database, directory) = try Self.canonicalRuntimeDatabase(
            headline: "Clint Eastwood dies", summary: "The director", link: "https://example.com/clint",
            sourceKey: sourceURL, sourceTitle: "Canonical Source"
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        store.useCanonicalContentSearch(CanonicalContentSearch(database: database, registry: store.registry))

        let followed = try await store.createSmartFeed(
            name: "Clint", query: "clint eastwood", includeSources: true, includeContents: true
        )
        let items = try await store.smartFeedStore.cachedItems(smartFeedID: followed.id)
        XCTAssertEqual(items.map(\.title), ["Clint Eastwood dies"])
        XCTAssertFalse(items[0].id.hasPrefix(CanonicalContentSearch.canonicalItemIDPrefix))
    }

    /// The source called exactly what was typed leads, whatever the catalogue's own ranking says.
    func testTheSourceCalledExactlyThatComesFirst() async throws {
        let store = try FeedStore(inMemory: true)
        store.search("Madonna", includeContents: false, demandOnlineContent: false)
        await waitUntilSearchSettles(store)
        let titles = store.unifiedSearchResults.sources.map(\.title)
        XCTAssertGreaterThan(titles.count, 1)
        XCTAssertEqual(titles.first, "Madonna", "\(titles)")
    }

    /// "Music" opened with podcasts that stopped years ago. They stay in the list, after the ones still going.
    func testTheSourcesThatStoppedComeAfterTheOnesStillGoing() async throws {
        let store = try FeedStore(inMemory: true)
        let catalogue = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalogue-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogue) }
        try Self.writeCatalogue(at: catalogue, title: "Music", feedURL: "https://example.com/exact.xml", activity: "dormant")
        try Self.writeCatalogue(at: catalogue, id: 2, title: "Music Talk", feedURL: "https://example.com/old.xml", activity: "dormant")
        try Self.writeCatalogue(at: catalogue, id: 3, title: "The Good Old Music Programme", feedURL: "https://example.com/new.xml")
        store.searchEngine.replaceCatalog(at: catalogue)
        store.search("music", includeContents: false, demandOnlineContent: false)
        await waitUntilSearchSettles(store)
        XCTAssertEqual(
            store.unifiedSearchResults.sources.map(\.title), ["Music", "The Good Old Music Programme", "Music Talk"]
        )
    }

    /// Four abandoned blogs are called just "Music". A name several share is a word, and does not lead by itself.
    func testANameThatSeveralShareDoesNotLead() async throws {
        let store = try FeedStore(inMemory: true)
        let catalogue = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalogue-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogue) }
        for id in 1...3 {
            try Self.writeCatalogue(
                at: catalogue, id: id, title: "Music", feedURL: "https://example.com/\(id).xml", activity: "dormant"
            )
        }
        try Self.writeCatalogue(at: catalogue, id: 4, title: "Music Talk", feedURL: "https://example.com/new.xml")
        store.searchEngine.replaceCatalog(at: catalogue)
        store.search("music", includeContents: false, demandOnlineContent: false)
        await waitUntilSearchSettles(store)
        XCTAssertEqual(store.unifiedSearchResults.sources.map(\.title), ["Music Talk", "Music", "Music", "Music"])
    }

    /// A site that refuses one source after another is refusing the search: the rest of its sources are not asked.
    func testASearchDoesNotInsistOnASiteThatRefuses() async throws {
        let transport = RecordingFeedTransport()
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = (0..<150).map {
            Self.exampleSource(url: "https://www.youtube.com/feeds/videos.xml?channel_id=UC\($0)")
        }
        store.search("climate", includeSources: false, includeContents: true, demandOnlineContent: true)
        await waitUntilSweepEnds(store)
        let asked = await transport.requestedURLs().filter { $0.contains("youtube.com") }
        XCTAssertGreaterThanOrEqual(asked.count, 8)
        XCTAssertLessThan(asked.count, 40, "24 are on their way at once, and no more follow")
    }

    /// The first ones listed are worth waiting for; one that does not answer must not hold up the other hundreds.
    func testOnlyTheFirstSourcesOfASearchAreWaitedForAtLength() async throws {
        let patient = RecordingFeedTransport(body: Self.feed(titles: ["One"]))
        let quick = RecordingFeedTransport(body: Self.feed(titles: ["Two"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: patient, starterTransport: quick))
        let podcast = "https://podcast.example.com/feed.xml", newspaper = "https://example.com/news.xml"
        store.registry.sources = [Self.exampleSource(url: podcast), Self.exampleSource(url: newspaper)]
        let catalogue = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalogue-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogue) }
        try Self.writeCatalogue(at: catalogue, title: "NerdCast", feedURL: podcast)
        store.searchEngine.replaceCatalog(at: catalogue)
        store.search("nerd cast", includeContents: true, demandOnlineContent: true)
        await waitUntilSweepEnds(store)
        let waited = await patient.requestedURLs(), notWaited = await quick.requestedURLs()
        XCTAssertEqual(waited, [podcast])
        XCTAssertEqual(notWaited, [newspaper])
    }

    /// A search fills the feed with the newspapers it asked, and not with the sources about its term.
    func testTheSourcesAboutTheTermDoNotFillTheFeed() async throws {
        let transport = RecordingFeedTransport(body: Self.feed(titles: ["One", "Two"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let podcast = "https://podcast.example.com/feed.xml", newspaper = "https://example.com/news.xml"
        store.registry.sources = [Self.exampleSource(url: podcast), Self.exampleSource(url: newspaper)]
        let catalogue = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalogue-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogue) }
        try Self.writeCatalogue(at: catalogue, title: "NerdCast", feedURL: podcast)
        store.searchEngine.replaceCatalog(at: catalogue)
        let (answers, told) = AsyncStream.makeStream(of: FeedAnswer.self)
        await store.fetcher.reportAnswers { told.yield($0) }

        store.search("nerd cast", includeContents: true, demandOnlineContent: true)
        await waitUntilSweepEnds(store)

        told.finish()
        var given: [String] = []
        for await answer in answers { given.append(answer.source.url) }
        XCTAssertEqual(given, [newspaper])
        XCTAssertEqual(store.searchSourcePosts[OPMLParser.normalizeURL(podcast)], .ready(2), "the search has them")
    }

    func testASearchMatchesWholeWords() {
        func finds(_ query: String, in text: String) -> Bool { SearchExpression(legacyQuery: query).matchesWords(text) }
        XCTAssertFalse(finds("nerd cast", in: "A nerd at the Flow Podcast"))
        XCTAssertTrue(finds("eleição", in: "A ELEICAO, enfim"))
        XCTAssertTrue(finds("\"Clint Eastwood\"", in: "Farewell, Clint Eastwood!"))
        XCTAssertFalse(finds("madonna -concert", in: "Madonna: the concert"))
        XCTAssertTrue(finds("東京", in: "今日の東京の天気"))
        XCTAssertTrue(finds("마돈나", in: "마돈나가 서울에 왔다"))
        XCTAssertTrue(finds("ירושלים", in: "הלילה בירושלים"))
        XCTAssertTrue(finds("မြန်မာ", in: "သည်မြန်မာနိုင်ငံ"))
        XCTAssertTrue(finds("🎄", in: "Feliz 🎄 a todos"))
        XCTAssertFalse(finds("мир", in: "Владимир"))
    }

    /// Followed before anything about it was downloaded, a term asks its sources instead of saying there is nothing.
    func testAFollowedTermWithNothingYetAsksItsSources() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }
        let transport = RecordingFeedTransport(body: Self.feed(titles: ["One", "Two"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = [FeedSource(
            title: "NerdCast", url: "https://podcast.example.com/feed.xml", category: "Podcasts", region: "global",
            mediaKind: .audio, language: "pt"
        ), FeedSource(
            title: "Prof. Mick", url: "https://podcast.example.com/micknerd.xml", category: "Podcasts", region: "global",
            mediaKind: .audio, language: "en"
        )]
        let followed = try await store.createSmartFeed(
            name: "nerd cast", query: "nerd cast", includeSources: true, includeContents: true
        )
        XCTAssertEqual(followed.cachedItemCount, 0)

        store.setPreset(.smartFeed(smartFeedID: followed.id, smartFeedName: followed.name))
        let deadline = Date().addingTimeInterval(20)
        while store.visibleItems.isEmpty, Date() < deadline {
            XCTAssertEqual(store.loadingState, .refreshing)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            Set(store.visibleItems.map(\.sourceURL)), ["https://podcast.example.com/feed.xml"],
            "NerdCast answers to nerd cast, and micknerd does not"
        )
        let searched = await store.sourcesEligibleForActiveSearch()
        XCTAssertEqual(searched.count, 2, "a search from inside the term still asks every source")
    }

    /// "Madonna" brought every post of a Catholic publisher, a university and a podcast that had once spoken of her.
    func testAFollowedTermHoldsWhatIsAboutIt() async throws {
        func source(_ title: String, _ about: String = "", tags: [String] = []) -> FeedSource {
            FeedSource(
                title: title, url: "https://\(title.filter(\.isLetter).lowercased()).example.com/feed", category: "",
                region: "global", mediaKind: .text, language: "en", sourceDescription: about, tags: tags
            )
        }
        let about = [source("Madonna"), source("Madonna Covers", tags: ["Madonna", "design"])]
        let mentioning = [
            source("88 Podcast", "Albums from Radiohead and Madonna to Dr. Dre"),
            source("Panama Blog", tags: ["madonna"]),
            source("Madonna House", tags: ["catholic"]),
        ]
        let store = try FeedStore(inMemory: true)
        store.registry.sources = about + mentioning
        _ = await store.persistFetchedItems((about + mentioning).flatMap { source in
            ["Unrelated", "Madonna sings"].map { title in
                FeedItem(
                    id: source.title + title, sourceTitle: source.title, sourceURL: source.url, category: "",
                    title: title, excerpt: "", url: source.url + "/" + title.filter(\.isLetter), imageURL: nil,
                    publishedAt: Date(), language: "en"
                )
            }
        })
        let everything = Set((about + mentioning).map { $0.title + "Madonna sings" })
        let expected = everything.union(about.map { $0.title + "Unrelated" })

        let followed = try await store.createSmartFeed(
            name: "Madonna", query: "madonna", includeSources: true, includeContents: true
        )
        var held = try await store.smartFeedStore.cachedItems(smartFeedID: followed.id)
        XCTAssertEqual(Set(held.map(\.id)), expected)

        // One followed before this rule still holds the others, and loses them when it is opened.
        try await store.smartFeedStore.cache(itemIDs: ["Panama BlogUnrelated"], for: followed.id)
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }
        store.setPreset(.smartFeed(smartFeedID: followed.id, smartFeedName: followed.name))
        let deadline = Date().addingTimeInterval(10)
        repeat {
            try await Task.sleep(for: .milliseconds(20))
            held = try await store.smartFeedStore.cachedItems(smartFeedID: followed.id)
        } while Set(held.map(\.id)) != expected && Date() < deadline
        XCTAssertEqual(Set(held.map(\.id)), expected)

        // Whoever searches among the sources alone follows the sources.
        let sourcesOnly = try await store.createSmartFeed(
            name: "Sources", query: "madonna", includeSources: true, includeContents: false
        )
        held = try await store.smartFeedStore.cachedItems(smartFeedID: sourcesOnly.id)
        XCTAssertTrue(held.contains { $0.id == "Panama BlogUnrelated" })
    }

    /// A fan's blog posted 25 times in a day and was the whole page. The newest still leads.
    func testAFollowedTermDoesNotShowOneSourceAfterAnother() async throws {
        let store = try FeedStore(inMemory: true)
        let now = Date()
        _ = await store.persistFetchedItems(["a", "a", "a", "a", "b", "c", "b"].enumerated().map { index, source in
            FeedItem(
                id: "\(index)", sourceTitle: source, sourceURL: "https://\(source).example.com/feed", category: "",
                title: "Madonna \(index)", excerpt: "", url: "https://example.com/\(index)", imageURL: nil,
                publishedAt: now.addingTimeInterval(Double(-index) * 60), language: "en"
            )
        })
        let followed = try await store.createSmartFeed(
            name: "Madonna", query: "madonna", includeSources: true, includeContents: true
        )
        let held = try await store.smartFeedStore.cachedItems(smartFeedID: followed.id)
        XCTAssertEqual(held.map(\.id), ["0", "4", "5", "1", "6", "2", "3"])
    }

    /// The word on everyone's lips is in the newspapers first.
    func testASearchAsksTheReadersNewspapersBeforeTheRest() {
        func source(_ name: String, language: String, nature: String, activity: String) -> FeedSource {
            FeedSource(title: name, url: "https://\(name).example.com/feed", category: "", region: "global",
                       mediaKind: .text, language: language, nature: nature, activity: activity)
        }
        let blog = source("blog", language: "pt", nature: "evergreen", activity: "prolific")
        let foreign = source("times", language: "en", nature: "current-sensitive", activity: "prolific")
        let paper = source("folha", language: "pt", nature: "current-sensitive", activity: "prolific")
        let known = source("known", language: "pt", nature: "evergreen", activity: "active")
        let subject = source("subject", language: "en", nature: "evergreen", activity: "active")
        let order = FeedStore.searchOrder(
            listed: [], onSubject: [subject], gaveResults: [known.id], eligible: [blog, foreign, paper, known],
            languages: ["pt"], lastFetched: [:]
        )
        XCTAssertEqual(order.map(\.title), ["subject", "known", "folha", "times", "blog"])
    }

    /// Nothing in the first 200 sources: it goes on by itself, stops where it finds, and goes on again when asked.
    func testASearchGoesOnUntilItFindsAndThenWhenAsked() async throws {
        let sources = (0..<900).map { Self.exampleSource(url: "https://s\($0).example.com/feed.xml") }
        let transport = SearchTransport(findingOnRequests: [450, 700])
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = sources

        store.search("zyxwvut", includeSources: false, demandOnlineContent: true)
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.searchScannedSourceCount, 600, "in groups of 200, and no further than where it found")
        XCTAssertEqual(store.unifiedSearchResults.localItems.count, 1)
        XCTAssertTrue(store.searchCanContinue)
        let stored = try await store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM feed_item WHERE title = 'Weather'") }
        XCTAssertEqual(stored, 599, "all that is read is stored, whether or not it was looked for")

        store.continueSearch()
        XCTAssertFalse(store.searchScanCompleted)
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.searchScannedSourceCount, 800)
        XCTAssertEqual(store.unifiedSearchResults.localItems.count, 2)

        store.continueSearch()
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.searchScannedSourceCount, 900)
        XCTAssertFalse(store.searchCanContinue, "there is no one left to ask")
        let asked = await transport.asked
        XCTAssertEqual(asked.count, 900)
        XCTAssertEqual(Set(asked).count, 900, "no one is asked twice")
    }

    /// A search that goes far brings more in a day than the launch cleanup used to take out in a month.
    func testTheStoreLetsGoOfWhatIsOldAndOfWhatDoesNotFit() async throws {
        let store = try FeedStore(inMemory: true)
        let now = Date()
        _ = await store.persistFetchedItems((0..<1_300).map { index in
            FeedItem(
                id: "\(index)", sourceTitle: "s", sourceURL: "https://s\(index % 40).example.com/feed", category: "",
                title: index == 1_299 ? "Madonna" : "Weather", excerpt: "", url: "https://example.com/\(index)",
                imageURL: nil, publishedAt: now.addingTimeInterval(Double(-index) * 60), language: "en"
            )
        })
        _ = try await store.createSmartFeed(name: "Madonna", query: "madonna", includeSources: true, includeContents: true)
        try await store.db.write { db in
            try db.execute(sql: "UPDATE feed_item SET fetched_at = 1 WHERE CAST(id AS INTEGER) < 600")
        }
        await store.performLightExpurgo(keepingAtMost: 100)
        let kept = try await store.db.read { db in
            try Int.fetchAll(db, sql: "SELECT CAST(id AS INTEGER) FROM feed_item ORDER BY 1")
        }
        XCTAssertEqual(kept, Array(600..<699) + [1_299], "the newest, and what a followed term holds")
    }

    /// The reader's own filters decide what stays: a page they come back to is not the one that empties.
    func testTheStoreKeepsWhatTheReadersFiltersShow() async throws {
        let before = Settings.usedFilters
        defer { Settings.usedFilters = before }
        let now = Date()
        let japanese = UsedFilter(languages: ["ja"]), podcasts = UsedFilter(contentType: FeedLoader.ContentType.audio.rawValue)
        var used = UsedFilter.noting(podcasts, in: [], at: now.addingTimeInterval(-60 * 86_400))
        used = UsedFilter.noting(japanese, in: used, at: now.addingTimeInterval(-86_400))
        used = UsedFilter.noting(japanese, in: used, at: now)
        used = UsedFilter.noting(japanese, in: used, at: now)
        XCTAssertEqual(used.map(\.days), [2, 1], "twice in a day is one day")
        XCTAssertEqual(UsedFilter.noting(UsedFilter(), in: used, at: now), used, "no filter is not a preference")
        Settings.usedFilters = used

        let store = try FeedStore(inMemory: true)
        func source(_ name: String, _ language: String, _ kind: MediaKind = .text) -> FeedSource {
            FeedSource(title: name, url: "https://\(name).example.com/feed", category: "", region: "global",
                       mediaKind: kind, language: language)
        }
        let sources = [source("ja", "ja"), source("audio", "en", .audio), source("other", "en"), source("saved", "en")]
        store.registry.sources = sources
        _ = await store.persistFetchedItems(sources.enumerated().flatMap { place, source in
            (0..<10).map { index in
                FeedItem(
                    id: "\(source.title)-\(index)", sourceTitle: source.title, sourceURL: source.url, category: "",
                    title: "Post", excerpt: "", url: source.url + "/\(index)", imageURL: nil,
                    // The ones the reader's filters show are the oldest here.
                    publishedAt: now.addingTimeInterval(Double(place * 100 - index) * 60 - 86_400), language: source.language
                )
            }
        })
        try await store.toggleBookmark(itemID: "saved-9")
        func kept() async throws -> [String] {
            try await store.db.read { try String.fetchAll($0, sql: "SELECT id FROM feed_item") }
        }
        await store.performLightExpurgo(keepingAtMost: 16)
        let first = try await kept()
        XCTAssertEqual(first.filter { $0.hasPrefix("ja-") }.count, 10, "used today, and on two days")
        XCTAssertEqual(first.filter { $0.hasPrefix("audio-") }.sorted(), (0..<5).map { "audio-\($0)" }, "used once, long ago")
        XCTAssertEqual(first.count, 16)
        XCTAssertTrue(first.contains("saved-9"), "what is saved never leaves")

        try await store.db.write { try $0.execute(sql: "UPDATE feed_item SET fetched_at = fetched_at - 40 * 86400") }
        await store.performLightExpurgo()
        let later = try await kept()
        XCTAssertEqual(Set(later), Set(first), "forty days later the reader's filters still have their posts")
    }

    /// Without an answer from anyone there is no network, and thousands more would say the same.
    func testASearchNobodyAnswersDoesNotGoOnByItself() async throws {
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: RecordingFeedTransport()))
        store.registry.sources = (0..<500).map { Self.exampleSource(url: "https://s\($0).example.com/feed.xml") }
        store.search("zyxwvut", includeSources: false, demandOnlineContent: true)
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.searchScannedSourceCount, 200)
        XCTAssertTrue(store.searchCanContinue)
    }

    /// Stopped halfway, it can be taken up again, and whoever had not answered is asked again.
    func testASearchIsStoppedAndTakenUpAgain() async throws {
        let transport = SearchTransport(findingOnRequests: [])
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = (0..<600).map { Self.exampleSource(url: "https://s\($0).example.com/feed.xml") }
        store.search("zyxwvut", includeSources: false, demandOnlineContent: true)
        let deadline = Date().addingTimeInterval(20)
        while store.searchScannedSourceCount < 230, Date() < deadline { await Task.yield() }
        store.stopSearch()
        let checked = store.searchScannedSourceCount
        XCTAssertFalse(store.isSearchScanning)
        XCTAssertTrue(store.searchScanCompleted)
        XCTAssertTrue(store.searchCanContinue)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.searchScannedSourceCount, checked, "stopped is stopped")
        store.continueSearch()
        await waitUntilSweepEnds(store)
        XCTAssertEqual(store.searchScannedSourceCount, 600)
    }

    func testWordsAreSeparateAndQuotesKeepAPhrase() {
        let expression = SearchExpression(terms: SearchExpression.words(of: "“Clint Eastwood” morreu -filme"))
        XCTAssertEqual(expression.requiredTerms, ["Clint Eastwood", "morreu"])
        XCTAssertEqual(expression.excludedTerms, ["filme"])
        XCTAssertEqual(SearchExpression(legacyQuery: expression.displayQuery), expression)
    }

    /// With thousands of sources to ask, the ones about the subject go first, whether or not the reader
    /// also wants to see them listed.
    func testAnOnlineSearchAsksTheSourcesOnTheSubjectFirst() async throws {
        let transport = RecordingFeedTransport(body: Self.feed(titles: ["Anything"]))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let subject = "https://subject.example.com/feed.xml"
        store.registry.sources = (0..<200).map { Self.exampleSource(url: "https://other\($0).example.com/feed.xml") }
            + [Self.exampleSource(url: subject)]
        let catalogue = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalogue-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogue) }
        try Self.writeCatalogue(at: catalogue, title: "Climate Desk", feedURL: subject)
        store.searchEngine.replaceCatalog(at: catalogue)

        store.search("climate", includeSources: false, includeContents: true, demandOnlineContent: true)
        await waitUntilSweepEnds(store)

        let requested = await transport.requestedURLs()
        let position = try XCTUnwrap(requested.firstIndex(of: subject))
        XCTAssertLessThan(position, 64, "asked in the first round, not after the other 200")
        XCTAssertTrue(store.unifiedSearchResults.sources.isEmpty, "and not listed when the reader did not ask")
    }

    private func waitUntilSweepEnds(_ store: FeedStore, timeout: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !store.searchScanCompleted, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(store.searchScanCompleted, "the sweep ended")
    }

    private static func feed(titles: [String]) -> String {
        let formatter = ISO8601DateFormatter()
        let entries = titles.enumerated().map { index, title in
            """
            <entry><id>urn:\(index)</id><title>\(title)</title>
            <link href="https://example.com/article-\(index)"/>
            <updated>\(formatter.string(from: Date().addingTimeInterval(-3600)))</updated>
            <summary>A summary</summary></entry>
            """
        }
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Example</title><id>urn:feed</id>\(entries.joined())</feed>
            """
    }

    /// A catalogue of one source, in the shape the source search reads.
    private static func writeCatalogue(
        at url: URL, id: Int = 1, title: String, feedURL: String, activity: String = "active"
    ) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS catalog_source (id INTEGER PRIMARY KEY, title TEXT, request_url TEXT, site_url TEXT,
                    display_host TEXT, media_kind TEXT, language TEXT, description TEXT, tags TEXT, nature TEXT,
                    activity TEXT, quality_score REAL, default_enabled INTEGER);
                CREATE VIRTUAL TABLE IF NOT EXISTS catalog_source_fts USING fts5(title, a, b, c, d, e, f);
                """)
            try db.execute(
                sql: """
                    INSERT INTO catalog_source VALUES
                        (?, ?, ?, NULL, 'example.com', 'text', 'en', NULL, '', NULL, ?, 1, 1)
                    """,
                arguments: [id, title, feedURL, activity]
            )
            try db.execute(sql: "INSERT INTO catalog_source_fts (rowid, title) VALUES (?, ?)", arguments: [id, title])
        }
        try queue.close()
    }

    // MARK: - Helpers

    private func waitUntilSearchSettles(_ store: FeedStore, timeout: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeout)
        while store.isSearchLoading, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Search fixtures

    /// One catalogue source the registry knows, so a result's source filters and metadata resolve.
    private static func exampleSource(url: String) -> FeedSource {
        FeedSource(
            title: "Example Source",
            url: url,
            category: "News",
            region: "global",
            mediaKind: .text,
            language: "en"
        )
    }

    /// One legacy content row, in the shape `SearchEngine`'s legacy read hydrates.
    private static func insertLegacyItem(
        into store: FeedStore,
        id: String,
        sourceURL: String,
        title: String
    ) async throws {
        let now = Int(Date().timeIntervalSince1970)
        try await store.db.write { db in
            try db.execute(sql: """
                INSERT INTO feed_item
                    (id, source_url, source_title, region, category, title, excerpt, url,
                     published_at, fetched_at, is_read, language)
                VALUES (?, ?, 'Example Source', 'global', 'News', ?,
                        'an excerpt the legacy index searched', 'https://example.com/article',
                        ?, ?, 0, 'en')
                """, arguments: [id, sourceURL, title, now, now])
        }
    }

    /// A real runtime database with one admitted record, written in the shape Admission writes: the
    /// current revision's `search_projection` is the index row, its payload is what a result renders
    /// from, and the source it is a member of carries the catalogue key the app resolves a source by.
    private static func canonicalRuntimeDatabase(
        headline: String,
        summary: String,
        link: String,
        sourceKey: String,
        sourceTitle: String
    ) throws -> (database: RuntimeDatabase, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("canonical-search-\(UUID().uuidString)", isDirectory: true)
        let database = try RuntimeDatabase(location: RuntimeDatabaseLocation(directory: directory))
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let projection = [headline, summary].joined(separator: "\n")
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO external_identity
                    (id, connector_namespace, scope_key, key_kind, external_key, key_digest,
                     first_observed_at, last_observed_at)
                VALUES (1, 'connector.test', 'scope', 'object', x'01', x'02', ?, ?)
                """, arguments: [now, now])
            try db.execute(sql: """
                INSERT INTO origin_record
                    (id, connector_namespace, scope_key, primary_identity_id,
                     first_observed_at, last_observed_at)
                VALUES (1, 'connector.test', 'scope', 1, ?, ?)
                """, arguments: [now, now])
            try db.execute(sql: """
                INSERT INTO origin_revision
                    (id, origin_record_id, payload_digest, headline, summary, primary_link,
                     authored_at, observed_at, search_projection, created_at)
                VALUES (1, 1, x'03', ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [headline, summary, link, now, now, projection, now])
            try db.execute(sql: "UPDATE origin_record SET current_revision_id = 1 WHERE id = 1")
            try db.execute(sql: """
                INSERT INTO source
                    (id, editorial_key, canonicalization_version, display_title, created_at)
                VALUES (1, ?, 1, ?, ?)
                """, arguments: [sourceKey, sourceTitle, now])
            try db.execute(sql: """
                INSERT INTO source_membership
                    (origin_record_id, source_id, membership_kind, first_observed_at, last_observed_at)
                VALUES (1, 1, 'editorial', ?, ?)
                """, arguments: [now, now])
            try db.execute(
                sql: "INSERT INTO origin_search (rowid, projection) VALUES (1, ?)",
                arguments: [projection]
            )
        }
        return (database, directory)
    }
}

/// A clock a test states, so a resolved plan is reproducible.
struct FixedSurfaceClock: EditorialClock {
    let milliseconds: Int64
    var now: Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }
}

/// Every source answers with the weather, and the named requests with what is looked for.
private actor SearchTransport: FeedHTTPTransport {
    private(set) var asked: [String] = []
    private let findings: Set<Int>

    init(findingOnRequests findings: Set<Int>) { self.findings = findings }

    func fetch(_ source: FeedSource, validators: HTTPValidators) async -> FetchHTTPResult {
        asked.append(source.url)
        let title = findings.contains(asked.count) ? "Zyxwvut sings" : "Weather"
        let data = Data("""
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Feed</title>
            <entry><id>\(source.url)#1</id><title>\(title)</title><link href="\(source.url)/1"/>
            <updated>\(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)))</updated></entry></feed>
            """.utf8)
        return FetchHTTPResult(
            data: data, outcome: .success(data), updatedValidators: validators, canonicalURL: source.url
        )
    }
}
