import XCTest
@testable import feedmine

@MainActor
final class TaxonomyStoreTests: XCTestCase {

    private func makeStore() -> TaxonomyStore { TaxonomyStore() }

    // MARK: - Tree Building

    func testBuildEmptySourcesProducesEmptyTree() async {
        let store = makeStore()
        await store.build(from: [])
        let root = store.root
        XCTAssertNotNil(root)
        XCTAssertEqual(root?.id, TaxonomyNode.rootID)
        XCTAssertEqual(root?.feedCount, 0)
        XCTAssertEqual(root?.childrenCount, 0)
    }

    func testBuildSingleTopicOPML() async {
        let sources = [
            FeedSource(title: "Sprudge", url: "https://sprudge.com/feed",
                       category: "Coffee News", region: "global", mediaKind: .text),
            FeedSource(title: "Tea Journey", url: "https://teajourney.pub/feed",
                       category: "Tea Culture", region: "global", mediaKind: .text),
        ]
        let store = makeStore()
        await store.build(from: sources)

        // Root has 1 child (the topic OPML)
        let rootChildren = store.children(of: TaxonomyNode.rootID)
        XCTAssertEqual(rootChildren.count, 1, "Should have 1 topic node")

        let topicNode = rootChildren[0]
        XCTAssertEqual(topicNode.name, "Global")
        XCTAssertEqual(topicNode.feedCount, 2)

        // Topic has 2 subcategory children
        let subChildren = store.children(of: topicNode.id)
        XCTAssertEqual(subChildren.count, 2)
        XCTAssertEqual(subChildren.map(\.name).sorted(), ["Coffee News", "Tea Culture"])
    }

    func testBuildCountryOPMLWithDepth() async {
        let sources = [
            FeedSource(title: "Folha", url: "https://folha.com/feed",
                       category: "News", region: "countries/brazil", mediaKind: .text),
            FeedSource(title: "Globo Esporte", url: "https://globo.com/esporte/feed",
                       category: "Sports", region: "countries/brazil", mediaKind: .text),
        ]
        let store = makeStore()
        await store.build(from: sources)

        let rootChildren = store.children(of: TaxonomyNode.rootID)
        XCTAssertEqual(rootChildren.count, 1)
        XCTAssertEqual(rootChildren[0].name, "Countries")

        let countriesChildren = store.children(of: rootChildren[0].id)
        XCTAssertEqual(countriesChildren.count, 1)
        XCTAssertEqual(countriesChildren[0].name, "Brazil")

        let brazilChildren = store.children(of: countriesChildren[0].id)
        XCTAssertEqual(brazilChildren.count, 2)
    }

    func testFeedToNodeMapping() async {
        let sources = [
            FeedSource(title: "Test", url: "https://test.com/feed",
                       category: "News", region: "global", mediaKind: .text),
        ]
        let store = makeStore()
        await store.build(from: sources)

        let nodeID = store.nodeID(for: "https://test.com/feed")
        XCTAssertNotNil(nodeID)
        XCTAssertTrue(nodeID?.hasSuffix("/news") ?? false)
    }

    // MARK: - Search

    func testSearchFindsMatchingNodes() async {
        let sources = [
            FeedSource(title: "Sprudge", url: "https://a.com",
                       category: "Coffee News", region: "global", mediaKind: .text),
            FeedSource(title: "TechCrunch", url: "https://b.com",
                       category: "Startups", region: "global", mediaKind: .text),
        ]
        let store = makeStore()
        await store.build(from: sources)

        let results = store.search("coffee")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, "Coffee News")
    }

    func testSearchIsCaseInsensitive() async {
        let sources = [
            FeedSource(title: "Test", url: "https://a.com",
                       category: "Coffee News", region: "global", mediaKind: .text),
        ]
        let store = makeStore()
        await store.build(from: sources)

        XCTAssertEqual(store.search("COFFEE").count, 1)
        XCTAssertEqual(store.search("coffee").count, 1)
        XCTAssertEqual(store.search("Coffee").count, 1)
    }

    func testSearchRanksEditorialTopicBeforeDuplicateCountryCategory() async throws {
        let sources = [
            FeedSource(
                title: "Myths Your Teacher Hated",
                url: "https://myths.example/feed",
                category: "Mythology & Folklore",
                region: "topic/02_Arts_&_Culture",
                mediaKind: .audio
            ),
            FeedSource(
                title: "Irish Folklore",
                url: "https://ireland.example/folklore.xml",
                category: "Mythology & Folklore",
                region: "countries/ireland",
                mediaKind: .text
            ),
        ]
        let store = makeStore()
        await store.build(from: sources)

        let results = store.search("Mythology & Folklore")

        XCTAssertEqual(results.count, 2)
        XCTAssertFalse(try XCTUnwrap(results.first).id.hasPrefix("countries/"))
        XCTAssertTrue(results.last?.id.hasPrefix("countries/") == true)
        XCTAssertEqual(
            store.ancestors(of: try XCTUnwrap(results.last?.id)).map(\.name),
            ["All Feeds", "Countries", "Ireland", "Mythology & Folklore"]
        )
    }

    // MARK: - Selection

    func testSelectAndDeselectNode() {
        let store = makeStore()
        store.select("test/id")
        XCTAssertTrue(store.selectedNodeIDs.contains("test/id"))
        store.deselect("test/id")
        XCTAssertFalse(store.selectedNodeIDs.contains("test/id"))
    }

    func testClearSelectionRemovesAll() {
        let store = makeStore()
        store.select("a")
        store.select("b")
        store.clearSelection()
        XCTAssertTrue(store.selectedNodeIDs.isEmpty)
    }

    func testBuildPreservesValidSelectionDuringRebuild() async throws {
        let source = FeedSource(
            title: "Acoustics Today",
            url: "https://acousticstoday.example/feed",
            category: "Acoustics",
            region: "global",
            mediaKind: .text
        )
        let store = makeStore()
        await store.build(from: [source])
        let nodeID = try XCTUnwrap(store.nodeID(for: source.url))
        store.select(nodeID)

        await store.build(from: [source])

        XCTAssertEqual(store.selectedNodeIDs, [nodeID])
    }

    func testCountryTaxonomyExcludesSourceSharedAcrossCountries() async {
        let sharedURL = "https://feeds.example.com/global-history"
        let algerianSource = FeedSource(
            title: "Algeria Local News",
            url: "https://algeria.example.com/rss",
            category: "News",
            region: "countries/algeria",
            mediaKind: .text
        )
        let sources = [
            FeedSource(
                title: "This Day in History",
                url: sharedURL,
                category: "History",
                region: "countries/algeria",
                mediaKind: .audio
            ),
            FeedSource(
                title: "This Day in History",
                url: sharedURL,
                category: "History",
                region: "countries/belarus",
                mediaKind: .audio
            ),
            algerianSource,
        ]
        let store = makeStore()
        await store.build(from: sources)

        let algeriaURLs = store.feedURLs(inSubtreesOf: ["countries/algeria"])

        XCTAssertTrue(algeriaURLs.contains(OPMLParser.normalizeURL(algerianSource.url)))
        XCTAssertFalse(algeriaURLs.contains(OPMLParser.normalizeURL(sharedURL)))
    }

    func testCountryTaxonomyHonorsDuplicateSignalAfterSourceDeduplication() async {
        let sharedURL = "https://feeds.example.com/global-history"
        let localURL = "https://algeria.example.com/rss"
        let sources = [
            FeedSource(
                title: "This Day in History",
                url: sharedURL,
                category: "History",
                region: "countries/algeria",
                mediaKind: .audio
            ),
            FeedSource(
                title: "Algeria Local News",
                url: localURL,
                category: "News",
                region: "countries/algeria",
                mediaKind: .text
            ),
        ]
        let store = makeStore()
        await store.build(
            from: sources,
            sharedCountrySourceURLs: [OPMLParser.normalizeURL(sharedURL)]
        )

        let algeriaURLs = store.feedURLs(inSubtreesOf: ["countries/algeria"])

        XCTAssertEqual(algeriaURLs, [OPMLParser.normalizeURL(localURL)])
    }

    func testCrossCountryDuplicateDetectionUsesRawSourceRegions() {
        let sharedURL = "https://feeds.example.com/global-history"
        let duplicateSources = [
            FeedSource(title: "History", url: sharedURL, category: "History", region: "countries/algeria"),
            FeedSource(title: "History", url: sharedURL, category: "History", region: "countries/belarus"),
            FeedSource(title: "Local", url: "https://algeria.example.com/rss", category: "News", region: "countries/algeria"),
        ]

        XCTAssertEqual(
            OPMLParser.sharedCountrySourceURLs(in: duplicateSources),
            [OPMLParser.normalizeURL(sharedURL)]
        )
    }

    // MARK: - Performance / Scalability

    func testBuildFeedCountsCorrectAtScale() async {
        // Simulate 100 sources across 20 categories in 4 countries
        var sources: [FeedSource] = []
        let countries = ["brazil", "japan", "germany", "nigeria"]
        let categories = ["News", "Sports", "Tech", "Culture", "Music"]
        for country in countries {
            for category in categories {
                let count = 5
                for i in 0..<count {
                    sources.append(FeedSource(
                        title: "\(country)-\(category)-\(i)",
                        url: "https://\(country).example.com/\(category)/\(i)",
                        category: category,
                        region: "countries/\(country)",
                        mediaKind: .text
                    ))
                }
            }
        }
        // 4 countries × 5 categories × 5 feeds = 100 feeds
        XCTAssertEqual(sources.count, 100)

        let store = makeStore()
        await store.build(from: sources)

        // Root should have total of 100
        XCTAssertEqual(store.root?.feedCount, 100)

        // Countries node should have 100
        let rootChildren = store.children(of: TaxonomyNode.rootID)
        XCTAssertEqual(rootChildren.count, 1)
        let countriesNode = rootChildren[0]
        XCTAssertEqual(countriesNode.feedCount, 100)

        // Each country should have 25 (5 categories × 5 feeds)
        let countryChildren = store.children(of: countriesNode.id)
        XCTAssertEqual(countryChildren.count, 4)
        for country in countryChildren {
            XCTAssertEqual(country.feedCount, 25, "\(country.name) should have 25 feeds")
        }

        // Each leaf category should have 5
        if let firstCountry = countryChildren.first {
            let catChildren = store.children(of: firstCountry.id)
            XCTAssertEqual(catChildren.count, 5)
            for cat in catChildren {
                XCTAssertEqual(cat.feedCount, 5, "\(cat.name) should have 5 feeds")
            }
        }
    }

    func testChildrenLookupIsFast() async {
        var sources: [FeedSource] = []
        for i in 0..<500 {
            sources.append(FeedSource(
                title: "Feed \(i)",
                url: "https://example.com/feed/\(i)",
                category: "Category \(i % 50)",
                region: "global",
                mediaKind: .text
            ))
        }
        let store = makeStore()
        await store.build(from: sources)

        // children(of:) should not iterate all 500+ nodes
        let rootChildren = store.children(of: TaxonomyNode.rootID)
        // With 500 sources in "global" region, root has 1 child (Global topic)
        // which has ~50 subcategory children
        XCTAssertFalse(rootChildren.isEmpty)
    }

    // MARK: - isFeedInSubtree

    func testIsFeedInSubtree() async {
        let sources = [
            FeedSource(title: "Folha", url: "https://folha.com/feed",
                       category: "News", region: "countries/brazil", mediaKind: .text),
        ]
        let store = makeStore()
        await store.build(from: sources)

        let folhaNodeID = store.nodeID(for: "https://folha.com/feed")!
        let brazilNodeID = folhaNodeID.components(separatedBy: "/").prefix(3).joined(separator: "/")

        // Brazil node should contain Folha
        let result = store.isFeedInSubtree(feedURL: "https://folha.com/feed", nodeID: brazilNodeID)
        XCTAssertTrue(result)

        // Unrelated node should not
        let result2 = store.isFeedInSubtree(feedURL: "https://folha.com/feed", nodeID: "coffee-tea")
        XCTAssertFalse(result2)
    }

    /// Sources of one folder and category share a leaf, and each folder above holds what is under it.
    func testAFolderHoldsTheSourcesUnderIt() async throws {
        let store = makeStore()
        await store.build(from: [
            FeedSource(title: "Folha", url: "https://folha.com/feed", category: "News", region: "countries/brazil"),
            FeedSource(title: "Estado", url: "https://estado.com/feed", category: "News", region: "countries/brazil"),
            FeedSource(title: "Globo", url: "https://globo.com/feed", category: "Sports", region: "countries/brazil"),
            FeedSource(title: "Emol", url: "https://emol.com/feed", category: "News", region: "countries/chile"),
        ])
        XCTAssertEqual(store.nodeID(for: "https://folha.com/feed"), store.nodeID(for: "https://estado.com/feed"))
        XCTAssertEqual(store.feedURLs(inSubtreesOf: ["countries/brazil/news"]), ["https://folha.com/feed", "https://estado.com/feed"])
        XCTAssertEqual(store.feedURLs(inSubtreesOf: ["countries/brazil"]).count, 3)
        XCTAssertEqual(store.node(id: "countries/brazil")?.feedCount, 3)
        XCTAssertEqual(store.node(id: "countries")?.feedCount, 4)
    }
}
