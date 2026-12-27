import GRDB
import XCTest
@testable import feedmine

final class SQLiteCatalogStoreTests: XCTestCase {
    func testOPMLFolderScannerIncludesFileNameAsCatalogNode() {
        let topicNodes = OPMLCatalogScanner.folderNodes(
            for: "Industry_Business/entrepreneurship.opml",
            fileName: "entrepreneurship"
        )
        XCTAssertEqual(topicNodes.map(\.keyComponent), ["industry-business", "entrepreneurship"])
        XCTAssertEqual(topicNodes.map(\.kind), [.topic, .subcategory])

        let countryNodes = OPMLCatalogScanner.folderNodes(
            for: "countries/brazil/brazil-acre.opml",
            fileName: "brazil-acre"
        )
        XCTAssertEqual(countryNodes.map(\.keyComponent), ["countries", "brazil", "acre"])
        XCTAssertEqual(countryNodes.map(\.kind), [.topic, .country, .region])

        let languageNodes = OPMLCatalogScanner.folderNodes(
            for: "languages/pt/entrepreneurship.opml",
            fileName: "entrepreneurship"
        )
        XCTAssertEqual(languageNodes.map(\.keyComponent), ["languages", "pt", "entrepreneurship"])
        XCTAssertEqual(languageNodes.map(\.kind), [.topic, .language, .subcategory])
    }

    /// The launch reads the catalogue from its database: it must hand over exactly what the OPML files say.
    func testTheDatabaseHoldsTheSameSourcesAsTheOPMLFiles() async throws {
        let feeds = try XCTUnwrap(CatalogRuntime.activeFeedsURL())
        let catalog = try XCTUnwrap(CatalogRuntime.activeCatalogURL())
        let clock = ContinuousClock()
        let started = clock.now
        let read = try OPMLParser.loadCatalog(at: catalog)
        print("CATALOG READ \(clock.now - started)")
        let parsed = await OPMLParser.fullParse(feedsURL: feeds)

        XCTAssertGreaterThan(parsed.sources.count, 70_000)
        XCTAssertEqual(read.sources.count, parsed.sources.count)
        XCTAssertEqual(read.fileCount, parsed.fileCount)
        XCTAssertEqual(read.sharedCountrySourceURLs, parsed.sharedCountrySourceURLs)
        let different = zip(read.sources, parsed.sources).filter { $0 != $1 }
        XCTAssertEqual(different.count, 0, "\(different.prefix(3))")
        let misnamed = read.sources.filter { $0.id != OPMLParser.normalizeURL($0.url) }
        XCTAssertEqual(misnamed.count, 0, "\(misnamed.prefix(3).map { [$0.id, $0.url] })")
    }

    /// Changing a database file by file leaves the same catalogue as compiling the files whole, change after change.
    func testApplyingChangesEqualsCompilingWhole() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let feeds = root.appendingPathComponent("Feeds")
        let paths = ["01_News/01_News.opml", "01_News/world.opml", "90_countries/brazil/brazil.opml",
                     "90_countries/brazil/brazil-acre.opml", "90_countries/chile/chile.opml", "17_Arts/17_Arts.opml"]
        var random = SplitMix(state: 7)
        func write(_ path: String) throws {
            let file = feeds.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var body = ""
            for _ in 0..<Int.random(in: 1...3, using: &random) {
                body += "<outline text=\"\(["Tech", "tech", "Food", "Acre"].randomElement(using: &random)!)\">"
                for _ in 0..<Int.random(in: 0...6, using: &random) {
                    // Now and then a source, or a topic, that another file has too.
                    let isShared = Int.random(in: 0..<40, using: &random) == 0
                    let url = "https://\(isShared ? "shared" : path.replacingOccurrences(of: "/", with: ".")).example/\(Int.random(in: 0..<30, using: &random))"
                    body += "<outline title=\"T\(Int.random(in: 0..<9, using: &random))\" xmlUrl=\"\(url)\" category=\"a,b\"/>"
                }
                body += "</outline>"
            }
            try "<opml version=\"2.0\"><body>\(body)</body></opml>".write(to: file, atomically: true, encoding: .utf8)
        }
        for path in paths.prefix(4) { try write(path) }
        let changed = root.appendingPathComponent("changed.sqlite"), whole = root.appendingPathComponent("whole.sqlite")
        _ = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: changed).compileFull()

        var incremental = 0
        for round in 0..<150 {
            var changes: [CatalogFileChange] = []
            for path in Set((0..<Int.random(in: 1...2, using: &random)).map { _ in paths.randomElement(using: &random)! }).sorted() {
                let file = feeds.appendingPathComponent(path)
                let exists = FileManager.default.fileExists(atPath: file.path)
                if exists, Int.random(in: 0..<4, using: &random) == 0 {
                    try FileManager.default.removeItem(at: file)
                    changes.append(CatalogFileChange(relativePath: path, change: .deleted))
                } else {
                    try write(path)
                    changes.append(CatalogFileChange(relativePath: path, change: exists ? .modified : .added))
                }
            }
            let report = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: changed)
                .compileIncremental(changes: changes)
            if report.mode == .incremental { incremental += 1 }
            _ = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: whole).compileFull()
            let (left, right) = (try Self.contents(of: changed), try Self.contents(of: whole))
            XCTAssertEqual(left, right, "round \(round): \(changes)")
            if left != right { return }
        }
        print("CATALOG CHANGES applied without a whole compile: \(incremental) of 150")
        XCTAssertGreaterThan(incremental, 30)
        XCTAssertLessThan(incremental, 150)
    }

    /// One list of the real catalogue changes: what a reader's phone does when a new revision comes.
    func testOneChangedListOfTheRealCatalogue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let feeds = root.appendingPathComponent("Feeds"), database = root.appendingPathComponent("catalog.sqlite")
        try FileManager.default.copyItem(at: XCTUnwrap(CatalogRuntime.activeFeedsURL()), to: feeds)
        try FileManager.default.copyItem(at: XCTUnwrap(CatalogRuntime.activeCatalogURL()), to: database)
        for path in ["90_countries/brazil/brazil.opml", "90_countries/chile/chile.opml"] {
            let file = feeds.appendingPathComponent(path)
            var text = try String(contentsOf: file, encoding: .utf8)
            let end = try XCTUnwrap(text.range(of: "</body>"))
            text.replaceSubrange(end, with: "<outline text=\"Novidade\"><outline title=\"Nova\" xmlUrl=\"https://nova.example/\(path)\"/></outline></body>")
            try text.write(to: file, atomically: true, encoding: .utf8)

            let clock = ContinuousClock(), started = clock.now
            let report = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: database)
                .compileIncremental(changes: [CatalogFileChange(relativePath: path, change: .modified)])
            print("CATALOG CHANGE \(path) \(clock.now - started) memory \(FeedMetrics.physicalFootprintMegabytes() ?? 0) MB")
            XCTAssertEqual(report.mode, .incremental)
        }
        let read = try OPMLParser.loadCatalog(at: database)
        let parsed = await OPMLParser.fullParse(feedsURL: feeds)
        XCTAssertEqual(read.sources.count, parsed.sources.count)
        let different = zip(read.sources, parsed.sources).filter { $0 != $1 }
        XCTAssertEqual(different.count, 0, "\(different.prefix(3))")
    }

    /// Every row a reader can see, placements by their order: their ids are free.
    private static func contents(of url: URL) throws -> [String] {
        try DatabaseQueue(path: url.path).read { db in
            try [
                "SELECT * FROM catalog_source ORDER BY id",
                "SELECT * FROM catalog_node ORDER BY id",
                "SELECT source_id, node_id, node_name, opml_file, sort_order, title_override, language_override, media_kind_override FROM catalog_placement ORDER BY id",
                "SELECT rowid, * FROM catalog_source_fts ORDER BY rowid",
                "SELECT * FROM catalog_metadata WHERE key <> 'catalog_version' ORDER BY key",
            ].flatMap { sql in try Row.fetchAll(db, sql: sql).map(\.description) }
        }
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The same, for a catalogue compiled on the device, with a source that two countries list.
    func testACatalogueCompiledHereIsReadAsItsFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let feeds = root.appendingPathComponent("Feeds")
        func write(_ path: String, _ outlines: String) throws {
            let file = feeds.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "<opml version=\"2.0\"><head><language>pt</language></head><body><outline text=\"News\">\(outlines)</outline></body></opml>"
                .write(to: file, atomically: true, encoding: .utf8)
        }
        let shared = "<outline title=\"Shared\" xmlUrl=\"https://shared.example/feed\"/>"
        try write("90_countries/brazil/brazil.opml", shared
            + "<outline title=\"Conversa\" xmlUrl=\"https://anchor.fm/s/1/rss\" feedmineMediaKind=\"text\" category=\"a, b\""
            + " feedmineTopic=\"Technology &amp; Science\" feedmineSubcategory=\"Space &amp; Astronomy\"/>")
        try write("90_countries/chile/chile.opml", shared
            + "<outline title=\"Radio\" xmlUrl=\"https://radio.example/feed\" feedmineMediaKind=\"audio\" language=\"und\""
            + " feedmineQualityScore=\"90\" feedmineDefaultEnabled=\"false\" feedmineContactName=\"Ana\" htmlUrl=\"https://radio.example\""
            + " feedmineTopic=\"Sports\" feedmineSubcategory=\"A Sport Added Later\"/>")
        let databaseURL = root.appendingPathComponent("catalog.sqlite")
        _ = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: databaseURL).compileFull()

        let read = try OPMLParser.loadCatalog(at: databaseURL)
        let parsed = await OPMLParser.fullParse(feedsURL: feeds)
        XCTAssertEqual(read.sources, parsed.sources)
        XCTAssertEqual(read.sources.map(\.mediaKind), [.text, .audio, .audio], "\"text\" is only what nobody classified")
        XCTAssertEqual(read.sources.last?.contactName, "Ana")
        XCTAssertEqual(read.sources.last?.siteURL, "https://radio.example")
        XCTAssertEqual(read.sources.map(\.topic), [nil, "technology-science/space-astronomy", "sports"])
        XCTAssertEqual(read.sharedCountrySourceURLs, ["https://shared.example/feed"])
        XCTAssertEqual(read.duplicateSourceCount, 1)
    }

    /// A reader who updates the app keeps the catalogue an earlier version built. It is read as it is, and the next
    /// change to it brings the topics of every source, also of the files that did not change.
    func testACatalogueWithoutTopicsIsGivenThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let feeds = root.appendingPathComponent("Feeds")
        func write(_ name: String, _ sources: [(url: String, topic: String)]) throws {
            let outlines = sources.map { "<outline title=\"T\" xmlUrl=\"\($0.url)\" feedmineTopic=\"\($0.topic)\"/>" }.joined()
            let file = feeds.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "<opml version=\"2.0\"><body>\(outlines)</body></opml>".write(to: file, atomically: true, encoding: .utf8)
        }
        try write("01_A/a.opml", [("https://a.example/feed", "Sports")])
        try write("02_B/b.opml", [("https://b.example/feed", "Food &amp; Drink")])
        let old = root.appendingPathComponent("old.sqlite"), whole = root.appendingPathComponent("whole.sqlite")
        _ = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: old).compileFull()
        XCTAssertFalse(SQLiteCatalogCompiler.lacksTopics(at: old))
        try await DatabaseQueue(path: old.path).write { try $0.execute(sql: "ALTER TABLE catalog_source DROP COLUMN topic") }
        XCTAssertTrue(SQLiteCatalogCompiler.lacksTopics(at: old))
        XCTAssertEqual(try OPMLParser.loadCatalog(at: old).sources.map(\.topic), [nil, nil])

        try write("02_B/b.opml", [("https://b.example/feed", "Food &amp; Drink"), ("https://c.example/feed", "Entertainment")])
        let report = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: old)
            .compileIncremental(changes: [CatalogFileChange(relativePath: "02_B/b.opml", change: .modified)])

        XCTAssertEqual(report.mode, .incremental)
        XCTAssertEqual(try OPMLParser.loadCatalog(at: old).sources.map(\.topic), ["sports", "food-drink", "entertainment"])
        _ = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: whole).compileFull()
        XCTAssertEqual(try Self.contents(of: old), try Self.contents(of: whole))
    }

    /// What giving the real catalogue its topics costs in the background, once.
    func testTheRealCatalogueIsGivenItsTopics() async throws {
        let feeds = try XCTUnwrap(CatalogRuntime.activeFeedsURL()), shipped = try XCTUnwrap(CatalogRuntime.activeCatalogURL())
        let database = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: database) }
        try FileManager.default.copyItem(at: shipped, to: database)
        try await DatabaseQueue(path: database.path).write { try $0.execute(sql: "ALTER TABLE catalog_source DROP COLUMN topic") }

        let clock = ContinuousClock(), started = clock.now
        let report = try await SQLiteCatalogCompiler(input: .opmlRoot(feeds), databaseURL: database).compileIncremental(changes: [])
        print("CATALOG TOPICS \(clock.now - started) memory \(FeedMetrics.physicalFootprintMegabytes() ?? 0) MB")

        XCTAssertEqual(report.mode, .incremental)
        let given = try OPMLParser.loadCatalog(at: database).sources, expected = try OPMLParser.loadCatalog(at: shipped).sources
        XCTAssertEqual(given.count, expected.count)
        XCTAssertFalse(expected.contains { $0.topic == nil })
        XCTAssertEqual(zip(given, expected).filter { $0 != $1 }.count, 0)
    }

    func testAnEmptyCatalogueIsRefused() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await SQLiteCatalogCompiler(input: .occurrences([]), databaseURL: url).compileFull()
        XCTAssertThrowsError(try OPMLParser.loadCatalog(at: url))
    }

    func testCompilerDeduplicatesSourcesAndKeepsPlacements() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.cleanup() }
        let report = try await fixture.compile()

        XCTAssertEqual(report.sourceCount, 2)
        XCTAssertEqual(report.placementCount, 3)
        XCTAssertEqual(report.duplicateOccurrenceCount, 1)
        XCTAssertEqual(report.failedFileCount, 0)

        let repository = try SQLiteCatalogRepository(databaseURL: fixture.databaseURL)
        let sourceID = CatalogIdentity.sourceID(for: CatalogIdentity.sourceKey(for: "https://startupi.com.br/feed/"))
        let details = try await repository.loadSourceDetails(sourceID: sourceID)

        XCTAssertEqual(details.title, "Startupi")
        XCTAssertEqual(details.language, "pt")
        XCTAssertEqual(details.placements.count, 2)
        XCTAssertEqual(Set(details.placements.map(\.opmlFile)), [
            "countries/brazil/business.opml",
            "languages/pt/entrepreneurship.opml",
        ])
    }

    func testBrowseCatalogReturnsRootNodesAndPagedSources() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.cleanup() }
        _ = try await fixture.compile()

        let repository = try SQLiteCatalogRepository(databaseURL: fixture.databaseURL)
        let rootPage = try await repository.browseCatalog(query: CatalogBrowseQuery(parentID: .root), cursor: nil, limit: 2)

        XCTAssertEqual(rootPage.nodes.map(\.name), ["Countries", "Global"])
        XCTAssertTrue(rootPage.sources.isEmpty)
        XCTAssertNotNil(rootPage.nextCursor)

        let rootNextPage = try await repository.browseCatalog(
            query: CatalogBrowseQuery(parentID: .root),
            cursor: rootPage.nextCursor,
            limit: 2
        )

        XCTAssertEqual(rootNextPage.nodes.map(\.name), ["Languages"])
        XCTAssertTrue(rootNextPage.sources.isEmpty)
        XCTAssertNil(rootNextPage.nextCursor)

        let brazilID = CatalogIdentity.nodeID(for: CatalogIdentity.nodeKey(pathComponents: ["countries", "brazil"]))
        let brazilPage = try await repository.browseCatalog(
            query: CatalogBrowseQuery(parentID: brazilID),
            cursor: nil,
            limit: 10
        )

        XCTAssertEqual(brazilPage.nodes.map(\.name), ["Business"])
        XCTAssertTrue(brazilPage.sources.isEmpty)
        XCTAssertNil(brazilPage.nextCursor)

        let businessID = CatalogIdentity.nodeID(for: CatalogIdentity.nodeKey(pathComponents: ["countries", "brazil", "business"]))
        let businessPage = try await repository.browseCatalog(query: CatalogBrowseQuery(parentID: businessID), cursor: nil, limit: 10)

        XCTAssertTrue(businessPage.nodes.isEmpty)
        XCTAssertEqual(businessPage.sources.map(\.title), ["Startupi"])
        XCTAssertNil(businessPage.nextCursor)
    }

    func testSearchCatalogUsesLocalFTSAndFilters() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.cleanup() }
        _ = try await fixture.compile()

        let repository = try SQLiteCatalogRepository(databaseURL: fixture.databaseURL)
        let startupResults = try await repository.searchCatalog(
            query: CatalogSearchQuery(text: "startupi"),
            cursor: nil,
            limit: 10
        )

        XCTAssertTrue(startupResults.nodes.isEmpty)
        XCTAssertEqual(startupResults.sources.map(\.title), ["Startupi"])
        XCTAssertEqual(startupResults.sources.first?.displayHost, "startupi.com.br")

        let portugueseResults = try await repository.searchCatalog(
            query: CatalogSearchQuery(
                text: "entrepreneurship",
                filters: CatalogSearchFilters(language: "pt")
            ),
            cursor: nil,
            limit: 10
        )

        XCTAssertEqual(portugueseResults.sources.map(\.title), ["Startupi"])

        let filteredOut = try await repository.searchCatalog(
            query: CatalogSearchQuery(
                text: "entrepreneurship",
                filters: CatalogSearchFilters(language: "en")
            ),
            cursor: nil,
            limit: 10
        )

        XCTAssertTrue(filteredOut.sources.isEmpty)
    }
}

private struct CatalogFixture {
    let directoryURL: URL
    let databaseURL: URL

    init() throws {
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("feedmine-catalog-\(UUID().uuidString)", isDirectory: true)
        databaseURL = directoryURL.appendingPathComponent("catalog.sqlite")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    func compile() async throws -> CatalogCompileReport {
        let compiler = SQLiteCatalogCompiler(
            input: .occurrences(Self.occurrences),
            databaseURL: databaseURL
        )
        return try await compiler.compileFull()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private static let occurrences: [CatalogSourceOccurrence] = [
        CatalogSourceOccurrence(
            title: "Startupi",
            declaredURL: "https://startupi.com.br/feed/",
            mediaKind: .text,
            language: "pt",
            nodePath: [
                CatalogInputNode(name: "Countries", kind: .topic, keyComponent: "countries"),
                CatalogInputNode(name: "Brazil", kind: .country, keyComponent: "brazil", language: "pt"),
                CatalogInputNode(name: "Business", kind: .subcategory, keyComponent: "business", language: "pt"),
            ],
            opmlFile: "countries/brazil/business.opml",
            sortOrder: 1,
            languageOverride: "pt"
        ),
        CatalogSourceOccurrence(
            title: "Startupi",
            declaredURL: "https://startupi.com.br/feed/",
            mediaKind: .text,
            language: "pt",
            nodePath: [
                CatalogInputNode(name: "Languages", kind: .topic, keyComponent: "languages"),
                CatalogInputNode(name: "Portuguese", kind: .language, keyComponent: "pt", language: "pt"),
                CatalogInputNode(name: "Entrepreneurship", kind: .subcategory, keyComponent: "entrepreneurship", language: "pt"),
            ],
            opmlFile: "languages/pt/entrepreneurship.opml",
            sortOrder: 2,
            languageOverride: "pt"
        ),
        CatalogSourceOccurrence(
            title: "Acoustics Today",
            declaredURL: "https://acousticstoday.org/feed/",
            mediaKind: .text,
            language: "en",
            nodePath: [
                CatalogInputNode(name: "Global", kind: .topic, keyComponent: "global"),
                CatalogInputNode(name: "Science", kind: .subcategory, keyComponent: "science", language: "en"),
                CatalogInputNode(name: "Acoustics", kind: .subcategory, keyComponent: "acoustics", language: "en"),
            ],
            opmlFile: "global/science/acoustics.opml",
            sortOrder: 3,
            languageOverride: "en"
        ),
    ]
}
