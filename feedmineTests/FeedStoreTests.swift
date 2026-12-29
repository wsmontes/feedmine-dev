import CryptoKit
import FeedDomain
import XCTest
import GRDB
import OSLog
import UIKit
@testable import feedmine

// MARK: - Wait instrumentation
//
// Lives here rather than in Support/TestHelpers.swift: that file is not a member of the
// feedmineTests target (it is absent from project.pbxproj, and nothing referenced its symbols, so it
// never failed a build). These two are used by other test files, which resolve them module-wide.

private let waitLog = Logger(subsystem: "com.feedmine.tests", category: "Wait")

/// Records how long a wait in a test actually took, and flags a slow one as a stall.
///
/// Test waits are bounded generously so a stalled process cannot fail an assertion that is about to
/// become true — but a generous deadline would also hide a *cold path* that genuinely took seconds.
/// So every widened wait reports its duration, and anything past `stallThreshold` is logged as a
/// stall to carry into the cold-path record instead of passing silently. This suite has logged an
/// 18.6 s one (run 1: 21:46:00.244 → 21:46:18.911, immediately before the app's own
/// "progressiveFetch starting: 200 filtered/diverse sources").
@MainActor
func recordWait(_ label: String, since start: CFAbsoluteTime, stallThreshold: TimeInterval = 2) {
    let waited = CFAbsoluteTimeGetCurrent() - start
    let rendered = String(format: "%.3f", waited)
    waitLog.info("WAIT \(label) — \(rendered)s")
    if waited > stallThreshold {
        waitLog.warning("WAIT STALL \(label) — \(rendered)s — too slow to be load; keep this window in the cold-path record")
    }
}

/// Wait for the async filter reload to publish a page — the condition the seeding helpers in
/// `FeedComposerPreviewTests`, `FeedLoaderCacheTests` and `FeedPreviewPipelineTests` assert on.
/// A condition with a bounded deadline, not a duration; the measured duration is recorded by
/// `recordWait`, and the caller asserts the exact page afterwards.
@MainActor
@discardableResult
func awaitPagePublication(
    of store: FeedStore,
    label: String,
    deadlineSeconds: TimeInterval = 30,
    stallThreshold: TimeInterval = 2
) async -> TimeInterval {
    let start = CFAbsoluteTimeGetCurrent()
    let deadline = Date().addingTimeInterval(deadlineSeconds)
    while store.visibleItems.isEmpty, Date() < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    recordWait("\(label) page publication (seeding)", since: start, stallThreshold: stallThreshold)
    return CFAbsoluteTimeGetCurrent() - start
}

/// The process-wide state every suite must normalize before it builds a `FeedStore`.
///
/// A new `FeedStore` reads its whole baseline from UserDefaults-backed `Settings` plus the shared taxonomy, so both
/// have to be reset or one suite's filter/taxonomy state (and any of its tasks still in flight) decides whether the
/// next suite's reload can even load its items — the failing leg then reads `loaded=0 … taxonomyURLs=N`. Measured on
/// this tree: `FeedLoaderCacheTests.testFilteredDateSectionsPreserveProviderOrderAcrossDates` inherited a taxonomy
/// selection, its reload excluded its own 4 items, and `awaitPagePublication`'s 30 s deadline expired — 5 assertion
/// failures in two of three gate runs (gate 2 today, 35.7 s; gate 3, 36.7 s) for a suite that never selects a
/// taxonomy node. Same list as `resetFiltersForUITestLaunch()` in the app.
///
/// This lives in `FeedStoreTests.swift` rather than `Support/TestHelpers.swift` because the latter is not a member of
/// the committed test target (see the project-file gap in `docs/release/HANDOFF.md`).
@MainActor
func normalizeSharedFilterStateForTests() {
    Settings.activePreset = .everything
    Settings.filterRegion = nil
    Settings.filterTaxonomyNodes = []
    Settings.filterContentType = FeedLoader.ContentType.all.rawValue
    Settings.filterLanguages = []
    Settings.filterSetAt = 0
    Settings.hasInitializedLanguageDefault = true
    TaxonomyStore.shared.clearSelection()
}

@MainActor
final class FeedStoreTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // The host app closes this at launch; what is tested here is the store that acquires for itself.
        LegacyAcquisitionGate.open()
        normalizeSharedFilterStateForTests()
    }

    override func tearDown() async throws {
        // Reset TaxonomyStore singleton between tests to avoid state leakage
        TaxonomyStore.shared.clearSelection()
        try await super.tearDown()
    }

    /// Poll `condition` until it holds, or `timeout` elapses. The waits in this file gate
    /// assertions on state an async write produces (a SQLite flush, a persisted seen/click
    /// timestamp); polling the readiness signal is what holds under full-suite load, where a
    /// fixed 50ms does not. Returns whether the condition held.
    private func waitUntil(
        timeout: TimeInterval = 30,
        _ condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let start = CFAbsoluteTimeGetCurrent()
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            guard Date() < deadline else {
                recordWait("\(self.name) persistence condition (timed out)", since: start)
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) persistence condition", since: start)
        return true
    }

    func testStartupProgressCountsOnlyDistinctSuccessfulSources() throws {
        let store = try FeedStore(inMemory: true)
        store.configureStartupProgress(targetSourceCount: 3)

        let failedSource = FeedSource(
            title: "Unavailable",
            url: "https://example.com/failed",
            category: "News",
            region: "global"
        )
        store.recordStartupFetchProgress(
            FeedFetchResult(source: failedSource, items: [], outcome: .failed(NSError(domain: "test", code: 0)))
        )

        for index in 0..<3 {
            let source = FeedSource(
                title: "Source \(index)",
                url: "https://example.com/feed-\(index)",
                category: "News",
                region: "global"
            )
            store.recordStartupFetchProgress(
                FeedFetchResult(source: source, items: [], outcome: .notModified)
            )
            if index == 0 {
                store.recordStartupFetchProgress(
                    FeedFetchResult(source: source, items: [], outcome: .notModified)
                )
            }
        }

        XCTAssertEqual(store.startupFetchedSourceCount, 3)
        XCTAssertEqual(store.startupRecentSourceNames, ["Source 0", "Source 1", "Source 2"])
        XCTAssertTrue(store.startupRunwayReady)
    }

    /// Opening the app froze the screen for two seconds: the counts, the regions and the languages each
    /// normalized every address of the catalogue again, on the main actor. A tap in that time was lost.
    func testDerivingTheCatalogueTablesDoesNotFreezeTheScreen() {
        let registry = SourceRegistry()
        registry.sources = (0..<40_000).map {
            FeedSource(
                title: "Source \($0)", url: "https://www.site\($0).example.com/feed/?a=1&amp;b=\($0)",
                category: "News", region: $0 % 2 == 0 ? "global" : "countries/brazil", language: "en"
            )
        }
        registry.disabled = [SourceRegistry.regionKey("countries/brazil")]
        let start = ContinuousClock.now
        registry.setAllCountriesEnabled(false)
        let enabled = registry.enabledSources.count
        let regions = registry.regionMap.count
        let languages = registry.languageMap.count
        let spent = ContinuousClock.now - start

        XCTAssertEqual(enabled, 20_000)
        XCTAssertEqual(regions, 40_000)
        XCTAssertEqual(languages, 40_000)
        XCTAssertLessThan(spent, .milliseconds(500), "the screen waits for all of this")
        XCTAssertEqual(registry.regionFor(sourceURL: "https://site1.example.com/feed?a=1&b=1"), "countries/brazil")
    }

    func testRegistryCacheKeepsFirstEquivalentSourceURL() {
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(
                title: "Canonical",
                url: "https://example.com/feed",
                category: "News",
                region: "global"
            ),
            FeedSource(
                title: "Equivalent",
                url: "http://www.example.com/feed/",
                category: "News",
                region: "global"
            ),
        ]

        XCTAssertTrue(registry.isSourceEnabled("https://example.com/feed"))
        XCTAssertTrue(registry.isSourceEnabled("http://www.example.com/feed/"))
    }

    func testV7MigrationAddsLanguageColumn() throws {
        let store = try FeedStore(inMemory: true)
        try store.db.write { db in
            // Verify column exists by inserting a row with language
            try db.execute(sql: """
                INSERT INTO feed_item (id, source_url, source_title, region, category,
                                       title, excerpt, url, published_at, fetched_at, language)
                VALUES ('test-id', 'https://example.com/feed', 'Test', 'global', 'News',
                        'Title', 'Excerpt', 'https://example.com', 0, 0, 'en')
            """)
            let lang: String? = try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = 'test-id'")
            XCTAssertEqual(lang, "en")
        }
    }

    func testExistingItemWithoutImageIsRepairedOnRefetch() async throws {
        let store = try FeedStore(inMemory: true)
        let original = FeedItem(
            id: "repair-image",
            sourceTitle: "Feed",
            sourceURL: "https://example.com/feed",
            category: "News",
            title: "Item",
            excerpt: "Excerpt",
            url: "https://example.com/item",
            imageURL: nil,
            publishedAt: Date(),
            region: "global"
        )
        _ = await store.persistFetchedItems([original])

        let repaired = FeedItem(
            id: original.id,
            sourceTitle: original.sourceTitle,
            sourceURL: original.sourceURL,
            category: original.category,
            title: original.title,
            excerpt: original.excerpt,
            url: original.url,
            imageURL: "https://cdn.example.com/image.jpg",
            publishedAt: original.publishedAt,
            region: original.region
        )
        _ = await store.persistFetchedItems([repaired])

        let storedImage: String? = try await store.db.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT image_url FROM feed_item WHERE id = ?",
                arguments: [original.id]
            )
        }
        XCTAssertEqual(storedImage, repaired.imageURL)
    }

    /// An entry revised under the same guid gets a different address or title: the article picture found for
    /// the old one no longer belongs to it and must not be reused.
    func testARevisedEntryDropsItsOldArticlePicture() async throws {
        let store = try FeedStore(inMemory: true)
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let first = FeedItem(
            id: "revised-title", sourceTitle: "Feed", sourceURL: "https://example.com/feed",
            category: "News", title: "Old title", excerpt: "Excerpt", url: "https://example.com/one",
            imageURL: nil, publishedAt: published, region: "global"
        )
        let second = FeedItem(
            id: "revised-url", sourceTitle: "Feed", sourceURL: "https://example.com/feed",
            category: "News", title: "Same title", excerpt: "Excerpt", url: "https://example.com/old",
            imageURL: nil, publishedAt: published, region: "global"
        )
        _ = await store.persistFetchedItems([first, second])
        try await store.db.write { db in
            for item in [first, second] {
                let row = ImageResolutionRecord(
                    itemID: item.id, candidateFingerprint: "article",
                    state: ImageResolutionOutcome.resolved.rawValue, cacheKey: "cache-\(item.id)",
                    resolvedURL: "https://cdn.example.com/\(item.id).png",
                    pixelWidth: 100, pixelHeight: 80, byteCount: 1000,
                    attemptCount: 1, lastAttemptAt: 1, nextRetryAt: nil,
                    failureClass: ImageResolutionSource.articleOpenGraph.rawValue,
                    failureCode: nil, updatedAt: 1
                )
                try row.save(db)
            }
        }
        let revisedTitle = FeedItem(
            id: first.id, sourceTitle: first.sourceTitle, sourceURL: first.sourceURL,
            category: first.category, title: "New title", excerpt: first.excerpt, url: first.url,
            imageURL: nil, publishedAt: published, region: first.region,
            updatedAt: published.addingTimeInterval(3600)
        )
        let revisedURL = FeedItem(
            id: second.id, sourceTitle: second.sourceTitle, sourceURL: second.sourceURL,
            category: second.category, title: second.title, excerpt: second.excerpt,
            url: "https://example.com/new", imageURL: nil, publishedAt: published, region: second.region,
            updatedAt: published.addingTimeInterval(3600)
        )
        _ = await store.persistFetchedItems([revisedTitle, revisedURL])
        let remaining = try await store.db.read { db in
            try ImageResolutionRecord.fetchCount(db)
        }
        XCTAssertEqual(remaining, 0, "changed address or title drops the article-sourced picture row")
    }

    /// An Atom entry refresh rewrites the stored row through `FeedItemRecord.update`,
    /// which writes every column. The reader's own state — read, opened, clicked,
    /// consumed — must survive that rewrite: before the fix the record's initializer
    /// defaults (`isRead = false`, nil stamps) were persisted and the item un-read
    /// itself on the next fetch.
    func testAtomEntryRefreshPreservesReaderState() async throws {
        let store = try FeedStore(inMemory: true)
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let original = FeedItem(
            id: "refresh-reader-state",
            sourceTitle: "Feed",
            sourceURL: "https://example.com/feed",
            category: "News",
            title: "Item",
            excerpt: "Excerpt",
            url: "https://example.com/item",
            imageURL: nil,
            publishedAt: published,
            region: "global"
        )
        _ = await store.persistFetchedItems([original])

        store.markAsRead(original.id)
        let readPersisted = await waitUntil {
            let isRead: Int? = try? await store.db.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT is_read FROM feed_item WHERE id = ?",
                    arguments: [original.id]
                )
            }
            return isRead == 1
        }
        XCTAssertTrue(readPersisted, "markAsRead must persist is_read before the refresh")

        // Same id with a newer Atom revision: the update-by-ID path.
        let refreshed = FeedItem(
            id: original.id,
            sourceTitle: original.sourceTitle,
            sourceURL: original.sourceURL,
            category: original.category,
            title: "Item (revised)",
            excerpt: original.excerpt,
            url: original.url,
            imageURL: nil,
            publishedAt: published,
            region: original.region,
            updatedAt: published.addingTimeInterval(3600)
        )
        _ = await store.persistFetchedItems([refreshed])

        let storedRead: Int? = try await store.db.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT is_read FROM feed_item WHERE id = ?",
                arguments: [original.id]
            )
        }
        let storedConsumed: Int? = try await store.db.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT consumed_at FROM feed_item WHERE id = ?",
                arguments: [original.id]
            )
        }
        let storedTitle: String? = try await store.db.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT title FROM feed_item WHERE id = ?",
                arguments: [original.id]
            )
        }

        XCTAssertEqual(storedRead, 1, "an Atom refresh must not un-read the item")
        XCTAssertNotNil(storedConsumed, "an Atom refresh must keep the consume stamp")
        XCTAssertEqual(storedTitle, "Item (revised)", "the refresh must still update the content")
    }

    /// P-01: a store that cannot be opened must be *visible* as such. The in-memory fallback
    /// keeps the loader constructible, and `persistenceUnavailable` is what `start()` and the
    /// screen branch on — if the failure were swallowed again, the app would draw an empty
    /// feed over data that still exists on disk and accept writes it discards at exit.
    func testPersistentStoreFailureIsVisibleRatherThanSwallowed() async {
        struct StoreFailure: Error {}
        let loader = FeedLoader(storeFactory: { throw StoreFailure() })

        XCTAssertNotNil(loader.initError, "the failure must be captured, not swallowed")
        XCTAssertTrue(loader.persistenceUnavailable, "start() and the screen branch on this")

        // The guard itself is a plain branch; this asserts the observable half — the loader
        // still answers after a refused start instead of publishing a fallback session.
        await loader.start()
        XCTAssertEqual(loader.sourceCount, 0, "a refused start must not load a source registry")
    }

    func testFeedItemRecordDecodesPersistedHTMLEntitiesWhenHydrating() {
        let record = FeedItemRecord(
            from: FeedItem(
                id: "entity-item",
                sourceTitle: "Example &amp; Co",
                sourceURL: "https://example.com/feed",
                category: "News",
                title: "That&#8217;s &quot;news&quot;",
                excerpt: "&lt;p&gt;A useful &amp; readable summary&#8217;s here.&lt;/p&gt;",
                url: "https://example.com/1",
                imageURL: nil,
                publishedAt: Date(),
                language: "en"
            ),
            region: "global",
            language: "en"
        )

        let item = record.toFeedItem()

        XCTAssertEqual(item.sourceTitle, "Example & Co")
        XCTAssertEqual(item.title, "That\u{2019}s \"news\"")
        XCTAssertEqual(item.excerpt, "A useful & readable summary\u{2019}s here.")
    }

    func testReloadFromSQLiteFiltersByTaxonomySourceURL() async throws {
        let store = try FeedStore(inMemory: true)

        // Seed sources and taxonomy
        let source = FeedSource(title: "Coffee Blog", url: "https://coffee.com/feed",
                                category: "Coffee", region: "global")
        store.registry.sources = [source]
        await TaxonomyStore.shared.build(from: [source])

        // Find the taxonomy node for our source
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://coffee.com/feed"))

        // Insert test items before triggering reload:
        // one item matching the taxonomy node, one that does not
        let matchingItem = FeedItemRecord(
            from: FeedItem(id: "match", sourceTitle: "S", sourceURL: "https://coffee.com/feed",
                           category: "Coffee", title: "Match", excerpt: "E",
                           url: "https://coffee.com/1", imageURL: nil, publishedAt: Date(),
                           audioURL: nil, duration: nil, region: "global"),
            region: "global"
        )
        let nonMatchingItem = FeedItemRecord(
            from: FeedItem(id: "nomatch", sourceTitle: "S", sourceURL: "https://other.com/feed",
                           category: "Other", title: "No Match", excerpt: "E",
                           url: "https://other.com/1", imageURL: nil, publishedAt: Date(),
                           audioURL: nil, duration: nil, region: "global"),
            region: "global"
        )
        try await store.db.write { db in
            try matchingItem.insert(db)
            try nonMatchingItem.insert(db)
        }

        // Trigger reload via setFilter — this computes cachedTaxonomyFeedURLs
        // internally and then flushes the pipeline after a 300ms debounce.
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        // Poll for result with timeout instead of a fixed sleep (avoids CI flakiness).
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        // Verify only matching item appears
        XCTAssertEqual(store.visibleItems.count, 1)
        XCTAssertEqual(store.visibleItems.first?.sourceURL, "https://coffee.com/feed")
    }

    // MARK: - Language Filter (shared rule)

    func testLanguageFilterNilBlockedEvenWhenDeviceLanguageSelected() {
        // Unknown language must not pass an active language filter. Falling
        // back to the device language lets unrelated video sources leak in.
        let result = FeedStore.languageFilterMatches(
            itemLanguage: nil,
            selectedLanguages: ["en", "pt"],
            deviceLanguage: "en"
        )
        XCTAssertFalse(result, "nil-language item must not pass an active language filter")
    }

    func testLanguageFilterNilBlockedWhenDeviceLanguageNotSelected() {
        // nil language + Japanese selected + device = English → block
        let result = FeedStore.languageFilterMatches(
            itemLanguage: nil,
            selectedLanguages: ["ja"],
            deviceLanguage: "en"
        )
        XCTAssertFalse(result, "nil-language item must not pass when device language (en) is NOT among selected (ja)")
    }

    func testLanguageFilterKnownLanguagePasses() {
        // ja + Japanese selected → pass
        let result = FeedStore.languageFilterMatches(
            itemLanguage: "ja",
            selectedLanguages: ["ja"],
            deviceLanguage: "en"
        )
        XCTAssertTrue(result)
    }

    func testLanguageFilterKnownLanguageBlocked() {
        // en + Japanese selected → block
        let result = FeedStore.languageFilterMatches(
            itemLanguage: "en",
            selectedLanguages: ["ja"],
            deviceLanguage: "pt"
        )
        XCTAssertFalse(result)
    }

    func testLanguageFilterEmptySelectionPassesAll() {
        // No selection → all pass (nil, known, any device language)
        XCTAssertTrue(FeedStore.languageFilterMatches(itemLanguage: nil, selectedLanguages: [], deviceLanguage: "en"))
        XCTAssertTrue(FeedStore.languageFilterMatches(itemLanguage: "ja", selectedLanguages: [], deviceLanguage: "en"))
        XCTAssertTrue(FeedStore.languageFilterMatches(itemLanguage: "pt", selectedLanguages: [], deviceLanguage: nil))
    }

    // MARK: - Language persistence: memory ↔ SQLite consistency

    func testPersistDetectedLanguageReturnsEnrichedItem() async throws {
        let store = try FeedStore(inMemory: true)

        // Register a source WITHOUT explicit language — detection must fill it
        let source = FeedSource(title: "Asahi Shimbun", url: "https://asahi.com/feed",
                                category: "News", region: "countries/japan", language: nil)
        store.registry.sources = [source]

        // Item with clearly Japanese title/excerpt, no language from the source
        let item = FeedItem(
            id: "ja-item-1", sourceTitle: "Asahi Shimbun",
            sourceURL: "https://asahi.com/feed",
            category: "News",
            title: "日本の首相が記者会見を開き新たな経済政策を発表しました",
            excerpt: "本日午前、首相官邸で記者会見が行われ、新しい経済政策について詳細が明らかになりました。",
            url: "https://asahi.com/article/1", imageURL: nil,
            publishedAt: Date(),
            region: "countries/japan",
            language: nil  // explicitly nil — detection must fill this
        )

        let result = await store.persistFetchedItems([item])

        // 1. The returned item must carry the detected language
        let returned: FeedItem = try XCTUnwrap(result.first)
        XCTAssertEqual(returned.language, "ja",
                       "persistFetchedItems must return an enriched FeedItem with detected language")

        // 2. The SQLite record must also have the same language
        let dbLanguage: String? = try await store.db.read { db in
            try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = ?", arguments: [item.id])
        }
        XCTAssertEqual(dbLanguage, "ja",
                       "SQLite record must contain the same detected language as the returned item")

        // 3. Both representations produce identical results in the language filter
        let japaneseSelected: Set<String> = ["ja"]
        let englishDevice = "en"
        XCTAssertTrue(FeedStore.languageFilterMatches(itemLanguage: returned.language, selectedLanguages: japaneseSelected, deviceLanguage: englishDevice),
                      "Enriched item (ja) must pass Japanese filter")
        XCTAssertTrue(FeedStore.languageFilterMatches(itemLanguage: dbLanguage, selectedLanguages: japaneseSelected, deviceLanguage: englishDevice),
                      "DB record (ja) must pass Japanese filter")

        // 4. Both reject English-only selection
        let englishSelected: Set<String> = ["en"]
        XCTAssertFalse(FeedStore.languageFilterMatches(itemLanguage: returned.language, selectedLanguages: englishSelected, deviceLanguage: englishDevice),
                       "Enriched item (ja) must NOT pass English filter")
        XCTAssertFalse(FeedStore.languageFilterMatches(itemLanguage: dbLanguage, selectedLanguages: englishSelected, deviceLanguage: englishDevice),
                       "DB record (ja) must NOT pass English filter")
    }

    func testPersistKhmerScriptOverridesIncorrectEnglishSourceMetadata() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(
            title: "Kim Sav Phearith Official",
            url: "https://youtube.com/feeds/videos.xml?channel_id=khmer",
            category: "Videos",
            region: "global",
            mediaKind: .video,
            language: "en"
        )
        store.registry.sources = [source]
        let item = FeedItem(
            id: "khmer-video-1",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "ខ្មោចម្តាយដើម ដោយនំកូនតោ",
            excerpt: "Horror movie from Karuna Team",
            url: "https://youtube.com/watch?v=khmer-video-1",
            imageURL: nil,
            publishedAt: .now,
            region: source.region,
            language: "en"
        )

        let results = await store.persistFetchedItems([item])
        let persisted = try XCTUnwrap(results.first)
        XCTAssertEqual(persisted.language, "km")
        XCTAssertFalse(
            FeedStore.languageFilterMatches(
                itemLanguage: persisted.language,
                selectedLanguages: ["en"],
                deviceLanguage: "en"
            ),
            "Khmer content must not pass an English-only filter"
        )
    }

    func testPersistPreservesItemLanguageOverDetection() async throws {
        let store = try FeedStore(inMemory: true)

        // Source has NO explicit language — detection would be needed
        let source = FeedSource(title: "Le Monde", url: "https://lemonde.fr/feed",
                                category: "News", region: "countries/france", language: nil)
        store.registry.sources = [source]

        // But the item itself already carries "fr" (set by the fetcher).
        // Short, ambiguous text that could mislead detection.
        let item = FeedItem(
            id: "fr-item-1", sourceTitle: "Le Monde",
            sourceURL: "https://lemonde.fr/feed",
            category: "News",
            title: "Édito",
            excerpt: "Bref.",
            url: "https://lemonde.fr/article/1", imageURL: nil,
            publishedAt: Date(),
            region: "countries/france",
            language: "fr"  // already known — must not be overwritten
        )

        let result = await store.persistFetchedItems([item])
        let returned: FeedItem = try XCTUnwrap(result.first)

        // The item's own language must survive, even with no registry language
        // and text too short for reliable detection
        XCTAssertEqual(returned.language, "fr",
                       "Item's own language 'fr' must be preserved when registry has none and text is short")

        let dbLanguage: String? = try await store.db.read { db in
            try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = ?", arguments: [item.id])
        }
        XCTAssertEqual(dbLanguage, "fr",
                       "SQLite must also store the item's own language")
    }

    func testEmptyItemLanguageFallsBackToRegistryLanguage() async throws {
        let store = try FeedStore(inMemory: true)

        // Source has explicit "pt" language in the registry
        let source = FeedSource(title: "Folha", url: "https://folha.com/feed",
                                category: "News", region: "countries/brazil", language: "pt")
        store.registry.sources = [source]

        // Item has empty string for language — must fall back to registry "pt"
        let item = FeedItem(
            id: "empty-lang-1", sourceTitle: "Folha",
            sourceURL: "https://folha.com/feed",
            category: "News",
            title: "Breve",
            excerpt: "Nota.",
            url: "https://folha.com/article/1", imageURL: nil,
            publishedAt: Date(),
            region: "countries/brazil",
            language: ""  // empty — should fall through to registry
        )

        let result = await store.persistFetchedItems([item])
        let returned: FeedItem = try XCTUnwrap(result.first)

        XCTAssertEqual(returned.language, "pt",
                       "Empty item.language must fall back to registry language 'pt'")

        let dbLanguage: String? = try await store.db.read { db in
            try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = ?", arguments: [item.id])
        }
        XCTAssertEqual(dbLanguage, "pt",
                       "SQLite must store the registry language when item.language is empty")
    }

    func testWhitespaceItemLanguageFallsBackToRegistryLanguage() async throws {
        let store = try FeedStore(inMemory: true)

        let source = FeedSource(title: "Asahi", url: "https://asahi.com/feed",
                                category: "News", region: "countries/japan", language: "ja")
        store.registry.sources = [source]

        let item = FeedItem(
            id: "ws-lang-1", sourceTitle: "Asahi",
            sourceURL: "https://asahi.com/feed",
            category: "News",
            title: "短い",
            excerpt: "記事。",
            url: "https://asahi.com/article/1", imageURL: nil,
            publishedAt: Date(),
            region: "countries/japan",
            language: "   "  // whitespace-only — should fall through to registry
        )

        let result = await store.persistFetchedItems([item])
        let returned: FeedItem = try XCTUnwrap(result.first)

        XCTAssertEqual(returned.language, "ja",
                       "Whitespace-only item.language must fall back to registry language 'ja'")

        let dbLanguage: String? = try await store.db.read { db in
            try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = ?", arguments: [item.id])
        }
        XCTAssertEqual(dbLanguage, "ja",
                       "SQLite must store the registry language when item.language is whitespace")
    }

    func testPersistExplicitSourceLanguagePreserved() async throws {
        let store = try FeedStore(inMemory: true)

        // Register a source WITH explicit Portuguese language
        let source = FeedSource(title: "Folha", url: "https://folha.com/feed",
                                category: "News", region: "countries/brazil", language: "pt")
        store.registry.sources = [source]

        // Item where the text might be detected as something else, but the
        // explicit source language must win
        let item = FeedItem(
            id: "pt-item-1", sourceTitle: "Folha",
            sourceURL: "https://folha.com/feed",
            category: "News",
            title: "Governo anuncia novas medidas econômicas para o segundo semestre",
            excerpt: "O ministro da Fazenda apresentou hoje as projeções atualizadas para o PIB.",
            url: "https://folha.com/article/1", imageURL: nil,
            publishedAt: Date(),
            region: "countries/brazil",
            language: nil
        )

        let result = await store.persistFetchedItems([item])
        let returned: FeedItem = try XCTUnwrap(result.first)

        // Explicit source language "pt" must be preserved — not overwritten by
        // text detection (which might also return "pt", but the point is the
        // source language takes priority)
        XCTAssertEqual(returned.language, "pt",
                       "Explicit source language 'pt' must be preserved in enriched item")

        let dbLanguage: String? = try await store.db.read { db in
            try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = ?", arguments: [item.id])
        }
        XCTAssertEqual(dbLanguage, "pt",
                       "SQLite must also store the explicit source language")
    }

    // MARK: - Language code normalization (BCP 47 → ISO 639-1)

    func testNormalizedLanguageCodeExtractsBaseCode() {
        XCTAssertEqual(FeedStore.normalizedLanguageCode("pt-BR"), "pt")
        XCTAssertEqual(FeedStore.normalizedLanguageCode("pt_BR"), "pt")
        XCTAssertEqual(FeedStore.normalizedLanguageCode(" EN-us "), "en")
        XCTAssertEqual(FeedStore.normalizedLanguageCode("zh-Hant"), "zh")
        XCTAssertEqual(FeedStore.normalizedLanguageCode("fr-CA"), "fr")
        XCTAssertEqual(FeedStore.normalizedLanguageCode("es-MX"), "es")
        // One language, one entry: feeds still write codes ISO 639 replaced long ago, and the filter listed
        // Indonesian twice, each row missing the other's sources.
        for (written, language) in [
            ("in", "id"), ("iw", "he"), ("ji", "yi"), ("mo", "ro"), ("tl", "fil"), ("nb-NO", "no"), ("nn", "no"),
        ] {
            XCTAssertEqual(FeedStore.normalizedLanguageCode(written), language)
            XCTAssertEqual(CuratedPreferenceEngine.baseLanguage(written), language)
        }
        XCTAssertNil(FeedStore.normalizedLanguageCode(""))
        XCTAssertNil(FeedStore.normalizedLanguageCode("   "))
        XCTAssertNil(FeedStore.normalizedLanguageCode(nil))
        // Already-clean codes pass through unchanged
        XCTAssertEqual(FeedStore.normalizedLanguageCode("pt"), "pt")
        XCTAssertEqual(FeedStore.normalizedLanguageCode("ja"), "ja")
    }

    func testBCP47ItemMatchesBaseCodeFilter() {
        // pt-BR vs pt → must match
        XCTAssertTrue(FeedStore.languageFilterMatches(
            itemLanguage: "pt-BR", selectedLanguages: ["pt"], deviceLanguage: "en"))
        // en-US vs en → must match
        XCTAssertTrue(FeedStore.languageFilterMatches(
            itemLanguage: "en-US", selectedLanguages: ["en"], deviceLanguage: "pt"))
        // fr-CA vs fr → must match
        XCTAssertTrue(FeedStore.languageFilterMatches(
            itemLanguage: "fr-CA", selectedLanguages: ["fr"], deviceLanguage: "en"))
    }

    func testBCP47ItemBlockedByDifferentBaseCodeFilter() {
        // pt-BR vs en → must NOT match
        XCTAssertFalse(FeedStore.languageFilterMatches(
            itemLanguage: "pt-BR", selectedLanguages: ["en"], deviceLanguage: "en"))
        // en-US vs ja → must NOT match
        XCTAssertFalse(FeedStore.languageFilterMatches(
            itemLanguage: "en-US", selectedLanguages: ["ja"], deviceLanguage: "en"))
    }

    func testBCP47PersistedAsBaseCode() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(title: "Test", url: "https://test.com/feed",
                                category: "News", region: "countries/brazil", language: "pt-BR")
        store.registry.sources = [source]

        let item = FeedItem(
            id: "bcp47-1", sourceTitle: "Test",
            sourceURL: "https://test.com/feed",
            category: "News",
            title: "Título em português do Brasil",
            excerpt: "Conteúdo do artigo com texto suficiente para detecção confiável de idioma.",
            url: "https://test.com/article/1", imageURL: nil,
            publishedAt: Date(),
            region: "countries/brazil",
            language: "pt-BR"  // BCP 47 — must be stored as "pt"
        )

        let result = await store.persistFetchedItems([item])
        let returned: FeedItem = try XCTUnwrap(result.first)

        XCTAssertEqual(returned.language, "pt",
                       "BCP 47 'pt-BR' must be normalized to 'pt' in returned item")

        let dbLanguage: String? = try await store.db.read { db in
            try String.fetchOne(db, sql: "SELECT language FROM feed_item WHERE id = ?", arguments: [item.id])
        }
        XCTAssertEqual(dbLanguage, "pt",
                       "BCP 47 'pt-BR' must be stored as 'pt' in SQLite")
    }

    // MARK: - BCP 47 normalization in selectedLanguages + deviceLanguage

    func testBCP47SelectedLanguagesNormalizedDefensively() {
        // item = "pt", selected = ["pt-BR"] → must match because both normalize to "pt"
        XCTAssertTrue(FeedStore.languageFilterMatches(
            itemLanguage: "pt",
            selectedLanguages: ["pt-BR"],
            deviceLanguage: "en-US"
        ))
    }

    func testBCP47DeviceLanguageDoesNotRescueUnknownItemLanguage() {
        // Device language is normalized defensively, but unknown item language
        // still cannot satisfy an active language filter.
        XCTAssertFalse(FeedStore.languageFilterMatches(
            itemLanguage: nil,
            selectedLanguages: ["en"],
            deviceLanguage: "en-GB"
        ))
    }

    func testNormalizedLanguageSetConvergesVariants() {
        let raw = ["pt-BR", "pt", "pt_BR", "en-US", "EN-us", "ja"]
        let normalized = FeedStore.normalizedLanguageSet(raw)
        XCTAssertEqual(normalized, ["pt", "en", "ja"])
    }

    func testLegacyBCP47SettingsNormalizedOnRestore() async throws {
        let store = try FeedStore(inMemory: true)

        // Simulate legacy persisted settings with BCP 47 codes
        UserDefaults.standard.set(["pt-BR", "en-US"], forKey: "filterLanguages")
        UserDefaults.standard.set(true, forKey: "filterAutoExpire")
        // Set a recent timestamp so auto-expire doesn't kick in
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "filterSetAt")
        // Persist neutral values for other filters
        UserDefaults.standard.set(nil, forKey: "filterRegion")
        UserDefaults.standard.set([], forKey: "filterTaxonomyNodes")
        UserDefaults.standard.set("All", forKey: "filterContentType")

        // Call restoreFilters directly — this is the actual code path that
        // reads legacy settings and populates activeLanguages
        store.restoreFilters()

        // activeLanguages must contain normalized base codes, not raw BCP 47
        XCTAssertEqual(store.activeLanguages, ["en", "pt"],
                       "restoreFilters must normalize legacy BCP 47 settings to ISO 639-1 base codes")

        // Clean up
        UserDefaults.standard.removeObject(forKey: "filterLanguages")
        UserDefaults.standard.removeObject(forKey: "filterAutoExpire")
        UserDefaults.standard.removeObject(forKey: "filterSetAt")
        UserDefaults.standard.removeObject(forKey: "filterRegion")
        UserDefaults.standard.removeObject(forKey: "filterTaxonomyNodes")
        UserDefaults.standard.removeObject(forKey: "filterContentType")
    }

    func testSetFilterNormalizesLanguagesOnEntry() async throws {
        let store = try FeedStore(inMemory: true)

        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt-BR", "en-US"])

        XCTAssertEqual(store.activeLanguages, ["en", "pt"],
                       "setFilter must normalize BCP 47 codes to base codes")
    }

    // MARK: - Taxonomy eligibility (category/region bypass)

    func testSourceExplicitlyDisabledFlag() {
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(title: "A", url: "https://a.com/feed", category: "Acoustics", region: "global"),
            FeedSource(title: "B", url: "https://b.com/feed", category: "Acoustics", region: "global"),
        ]
        // Disable source A individually
        registry.toggleSource("https://a.com/feed")

        XCTAssertTrue(registry.isSourceExplicitlyDisabled("https://a.com/feed"))
        XCTAssertFalse(registry.isSourceExplicitlyDisabled("https://b.com/feed"))
    }

    func testSourceKeyNormalizesURLVariants() {
        // Trailing slash, http vs https, and www. must all map to the same key
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(title: "A", url: "https://example.com/feed", category: "X", region: "global"),
        ]
        // Disable with trailing slash
        registry.toggleSource("https://example.com/feed/")
        // Check without trailing slash — must still be recognized as disabled
        XCTAssertTrue(registry.isSourceExplicitlyDisabled("https://example.com/feed"),
                      "Trailing-slash variant must match normalized key")
        // Check http variant
        XCTAssertTrue(registry.isSourceExplicitlyDisabled("http://example.com/feed"),
                      "http→https upgrade must converge on same key")
        // Check www variant
        XCTAssertTrue(registry.isSourceExplicitlyDisabled("http://www.example.com/feed"),
                      "www. stripping must converge on same key")
    }

    func testTaxonomySelectionMakesDisabledCategorySourcesEligible() async throws {
        let store = try FeedStore(inMemory: true)

        // Four sources in Acoustics, category disabled
        let sources = [
            FeedSource(title: "Sound1", url: "https://sound1.com/feed", category: "Acoustics", region: "global"),
            FeedSource(title: "Sound2", url: "https://sound2.com/feed", category: "Acoustics", region: "global"),
            FeedSource(title: "Sound3", url: "https://sound3.com/feed", category: "Acoustics", region: "global"),
            FeedSource(title: "Sound4", url: "https://sound4.com/feed", category: "Acoustics", region: "global"),
        ]
        store.registry.sources = sources
        store.registry.toggleCategory("Acoustics")  // disable entire category

        // Normally none are enabled
        XCTAssertFalse(store.registry.isSourceEnabled("https://sound1.com/feed"))
        XCTAssertFalse(store.registry.isSourceEnabled("https://sound2.com/feed"))

        // Build taxonomy tree
        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://sound1.com/feed"))
        let taxonomyURLs = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(taxonomyURLs.count, 4)

        // Set taxonomy filter (simulates selecting Acoustics node)
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        // Settle signal, not a sampled duration: the assertions below read state the flush
        // writes, so wait for the pipeline to reach idle and then assert that it did — a
        // timeout here used to be silent and surfaced later as a confusing content mismatch.
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")

        // All four should now be visible as eligible (category bypassed, none individually disabled)
        // Insert test items for these sources and verify they pass the REAL applyFilters
        let items = sources.map { src in
            FeedItem(id: FeedItem.generateID(sourceURL: src.url, guid: src.url, link: nil),
                     sourceTitle: src.title, sourceURL: src.url, category: "Acoustics",
                     title: "Test Article", excerpt: "Content.",
                     url: src.url + "/article/1", imageURL: nil,
                     publishedAt: Date(), region: "global")
        }
        let persisted = await store.persistFetchedItems(items)
        XCTAssertEqual(persisted.count, 4, "All 4 items should be persisted")

        // This is the real filter pipeline — isSourceEligible, isItemEnabled,
        // cachedTaxonomyFeedURLs, all of it
        let filtered = store.applyFilters(persisted)
        XCTAssertEqual(filtered.count, 4,
                       "applyFilters must keep all 4 taxonomy items when none are individually disabled")
    }

    func testTaxonomySelectionStillBlocksIndividuallyDisabledSource() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "S1", url: "https://s1.com/feed", category: "Acoustics", region: "global"),
            FeedSource(title: "S2", url: "https://s2.com/feed", category: "Acoustics", region: "global"),
        ]
        store.registry.sources = sources
        // Toggle S1 off individually FIRST (category still enabled)
        store.registry.toggleSource("https://s1.com/feed")  // S1 → disabled
        // Then disable the category (S2 now blocked by category, S1 still individually off)
        store.registry.toggleCategory("Acoustics")

        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://s1.com/feed"))

        // Select Acoustics node
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        // Settle signal, not a sampled duration: the assertions below read state the flush
        // writes, so wait for the pipeline to reach idle and then assert that it did — a
        // timeout here used to be silent and surfaced later as a confusing content mismatch.
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")

        // S1 individually disabled → must be blocked
        // S2 category-disabled but taxonomy overrides → must be eligible
        XCTAssertTrue(store.registry.isSourceExplicitlyDisabled("https://s1.com/feed"),
                      "S1 is individually off")
        XCTAssertFalse(store.registry.isSourceExplicitlyDisabled("https://s2.com/feed"),
                       "S2 is NOT individually off")

        let items = sources.map { src in
            FeedItem(id: FeedItem.generateID(sourceURL: src.url, guid: src.url, link: nil),
                     sourceTitle: src.title, sourceURL: src.url, category: "Acoustics",
                     title: "Test", excerpt: "Content.",
                     url: src.url + "/a/1", imageURL: nil,
                     publishedAt: Date(), region: "global")
        }
        let persisted = await store.persistFetchedItems(items)

        // This is the real filter — only S2 should survive
        let filtered = store.applyFilters(persisted)
        XCTAssertEqual(filtered.count, 1,
                       "Only S2 (not individually disabled) should pass taxonomy override")
        XCTAssertEqual(filtered.first?.sourceURL, "https://s2.com/feed",
                       "S2 must be the sole survivor")
    }

    func testClearingTaxonomyRestoresNormalEnablement() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "S1", url: "https://s1.com/feed", category: "Acoustics", region: "global"),
        ]
        store.registry.sources = sources
        store.registry.toggleCategory("Acoustics")

        XCTAssertFalse(store.registry.isSourceEnabled("https://s1.com/feed"),
                       "Category disabled → source not enabled")

        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://s1.com/feed"))

        // Select taxonomy → temporarily eligible
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        // Settle signal, not a sampled duration: the assertions below read state the flush
        // writes, so wait for the pipeline to reach idle and then assert that it did — a
        // timeout here used to be silent and surfaced later as a confusing content mismatch.
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")

        // Clear filters → normal enablement restored
        store.clearAllFilters()
        let clearDeadline = Date().addingTimeInterval(30)
        let waitStart2 = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < clearDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart2)
        XCTAssertEqual(store.loadingState, .idle,
                       "clearing the filters must settle the pipeline (loadingState == .idle) within 30s")

        // Source should be disabled again (category still off, no taxonomy override)
        XCTAssertFalse(store.registry.isSourceEnabled("https://s1.com/feed"),
                       "After clearing taxonomy, normal category disable must be restored")
    }

    // MARK: - Acoustics real-world diagnostic

    /// Acoustics resolves exactly 4 URLs — the four feeds from general_english.opml.
    func testAcousticsResolvesExactlyFourURLs() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "Acoustical Society of America (ASA)", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics Today (ASA Magazine)", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics.org (Resource)", url: "https://acoustics.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Audio Engineering Society (AES)", url: "https://www.aes.org/rss/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        await TaxonomyStore.shared.build(from: sources)

        // Find the Acoustics node
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticstoday.org/feed/"))
        XCTAssertEqual(nodeID, "general/acoustics", "Node ID must be general/acoustics")

        let taxonomyURLs = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(taxonomyURLs.count, 4, "Acoustics must resolve exactly 4 URLs")

        // Verify each URL is normalized correctly in the set
        let normalizedASA = OPMLParser.normalizeURL("https://acousticalsociety.org/rss/")
        let normalizedToday = OPMLParser.normalizeURL("https://acousticstoday.org/feed/")
        let normalizedOrg = OPMLParser.normalizeURL("https://acoustics.org/feed/")
        let normalizedAES = OPMLParser.normalizeURL("https://www.aes.org/rss/")
        XCTAssertTrue(taxonomyURLs.contains(normalizedASA))
        XCTAssertTrue(taxonomyURLs.contains(normalizedToday))
        XCTAssertTrue(taxonomyURLs.contains(normalizedOrg))
        XCTAssertTrue(taxonomyURLs.contains(normalizedAES))

        // Verify AES www→no-www normalization
        XCTAssertEqual(OPMLParser.normalizeURL("https://www.aes.org/rss/"), "https://aes.org/rss")
    }

    /// URL variants of the same source must resolve to the same identity.
    func testAcousticsURLNormalizationVariants() {
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(title: "AES", url: "https://www.aes.org/rss/", category: "Acoustics", region: "topic/General"),
        ]
        // Trailing slash variant
        XCTAssertEqual(OPMLParser.normalizeURL("https://www.aes.org/rss/"), OPMLParser.normalizeURL("https://www.aes.org/rss"))
        // HTTP variant
        XCTAssertEqual(OPMLParser.normalizeURL("http://www.aes.org/rss/"), "https://aes.org/rss")
        // No www, no trailing slash
        XCTAssertEqual(OPMLParser.normalizeURL("https://aes.org/rss"), "https://aes.org/rss")
        XCTAssertEqual(
            OPMLParser.normalizeURL("https://www.aes.org/rss/?utm_source=mail#latest"),
            "https://aes.org/rss"
        )
    }

    /// Acoustics selected, category disabled, no source individually disabled → 4 eligible.
    func testAcousticsEligibilityAllFourEnabled() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "ASA", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics Today", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics.org", url: "https://acoustics.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "AES", url: "https://www.aes.org/rss/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        store.registry.toggleCategory("Acoustics")  // disable entire category

        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticstoday.org/feed/"))

        // Select Acoustics
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        // Settle signal, not a sampled duration: the assertions below read state the flush
        // writes, so wait for the pipeline to reach idle and then assert that it did — a
        // timeout here used to be silent and surfaced later as a confusing content mismatch.
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")

        // Create test items for all 4 sources
        let items = sources.map { src in
            FeedItem(id: FeedItem.generateID(sourceURL: src.url, guid: src.url, link: nil),
                     sourceTitle: src.title, sourceURL: src.url, category: "Acoustics",
                     title: "Article from \(src.title)", excerpt: "Content.",
                     url: src.url + "/a/1", imageURL: nil,
                     publishedAt: Date(), region: "topic/General")
        }
        let persisted = await store.persistFetchedItems(items)
        XCTAssertEqual(persisted.count, 4)

        let filtered = store.applyFilters(persisted)
        XCTAssertEqual(filtered.count, 4, "All 4 Acoustics items must pass filters when none individually disabled")
    }

    /// 4 sources, 1 individually disabled, Acoustics selected → 3 eligible.
    func testAcousticsEligibilityWithOneDisabled() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "ASA", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics Today", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics.org", url: "https://acoustics.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "AES", url: "https://www.aes.org/rss/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        store.registry.toggleSource("https://acousticalsociety.org/rss/")  // disable ASA

        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticstoday.org/feed/"))

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        // Settle signal, not a sampled duration: the assertions below read state the flush
        // writes, so wait for the pipeline to reach idle and then assert that it did — a
        // timeout here used to be silent and surfaced later as a confusing content mismatch.
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")

        let items = sources.map { src in
            FeedItem(id: FeedItem.generateID(sourceURL: src.url, guid: src.url, link: nil),
                     sourceTitle: src.title, sourceURL: src.url, category: "Acoustics",
                     title: "Test", excerpt: "Content.",
                     url: src.url + "/a/1", imageURL: nil,
                     publishedAt: Date(), region: "topic/General")
        }
        let filtered = store.applyFilters(items)
        XCTAssertEqual(filtered.count, 3, "Only 3 of 4 must pass — ASA is individually disabled")
        XCTAssertFalse(filtered.contains { OPMLParser.normalizeURL($0.sourceURL) == OPMLParser.normalizeURL("https://acousticalsociety.org/rss/") },
                       "ASA must be excluded")
    }

    /// Items from Acoustics URLs in SQLite must be loaded by Acoustics taxonomy selection.
    func testAcousticsSQLiteItemsLoadable() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "ASA", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics Today", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        await TaxonomyStore.shared.build(from: sources)

        // Insert items into SQLite
        let item1 = FeedItemRecord(from: FeedItem(
            id: "acoustics-1", sourceTitle: "ASA", sourceURL: "https://acousticalsociety.org/rss/",
            category: "Acoustics", title: "ASA Article", excerpt: "Content",
            url: "https://acousticalsociety.org/rss/1", imageURL: nil,
            publishedAt: Date(), region: "topic/General"), region: "topic/General")
        let item2 = FeedItemRecord(from: FeedItem(
            id: "acoustics-2", sourceTitle: "Acoustics Today", sourceURL: "https://acousticstoday.org/feed/",
            category: "Acoustics", title: "Today Article", excerpt: "Content",
            url: "https://acousticstoday.org/feed/1", imageURL: nil,
            publishedAt: Date(), region: "topic/General"), region: "topic/General")
        let nonAcoustics = FeedItemRecord(from: FeedItem(
            id: "other-1", sourceTitle: "Other", sourceURL: "https://other.com/feed",
            category: "Other", title: "Other Article", excerpt: "Content",
            url: "https://other.com/1", imageURL: nil,
            publishedAt: Date(), region: "global"), region: "global")

        try await store.db.write { db in
            try item1.insert(db)
            try item2.insert(db)
            try nonAcoustics.insert(db)
        }

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticalsociety.org/rss/"))
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        XCTAssertEqual(store.visibleItems.count, 2, "Should load 2 Acoustics items from SQLite")
        XCTAssertTrue(store.visibleItems.allSatisfy { $0.sourceURL.contains("acoustic") || $0.sourceURL.contains("aes") },
                      "All visible items must be from Acoustics sources")
    }

    /// End-to-end: Acoustics selected → 4 taxonomy URLs → 4 eligible sources → 4 items visible.
    /// Uses the real applyFilters pipeline without any network dependency.
    func testAcousticsEndToEndLocalPipeline() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "ASA", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics Today", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Acoustics.org", url: "https://acoustics.org/feed/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "AES", url: "https://www.aes.org/rss/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        store.registry.toggleCategory("Acoustics")  // disable category — taxonomy must bypass

        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticstoday.org/feed/"))
        XCTAssertEqual(nodeID, "general/acoustics")

        let taxonomyURLs = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(taxonomyURLs.count, 4, "Step 1: taxonomy URLs = 4")

        // Insert items into SQLite for all 4 sources
        let items = sources.map { src in
            FeedItemRecord(from: FeedItem(
                id: FeedItem.generateID(sourceURL: src.url, guid: UUID().uuidString, link: nil),
                sourceTitle: src.title, sourceURL: src.url, category: "Acoustics",
                title: "Article from \(src.title)", excerpt: "Test content",
                url: src.url + "/a/\(UUID().uuidString.prefix(8))", imageURL: nil,
                publishedAt: Date(), region: "topic/General"), region: "topic/General")
        }
        try await store.db.write { db in
            for item in items { try item.insert(db) }
        }

        // Apply filter
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        // Final assertions
        let eligibleSources = store.registry.sources.filter {
            store.registry.isSourceExplicitlyDisabled($0.url) == false
        }
        XCTAssertEqual(eligibleSources.count, 4, "Step 2: eligible sources = 4")

        XCTAssertEqual(store.visibleItems.count, 4, "Step 3: visibleItems = 4")
        XCTAssertTrue(store.visibleItems.allSatisfy { item in
            sources.contains { OPMLParser.normalizeURL($0.url) == OPMLParser.normalizeURL(item.sourceURL) }
        }, "All visible items must be from Acoustics sources")
    }

    /// Verify generation tracking prevents stale filter results from overwriting fresh ones.
    func testFilterGenerationPreventsStaleOverwrite() async throws {
        let store = try FeedStore(inMemory: true)

        let sources = [
            FeedSource(title: "ASA", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Today", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        await TaxonomyStore.shared.build(from: sources)

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticstoday.org/feed/"))

        // Insert ASA items into SQLite
        let asaItem = FeedItemRecord(from: FeedItem(
            id: "asa-1", sourceTitle: "ASA", sourceURL: "https://acousticalsociety.org/rss/",
            category: "Acoustics", title: "ASA Article", excerpt: "Content",
            url: "https://acousticalsociety.org/rss/1", imageURL: nil,
            publishedAt: Date(), region: "topic/General"), region: "topic/General")
        try await store.db.write { db in try asaItem.insert(db) }

        // Apply Acoustics filter
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        let itemsAfterAcoustics = store.visibleItems.count
        XCTAssertEqual(itemsAfterAcoustics, 1, "Should have 1 ASA item")

        // Clear filters → all items should be visible again (no taxonomy filter)
        // The ASA item from SQLite will appear since clearAllFilters reloads without taxonomy restriction
        store.clearAllFilters()
        let clearDeadline = Date().addingTimeInterval(30)
        let waitStart2 = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < clearDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) pipeline settle", since: waitStart2)
        XCTAssertEqual(store.loadingState, .idle,
                       "clearing the filters must settle the pipeline (loadingState == .idle) within 30s")

        // After clearing filters, the ASA item should still be visible (no taxonomy filter = show all)
        XCTAssertGreaterThan(store.visibleItems.count, 0, "Items should remain visible after clearing filters")
    }

    // MARK: - Single-feed category validation

    func testSingleFeedCategoryResolution() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(title: "Sententiae Antiquae", url: "https://sententiaeantiquae.com/feed/",
                                category: "Greek & Roman Mythology", region: "topic/Arts_Culture")
        store.registry.sources = [source]
        await TaxonomyStore.shared.build(from: [source])

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://sententiaeantiquae.com/feed/"))
        let urls = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(urls.count, 1, "Single-feed category must resolve exactly 1 URL")

        // Insert item and verify filter
        let item = FeedItemRecord(from: FeedItem(
            id: FeedItem.generateID(sourceURL: source.url, guid: "g1", link: nil),
            sourceTitle: source.title, sourceURL: source.url, category: source.category,
            title: "Test", excerpt: "Content", url: source.url + "/1", imageURL: nil,
            publishedAt: Date(), region: source.region), region: source.region)
        try await store.db.write { db in try item.insert(db) }

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.count, 1, "Single-feed category must show exactly 1 item")
    }

    // MARK: - Many-feeds category validation

    func testManyFeedsCategoryResolution() async throws {
        let store = try FeedStore(inMemory: true)
        // Create 20 synthetic feeds in one category
        let sources = (0..<20).map { i in
            FeedSource(title: "Feed\(i)", url: "https://feed\(i).com/rss",
                       category: "Podcasts", region: "countries/italy")
        }
        store.registry.sources = sources
        await TaxonomyStore.shared.build(from: sources)

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://feed0.com/rss"))
        let urls = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(urls.count, 20, "Many-feeds category must resolve all 20 URLs")

        // Insert 1 item per source
        let items = sources.map { src in
            FeedItemRecord(from: FeedItem(
                id: FeedItem.generateID(sourceURL: src.url, guid: UUID().uuidString, link: nil),
                sourceTitle: src.title, sourceURL: src.url, category: "Podcasts",
                title: "Item from \(src.title)", excerpt: "Content",
                url: src.url + "/a/1", imageURL: nil,
                publishedAt: Date(), region: "countries/italy"), region: "countries/italy")
        }
        try await store.db.write { db in for item in items { try item.insert(db) } }

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.count, 20, "Many-feeds category must show all 20 items")
    }

    // MARK: - Audio/podcast category validation

    func testPodcastCategoryFiltering() async throws {
        let store = try FeedStore(inMemory: true)
        // Podcast feed with audio URL
        let source = FeedSource(title: "NPR Wait Wait", url: "https://waitwait.npr.org/feed",
                                category: "More Comedy Podcasts", region: "topic/Entertainment", mediaKind: .audio)
        store.registry.sources = [source]
        await TaxonomyStore.shared.build(from: [source])

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://waitwait.npr.org/feed"))

        let item = FeedItemRecord(from: FeedItem(
            id: FeedItem.generateID(sourceURL: source.url, guid: "pod1", link: nil),
            sourceTitle: source.title, sourceURL: source.url, category: source.category,
            title: "Comedy Podcast Episode", excerpt: "Funny stuff",
            url: source.url + "/ep1", imageURL: nil,
            publishedAt: Date(), audioURL: "https://npr.org/audio.mp3", duration: 3600,
            region: source.region), region: source.region)
        try await store.db.write { db in try item.insert(db) }

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.count, 1)
        XCTAssertTrue(store.visibleItems.first?.isPodcast ?? false, "Item must be identified as podcast")
    }

    // MARK: - Video category validation

    func testVideoCategoryFiltering() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(title: "Sorted Food", url: "https://www.youtube.com/feeds/videos.xml?channel_id=UCFallback",
                                category: "YouTube — Cooking Channels", region: "topic/Food_Drink", mediaKind: .video)
        store.registry.sources = [source]
        await TaxonomyStore.shared.build(from: [source])

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: source.url))

        let item = FeedItemRecord(from: FeedItem(
            id: FeedItem.generateID(sourceURL: source.url, guid: "vid1", link: nil),
            sourceTitle: source.title, sourceURL: source.url, category: source.category,
            title: "Cooking Tutorial", excerpt: "Learn to cook",
            url: "https://youtube.com/watch?v=abc123", imageURL: nil,
            publishedAt: Date(), region: source.region), region: source.region)
        try await store.db.write { db in try item.insert(db) }

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.count, 1)
        XCTAssertTrue(store.visibleItems.first?.isYouTube ?? false, "Item must be identified as YouTube video")
    }

    // MARK: - Country-based category validation

    func testCountryCategoryFiltering() async throws {
        let store = try FeedStore(inMemory: true)
        let sources = [
            FeedSource(title: "Echorouk", url: "https://www.echoroukonline.com/rss/", category: "News", region: "countries/algeria"),
            FeedSource(title: "Algerie 360", url: "https://www.algerie360.com/rss/", category: "News", region: "countries/algeria"),
        ]
        store.registry.sources = sources
        await TaxonomyStore.shared.build(from: sources)

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://www.echoroukonline.com/rss/"))
        // Verify it's under countries/algeria path
        XCTAssertTrue(nodeID.hasPrefix("countries/") || nodeID.hasPrefix("algeria"),
                      "Country category node must be under countries hierarchy")

        let urls = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(urls.count, 2)

        let items = sources.map { src in
            FeedItemRecord(from: FeedItem(
                id: FeedItem.generateID(sourceURL: src.url, guid: UUID().uuidString, link: nil),
                sourceTitle: src.title, sourceURL: src.url, category: "News",
                title: "News from \(src.title)", excerpt: "Content",
                url: src.url + "/a/1", imageURL: nil,
                publishedAt: Date(), region: "countries/algeria"), region: "countries/algeria")
        }
        try await store.db.write { db in for item in items { try item.insert(db) } }

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.count, 2)
    }

    // MARK: - Individually disabled feed still blocked under taxonomy

    func testIndividuallyDisabledFeedBlockedUnderTaxonomy() async throws {
        let store = try FeedStore(inMemory: true)
        let sources = [
            FeedSource(title: "ASA", url: "https://acousticalsociety.org/rss/", category: "Acoustics", region: "topic/General"),
            FeedSource(title: "Today", url: "https://acousticstoday.org/feed/", category: "Acoustics", region: "topic/General"),
        ]
        store.registry.sources = sources
        // Disable ASA individually, then disable entire category
        store.registry.toggleSource("https://acousticalsociety.org/rss/")
        store.registry.toggleCategory("Acoustics")

        await TaxonomyStore.shared.build(from: sources)
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://acousticstoday.org/feed/"))

        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")

        let items = sources.map { src in
            FeedItem(id: FeedItem.generateID(sourceURL: src.url, guid: src.url, link: nil),
                     sourceTitle: src.title, sourceURL: src.url, category: "Acoustics",
                     title: "Test", excerpt: "Content", url: src.url + "/1", imageURL: nil,
                     publishedAt: Date(), region: "topic/General")
        }
        let persisted = await store.persistFetchedItems(items)
        let filtered = store.applyFilters(persisted)
        XCTAssertEqual(filtered.count, 1, "ASA (individually disabled) must be blocked; Today must pass")
        // sourceURL is now normalized during persistence (no trailing slash)
        let todayURL = OPMLParser.normalizeURL("https://acousticstoday.org/feed/")
        XCTAssertEqual(OPMLParser.normalizeURL(filtered.first?.sourceURL ?? ""), todayURL)
    }

    // MARK: - Category with no recent items (graceful empty state)

    func testCategoryWithNoItemsShowsEmptyState() async throws {
        let store = try FeedStore(inMemory: true)
        let sources = [
            FeedSource(title: "EmptyFeed", url: "https://empty.example.com/feed", category: "Archived", region: "topic/General"),
        ]
        store.registry.sources = sources
        await TaxonomyStore.shared.build(from: sources)

        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://empty.example.com/feed"))
        let urls = TaxonomyStore.shared.feedURLs(inSubtreesOf: [nodeID])
        XCTAssertEqual(urls.count, 1)

        // No items in SQLite → filter should show empty state gracefully
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.loadingState != .idle && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recordWait("\(self.name) pipeline settle", since: waitStart)
        XCTAssertEqual(store.loadingState, .idle,
                       "the feed pipeline must settle (loadingState == .idle) within 30s of the filter change")
        XCTAssertEqual(store.visibleItems.count, 0, "Category with no items must show 0 visible items")
        // App must not crash, loadingState must settle
        XCTAssertEqual(store.loadingState, .idle, "Loading state must settle even with empty results")
    }

    // MARK: - Bookmark Stamping

    func testStampedPreservesBookmarkStateFromRealIDs() {
        // Verify the stamping function passes through real bookmark IDs (not [])
        let item = FeedItem(id: "bm-test", sourceTitle: "S", sourceURL: "https://x.com/feed",
                           category: "News", title: "Test", excerpt: "E",
                           url: "https://x.com/1", imageURL: nil, publishedAt: Date(),
                           audioURL: nil, duration: nil, region: "global")

        // With real bookmark IDs — item should be stamped as bookmarked
        let stamped = item.stamped(readItemIDs: [], bookmarkItemIDs: ["bm-test"])
        XCTAssertTrue(stamped.isBookmarked, "Item whose ID is in bookmarkItemIDs must be stamped as bookmarked")

        // With empty bookmark IDs — item should NOT be bookmarked
        let notBookmarked = item.stamped(readItemIDs: [], bookmarkItemIDs: [])
        XCTAssertFalse(notBookmarked.isBookmarked, "Item stamped with empty set must not be bookmarked")

        // With unrelated bookmark IDs — item should NOT be bookmarked
        let unrelated = item.stamped(readItemIDs: [], bookmarkItemIDs: ["other-id"])
        XCTAssertFalse(unrelated.isBookmarked, "Item whose ID is not in bookmarkItemIDs must not be bookmarked")
    }

    // MARK: - Reservoir Flush Ordering

    func testPendingReservoirFlushCancelsDebounceAndCommitsImmediately() async throws {
        let store = try FeedStore(inMemory: true)
        store.registry.sources = [
            FeedSource(title: "S", url: "https://x.com/feed", category: "News", region: "global")
        ]
        let item = FeedItem(id: "pending-flush", sourceTitle: "S",
                            sourceURL: "https://x.com/feed",
                            category: "News", title: "Pending", excerpt: "E",
                            url: "https://x.com/1", imageURL: nil,
                            publishedAt: Date(), audioURL: nil,
                            duration: nil, region: "global")

        store.throttledReservoirAppend([item])

        let started = Date()
        await store.flushPendingReservoirForTesting()
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 2.5, "Explicit flush must not wait for the 3s debounce")
        XCTAssertEqual(store.visibleItems.map(\.id), ["pending-flush"])
        XCTAssertEqual(store.reservoirCount, 0)
    }

    func testBalancedCandidatePoolProtectsSmallProvidersFromProlificSource() {
        func item(_ id: String, source: String) -> FeedItem {
            FeedItem(id: id, sourceTitle: source, sourceURL: "https://\(source).com/feed",
                     category: "News", title: id, excerpt: "E",
                     url: "https://example.com/\(id)", imageURL: nil,
                     publishedAt: Date(), region: "global")
        }

        let prolific = (0..<50).map { item("a-\($0)", source: "a") }
        let small = [item("b-0", source: "b"), item("c-0", source: "c"), item("d-0", source: "d")]

        let selected = FeedStore.balancedCandidatePool(
            prolific + small, limit: 12, initialPerSource: 2
        )

        XCTAssertEqual(selected.count, 12)
        XCTAssertTrue(Set(selected.prefix(5).map(\.sourceURL)).isSuperset(of: small.map(\.sourceURL)))
    }

    func testBalancedCandidatePoolRoundRobinsOverflowBetweenProviders() {
        func items(source: String, count: Int) -> [FeedItem] {
            (0..<count).map { index in
                FeedItem(id: "\(source)-\(index)", sourceTitle: source,
                         sourceURL: "https://\(source).com/feed", category: "News",
                         title: "Item \(index)", excerpt: "E",
                         url: "https://example.com/\(source)/\(index)", imageURL: nil,
                         publishedAt: Date(), region: "global")
            }
        }

        let selected = FeedStore.balancedCandidatePool(
            items(source: "a", count: 30)
                + items(source: "b", count: 6)
                + items(source: "c", count: 6),
            limit: 18,
            initialPerSource: 2
        )
        let counts = Dictionary(grouping: selected, by: \.sourceURL).mapValues(\.count)

        XCTAssertEqual(counts["https://a.com/feed"], 6)
        XCTAssertEqual(counts["https://b.com/feed"], 6)
        XCTAssertEqual(counts["https://c.com/feed"], 6)
    }

    func testBalancedCandidatePoolTreatsGoogleNewsQueriesAsOneProvider() {
        func items(sourceURL: String, prefix: String) -> [FeedItem] {
            (0..<10).map { index in
                FeedItem(
                    id: "\(prefix)-\(index)", sourceTitle: prefix,
                    sourceURL: sourceURL, category: "News",
                    title: "Item \(index)", excerpt: "E",
                    url: "https://example.com/\(prefix)/\(index)", imageURL: nil,
                    publishedAt: Date(), region: "global"
                )
            }
        }

        let googleNews = (0..<3).flatMap { query in
            items(
                sourceURL: "https://news.google.com/rss/search?q=topic-\(query)&hl=zh",
                prefix: "google-\(query)"
            )
        }
        let direct = (0..<3).flatMap { provider in
            items(sourceURL: "https://publisher-\(provider).cn/feed", prefix: "direct-\(provider)")
        }

        let selected = FeedStore.balancedCandidatePool(
            googleNews + direct, limit: 16, initialPerSource: 2
        )
        let counts = Dictionary(grouping: selected, by: Reservoir.providerKey).mapValues(\.count)

        XCTAssertEqual(counts["aggregator:news.google.com"], 4)
        XCTAssertEqual(Set(selected.map(Reservoir.providerKey)).count, 4)
        XCTAssertTrue(counts.values.allSatisfy { $0 == 4 })
    }

    func testBalancedCandidatePoolReservesAudioAndVideoInMixedResults() {
        func item(_ id: String, source: String, url: String, audioURL: String? = nil) -> FeedItem {
            FeedItem(
                id: id,
                sourceTitle: source,
                sourceURL: "https://\(source).example/feed",
                category: "General",
                title: id,
                excerpt: "Excerpt",
                url: url,
                imageURL: nil,
                publishedAt: Date(),
                audioURL: audioURL,
                region: "global"
            )
        }

        let text = (0..<300).map {
            item("text-\($0)", source: "text-\($0 / 10)", url: "https://example.com/text/\($0)")
        }
        let audio = (0..<12).map {
            item("audio-\($0)", source: "podcast-\($0 / 3)",
                 url: "https://example.com/audio/\($0)",
                 audioURL: "https://cdn.example.com/audio/\($0).mp3")
        }
        let video = (0..<12).map {
            item("video-\($0)", source: "video-\($0 / 3)",
                 url: "https://youtube.com/watch?v=video\($0)")
        }

        let selected = FeedStore.balancedCandidatePool(text + audio + video, limit: 60)

        XCTAssertEqual(selected.count, 60)
        XCTAssertTrue(selected.contains(where: \.isPodcast))
        XCTAssertTrue(selected.contains(where: \.isYouTube))
    }

    func testBalancedCandidatePoolToleratesRepeatedSourceOrder() {
        let items = (0..<4).map { index in
            FeedItem(
                id: "clockify-\(index)", sourceTitle: "Clockify Blog",
                sourceURL: "https://clockify.me/blog/feed", category: "News",
                title: "Item \(index)", excerpt: "E",
                url: "https://example.com/\(index)", imageURL: nil,
                publishedAt: Date(), region: "global"
            )
        }

        let selected = FeedStore.balancedCandidatePool(
            items,
            limit: 4,
            initialPerSource: 0
        )

        XCTAssertEqual(selected.map(\.id), items.map(\.id))
    }

    func testBundledStarterCatalogProvidesLanguageMatchedVariety() async {
        let sources = await FeedStore.bundledStarterSources(language: "en", limit: 30)
        let repeated = await FeedStore.bundledStarterSources(language: "en", limit: 30)

        XCTAssertEqual(sources.count, 30)
        XCTAssertTrue(sources.allSatisfy { $0.language == "en" })
        XCTAssertGreaterThanOrEqual(Set(sources.map(\.category)).count, 8)
        XCTAssertEqual(
            sources.map(\.url),
            repeated.map(\.url),
            "The first-run editorial runway must never depend on randomness"
        )
        XCTAssertTrue(sources.allSatisfy {
            CuratedPreferenceEngine.editorialAssessment(for: $0).isEligible
        })
    }

    func testColdStartRunwayRequiresBreadthNotJustItemVolume() {
        func items(sourceCount: Int, itemsPerSource: Int) -> [FeedItem] {
            (0..<sourceCount).flatMap { source in
                (0..<itemsPerSource).map { index in
                    FeedItem(
                        id: "\(source)-\(index)", sourceTitle: "Source \(source)",
                        sourceURL: "https://source\(source).example/feed",
                        category: "Category \(source % 8)", title: "Item \(index)",
                        excerpt: "Excerpt", url: "https://example.com/\(source)/\(index)",
                        imageURL: nil, publishedAt: Date(), region: "global", language: "en"
                    )
                }
            }
        }

        XCTAssertFalse(FeedStore.coldStartRunwayIsUseful(items(sourceCount: 5, itemsPerSource: 20)))
        XCTAssertFalse(FeedStore.coldStartRunwayIsUseful(items(sourceCount: 99, itemsPerSource: 2)))
        XCTAssertTrue(FeedStore.coldStartRunwayIsUseful(items(sourceCount: 100, itemsPerSource: 1)))
        XCTAssertTrue(FeedStore.coldStartRunwayIsUseful(
            items(sourceCount: 25, itemsPerSource: 1),
            targetSourceCount: 25
        ))
    }

    /// The **publish** gate: a full page of items with a diversity *floor* — not a screenful, and not one
    /// provider per item.
    ///
    /// The item floor is what stops the `Loading → partial → better` sequence the review forbids (twelve
    /// items appeared, the reader started scrolling, and the page grew underneath them). The provider
    /// floor does not mirror the item count: demanding `Reservoir.pageSize` distinct providers made the
    /// gate unreachable, because the cold-start fetch stops at three successful sources by design — the
    /// batch that produced 70 real items could never satisfy `count == providers`, and the measured cost
    /// was that whole batch withheld behind a false "No articles found for…" surface for the last 18 s of
    /// a 54 s cold start.
    func testColdStartPageGateRequiresAFullPageOfDistinctProviders() {
        func items(sourceCount: Int, itemsPerSource: Int) -> [FeedItem] {
            (0..<sourceCount).flatMap { source in
                (0..<itemsPerSource).map { index in
                    FeedItem(
                        id: "\(source)-\(index)", sourceTitle: "Source \(source)",
                        sourceURL: "https://source\(source).example/feed",
                        category: "Category \(source % 8)", title: "Item \(index)",
                        excerpt: "Excerpt", url: "https://example.com/\(source)/\(index)",
                        imageURL: nil, publishedAt: Date(), region: "global", language: "en"
                    )
                }
            }
        }

        XCTAssertFalse(FeedStore.coldStartPageIsReady(items(sourceCount: 6, itemsPerSource: 2)),
                       "twelve items is a screenful, not a page")
        XCTAssertFalse(FeedStore.coldStartPageIsReady(items(sourceCount: 1, itemsPerSource: 40)),
                       "one provider is a single channel, however many items it delivered")
        XCTAssertTrue(FeedStore.coldStartPageIsReady(items(sourceCount: Reservoir.pageSize, itemsPerSource: 1)),
                      "a page from a page's worth of providers")
        XCTAssertTrue(FeedStore.coldStartPageIsReady(items(sourceCount: 3, itemsPerSource: 30)),
                      "the measured cold-start shape: 70 publishable items from the three sources the fetch stops at")
    }

    // MARK: - HTTP Legacy Alias Compatibility

    func testInMemoryFilterMatchesHTTPSourceForHTTPItem() async throws {
        let store = try FeedStore(inMemory: true)

        // Register source with https URL (as normalizeURL produces)
        let source = FeedSource(title: "Legacy Blog", url: "https://legacy.com/feed",
                                category: "News", region: "global")
        store.registry.sources = [source]
        await TaxonomyStore.shared.build(from: [source])
        let nodeID = try XCTUnwrap(TaxonomyStore.shared.nodeID(for: "https://legacy.com/feed"))

        // Activate taxonomy filter — this populates cachedTaxonomyFeedURLs
        store.setFilter(region: nil, nodeIDs: [nodeID], type: .all, languages: [])

        // Item with http:// URL (legacy row from v1-v5 era)
        let legacyItem = FeedItem(id: "http-item", sourceTitle: "S",
                                  sourceURL: "http://legacy.com/feed",
                                  category: "News", title: "Legacy", excerpt: "E",
                                  url: "http://legacy.com/1", imageURL: nil, publishedAt: Date(),
                                  audioURL: nil, duration: nil, region: "global")

        // applyFilters must not reject http:// items when https:// is in taxonomy
        let filtered = store.applyFilters([legacyItem])
        XCTAssertEqual(filtered.count, 1,
                       "http:// legacy source_url must survive in-memory filter when https:// counterpart is in taxonomy")
    }

    func testRegistrySourceLookupHandlesHTTPSchemeDifference() {
        let store = try! FeedStore(inMemory: true)

        // Source registered with https
        let source = FeedSource(title: "Test", url: "https://example.com/feed",
                                category: "News", region: "global")
        store.registry.sources = [source]

        // Legacy item with http:// — should still match via normalizeURL
        let isEnabled = store.registry.isSourceEnabled("http://example.com/feed")
        XCTAssertTrue(isEnabled, "Registry must match http:// source URLs via normalizeURL")
    }

    // MARK: - Language Filter: Content Type + Language Interaction

    func testVideoFilterWithPortugueseLanguageExcludesNonPortuguese() {
        // pt item + pt selected → passes
        XCTAssertTrue(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: "pt", selectedLanguages: ["pt"], deviceLanguage: "en"))

        // tr item + pt selected → blocked
        XCTAssertFalse(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: "tr", selectedLanguages: ["pt"], deviceLanguage: "en"))

        // en item + pt selected → blocked
        XCTAssertFalse(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: "en", selectedLanguages: ["pt"], deviceLanguage: "en"))

        // nil item + pt selected + device en → blocked (device doesn't match pt)
        XCTAssertFalse(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: nil, selectedLanguages: ["pt"], deviceLanguage: "en"))
    }

    func testEmptyLanguageSelectionShowsAllUnlessUserExplicitlyCleared() {
        // No language filter → all pass
        XCTAssertTrue(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: "tr", selectedLanguages: [], deviceLanguage: "en"))
        XCTAssertTrue(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: "pt", selectedLanguages: [], deviceLanguage: "en"))
        XCTAssertTrue(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: nil, selectedLanguages: [], deviceLanguage: "en"))
    }

    func testNilLanguageItemBlockedWhenDeviceLanguageSelected() {
        // nil item + en selected + device en → blocked (unknown is not en)
        XCTAssertFalse(FeedStore.languageFilterMatchesNormalized(
            itemLanguage: nil, selectedLanguages: ["en"], deviceLanguage: "en"))
    }

    func testSetFilterImmediatelyRemovesVisibleItemsOutsideSelectedLanguage() async throws {
        let store = try FeedStore(inMemory: true)
        let englishURL = "https://en.example/feed"
        let portugueseURL = "https://pt.example/feed"
        store.registry.sources = [
            FeedSource(title: "English", url: englishURL,
                       category: "News", region: "global", language: "en"),
            FeedSource(title: "Portuguese", url: portugueseURL,
                       category: "News", region: "global", language: "pt"),
        ]

        let englishItem = FeedItem(
            id: "en-visible", sourceTitle: "English", sourceURL: englishURL,
            category: "News", title: "English item", excerpt: "English content",
            url: "https://en.example/1", imageURL: nil, publishedAt: Date(),
            region: "global", language: "en"
        )
        let portugueseItem = FeedItem(
            id: "pt-visible", sourceTitle: "Portuguese", sourceURL: portugueseURL,
            category: "News", title: "Item em portugues", excerpt: "Conteudo em portugues",
            url: "https://pt.example/1", imageURL: nil, publishedAt: Date(),
            region: "global", language: "pt"
        )

        // Persist items to SQLite so filter reload can find them.
        try await store.db.write { db in
            try FeedItemRecord(from: englishItem, region: "global", language: englishItem.language).insert(db)
            try FeedItemRecord(from: portugueseItem, region: "global", language: portugueseItem.language).insert(db)
        }

        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["en"])

        // Wait for async filter reload to complete.
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.count < 1 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication (count)", since: waitStart)

        XCTAssertEqual(store.visibleItems.map(\.id), ["en-visible"],
                       "Selecting English should show only English items after reload")
    }

    func testDetectedLanguageOverridesWrongSourceLanguage() async {
        // When source says "en" but content is clearly Japanese,
        // detection should return "ja" — not blindly trust the source.
        let store = try! FeedStore(inMemory: true)
        let source = FeedSource(title: "YouTube Channel", url: "https://youtube.com/feed",
                                category: "General", region: "global",
                                language: "en")  // OPML says English
        store.registry.sources = [source]

        let item = FeedItem(
            id: "ja-video", sourceTitle: "YouTube",
            sourceURL: "https://youtube.com/feed",
            category: "General", title: "日本語のニュースまとめ 2024年最新情報をお届けします",
            excerpt: "本日は日本国内の最新ニュースを詳しく解説していきます。",
            url: "https://youtube.com/watch?v=test", imageURL: nil,
            publishedAt: Date(), region: "global",
            language: nil  // item has no explicit language — must be detected
        )

        let result = await store.persistFetchedItems([item])
        XCTAssertEqual(result.count, 1, "Japanese video should not be discarded")
        // The detected language should be Japanese, not English from the source
        if let lang = result.first?.language {
            XCTAssertEqual(lang, "ja",
                "Japanese-content video from English-tagged OPML should be detected as ja, got: \(lang)")
        } else {
            XCTFail("Language must be resolved for this item")
        }
    }

    func testIncidentalHanDoesNotTurnEnglishArticleChinese() {
        let language = FeedStore.resolvedLanguage(
            title: "The Lure of Jinxuan (金萱): Following a Tea Cultivar",
            excerpt: "This article follows Taiwan's celebrated tea cultivar across places, names, and sensory identities.",
            explicitLanguage: "zh"
        )

        XCTAssertEqual(language, "en")
    }

    func testChineseTextStillResolvesAsChineseWithoutScriptShortcut() {
        let language = FeedStore.resolvedLanguage(
            title: "中国茶文化的历史与现代发展",
            excerpt: "这篇文章介绍中国茶叶的种植方式、传统工艺以及现代市场的发展趋势。"
        )

        XCTAssertEqual(language, "zh")
    }

    func testRecoversGoogleNewsPublisherFromStoredArticleTitle() {
        XCTAssertEqual(
            FeedStore.googleNewsPublisher(fromArticleTitle: "咖啡的功效与副作用_哑评 - 新浪网"),
            "新浪网"
        )
        XCTAssertNil(FeedStore.googleNewsPublisher(fromArticleTitle: "没有发布者后缀"))
    }

    func testDetectedLanguageOverridesEnglishSourceForRussianContent() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://youtube.com/feeds/videos.xml?channel_id=russian"
        store.registry.sources = [
            FeedSource(
                title: "Russian channel mislabeled in catalogue",
                url: sourceURL,
                category: "Video",
                region: "global",
                language: "en"
            )
        ]
        let item = FeedItem(
            id: "ru-video",
            sourceTitle: "Лунтик",
            sourceURL: sourceURL,
            category: "Video",
            title: "Лунтик Футбольный праздник Сборник мультиков для детей",
            excerpt: "No description",
            url: "https://youtube.com/watch?v=russian",
            imageURL: nil,
            publishedAt: Date(),
            region: "global",
            language: nil
        )

        let result = await store.persistFetchedItems([item])

        XCTAssertEqual(try XCTUnwrap(result.first).language, "ru")
        XCTAssertFalse(FeedStore.languageFilterMatches(
            itemLanguage: result.first?.language,
            selectedLanguages: ["en"],
            deviceLanguage: "en"
        ))
    }

    func testAzerbaijaniOrthographyOverridesEnglishSource() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://modern.az/rss"
        store.registry.sources = [
            FeedSource(
                title: "Modern",
                url: sourceURL,
                category: "News",
                region: "countries/azerbaijan",
                language: "en"
            )
        ]
        let item = FeedItem(
            id: "azerbaijani-item",
            sourceTitle: "Modern",
            sourceURL: sourceURL,
            category: "News",
            title: "Azərbaycan İraqa 1 milyonluq peçenye göndərdi",
            excerpt: "Modern.az xəbər verir ki, məlumat bu gün açıqlanıb.",
            url: "https://modern.az/item",
            imageURL: nil,
            publishedAt: Date(),
            region: "countries/azerbaijan",
            language: nil
        )

        let result = await store.persistFetchedItems([item])

        XCTAssertEqual(result.first?.language, "az")
        XCTAssertFalse(FeedStore.languageFilterMatches(
            itemLanguage: result.first?.language,
            selectedLanguages: ["en"],
            deviceLanguage: "en"
        ))
    }

    func testBengaliScriptOverridesIncorrectItemLanguage() async throws {
        let store = try FeedStore(inMemory: true)
        let item = FeedItem(
            id: "bengali-item",
            sourceTitle: "Bangla Quran",
            sourceURL: "https://example.com/bangla.xml",
            category: "Podcast",
            title: "আল কোরআন বাংলা অনুবাদ সহ",
            excerpt: "Quran recitation with Bangla translation",
            url: "https://example.com/episode",
            imageURL: nil,
            publishedAt: Date(),
            region: "global",
            language: "en"
        )

        let result = await store.persistFetchedItems([item])

        XCTAssertEqual(result.first?.language, "bn")
        XCTAssertFalse(FeedStore.languageFilterMatches(
            itemLanguage: result.first?.language,
            selectedLanguages: ["en"],
            deviceLanguage: "en"
        ))
    }

    func testSourceWithCorrectLanguageIsPreserved() async {
        // When source says "pt" and content IS Portuguese, detection
        // should confirm "pt" — not override with something else.
        let store = try! FeedStore(inMemory: true)
        let source = FeedSource(title: "Brazilian Channel", url: "https://br.com/feed",
                                category: "News", region: "countries/brazil",
                                language: "pt")
        store.registry.sources = [source]

        let item = FeedItem(
            id: "pt-video", sourceTitle: "Brazilian News",
            sourceURL: "https://br.com/feed",
            category: "News", title: "Notícias do Brasil hoje",
            excerpt: "Confira as principais notícias do Brasil nesta semana.",
            url: "https://br.com/video", imageURL: nil,
            publishedAt: Date(), region: "countries/brazil",
            language: nil
        )

        let result = await store.persistFetchedItems([item])
        // Source is pt, content is pt — should stay pt
        if let lang = result.first?.language {
            XCTAssertEqual(lang, "pt",
                "Portuguese content from Portuguese source should stay pt, got: \(lang)")
        }
    }

    func testSourceLanguageNotOverriddenByShortContradictoryText() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(title: "Brazilian Channel", url: "https://br-short.com/feed",
                                category: "News", region: "countries/brazil",
                                language: "pt")
        store.registry.sources = [source]

        let item = FeedItem(
            id: "short-source-lang", sourceTitle: "Brazilian News",
            sourceURL: "https://br-short.com/feed",
            category: "News", title: "Breaking update",
            excerpt: "Live now",
            url: "https://br-short.com/video", imageURL: nil,
            publishedAt: Date(), region: "countries/brazil",
            language: nil
        )

        let result = await store.persistFetchedItems([item])
        let returned = try XCTUnwrap(result.first)
        XCTAssertEqual(returned.language, "pt",
                       "Short ambiguous text must not override an explicit source language")
    }

    func testSQLiteLanguageFilterExcludesUnknownLanguageVideos() async throws {
        let store = try FeedStore(inMemory: true)
        let ptURL = "https://youtube.com/feeds/videos.xml?channel_id=pt"
        let unknownURL = "https://youtube.com/feeds/videos.xml?channel_id=unknown"
        store.registry.sources = [
            FeedSource(title: "PT", url: ptURL, category: "Video", region: "global", mediaKind: .video, language: "pt"),
            FeedSource(title: "Unknown", url: unknownURL, category: "Video", region: "global", mediaKind: .video, language: nil),
        ]

        let ptItem = FeedItemRecord(from: FeedItem(
            id: "pt-video-db", sourceTitle: "PT", sourceURL: ptURL,
            category: "Video", title: "Video em portugues", excerpt: "Conteudo",
            url: "https://youtube.com/watch?v=pt", imageURL: nil,
            publishedAt: Date(), region: "global",
            language: "pt"
        ), region: "global", language: "pt")
        let unknownItem = FeedItemRecord(from: FeedItem(
            id: "unknown-video-db", sourceTitle: "Unknown", sourceURL: unknownURL,
            category: "Video", title: "Unknown video", excerpt: "Content",
            url: "https://youtube.com/watch?v=unknown", imageURL: nil,
            publishedAt: Date(), region: "global",
            language: nil
        ), region: "global", language: nil)

        try await store.db.write { db in
            try ptItem.insert(db)
            try unknownItem.insert(db)
        }

        store.setFilter(region: nil, nodeIDs: [], type: .video, languages: ["pt"])

        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        XCTAssertEqual(store.visibleItems.map(\.id), ["pt-video-db"],
                       "SQLite reload must not include unknown-language videos for an active language filter")
    }

    func testTopLevelVideoFilterQueriesCatalogueButRespectsExplicitSourceOptOut() throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://www.youtube.com/feeds/videos.xml?channel_id=country-video"
        store.registry.sources = [
            FeedSource(
                title: "Country Video",
                url: sourceURL,
                category: "Video",
                region: "countries/brazil",
                mediaKind: .video,
                language: "en"
            ),
        ]
        store.registry.toggleRegion("countries/brazil")
        XCTAssertFalse(store.registry.isSourceEnabled(sourceURL))

        store.beginFilterEditing()
        store.setFilter(
            region: nil,
            nodeIDs: [],
            type: .video,
            languages: ["en"]
        )
        let item = FeedItem(
            id: "country-video-item",
            sourceTitle: "Country Video",
            sourceURL: sourceURL,
            category: "Video",
            title: "A useful English video",
            excerpt: "Fresh content from the wider catalogue.",
            url: "https://www.youtube.com/watch?v=country-video",
            imageURL: nil,
            publishedAt: Date(),
            region: "countries/brazil",
            language: "en"
        )

        XCTAssertEqual(store.applyFilters([item]).map(\.id), [item.id])

        store.registry.toggleRegion("countries/brazil")
        store.registry.toggleSource(sourceURL)
        XCTAssertTrue(store.registry.isSourceExplicitlyDisabled(sourceURL))
        XCTAssertTrue(store.applyFilters([item]).isEmpty)
    }

    // MARK: - Clear All Filters + Content Type Integration

    func testClearAllFiltersThenSelectVideoHonorsLanguageFlag() async throws {
        let store = try FeedStore(inMemory: true)

        let deviceLang = FeedStore.normalizedLanguageCode(
            Locale.current.language.languageCode?.identifier
        ) ?? "en"
        let source = FeedSource(title: "Test", url: "https://test.com/feed",
                                category: "News", region: "global",
                                language: deviceLang)
        store.registry.sources = [source]

        // Clear all filters sets hasUserClearedLanguageFilter = true
        store.clearAllFilters()
        XCTAssertTrue(store.activeLanguages.isEmpty)
        XCTAssertTrue(store.hasUserClearedLanguageFilter,
                      "clearAllFilters must set hasUserClearedLanguageFilter")

        // When the flag is true, selecting content types with empty languages
        // yields all languages (user explicitly chose 'all')
        store.setFilter(region: nil, nodeIDs: [],
                        type: .video,
                        languages: store.activeLanguages)
        XCTAssertTrue(store.activeLanguages.isEmpty,
                      "After clearAllFilters + selectContentType, languages stay empty (user chose all)")

        // When the user toggles a specific language, the flag resets
        store.hasUserClearedLanguageFilter = false
        XCTAssertFalse(store.hasUserClearedLanguageFilter,
                       "Flag must reset after explicit language toggle")
    }

    func testTogglingLastLanguageKeepsAllLanguagesIntentForNextFilter() throws {
        let store = try FeedStore(inMemory: true)
        store.registry.sources = [
            FeedSource(title: "PT", url: "https://pt.com/feed",
                       category: "News", region: "global", language: "pt")
        ]
        let loader = FeedLoader(store: store)

        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])

        loader.toggleLanguage("pt")
        XCTAssertTrue(store.activeLanguages.isEmpty)
        XCTAssertTrue(store.hasUserClearedLanguageFilter,
                      "Removing the last language is an explicit all-languages choice")

        loader.selectContentType(.video)
        XCTAssertTrue(store.activeLanguages.isEmpty,
                      "Selecting a content type after clearing languages must not reapply device language")
    }

    func testBulkCountryToggleReportsOffBeforeCountRebuildCompletes() {
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(title: "Brazil", url: "https://example.com/br", category: "News", region: "countries/brazil"),
            FeedSource(title: "Canada", url: "https://example.com/ca", category: "News", region: "countries/canada"),
        ]

        registry.setAllCountriesEnabled(false)

        XCTAssertFalse(registry.isAnyCountryEnabled)
        XCTAssertEqual(registry.status(of: SourceRegistry.regionKey("countries/brazil")), .off)
        XCTAssertFalse(registry.isSourceEnabled("https://example.com/br"))
    }

    /// The catalogue is walked away from the main thread, and gives what walking it there gives.
    @MainActor
    func testSettlingTheEnabledSourcesMatchesReadingThem() async {
        func registry() -> SourceRegistry {
            let registry = SourceRegistry()
            registry.sources = [("countries/brazil", "News"), ("countries/chile", "News"), ("topic/art", "Art")].map {
                FeedSource(title: $0.0, url: "https://example.test/\($0.0)", category: $0.1, region: $0.0)
            }
            registry.disabled = [SourceRegistry.regionKey("countries/brazil")]
            registry.enabledOverrides = []
            return registry
        }
        let settled = registry(), read = registry()
        await settled.settleActiveCounts()
        XCTAssertEqual(settled.enabledSources.map(\.region), ["countries/chile", "topic/art"])
        XCTAssertEqual(settled.enabledSources, read.enabledSources)
        XCTAssertEqual(settled.availableCategories, read.availableCategories)
        XCTAssertEqual(settled.activeCount(for: SourceRegistry.categoryKey("News")), 1)
    }

    func testAnItemIDIsTheHexOfItsDigest() {
        let id = FeedItem.generateID(sourceURL: "https://example.test/feed", guid: "a", link: nil)
        let digest = SHA256.hash(data: Data("https://example.test/feed|a".utf8))
        XCTAssertEqual(id, digest.map { String(format: "%02x", $0) }.joined())
    }

    func testRegionSetterAppliesTheLatestRequestedState() {
        let registry = SourceRegistry()
        let sourceURL = "https://example.com/sao-paulo"
        registry.sources = [
            FeedSource(
                title: "Sao Paulo",
                url: sourceURL,
                category: "News",
                region: "countries/brazil/sao-paulo"
            ),
        ]

        registry.setRegionEnabled("countries/brazil", enabled: false)
        XCTAssertFalse(registry.isSourceEnabled(sourceURL))

        registry.setRegionEnabled("countries/brazil", enabled: true)
        XCTAssertTrue(registry.isSourceEnabled(sourceURL))
    }

    func testDormantCurrentSensitiveSourceIsDiscoverableButOptIn() {
        let registry = SourceRegistry()
        let source = FeedSource(
            title: "Dormant Daily News",
            url: "https://example.com/dormant-news.xml",
            category: "World News",
            region: "topic/01_News_&_Current_Affairs",
            sourceDescription: "An archived daily news source.",
            tags: ["news", "politics"],
            nature: "current-sensitive",
            activity: "dormant",
            qualityScore: 82,
            defaultEnabled: false
        )
        registry.sources = [source]

        XCTAssertEqual(registry.sources.count, 1, "Dormant source remains discoverable")
        XCTAssertFalse(registry.isSourceEnabled(source.url), "Dormant news is not fetched by default")

        registry.toggleSource(source.url)
        XCTAssertTrue(registry.isSourceEnabled(source.url), "Explicit user opt-in overrides the curated default")
    }

    func testTheStarterSourcesCarryTheirTopic() async {
        let sources = await FeedStore.activeStarterSources(language: "en", limit: 20)
        XCTAssertFalse(sources.isEmpty)
        XCTAssertFalse(sources.contains { $0.topic == nil })
    }

    func testUnifiedSearchPrioritizesSourcesThenSavedThenOldLocalContent() async throws {
        let store = try FeedStore(inMemory: true)
        let catalogURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("feedmine-search-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: catalogURL) }

        let occurrence = CatalogSourceOccurrence(
            title: "Deep Sky Notes",
            declaredURL: "https://example.com/deep-sky.xml",
            mediaKind: .text,
            language: "en",
            nodePath: [CatalogInputNode(name: "Technology & Science", kind: .topic)],
            opmlFile: "04_Technology_&_Science.opml",
            sortOrder: 0,
            sourceDescription: "Evergreen observations of the night sky.",
            tags: ["astronomy", "stargazing"],
            nature: "evergreen",
            activity: "dormant",
            qualityScore: 88,
            defaultEnabled: true,
            topic: "technology-science/space-astronomy"
        )
        _ = try await SQLiteCatalogCompiler(
            input: .occurrences([occurrence]),
            databaseURL: catalogURL
        ).compileFull()

        let oldEpoch = Int(Date().addingTimeInterval(-120 * 86_400).timeIntervalSince1970)
        try await store.db.write { db in
            for (id, saved) in [("saved-astronomy", true), ("local-astronomy", false)] {
                let openedAt: Int? = saved ? nil : oldEpoch
                try db.execute(sql: """
                    INSERT INTO feed_item
                        (id, source_url, source_title, region, category, title, excerpt, url,
                         published_at, fetched_at, is_read, opened_at, language)
                    VALUES (?, ?, ?, 'global', 'Astronomy', ?, 'night sky observing', ?, ?, ?, ?, ?, 'en')
                    """, arguments: [
                        id,
                        "https://example.com/\(id).xml",
                        saved ? "Saved Observatory" : "Local Observatory",
                        saved ? "Saved astronomy guide" : "Old astronomy guide",
                        "https://example.com/\(id)",
                        oldEpoch,
                        oldEpoch,
                        saved ? 0 : 1,
                        openedAt,
                    ])
            }
        }
        try await store.bookmarkStore.toggleBookmark(itemID: "saved-astronomy")

        let engine = SearchEngine(db: store.db, userDB: store.userRepo.db, catalogURL: catalogURL)
        let results = await engine.unifiedSearch("astronomy")

        XCTAssertEqual(results.sources.first?.title, "Deep Sky Notes")
        XCTAssertEqual(results.savedItems.map(\.id), ["saved-astronomy"])
        XCTAssertEqual(results.localItems.map(\.id), ["local-astronomy"])
        XCTAssertEqual(results.sources.first?.nature, "evergreen")
        XCTAssertEqual(results.sources.first?.sourceReference.feedSource.topic, "technology-science/space-astronomy")
    }

    func testSourceCollectionsAreManyToManyReferencesAndNeverMoveCatalogSources() async throws {
        let store = try FeedStore(inMemory: true)
        let catalogSource = FeedSource(
            title: "RuPaul",
            url: "https://example.com/rupaul/feed/",
            category: "Entertainment",
            region: "topic/03_Entertainment",
            mediaKind: .video,
            tags: ["drag", "reality television"]
        )
        store.registry.sources = [catalogSource]
        let reference = SourceReference(source: catalogSource)

        let queens = try await store.createSourceCollection(name: "Drag queens")
        let favorites = try await store.createSourceCollection(name: "Favorite creators")
        try await store.addSource(reference, toCollectionID: queens)
        try await store.addSource(reference, toCollectionID: favorites)
        // Equivalent URL is the same durable source identity, not a duplicate.
        try await store.addSource(
            SourceReference(title: "Duplicate label", feedURL: "http://www.example.com/rupaul/feed"),
            toCollectionID: queens
        )

        let queenMembers = try await store.sourceCollectionMembers(collectionID: queens)
        let favoriteMembers = try await store.sourceCollectionMembers(collectionID: favorites)
        let memberships = try await store.sourceCollectionIDs(containing: catalogSource.url)
        XCTAssertEqual(queenMembers.count, 1)
        XCTAssertEqual(favoriteMembers.count, 1)
        XCTAssertEqual(memberships, Set([queens, favorites]))
        XCTAssertEqual(store.registry.sources.count, 1)
        XCTAssertEqual(store.registry.sources.first?.category, "Entertainment")
        XCTAssertEqual(store.registry.sources.first?.region, "topic/03_Entertainment")

        try await store.deleteSourceCollection(id: queens)
        XCTAssertEqual(store.registry.sources.count, 1, "Deleting a playlist must not delete its source")
        let remainingMembers = try await store.sourceCollectionMembers(collectionID: favorites)
        XCTAssertEqual(remainingMembers.map(\.id), [reference.id])
    }

    func testCollectionPresetImmediatelyHydratesCachedExternalSource() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let externalSource = SourceReference(
            title: "Private Blog",
            feedURL: "https://127.0.0.1:1/private-feed.xml"
        )
        let collectionID = try await store.createSourceCollection(name: "Private")
        try await store.addSource(externalSource, toCollectionID: collectionID)

        let cachedItem = FeedItem(
            id: "private-cached-post",
            sourceTitle: externalSource.title,
            sourceURL: externalSource.feedURL,
            category: "Personal",
            title: "Cached private post",
            excerpt: "Available locally before the endpoint refresh finishes.",
            url: "https://example.com/private-cached-post",
            imageURL: nil,
            publishedAt: .now,
            region: "imported"
        )
        let persisted = await store.persistFetchedItems([cachedItem])
        XCTAssertEqual(persisted.map(\.id), [cachedItem.id])

        store.setPreset(.collection(
            collectionID: collectionID,
            collectionName: "Private"
        ))

        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        XCTAssertEqual(store.visibleItems.map(\.id), [cachedItem.id])
        XCTAssertEqual(
            store.presetSourceFilter,
            Set([OPMLParser.normalizeURL(externalSource.feedURL)])
        )

        let unrelatedItem = FeedItem(
            id: "unrelated-post",
            sourceTitle: "Other",
            sourceURL: "https://example.com/other.xml",
            category: "News",
            title: "Unrelated post",
            excerpt: "Must not leak into the collection preset.",
            url: "https://example.com/unrelated-post",
            imageURL: nil,
            publishedAt: .now,
            region: "global"
        )
        XCTAssertEqual(store.applyFilters([cachedItem, unrelatedItem]).map(\.id), [cachedItem.id])

        // Cancel the endpoint refresh started by setPreset before releasing the store.
        store.setPreset(.everything)
    }

    func testSourceURLsCanBeFiledInBulkWithoutChangingCatalogClassification() async throws {
        let store = try FeedStore(inMemory: true)
        let catalogSource = FeedSource(
            title: "Catalog Source",
            url: "https://example.com/catalog.xml",
            category: "Technology",
            region: "topic/technology"
        )
        let importedSource = FeedSource(
            title: "Personal Source",
            url: "https://example.com/personal.xml",
            category: "Imported",
            region: "imported"
        )
        store.registry.sources = [catalogSource, importedSource]
        let collectionID = try await store.createSourceCollection(name: "Weekend")

        let filedCount = try await store.addSourceURLs([
            catalogSource.url,
            "http://www.example.com/catalog.xml/",
            importedSource.url,
            "https://example.com/not-in-registry.xml",
        ], toCollectionID: collectionID)

        let members = try await store.sourceCollectionMembers(collectionID: collectionID)
        XCTAssertEqual(filedCount, 2)
        XCTAssertEqual(Set(members.map(\.sourceURL)), Set([
            OPMLParser.normalizeURL(catalogSource.url),
            OPMLParser.normalizeURL(importedSource.url),
        ]))
        XCTAssertEqual(store.registry.sources.first?.category, "Technology")
        XCTAssertEqual(store.registry.sources.first?.region, "topic/technology")
    }

    func testLegacyImportedCategoriesBecomeVisibleCollectionsOnlyOnce() async throws {
        let store = try FeedStore(inMemory: true)
        store.registry.sources = [
            FeedSource(
                title: "Unfiled Import",
                url: "https://example.com/imported.xml",
                category: "Imported",
                region: "imported"
            ),
            FeedSource(
                title: "Reading Import",
                url: "https://example.com/reading.xml",
                category: "Reading",
                region: "imported"
            ),
            FeedSource(
                title: "Bundled Reading",
                url: "https://example.com/bundled.xml",
                category: "Reading",
                region: "global"
            ),
        ]

        let migratedCount = try await store.migrateImportedSourceCollections()
        let collections = try await store.allSourceCollections()

        XCTAssertEqual(migratedCount, 2)
        XCTAssertEqual(Set(collections.map(\.name)), Set(["Imported", "Reading"]))
        XCTAssertEqual(collections.reduce(0) { $0 + $1.memberCount }, 2)

        let readingID = try XCTUnwrap(collections.first { $0.name == "Reading" }?.id)
        try await store.deleteSourceCollection(id: readingID)
        let repeatedMigrationCount = try await store.migrateImportedSourceCollections()
        let collectionsAfterDeletion = try await store.allSourceCollections()
        XCTAssertEqual(repeatedMigrationCount, 0)
        XCTAssertFalse(collectionsAfterDeletion.contains { $0.name == "Reading" })
    }

    func testExplicitSourceViewKeepsCompleteLocalHistoryPastAutomaticCap() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://example.com/archive.xml"
        let source = SourceReference(title: "Archive", feedURL: sourceURL)
        let items = (0..<75).map { index in
            FeedItem(
                id: "archive-\(index)",
                sourceTitle: source.title,
                sourceURL: sourceURL,
                category: "History",
                title: "Archived post \(index)",
                excerpt: "A retained post from the source archive.",
                url: "https://example.com/posts/\(index)",
                imageURL: nil,
                publishedAt: Date().addingTimeInterval(TimeInterval(-index * 86_400)),
                region: "global",
                language: "en"
            )
        }
        let persisted = await store.persistFetchedItems(items)
        XCTAssertEqual(persisted.count, 75)

        await store.recordExplicitSourceAccess(sourceURL)
        await store.capSourceItemsBatch([sourceURL])

        let retained = await store.sourceContentFromCache(source)
        XCTAssertEqual(retained.count, 75)
        XCTAssertEqual(retained.first?.id, "archive-0")
        XCTAssertEqual(retained.last?.id, "archive-74")
    }

    /// A card opened in the feed is stored under the card's own id, and the source's page reads the same
    /// post under the feed's. Seen as the same video twice, one under the other.
    func testAPostOpenedInTheFeedIsShownOnceOnItsSourcesPage() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://channel.example/feed.xml"
        let home = "https://channel.example/"
        func post(_ id: String, _ title: String, _ url: String, category: String = "Music") -> FeedItem {
            FeedItem(
                id: id, sourceTitle: "Channel", sourceURL: sourceURL, category: category, title: title,
                excerpt: "", url: url, imageURL: nil, publishedAt: Date(timeIntervalSince1970: 1_790_000_000),
                region: "global", language: "en"
            )
        }
        _ = await store.persistFetchedItems([
            post("card", "A video", home + "v/1", category: ""), post("feed", "A video", home + "v/1"),
            post("saved-card", "Saved", home + "v/2", category: ""), post("saved-feed", "Saved", home + "v/2"),
            // A source may link every post to its front page: these are two posts.
            post("news-1", "Monday", home), post("news-2", "Tuesday", home),
        ])
        try await store.db.write { try $0.execute(sql: "UPDATE feed_item SET is_read = 1 WHERE id = 'card'") }
        try await store.bookmarkStore.toggleBookmark(itemID: "saved-card")

        let shown = await store.sourceContentFromCache(
            SourceReference(title: "Channel", feedURL: sourceURL, mediaKind: .video)
        )

        XCTAssertEqual(Set(shown.map(\.id)), ["feed", "saved-card", "news-1", "news-2"])
        XCTAssertEqual(shown.count, 4)
        XCTAssertEqual(shown.first { $0.id == "feed" }?.isRead, true, "Opened in the feed, it is read here too")
        XCTAssertEqual(shown.first { $0.id == "saved-card" }?.isBookmarked, true, "The copy that was saved is the one shown")
    }

    // MARK: - Collection preset round-trip

    /// Insert a single cached post directly into SQLite for an external source.
    /// Marking it as read ensures the generic ``reloadFromSQLite`` path (which
    /// filters `is_read == 0`) will **never** find it, while the collection-
    /// aware ``cachedSourceItems`` path (no read filter) will always find it.
    /// This makes the round-trip tests deterministic without needing thousands
    /// of catalog rows.
    private func insertReadPost(store: FeedStore, id: String, sourceURL: String, sourceTitle: String) async throws {
        let now = Int(Date().timeIntervalSince1970)
        try await store.db.write { db in
            try db.execute(sql: """
                INSERT INTO feed_item (id, source_url, source_title, region, category,
                    title, excerpt, url, published_at, fetched_at, is_read, language)
                VALUES (?, ?, ?, 'imported', 'Personal', ?, ?, ?, ?, ?, 1, 'en')
                """, arguments: [
                    id, sourceURL, sourceTitle,
                    "Cached post \(id)", "Cached excerpt.",
                    "https://example.com/posts/\(id)",
                    now, now,
                ])
        }
    }

    func testCollectionPresetSurvivesEditorialRoundTripFast() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let externalURL = "https://127.0.0.1:1/private-feed.xml"
        let collectionID = try await store.createSourceCollection(name: "Private")
        try await store.addSource(
            SourceReference(title: "Private Blog", feedURL: externalURL),
            toCollectionID: collectionID
        )

        // Insert a read post so the generic reloadFromSQLite (is_read == 0)
        // cannot find it, but cachedSourceItems (no read filter) can.
        try await insertReadPost(store: store, id: "roundtrip-fast", sourceURL: externalURL, sourceTitle: "Private Blog")

        // Enter collection preset — must find the read post via exact-URL query.
        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        var deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.map(\.id), ["roundtrip-fast"],
                       "Collection should hydrate the read post from cache")

        // Switch to editorial — fast return before the 300 ms source-enablement
        // refresh fires. Then immediately switch back to the collection.
        store.setPreset(.everything)
        // Yield a single tick so setPreset cancels stale work but does NOT
        // wait for the 300 ms editorial flush.
        try await Task.sleep(for: .milliseconds(10))

        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        deadline = Date().addingTimeInterval(30)
        let waitStart2 = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart2)
        XCTAssertEqual(store.visibleItems.map(\.id), ["roundtrip-fast"],
                       "Fast return to collection must restore the cached post")
        // Cancel any in-flight work before the store is deallocated.
        store.setPreset(.everything)
    }

    func testCollectionPresetSurvivesEditorialRoundTripSlow() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let externalURL = "https://127.0.0.1:2/private-feed.xml"
        let collectionID = try await store.createSourceCollection(name: "Private")
        try await store.addSource(
            SourceReference(title: "Private Blog", feedURL: externalURL),
            toCollectionID: collectionID
        )

        try await insertReadPost(store: store, id: "roundtrip-slow", sourceURL: externalURL, sourceTitle: "Private Blog")

        // Enter collection.
        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        var deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.map(\.id), ["roundtrip-slow"])

        // Switch to editorial and WAIT longer than the 300 ms source-enablement
        // refresh delay. This gives the stale editorial flush time to fire (and
        // be correctly discarded by the presetGeneration guard).
        store.setPreset(.everything)
        try await Task.sleep(for: .milliseconds(500))

        // Now switch back to the collection.
        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        deadline = Date().addingTimeInterval(30)
        let waitStart2 = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart2)
        XCTAssertEqual(store.visibleItems.map(\.id), ["roundtrip-slow"],
                       "Slow return must survive the 300 ms editorial flush")
        XCTAssertEqual(
            store.presetSourceFilter,
            Set([OPMLParser.normalizeURL(externalURL)])
        )

        // Verify no non-member content leaked in.
        let allSourceURLs = Set(store.visibleItems.map(\.sourceURL))
        XCTAssertTrue(allSourceURLs.isSubset(of: [externalURL]),
                      "No content from outside the collection should appear")

        store.setPreset(.everything)
    }

    func testFilterSheetSimulationDoesNotTriggerUnnecessaryFilterReload() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let externalURL = "https://127.0.0.1:3/private-feed.xml"
        let collectionID = try await store.createSourceCollection(name: "Private")
        try await store.addSource(
            SourceReference(title: "Private Blog", feedURL: externalURL),
            toCollectionID: collectionID
        )

        try await insertReadPost(store: store, id: "filtersheet-sim", sourceURL: externalURL, sourceTitle: "Private Blog")

        // Simulate FilterSheetView.onAppear
        store.beginFilterEditing()

        // Enter collection preset (simulating user selecting it in the picker)
        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.map(\.id), ["filtersheet-sim"])

        // Simulate FilterSheetView.onDisappear: set the same filters (no actual
        // filter change — the old code would still trigger a reload because
        // draftIsDirty was true from the preset change alone).
        store.setFilter(region: nil, nodeIDs: [], type: .all)
        store.endFilterEditing()

        // Wait for the 80 ms filter reload debounce + some processing time.
        try await Task.sleep(for: .milliseconds(200))

        // The cached post must still be visible — the filter reload should
        // have used the collection-aware path (or been skipped because no
        // actual filter change occurred).
        XCTAssertFalse(store.visibleItems.isEmpty,
                       "FilterSheet dismiss should not flush collection content")
        XCTAssertEqual(store.visibleItems.map(\.id), ["filtersheet-sim"])

        store.setPreset(.everything)
    }

    func testCollectionToCollectionSwitch() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)

        let urlA = "https://127.0.0.1:4/collection-a.xml"
        let urlB = "https://127.0.0.1:5/collection-b.xml"

        let collA = try await store.createSourceCollection(name: "Collection A")
        let collB = try await store.createSourceCollection(name: "Collection B")
        try await store.addSource(SourceReference(title: "A", feedURL: urlA), toCollectionID: collA)
        try await store.addSource(SourceReference(title: "B", feedURL: urlB), toCollectionID: collB)

        try await insertReadPost(store: store, id: "post-a", sourceURL: urlA, sourceTitle: "Source A")
        try await insertReadPost(store: store, id: "post-b", sourceURL: urlB, sourceTitle: "Source B")

        // Open collection A.
        store.setPreset(.collection(collectionID: collA, collectionName: "Collection A"))
        var deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertEqual(store.visibleItems.map(\.id), ["post-a"])

        // Switch to collection B.
        store.setPreset(.collection(collectionID: collB, collectionName: "Collection B"))
        deadline = Date().addingTimeInterval(30)
        let waitStart2 = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.map(\.id) != ["post-b"] && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication (composition)", since: waitStart2)
        XCTAssertEqual(store.visibleItems.map(\.id), ["post-b"],
                       "Collection B should show only its own content")

        store.setPreset(.everything)
    }

    func testFilterChangesWhileCollectionActive() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let externalURL = "https://127.0.0.1:6/private-feed.xml"
        let collectionID = try await store.createSourceCollection(name: "Private")
        try await store.addSource(
            SourceReference(title: "Private Blog", feedURL: externalURL),
            toCollectionID: collectionID
        )

        // Insert one post in English, one in Portuguese.
        let now = Int(Date().timeIntervalSince1970)
        try await store.db.write { db in
            try db.execute(sql: """
                INSERT INTO feed_item (id, source_url, source_title, region, category,
                    title, excerpt, url, published_at, fetched_at, is_read, language)
                VALUES (?, ?, ?, 'imported', 'Personal', ?, ?, ?, ?, ?, 1, ?)
                """, arguments: [
                    "post-en", externalURL, "Private Blog",
                    "English post", "English excerpt.",
                    "https://example.com/en", now, now, "en",
                ])
            try db.execute(sql: """
                INSERT INTO feed_item (id, source_url, source_title, region, category,
                    title, excerpt, url, published_at, fetched_at, is_read, language)
                VALUES (?, ?, ?, 'imported', 'Personal', ?, ?, ?, ?, ?, 1, ?)
                """, arguments: [
                    "post-pt", externalURL, "Private Blog",
                    "Post em português", "Resumo em português.",
                    "https://example.com/pt", now, now, "pt",
                ])
        }

        // Open collection (all languages).
        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication (count)", since: waitStart)
        XCTAssertEqual(Set(store.visibleItems.map(\.id)), ["post-en", "post-pt"])

        // Apply Portuguese-only language filter.
        store.beginFilterEditing()
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])
        store.endFilterEditing()
        // Signal, not a duration: `setFilter` clears the page synchronously, so the reload's
        // first non-empty publication *is* the filtered composition. Waiting for that
        // publication (instead of sampling a fixed delay) is what makes this hold under suite
        // load; the exact page is asserted below, so a wrong composition still fails here
        // rather than being polled away.
        let publicationDeadline = Date().addingTimeInterval(30)
        let waitStart2 = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty, Date() < publicationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart2)
        XCTAssertFalse(
            store.visibleItems.isEmpty,
            "the filter reload must publish a page within 30s of endFilterEditing (setFilter cleared it synchronously and nothing came back)"
        )

        XCTAssertEqual(store.visibleItems.map(\.id), ["post-pt"],
                       "Language filter should apply over the collection allowlist")

        store.setPreset(.everything)
    }

    func testNoExternalContentLeaksIntoCollection() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let memberURL = "https://127.0.0.1:7/member.xml"
        let nonMemberURL = "https://example.com/non-member.xml"

        // Register the non-member source in the catalog so it has enabled
        // status and could leak through if the allowlist is broken.
        store.registry.sources = [
            FeedSource(title: "Non-Member", url: nonMemberURL, category: "News", region: "global")
        ]

        let collectionID = try await store.createSourceCollection(name: "Private")
        try await store.addSource(
            SourceReference(title: "Member", feedURL: memberURL),
            toCollectionID: collectionID
        )

        try await insertReadPost(store: store, id: "member-post", sourceURL: memberURL, sourceTitle: "Member")
        try await insertReadPost(store: store, id: "non-member-post", sourceURL: nonMemberURL, sourceTitle: "Non-Member")

        store.setPreset(.collection(collectionID: collectionID, collectionName: "Private"))
        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)

        XCTAssertEqual(store.visibleItems.map(\.id), ["member-post"],
                       "Only collection member content should appear")
        XCTAssertFalse(store.visibleItems.contains(where: { $0.id == "non-member-post" }),
                       "Non-member content must not leak into collection")

        store.setPreset(.everything)
    }

    func testEmptyCollectionShowsEmptyState() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let collectionID = try await store.createSourceCollection(name: "Empty")
        // Collection with zero items in cache and no members with content.
        try await store.addSource(
            SourceReference(title: "Empty Feed", feedURL: "https://127.0.0.1:8/empty.xml"),
            toCollectionID: collectionID
        )

        store.setPreset(.collection(collectionID: collectionID, collectionName: "Empty"))
        // Allow the cache hydration path to run (it will find nothing).
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertTrue(store.visibleItems.isEmpty,
                      "Empty collection should show no articles")
        // The loading state will be .refreshing while the network phase runs
        // (the in-memory store still tries real connections which take time
        // to fail). The key invariant is that no items appear, not that the
        // state settles quickly.

        store.setPreset(.everything)
    }

    func testSeenContentIsConsumedWithoutEnteringClickHistory() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let item = FeedItem(
            id: "seen-not-clicked",
            sourceTitle: "Example",
            sourceURL: "https://example.com/feed.xml",
            category: "Test",
            title: "Visible article",
            excerpt: "Crossed the visibility threshold.",
            url: "https://example.com/article",
            imageURL: nil,
            publishedAt: .now,
            region: "global",
            language: "en"
        )
        _ = await store.persistFetchedItems([item])

        store.markAsSeen(item.id)
        // `markAsSeen` persists in a fire-and-forget task; wait for that write to land (the
        // readiness signal) instead of assuming 50ms covers it under suite load, then assert
        // the exact row state.
        let persisted = await waitUntil {
            let consumedAt = try? await store.db.read { db -> Int? in
                try Int.fetchOne(
                    db,
                    sql: "SELECT consumed_at FROM feed_item WHERE id = ?",
                    arguments: [item.id]
                )
            }
            return consumedAt.flatMap { $0 } != nil
        }
        XCTAssertTrue(persisted, "markAsSeen must persist consumed_at within 30s")

        let state = try await store.db.read { db -> (Int?, Int?, Int?) in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT is_read, consumed_at, clicked_at FROM feed_item WHERE id = ?",
                arguments: [item.id]
            )
            return (row?["is_read"], row?["consumed_at"], row?["clicked_at"])
        }
        XCTAssertEqual(state.0, 0)
        XCTAssertNotNil(state.1)
        XCTAssertNil(state.2)

        store.setPreset(.lastClicked)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(store.visibleItems.isEmpty)
    }

    func testLastClickedOrdersOnlyActualClicksNewestFirst() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let items = ["older-click", "newer-click"].enumerated().map { index, id in
            FeedItem(
                id: id,
                sourceTitle: "Example \(index)",
                sourceURL: "https://example.com/\(index).xml",
                category: "Test",
                title: id,
                excerpt: "Clicked content.",
                url: "https://example.com/\(id)",
                imageURL: nil,
                publishedAt: .now,
                region: "global",
                language: "en"
            )
        }
        _ = await store.persistFetchedItems(items)

        store.markAsClicked("older-click")
        // `clicked_at` has second resolution, so the two clicks must land in different seconds
        // for the ordering assertion to mean anything. Wait for the clock to tick — a signal —
        // instead of sleeping a blind second.
        let firstClickSecond = Int(Date().timeIntervalSince1970)
        let ticked = await waitUntil { Int(Date().timeIntervalSince1970) > firstClickSecond }
        XCTAssertTrue(ticked, "the wall clock must reach a new second before the second click")

        store.markAsClicked("newer-click")
        // Both clicks must be persisted before the preset reads them back out of SQLite.
        let bothPersisted = await waitUntil {
            let clicked = try? await store.db.read { db -> Int? in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM feed_item WHERE clicked_at IS NOT NULL"
                )
            }
            return clicked.flatMap { $0 } == 2
        }
        XCTAssertTrue(bothPersisted, "both clicks must be persisted (clicked_at set) within 30s")

        store.setPreset(.lastClicked)

        let deadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication (count)", since: waitStart)
        XCTAssertEqual(store.visibleItems.map(\.id), ["newer-click", "older-click"])
    }

    /// "No articles found for" named nothing when no topic was chosen.
    func testAnEmptyPageWithoutATopicDoesNotNameOne() {
        func title(_ mode: FeedEmptyMode) -> String {
            FeedEmptyDisplay.legacy(FeedEmptyLegacyFacts(
                mode: mode, isRefreshing: false, isInitial: false, sourceCount: 1, fetchErrorCount: 0,
                totalFetched: 1, hasAnySource: true, disabledSourceCount: 0
            )).title
        }
        XCTAssertEqual(title(.noResults(topic: "")), title(.generic))
        XCTAssertNotEqual(title(.noResults(topic: "Music")), title(.generic))
        XCTAssertNotEqual(title(.nothingOpened), title(.generic))
    }

    /// The feed's runtime tells the store what was opened, and a curated feed that adjusts itself learns from it.
    func testACuratedFeedLearnsFromAnOpenedPost() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let source = FeedSource(
            title: "Science", url: "https://science.example/feed", category: "Science", region: "global", language: "en"
        )
        store.registry.sources = [source]
        let feed = try await store.createCuratedFeed(
            FeedRecipeDefinition.neutral(languages: ["en"]).recipe(named: "Mine"), adjustsFromOpens: true
        )
        store.setPreset(.curatedFeed(curatedFeedID: feed.id, curatedFeedName: feed.name))
        await store.learnCuratedPreference(from: FeedItem(
            id: "card:1", sourceTitle: "Science", sourceURL: source.url, category: "Science", title: "Opened",
            excerpt: "", url: "https://science.example/1", imageURL: nil, publishedAt: .now, region: "global", language: "en"
        ))
        let learned = try await store.curatedFeed(id: feed.id)
        XCTAssertEqual(learned?.history.evidence.last?.outcome, .opened)
    }

    // MARK: - A feed is its recipe

    private func makeFeedStore(_ topic: String = "sports") throws -> (store: FeedStore, open: (Int64) async -> Void) {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(
            title: "Goals", url: "https://goals.example/feed", category: "Sports", region: "global", language: "en", topic: topic
        )
        store.registry.sources = [source]
        return (store, { id in
            store.setPreset(.curatedFeed(curatedFeedID: id, curatedFeedName: "Mine"))
            await store.learnCuratedPreference(from: FeedItem(
                id: "card:1", sourceTitle: "Goals", sourceURL: source.url, category: "Sports", title: "A secret headline",
                excerpt: "", url: "https://goals.example/1", imageURL: nil, publishedAt: .now, region: "global", language: "en"
            ))
        })
    }

    /// Learning used to erase the record of what was chosen.
    func testLearningKeepsTheChoicesOfTheComposer() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }
        let (store, open) = try makeFeedStore()
        let chosen = FeedRecipeDefinition(
            languages: ["en"], topicPreferences: ["topic:arts-culture": .more, "topic:food-drink": .less],
            mediaTypes: [.article, .podcast]
        )
        let feed = try await store.createCuratedFeed(chosen.recipe(named: "Mine"), adjustsFromOpens: true)
        await open(feed.id)

        let saved = try await store.curatedFeed(id: feed.id)
        let learned = try XCTUnwrap(saved)
        XCTAssertGreaterThan(learned.recipe.prefer["topic:sports", default: 0], 0)
        XCTAssertEqual(learned.recipe.lanes, feed.recipe.lanes)
        XCTAssertEqual(FeedRecipeDefinition(recipe: learned.recipe), chosen)
    }

    func testTheHistoryIsNotInTheExportedFile() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }
        let (store, open) = try makeFeedStore()
        let feed = try await store.createCuratedFeed(
            FeedRecipeDefinition.neutral(languages: ["en"]).recipe(named: "Mine"), adjustsFromOpens: true
        )
        await open(feed.id)
        let saved = try await store.curatedFeed(id: feed.id)
        XCTAssertEqual(saved?.history.evidence.count, 1)
        let text = try await FeedLoader(store: store).exportedRecipe(curatedFeedID: feed.id).text
        XCTAssertTrue(text.contains("topic:sports"))
        for secret in ["A secret headline", "Goals", "goals.example", "evidence", "count", "history", "adjust", "scale"] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains(secret), secret)
        }
    }

    func testAnImportedRecipeDoesNotAdjustItself() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }
        let (store, open) = try makeFeedStore()
        let recipe = try RecipeReader.read(Data("""
            {"format": "feedmine.recipe", "version": 1, "name": "Mine", "lanes": [{"name": "All", "share": 1, "from": {}}]}
            """.utf8), vocabulary: try XCTUnwrap(OPMLParser.recipeVocabulary))
        let feed = try await store.createCuratedFeed(recipe)
        XCTAssertFalse(feed.adjustsFromOpens)
        await open(feed.id)
        let after = try await store.curatedFeed(id: feed.id)
        XCTAssertEqual(after?.recipe, recipe)
        XCTAssertEqual(after?.history, OpenHistory())
    }

    func testTheSameRecipeTwiceMakesTwoFeeds() async throws {
        let store = CuratedFeedStore(db: try UserStateStore(inMemory: true).db)
        let recipe = FeedRecipeDefinition.neutral(languages: ["pt"]).recipe(named: "Manhã")
        let first = try await store.create(recipe)
        let before = try await store.curatedFeed(id: first)
        _ = try await store.create(recipe)
        _ = try await store.create(recipe)
        let long = String(repeating: "a", count: 80)
        for _ in 0..<2 { _ = try await store.create(FeedRecipe(name: long, lanes: recipe.lanes)) }

        let feeds = try await store.allCuratedFeeds()
        XCTAssertEqual(feeds.map(\.name), ["Manhã", "Manhã 2", "Manhã 3", long, String(repeating: "a", count: 78) + " 2"])
        XCTAssertEqual(feeds.first, before)
    }

    func testARecipeThatCouldNotBeReadBackIsNotSaved() async throws {
        let store = CuratedFeedStore(db: try UserStateStore(inMemory: true).db)
        let good = FeedRecipeDefinition.neutral(languages: ["pt"]).recipe(named: "Manhã")
        let id = try await store.create(good)
        do {
            try await store.update(
                id: id, from: good, to: FeedRecipe(name: "Manhã", lanes: []), adjustsFromOpens: false
            )
            XCTFail("a feed without lanes cannot be read")
        } catch {}
        let kept = try await store.curatedFeed(id: id)
        XCTAssertEqual(kept?.recipe, good)
    }

    // MARK: - Feeds of older versions

    /// The user database as 1.0 leaves it, with the rows given, opened by this version.
    private func upgraded(_ rows: [(name: String, definition: String, recipe: String?)]) throws -> UserStateStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("user.sqlite")
        let old = try UserStateStore(databaseURL: url).db
        try old.write { db in
            for column in ["open_recipe", "adjusts_from_opens", "history_json"] {
                try db.execute(sql: "ALTER TABLE curated_feed DROP COLUMN \(column)")
            }
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v13_open_recipe'")
            for row in rows {
                try db.execute(sql: """
                    INSERT INTO curated_feed (name, definition_json, recipe_json, created_at, updated_at) VALUES (?, ?, ?, 5, 6)
                    """, arguments: [row.name, row.definition, row.recipe])
            }
        }
        try old.close()
        return try UserStateStore(databaseURL: url)
    }

    private func json(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    func testMigrationConvertsEveryFeedAndKeepsTheOldColumns() async throws {
        // As the Composer saved it: the definition already holds the choices.
        let chosen = FeedRecipeDefinition(
            languages: ["en", "pt"], discoveryLevel: 0.7,
            topicPreferences: ["topic:technology-science": .more, "topic:general-interests": .less], mediaTypes: [.article, .podcast]
        )
        let composed = FeedRecipeResolver.effectiveProfile(recipe: chosen, evidence: CuratedProfileDefinition())
        // As the first setup of 1.0 left it, after some openings.
        let learned = CuratedProfileDefinition(
            languages: ["pt"], weights: ["topic:sports": 0.4, "media:audio": 0.2, "scope:global": 0.1],
            evidenceCounts: ["topic:sports": 5, "scope:global": 5],
            evidence: [CuratedEvidence(
                leftTitle: "A", leftSource: "S", rightTitle: "", rightSource: "", outcome: .opened, affectedKeys: ["topic:sports"]
            )]
        )
        let rows = [
            (name: "Composed", definition: try json(composed), recipe: try json(chosen) as String?),
            (name: "Learned", definition: try json(learned), recipe: nil),
        ]
        let state = try upgraded(rows)
        let store = CuratedFeedStore(db: state.db)
        let feeds = try await store.allCuratedFeeds()
        XCTAssertEqual(feeds.map(\.name), ["Composed", "Learned"])
        XCTAssertEqual(feeds.map(\.adjustsFromOpens), [false, true])
        XCTAssertEqual(feeds.map(\.createdAt.timeIntervalSince1970), [5, 5])

        // Once, not twice: the choices are in the definition and in the Composer's record.
        XCTAssertEqual(feeds[0].recipe.prefer, ["topic:technology-science": 1.5, "topic:general-interests": -1.5])
        XCTAssertEqual(feeds[0].recipe.lanes[0].from, .init(not: .init(media: ["video"])))
        XCTAssertEqual(feeds[0].recipe.languages, ["en", "pt"])
        XCTAssertEqual(feeds[0].recipe.discovery, 0.7)
        XCTAssertEqual(feeds[1].history.counts, learned.evidenceCounts)
        XCTAssertEqual(feeds[1].history.evidence, learned.evidence)

        // The feed has the sources it had.
        let sources = CuratedTopic.allCases.flatMap { topic in
            ["global", "countries/brazil"].flatMap { region in
                [MediaKind.text, .audio, .video].map { media in
                    FeedSource(
                        title: "S", url: "https://\(topic.rawValue).\(media.rawValue).example/\(region)", category: "Other",
                        region: region, mediaKind: media, language: "en", topic: topic.rawValue
                    )
                }
            }
        }
        func shown(_ profile: CuratedProfileDefinition) -> [String] {
            let preset = PresetSelector.curatedFeed(curatedFeedID: 1, curatedFeedName: "Composed")
            return PresetScorer.preferred(sources, of: sources, by: preset, profile: profile).map(\.url)
        }
        let compiled = await RecipeCatalogue.compile(feeds[0].recipe, sources: sources)
        let asked = compiled.lanes[0].whole.union(compiled.lanes[0].byStory)
        XCTAssertEqual(sources.filter { asked.contains($0.id) }.map(\.url), shown(composed))
        XCTAssertLessThan(shown(composed).count, sources.count)

        let kept = try await state.db.read {
            try Row.fetchAll($0, sql: "SELECT name, definition_json, recipe_json, open_recipe FROM curated_feed ORDER BY id")
        }
        for (row, old) in zip(kept, rows) {
            XCTAssertEqual(row["name"], old.name)
            XCTAssertEqual(row["definition_json"], old.definition)
            XCTAssertEqual(row["recipe_json"], old.recipe)
            XCTAssertNotNil(row["open_recipe"] as String?)
        }
    }

    func testAFeedThatCannotBeReadDoesNotStopTheOthers() async throws {
        let good = try json(CuratedProfileDefinition(languages: ["en"]))
        let state = try upgraded([("Before", good, nil), ("Broken", "x", nil), ("After", good, nil)])
        let store = CuratedFeedStore(db: state.db)
        let feeds = try await store.allCuratedFeeds()
        XCTAssertEqual(feeds.map(\.name), ["Before", "After"])
        let unreadable = try await store.unreadableFeeds()
        XCTAssertEqual(unreadable.map(\.name), ["Broken"], "it is named to the reader, not lost")

        let broken = try await state.db.read {
            try Row.fetchOne($0, sql: "SELECT definition_json, open_recipe FROM curated_feed WHERE name = 'Broken'")
        }
        XCTAssertEqual(broken?["definition_json"], "x")
        XCTAssertNil(broken?["open_recipe"] as String?)
    }

    /// The record of the Composer may be gone, and the Inspector never kept one.
    func testAChoiceAboutGeneralInterestsSurvives() async throws {
        let general = CuratedTopic.generalInterests.featureKey
        let item = FeedItem(
            id: "1", sourceTitle: "S", sourceURL: "https://s.example/feed", category: "Other", title: "T", excerpt: "",
            url: "https://s.example/1", imageURL: nil, publishedAt: .now, region: "global", language: "en"
        )
        let source = FeedSource(
            title: "S", url: "https://s.example/feed", category: "Other", region: "global", topic: "general-interests"
        )
        func opened(_ times: Int, from weight: Double) -> CuratedProfileDefinition {
            (0..<times).reduce(CuratedProfileDefinition(languages: ["en"], weights: [general: weight])) { profile, _ in
                CuratedPreferenceEngine.applyingExplicitOpen(item: item, source: source, to: profile)
            }
        }
        /// The Inspector replaces the weight and leaves the count.
        func set(_ weight: Double, after times: Int) -> CuratedProfileDefinition {
            var profile = opened(times, from: 0)
            profile.weights[general] = weight
            return profile
        }
        func answered(_ change: Double, recorded: Bool) -> CuratedProfileDefinition {
            CuratedProfileDefinition(
                weights: [general: change], evidenceCounts: [general: 1],
                evidence: [CuratedEvidence(
                    leftTitle: "", leftSource: "", rightTitle: "", rightSource: "", outcome: .left,
                    affectedKeys: [general], weightChanges: recorded ? [general: change] : [:]
                )]
            )
        }
        let rows = try [
            ("Wiped", opened(10, from: -1.5)), ("Outweighed", opened(40, from: -1.5)), ("Inspector", opened(0, from: 0.4)),
            ("More", opened(40, from: 1.5)), ("Set to 0 later", set(0, after: 10)), ("Set to 0.3 later", set(0.3, after: 10)),
            ("Learned", opened(10, from: 0)), ("Learned long", opened(100, from: 0)),
            ("Answered", answered(0.38, recorded: true)), ("Answered before", answered(0.38, recorded: false)),
        ].map { (name: $0.0, definition: try json($0.1), recipe: String?.none) }
        let feeds = try await CuratedFeedStore(db: upgraded(rows).db).allCuratedFeeds()
        XCTAssertEqual(feeds.count, rows.count)
        let weights = Dictionary(uniqueKeysWithValues: feeds.map { ($0.name, $0.recipe.prefer[general]) })
        XCTAssertLessThan(try XCTUnwrap(weights["Wiped"] ?? nil), -0.75)
        XCTAssertGreaterThan(try XCTUnwrap(weights["More"] ?? nil), 0)
        XCTAssertEqual(weights["Inspector"], 0.4)
        // Asked for less and by now above zero, or set by hand after the openings: which of them cannot be told.
        for name in [
            "Learned", "Learned long", "Answered", "Answered before", "Outweighed", "Set to 0 later", "Set to 0.3 later",
        ] {
            XCTAssertEqual(weights[name], .some(nil), name)
        }

        // The choice is not taken for an edit made since.
        let more = try XCTUnwrap(feeds.first { $0.name == "More" })
        XCTAssertLessThan(more.history.scale, 1)
        let (recipe, history) = RecipeLearning.opened(
            source, title: "", recipe: more.recipe, history: more.history
        )
        XCTAssertLessThanOrEqual(history.scale, more.history.scale)
        XCTAssertGreaterThan(recipe.prefer[general, default: 0], 0)
    }

    /// The Inspector may be open while the feed learns.
    func testAnEditDoesNotUndoWhatTheFeedLearnedMeanwhile() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }
        let (store, open) = try makeFeedStore()
        let loaded = try await store.createCuratedFeed(
            FeedRecipeDefinition.neutral(languages: ["en"]).recipe(named: "Mine"), adjustsFromOpens: true
        )
        await open(loaded.id)
        let current = try await store.curatedFeed(id: loaded.id)
        let learned = try XCTUnwrap(current)

        var edited = loaded.recipe
        edited.setPreference("topic:food-drink", 2)
        let saved = try await store.updateCuratedFeed(
            id: loaded.id, from: loaded.recipe, to: edited, adjustsFromOpens: true
        )
        XCTAssertEqual(saved.history, learned.history)
        XCTAssertGreaterThan(learned.recipe.prefer["topic:sports", default: 0], 0)
        XCTAssertEqual(saved.recipe.prefer, learned.recipe.prefer.merging(["topic:food-drink": 2]) { $1 })
    }

    func testTheBackupSaysWhichFeedsAreNotInIt() async throws {
        let store = try FeedStore(inMemory: true)
        try await store.userRepo.db.write {
            try $0.execute(sql: """
                INSERT INTO curated_feed (name, definition_json, created_at, updated_at) VALUES ('Broken', 'x', 1, 1)
                """)
        }
        let loader = FeedLoader(store: store)
        let (recipes, missing) = try await loader.recipesForBackup()
        XCTAssertEqual(recipes, [])
        XCTAssertEqual(missing, ["Broken"])
    }

    /// An older version run after this one makes feeds without a recipe, and this one opens them.
    func testAFeedMadeByAnOlderVersionAfterwardsIsRead() async throws {
        let state = try UserStateStore(inMemory: true)
        let definition = try json(CuratedProfileDefinition(languages: ["en"], weights: ["topic:sports": 1.2]))
        try await state.db.write {
            try $0.execute(sql: """
                INSERT INTO curated_feed (name, definition_json, created_at, updated_at) VALUES ('Late', ?, 1, 1)
                """, arguments: [definition])
            try $0.execute(sql: """
                INSERT INTO curated_feed (name, definition_json, open_recipe, created_at, updated_at)
                VALUES ('Newer', '{}', '{"format": "feedmine.recipe", "version": 9}', 1, 1)
                """)
        }
        let store = CuratedFeedStore(db: state.db)
        let feeds = try await store.allCuratedFeeds()
        XCTAssertEqual(feeds.map(\.recipe.prefer), [["topic:sports": 1.2]])
        let unreadable = try await store.unreadableFeeds()
        XCTAssertEqual(unreadable.map(\.name), ["Newer"])
    }

    func testTheBackupCarriesTheReadersFeeds() async throws {
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        let feed = try await store.createCuratedFeed(FeedRecipeDefinition.neutral(languages: ["en"]).recipe(named: "Mine"))
        _ = try await store.createSmartFeed(name: "Whales", query: "whale", includeSources: false, includeContents: true)
        let (recipes, missing) = try await loader.recipesForBackup()
        XCTAssertEqual(recipes.map(\.name), ["Mine", "Whales"])
        XCTAssertEqual(missing, [])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = ExportEngine.jsonBackup(sources: [], contentFilters: [], recipes: recipes)
        let backup = try decoder.decode(FeedmineBackup.self, from: data)
        XCTAssertEqual(backup.version, 2)
        XCTAssertEqual(backup.recipes, recipes.map(\.text))
        let vocabulary = try XCTUnwrap(OPMLParser.recipeVocabulary)
        let first = try XCTUnwrap(backup.recipes?.first)
        XCTAssertEqual(try RecipeReader.read(Data(first.utf8), vocabulary: vocabulary), feed.recipe)

        // One made before feeds were in it.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["recipes"] = nil
        old["version"] = 1
        let read = try decoder.decode(FeedmineBackup.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(read.version, 1)
        XCTAssertNil(read.recipes)
    }

    /// The feed's runtime writes the click to the database, not to this store's memory.
    func testLastClickedShowsAClickWrittenByTheRuntime() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        _ = await store.persistFetchedItems([FeedItem(
            id: "runtime-click", sourceTitle: "Example", sourceURL: "https://example.com/feed.xml", category: "Test",
            title: "Opened", excerpt: "", url: "https://example.com/opened", imageURL: nil, publishedAt: .now,
            region: "global", language: "en"
        )])
        try await store.db.write { try $0.execute(sql: "UPDATE feed_item SET is_read = 1, clicked_at = 1") }

        store.setPreset(.lastClicked)
        let shown = await waitUntil { store.visibleItems.map(\.id) == ["runtime-click"] }
        XCTAssertTrue(shown)
    }

    func testSmartFeedCachesContentMatchesAndMovesSeenItemsToTailOnReload() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let source = FeedSource(
            title: "Culture Desk",
            url: "https://example.com/culture.xml",
            category: "Culture",
            region: "global",
            language: "en"
        )
        store.registry.sources = [source]
        store.activeLanguages = ["en"]

        let newer = FeedItem(
            id: "smart-madonna-newer",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "Madonna announces a new project",
            excerpt: "A detailed interview.",
            url: "https://example.com/newer",
            imageURL: nil,
            publishedAt: Date(),
            region: "global",
            language: "en"
        )
        let older = FeedItem(
            id: "smart-madonna-older",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "The influence of Madonna",
            excerpt: "A retrospective.",
            url: "https://example.com/older",
            imageURL: nil,
            publishedAt: Date().addingTimeInterval(-60),
            region: "global",
            language: "en"
        )
        let otherLanguage = FeedItem(
            id: "smart-madonna-portuguese",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "Madonna anuncia novo projeto",
            excerpt: "Entrevista em português.",
            url: "https://example.com/pt",
            imageURL: nil,
            publishedAt: Date().addingTimeInterval(-120),
            region: "global",
            language: "pt"
        )
        _ = await store.persistFetchedItems([newer, older, otherLanguage])

        let smartFeed = try await store.createSmartFeed(
            name: "Madonna",
            query: "madonna",
            includeSources: false,
            includeContents: true
        )
        XCTAssertEqual(smartFeed.cachedItemCount, 3, "a followed term holds what its search shows, in every language")

        store.setPreset(.smartFeed(
            smartFeedID: smartFeed.id,
            smartFeedName: smartFeed.name
        ))
        XCTAssertEqual(store.loadingState, .refreshing, "a followed term must not say it is empty before it was read")
        let loadDeadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while store.visibleItems.count < 2 && Date() < loadDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication (count)", since: waitStart)
        XCTAssertEqual(
            store.visibleItems.map(\.id),
            [newer.id, older.id],
            "Fresh Smart Feed items should start in publication order and obey the active English filter"
        )

        store.markAsSeen(newer.id)
        // The order on screen is synchronous — assert it before any wait, so the claim is about
        // visibility tracking rather than about how fast the cache write happens to be.
        XCTAssertEqual(
            store.visibleItems.map(\.id),
            [newer.id, older.id],
            "Visibility tracking must not move the card under the user's scroll position"
        )

        // The cache rewrite is what needs waiting for: wait for the seen item to leave the head
        // of the cached queue (the write landing), then assert the exact queue order.
        let queueMoved = await waitUntil {
            let cached = try? await store.smartFeedStore.cachedItems(smartFeedID: smartFeed.id)
            return cached?.first?.id != newer.id
        }
        XCTAssertTrue(queueMoved, "the seen item must be moved off the cached queue head within 30s")

        let reloadedQueue = try await store.smartFeedStore.cachedItems(
            smartFeedID: smartFeed.id
        )
        XCTAssertEqual(
            reloadedQueue.map(\.id),
            [older.id, otherLanguage.id, newer.id],
            "Seen Smart Feed content should move behind every unseen item on reload"
        )
    }

    func testSourceScopedSmartFeedCachesContentFromMatchingSourceMetadataOnly() async throws {
        let store = try FeedStore(inMemory: true)
        let matchingSource = FeedSource(
            title: "Madonna Fan Club",
            url: "https://example.com/madonna.xml",
            category: "Music",
            region: "global",
            language: "en",
            sourceDescription: "News about the artist"
        )
        let otherSource = FeedSource(
            title: "General Culture",
            url: "https://example.com/general.xml",
            category: "Culture",
            region: "global",
            language: "en"
        )
        store.registry.sources = [matchingSource, otherSource]

        let sourceMatch = FeedItem(
            id: "source-scope-match",
            sourceTitle: matchingSource.title,
            sourceURL: matchingSource.url,
            category: matchingSource.category,
            title: "A completely unrelated headline",
            excerpt: "The query is absent from this article.",
            url: "https://example.com/source-match",
            imageURL: nil,
            publishedAt: .now,
            region: "global",
            language: "en"
        )
        let contentOnlyMatch = FeedItem(
            id: "source-scope-content-only",
            sourceTitle: otherSource.title,
            sourceURL: otherSource.url,
            category: otherSource.category,
            title: "Madonna retrospective",
            excerpt: "The query appears only in content.",
            url: "https://example.com/content-only",
            imageURL: nil,
            publishedAt: .now,
            region: "global",
            language: "en"
        )
        _ = await store.persistFetchedItems([sourceMatch, contentOnlyMatch])

        let smartFeed = try await store.createSmartFeed(
            name: "Madonna sources",
            query: "madonna",
            includeSources: true,
            includeContents: false
        )
        let cached = try await store.smartFeedStore.cachedItems(
            smartFeedID: smartFeed.id
        )
        XCTAssertEqual(cached.map(\.id), [sourceMatch.id])
    }

    func testSmartCollectionIncludesOnlyMatchingEnabledSourcesEvenBeforeFirstPost() async throws {
        let previous = Settings.activePreset
        defer { Settings.activePreset = previous }
        let store = try FeedStore(inMemory: true)
        let lighthouse = FeedSource(title: "Lighthouse", url: "https://example.com/coast.xml",
                                    category: "Nature", region: "global", language: "en")
        let unrelated = FeedSource(title: "Cooking", url: "https://example.com/food.xml",
                                   category: "Food", region: "global", language: "en")
        let otherLanguage = FeedSource(title: "Lighthouse News", url: "https://example.com/farol.xml",
                                       category: "Nature", region: "global", language: "pt")
        store.registry.sources = [lighthouse, unrelated, otherLanguage]
        let feed = try await store.createSmartFeed(name: "Coast", query: "lighthouse", includeSources: true, includeContents: false)
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["en"])
        store.setPreset(.smartFeed(smartFeedID: feed.id, smartFeedName: feed.name))
        let preview = try await store.smartCollectionSources(id: feed.id)
        let previewCounts = try await store.smartSourcePreview(feed.definition)
        XCTAssertEqual(previewCounts.termSources, 2)
        XCTAssertEqual(previewCounts.remainingSources, preview.count)
        XCTAssertEqual(preview.map(\.feedURL), [lighthouse.url])
        let collection = try await store.createSourceCollection(name: "Coast", sources: preview)
        let members = try await store.sourceCollectionMembers(collectionID: collection)
        XCTAssertEqual(members.map(\.sourceURL), [lighthouse.url])
    }

    func testSmartFeedCombinesWithActiveFilters() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let enSource = FeedSource(
            title: "Madonna Music",
            url: "https://example.com/madonna-music.xml",
            category: "Music",
            region: "countries/canada",
            mediaKind: .text,
            language: "en"
        )
        let ptSource = FeedSource(
            title: "Madonna Podcast",
            url: "https://example.com/madonna-podcast.xml",
            category: "Podcasts",
            region: "countries/brazil",
            mediaKind: .audio,
            language: "pt"
        )
        store.registry.sources = [enSource, ptSource]

        let enArticle = FeedItem(
            id: "smart-filter-en-article",
            sourceTitle: enSource.title,
            sourceURL: enSource.url,
            category: enSource.category,
            title: "Madonna announces tour",
            excerpt: "English article.",
            url: "https://example.com/en-article",
            imageURL: nil,
            publishedAt: Date(),
            region: enSource.region,
            language: "en"
        )
        let ptPodcast = FeedItem(
            id: "smart-filter-pt-podcast",
            sourceTitle: ptSource.title,
            sourceURL: ptSource.url,
            category: ptSource.category,
            title: "Madonna em português",
            excerpt: "Episódio em português.",
            url: "https://example.com/pt-podcast",
            imageURL: nil,
            publishedAt: Date().addingTimeInterval(-60),
            audioURL: "https://example.com/pt-podcast.mp3",
            region: ptSource.region,
            language: "pt"
        )
        _ = await store.persistFetchedItems([enArticle, ptPodcast])

        let smartFeed = try await store.createSmartFeed(
            name: "Madonna",
            query: "madonna",
            includeSources: true,
            includeContents: true
        )
        XCTAssertEqual(smartFeed.cachedItemCount, 2)

        // The saved term is created with no active filters; the lens is added
        // on top after it exists, as when a reader picks a Smart Feed and then
        // chooses a content type and language.
        store.setFilter(region: nil, nodeIDs: [], type: .audio, languages: ["pt"])
        store.setPreset(.smartFeed(smartFeedID: smartFeed.id, smartFeedName: smartFeed.name))
        let filteredToPodcast = await waitUntil { store.visibleItems.map(\.id) == [ptPodcast.id] }
        XCTAssertTrue(filteredToPodcast)

        store.setFilter(region: nil, nodeIDs: [], type: .text, languages: ["en"])
        let filteredToArticle = await waitUntil { store.visibleItems.map(\.id) == [enArticle.id] }
        XCTAssertTrue(filteredToArticle)

        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])
        let filteredByLanguage = await waitUntil { store.visibleItems.map(\.id) == [ptPodcast.id] }
        XCTAssertTrue(filteredByLanguage, "the active language filter must hide other-language Smart Feed items")

        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: [])
        let clearedFilters = await waitUntil { Set(store.visibleItems.map(\.id)) == [enArticle.id, ptPodcast.id] }
        XCTAssertTrue(clearedFilters)

        // Countries are source enablement, not an active-region filter: their
        // toggles must also narrow the open Smart Feed and restore it on enable.
        store.setRegionEnabled("countries/brazil", enabled: false)
        let withoutBrazil = await waitUntil { store.visibleItems.map(\.id) == [enArticle.id] }
        XCTAssertTrue(withoutBrazil)

        store.setRegionEnabled("countries/brazil", enabled: true)
        let withBrazil = await waitUntil { Set(store.visibleItems.map(\.id)) == [enArticle.id, ptPodcast.id] }
        XCTAssertTrue(withBrazil)

        store.toggleSource(ptPodcast.sourceURL)
        let hidden = await waitUntil { store.visibleItems.map(\.id) == [enArticle.id] }
        XCTAssertTrue(hidden)
        let retained = try await store.smartFeedStore.cachedItems(smartFeedID: smartFeed.id)
        XCTAssertEqual(Set(retained.map(\.id)), [enArticle.id, ptPodcast.id])
        store.toggleSource(ptPodcast.sourceURL)
        let restored = await waitUntil { Set(store.visibleItems.map(\.id)) == [enArticle.id, ptPodcast.id] }
        XCTAssertTrue(restored)

        store.setFilter(region: nil, nodeIDs: [], type: .forum, languages: ["es"])
        let filteredToNothing = await waitUntil { store.loadingState == .idle && store.visibleItems.isEmpty }
        XCTAssertTrue(filteredToNothing)
        XCTAssertFalse(store.isPreparingSmartFeedPage, "a filtered Smart Feed with no matches is an answer, not a loading page")
    }

    func testSmartFeedRefreshShowsArrivalsUntilItFinishes() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let body = """
            <?xml version="1.0" encoding="utf-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Marine Wire</title><id>urn:feed</id>
            <entry><id>urn:1</id><title>Marine biology discovery</title>
            <link href="https://example.com/marine-1"/><updated>\(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)))</updated>
            <summary>A summary</summary></entry></feed>
            """
        let transport = SmartFeedRefreshProbeTransport(body: body, delay: .milliseconds(120))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let source = FeedSource(
            title: "Marine Biology Wire",
            url: "https://example.com/marine.xml",
            category: "Science",
            region: "global",
            mediaKind: .text,
            language: "pt",
            sourceDescription: "Marine biology"
        )
        store.registry.sources = [source]

        let smartFeed = try await store.createSmartFeed(
            name: "Marine",
            query: "marine biology",
            includeSources: true,
            includeContents: false
        )
        XCTAssertEqual(smartFeed.cachedItemCount, 0)
        store.setPreset(.smartFeed(smartFeedID: smartFeed.id, smartFeedName: smartFeed.name))

        let loading = await waitUntil { store.isRefreshingSmartFeed && store.isSmartFeedLoading }
        XCTAssertTrue(loading, "the waiting surface is active while the Smart Feed asks its sources")
        let arrivals = await waitUntil { store.smartFeedArrivals.items >= 1 }
        XCTAssertTrue(arrivals, "real arrivals feed the waiting surface")
        XCTAssertEqual(store.smartFeedArrivalKinds[.text], 1)
        let report = try XCTUnwrap(store.smartFeedFilterReport)
        XCTAssertEqual(report.termSources, 1)
        XCTAssertEqual(report.remainingSources, 1)
        XCTAssertFalse(report.hasNothingToSearch)

        let finished = await waitUntil { !store.isRefreshingSmartFeed && store.visibleItems.count == 1 }
        XCTAssertTrue(finished)
        XCTAssertFalse(store.isSmartFeedLoading)
        XCTAssertEqual(store.visibleItems.first?.title, "Marine biology discovery")
        XCTAssertEqual(store.smartFeedFilterReport?.planned, 1)
        XCTAssertEqual(store.smartFeedFilterReport?.requested, 1)
        XCTAssertEqual(store.smartFeedFilterReport?.answered, 1)
        XCTAssertEqual(store.smartFeedFilterReport?.failed, 0)
        XCTAssertEqual(store.smartFeedFilterReport?.accepted, 1)
    }

    func testSmartFeedFilterFunnelConcludesZeroWithoutAskingSources() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let transport = RecordingFeedTransport()
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let source = FeedSource(
            title: "Beekeeping Today",
            url: "https://example.com/beekeeping.xml",
            category: "Food",
            region: "global",
            mediaKind: .text,
            language: "en",
            sourceDescription: "Beekeeping"
        )
        store.registry.sources = [source]
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"])

        let smartFeed = try await store.createSmartFeed(
            name: "Bees",
            query: "beekeeping",
            includeSources: true,
            includeContents: false
        )
        store.setPreset(.smartFeed(smartFeedID: smartFeed.id, smartFeedName: smartFeed.name))

        let settled = await waitUntil {
            store.smartFeedFilterReport != nil
                && !store.isRefreshingSmartFeed
                && store.loadingState == .idle
        }
        XCTAssertTrue(settled)
        let report = try XCTUnwrap(store.smartFeedFilterReport)
        XCTAssertEqual(report.termSources, 1)
        XCTAssertEqual(report.remainingSources, 0)
        XCTAssertEqual(report.steps.map(\.id), ["language"])
        XCTAssertEqual(report.steps.first?.remaining, 0)
        XCTAssertTrue(report.hasNothingToSearch)
        XCTAssertEqual(report.blockingStep?.id, "language")
        let states = try await store.smartFeedStore.refreshStates()
        XCTAssertNil(states.first { $0.id == smartFeed.id }?.lastSuccessAt)
        let asked = await transport.requestedURLs()
        XCTAssertTrue(asked.isEmpty, "a combination with no compatible source must not ask the network")
        XCTAssertTrue(store.visibleItems.isEmpty)
        XCTAssertFalse(store.isSmartFeedLoading)
    }

    func testSmartFeedFilterRecoveryPreservesBookmarkAndReportsTransportFailure() async throws {
        let previous = Settings.activePreset
        defer { Settings.activePreset = previous }
        let transport = RecordingFeedTransport()
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let loader = FeedLoader(store: store)
        store.registry.sources = [FeedSource(title: "Lighthouse", url: "https://example.com/coast.xml",
                                           category: "Sea", region: "global", language: "en")]
        store.setFilter(region: nil, nodeIDs: [], type: .text, languages: ["pt"])
        let feed = try await store.createSmartFeed(name: "Lights", query: "lighthouse", includeSources: true, includeContents: false)
        store.setPreset(.smartFeed(smartFeedID: feed.id, smartFeedName: feed.name))
        let zero = await waitUntil(timeout: 4) { store.smartFeedFilterReport?.blockingStep != nil && !store.isRefreshingSmartFeed }
        XCTAssertTrue(zero)
        let step = try XCTUnwrap(store.smartFeedFilterReport?.blockingStep)
        loader.removeSmartFeedFilter(step)
        let done = await waitUntil(timeout: 5) { store.smartFeedFilterReport?.failed == 1 && !store.isRefreshingSmartFeed }
        XCTAssertTrue(done)
        XCTAssertEqual(store.activePreset.smartFeedID, feed.id)
        XCTAssertEqual(store.activeContentType, .text)
        XCTAssertTrue(store.activeLanguages.isEmpty)
        XCTAssertEqual(store.smartFeedFilterReport?.answered, 0)
        XCTAssertEqual(store.smartFeedFilterReport?.requested, 1)
        let states = try await store.smartFeedStore.refreshStates()
        XCTAssertNil(states.first?.lastSuccessAt)
        XCTAssertFalse(store.hasReachedTheEnd)
    }

    func testSmartFeedSourceCollectionResolvesPublisherOutsideCatalogue() async throws {
        let previous = Settings.activePreset
        defer { Settings.activePreset = previous }
        let transport = RecordingFeedTransport()
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        let source = SourceReference(title: "Coastal Lighthouse", feedURL: "https://example.com/private.xml")
        let collection = try await store.createSourceCollection(name: "Personal", sources: [source])
        let definition = SmartFeedDefinition(query: "lighthouse", includeSources: true, includeContents: false,
                                             sourceCollectionID: collection)
        let id = try await store.smartFeedStore.createSmartFeed(name: "Coast", definition: definition)
        store.setPreset(.smartFeed(smartFeedID: id, smartFeedName: "Coast"))
        let done = await waitUntil(timeout: 5) { store.smartFeedFilterReport?.requested == 1 && !store.isRefreshingSmartFeed }
        XCTAssertTrue(done)
        let asked = await transport.requestedURLs()
        XCTAssertEqual(asked, [source.feedURL])
        let collected = try await store.smartCollectionSources(id: id)
        XCTAssertEqual(collected.map(\.id), [source.id])
    }

    func testArticleSearchCountsAttemptsAndLimitsUnknownLanguageProbes() async throws {
        let previous = Settings.activePreset
        defer { Settings.activePreset = previous }
        let transport = RecordingFeedTransport()
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = (0..<6).map {
            FeedSource(title: "Seismology \($0)", url: "https://site\($0).example.com/news.xml",
                       category: "News", region: "global", language: nil)
        }
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["en"])
        let feed = try await store.createSmartFeed(name: "Quakes", query: "seismology", includeSources: false, includeContents: true)
        store.setPreset(.smartFeed(smartFeedID: feed.id, smartFeedName: feed.name))
        let done = await waitUntil(timeout: 5) { store.smartFeedFilterReport != nil && !store.isRefreshingSmartFeed }
        XCTAssertTrue(done)
        let report = try XCTUnwrap(store.smartFeedFilterReport)
        XCTAssertFalse(report.followsSources)
        XCTAssertFalse(report.chain.contains("seismology: 0"))
        XCTAssertEqual(report.contentSources, 6)
        XCTAssertEqual(report.unknownLanguage, 3)
        XCTAssertEqual(report.requested, 3)
        XCTAssertEqual(report.failed, 3)
        let asked = await transport.requestedURLs()
        XCTAssertEqual(Set(asked).count, 3)
    }

    func testSmartFeedSwitchWhileFirstRequestIsPendingKeepsNewReport() async throws {
        let previous = Settings.activePreset
        defer { Settings.activePreset = previous }
        let transport = SmartFeedRefreshProbeTransport(body: "<rss><channel></channel></rss>", delay: .milliseconds(250))
        let store = try FeedStore(inMemory: true, fetcher: RSSFetcher(transport: transport))
        store.registry.sources = [FeedSource(title: "Coast", url: "https://example.com/coast.xml", category: "Sea")]
        let first = try await store.createSmartFeed(name: "A", query: "Coast", includeSources: true, includeContents: false)
        let next = try await store.createSmartFeed(name: "B", query: "Cooking", includeSources: true, includeContents: false)
        store.setPreset(.smartFeed(smartFeedID: first.id, smartFeedName: first.name))
        let pending = await waitUntil(timeout: 4) { store.smartFeedFilterReport?.requested == 1 }
        XCTAssertTrue(pending)
        store.setPreset(.smartFeed(smartFeedID: next.id, smartFeedName: next.name))
        XCTAssertNil(store.smartFeedFilterReport)
        let done = await waitUntil(timeout: 4) {
            store.smartFeedFilterReport?.term == "Cooking" && !store.isRefreshingSmartFeed && store.sourcesInFlight == 0
        }
        XCTAssertTrue(done)
        XCTAssertEqual(store.smartFeedFilterReport?.requested, 0)
        XCTAssertEqual(store.smartFeedFilterReport?.remainingSources, 0)
        XCTAssertTrue(store.visibleItems.isEmpty)
    }

    func testContentsSearchDoesNotMatchSourceMetadata() async throws {
        let store = try FeedStore(inMemory: true)
        let items = [
            FeedItem(
                id: "source-metadata-only",
                sourceTitle: "Madonna Daily",
                sourceURL: "https://example.com/madonna-daily.xml",
                category: "Madonna",
                title: "An unrelated culture headline",
                excerpt: "No artist name appears in the article.",
                url: "https://example.com/unrelated",
                imageURL: nil,
                publishedAt: .now,
                region: "global",
                language: "en"
            ),
            FeedItem(
                id: "contents-match",
                sourceTitle: "Culture Daily",
                sourceURL: "https://example.com/culture.xml",
                category: "Culture",
                title: "Madonna announces a new project",
                excerpt: "The term appears in the content.",
                url: "https://example.com/contents",
                imageURL: nil,
                publishedAt: .now,
                region: "global",
                language: "en"
            ),
        ]
        _ = await store.persistFetchedItems(items)

        let results = await store.searchEngine.unifiedSearch(
            "madonna",
            includeSources: false,
            includeContents: true
        )
        XCTAssertEqual(results.localItems.map(\.id), ["contents-match"])
    }

    func testLiveSearchEligibilityIncludesSourcesWithoutCachedContentAndRespectsFilters() async throws {
        let store = try FeedStore(inMemory: true)
        let cachedEnglish = FeedSource(
            title: "Cached English",
            url: "https://example.com/cached-en.xml",
            category: "News",
            region: "global",
            language: "en"
        )
        let uncachedEnglish = FeedSource(
            title: "Uncached English",
            url: "https://example.com/uncached-en.xml",
            category: "News",
            region: "global",
            language: "en"
        )
        let uncachedPortuguese = FeedSource(
            title: "Uncached Portuguese",
            url: "https://example.com/uncached-pt.xml",
            category: "News",
            region: "global",
            language: "pt"
        )
        store.registry.sources = [
            cachedEnglish,
            uncachedEnglish,
            uncachedPortuguese,
        ]
        _ = await store.persistFetchedItems([
            FeedItem(
                id: "cached-search-item",
                sourceTitle: cachedEnglish.title,
                sourceURL: cachedEnglish.url,
                category: cachedEnglish.category,
                title: "Already cached",
                excerpt: "Only this source has local content.",
                url: "https://example.com/cached-item",
                imageURL: nil,
                publishedAt: .now,
                region: "global",
                language: "en"
            ),
        ])

        store.activeLanguages = ["en"]
        let eligibleURLs = Set(
            await store.sourcesEligibleForActiveSearch().map {
                OPMLParser.normalizeURL($0.url)
            }
        )
        XCTAssertEqual(
            eligibleURLs,
            Set([cachedEnglish.url, uncachedEnglish.url])
        )
        XCTAssertFalse(
            eligibleURLs.contains(uncachedPortuguese.url),
            "The active language filter must constrain the remote sweep"
        )

        store.registry.toggleSource(uncachedEnglish.url)
        let afterOptOut = Set(
            await store.sourcesEligibleForActiveSearch().map {
                OPMLParser.normalizeURL($0.url)
            }
        )
        XCTAssertEqual(afterOptOut, Set([cachedEnglish.url]))
    }

    func testSmartFeedAutomaticallyAccumulatesNewMatchingContentAtIngestion() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(
            title: "Music Wire",
            url: "https://example.com/music.xml",
            category: "Music",
            region: "global",
            language: "en"
        )
        store.registry.sources = [source]

        let smartFeed = try await store.createSmartFeed(
            name: "Madonna",
            query: "madonna",
            includeSources: false,
            includeContents: true
        )
        XCTAssertEqual(smartFeed.cachedItemCount, 0)

        let newMatch = FeedItem(
            id: "future-smart-match",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "Madonna returns with a surprise single",
            excerpt: "This arrived after the Smart Feed was created.",
            url: "https://example.com/future",
            imageURL: nil,
            publishedAt: .now,
            region: "global",
            language: "en"
        )
        _ = await store.persistFetchedItems([newMatch])

        let cached = try await store.smartFeedStore.cachedItems(
            smartFeedID: smartFeed.id
        )
        XCTAssertEqual(cached.map(\.id), [newMatch.id])
    }

    func testSmartFeedReuseRequiresSameScopeAndExclusions() async throws {
        let store = try FeedStore(inMemory: true)
        let original = try await store.createSmartFeed(name: "Jazz", query: "jazz -rock", includeSources: true, includeContents: false)
        let reopened = try await store.createSmartFeed(name: "Jazz", query: "JAZZ -rock", includeSources: true, includeContents: false)
        let articles = try await store.createSmartFeed(name: "Jazz", query: "jazz -rock", includeSources: false, includeContents: true)
        let unrestricted = try await store.createSmartFeed(name: "Jazz", query: "jazz", includeSources: true, includeContents: false)
        XCTAssertEqual(original.id, reopened.id)
        XCTAssertNotEqual(original.id, articles.id)
        XCTAssertNotEqual(original.id, unrestricted.id)
        XCTAssertNotEqual(original.name, articles.name)
    }

    func testSmartFeedCacheRetainsSameIDsWhenPublicationTimesTie() async throws {
        let store = try FeedStore(inMemory: true)
        let feed = try await store.createSmartFeed(name: "Tie", query: "example", includeSources: false, includeContents: true)
        let timestamp = Date.now
        let items = (0...SmartFeedStore.cacheLimit).map { index in
            FeedItem(id: "tie-\(index)", sourceTitle: "Wire", sourceURL: "https://example.com/feed.xml",
                     category: "News", title: "Story \(index)", excerpt: "News",
                     url: "https://example.com/\(index)", imageURL: nil, publishedAt: timestamp,
                     region: "global", language: "en")
        }
        _ = await store.persistFetchedItems(items)
        let ids = items.map(\.id)
        try await store.smartFeedStore.cache(itemIDs: ids, for: feed.id)
        let first = try await store.smartFeedStore.cachedItems(smartFeedID: feed.id)
        XCTAssertEqual(first.count, SmartFeedStore.cacheLimit)
        try await store.db.write { db in
            try db.execute(sql: "UPDATE smart_feed_item SET matched_at = matched_at - 60 WHERE smart_feed_id = ?", arguments: [feed.id])
        }
        try await store.smartFeedStore.cache(itemIDs: ids, for: feed.id)
        let second = try await store.smartFeedStore.cachedItems(smartFeedID: feed.id)
        XCTAssertEqual(Set(first.map(\.id)), Set(second.map(\.id)))
        let counts = try await store.db.read { db in
            try Int.fetchOne(db, sql: "SELECT SUM(hit_count) FROM smart_feed_source WHERE smart_feed_id = ?",
                             arguments: [feed.id])
        }
        XCTAssertEqual(counts, SmartFeedStore.cacheLimit)
    }

    func testSmartFeedLearnsAndPrioritizesSourcesWithoutDoubleCountingMatches() async throws {
        let store = try FeedStore(inMemory: true)
        let frequentURL = "https://example.com/frequent.xml"
        let occasionalURL = "https://example.com/occasional.xml"
        store.registry.sources = [
            FeedSource(
                title: "Frequent Culture",
                url: frequentURL,
                category: "Culture",
                region: "global",
                language: "en"
            ),
            FeedSource(
                title: "Occasional Culture",
                url: occasionalURL,
                category: "Culture",
                region: "global",
                language: "en"
            ),
        ]
        let matches = [
            FeedItem(
                id: "affinity-frequent-1",
                sourceTitle: "Frequent Culture",
                sourceURL: frequentURL,
                category: "Culture",
                title: "Madonna announces a tour",
                excerpt: "First matching item.",
                url: "https://example.com/frequent/1",
                imageURL: nil,
                publishedAt: .now,
                region: "global",
                language: "en"
            ),
            FeedItem(
                id: "affinity-frequent-2",
                sourceTitle: "Frequent Culture",
                sourceURL: frequentURL,
                category: "Culture",
                title: "A Madonna retrospective",
                excerpt: "Second matching item.",
                url: "https://example.com/frequent/2",
                imageURL: nil,
                publishedAt: .now.addingTimeInterval(-60),
                region: "global",
                language: "en"
            ),
            FeedItem(
                id: "affinity-occasional-1",
                sourceTitle: "Occasional Culture",
                sourceURL: occasionalURL,
                category: "Culture",
                title: "Madonna appears at an event",
                excerpt: "One matching item.",
                url: "https://example.com/occasional/1",
                imageURL: nil,
                publishedAt: .now.addingTimeInterval(-120),
                region: "global",
                language: "en"
            ),
        ]
        _ = await store.persistFetchedItems(matches)

        let smartFeed = try await store.createSmartFeed(
            name: "Madonna",
            query: "madonna",
            includeSources: false,
            includeContents: true
        )
        let prioritizedURLs = try await store.smartFeedStore.prioritizedSourceURLs(
            smartFeedID: smartFeed.id
        )
        XCTAssertEqual(prioritizedURLs, [frequentURL, occasionalURL])

        try await store.smartFeedStore.cache(
            itemIDs: matches.map(\.id),
            for: smartFeed.id
        )
        let hitCounts = try await store.db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT source_url, hit_count
                FROM smart_feed_source
                WHERE smart_feed_id = ?
                """, arguments: [smartFeed.id]).reduce(into: [String: Int]()) {
                    result, row in
                    let sourceURL: String = row["source_url"]
                    let hitCount: Int = row["hit_count"]
                    result[sourceURL] = hitCount
                }
        }
        XCTAssertEqual(hitCounts[frequentURL], 2)
        XCTAssertEqual(hitCounts[occasionalURL], 1)

        try await store.deleteSmartFeed(id: smartFeed.id)
        let remainingAffinityCount = try await store.db.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM smart_feed_source WHERE smart_feed_id = ?",
                arguments: [smartFeed.id]
            ) ?? 0
        }
        XCTAssertEqual(remainingAffinityCount, 0)
    }

    func testSmartFeedRefreshPolicyPrioritizesActivePresetAndBacksOffFailures() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let activeID: Int64 = 7
        let savedID: Int64 = 8
        let states = [
            SmartFeedRefreshState(
                id: savedID,
                lastAttemptAt: nil,
                lastSuccessAt: nil,
                consecutiveFailures: 0
            ),
            SmartFeedRefreshState(
                id: activeID,
                lastAttemptAt: now.addingTimeInterval(-6 * 60),
                lastSuccessAt: now.addingTimeInterval(-6 * 60),
                consecutiveFailures: 0
            ),
        ]
        XCTAssertEqual(
            SmartFeedRefreshPolicy.orderedDueStates(
                states,
                activeSmartFeedID: activeID,
                mode: .foreground,
                now: now
            ).map(\.id),
            [activeID, savedID],
            "The open Smart Feed must lead the opportunistic queue"
        )

        let failingActive = SmartFeedRefreshState(
            id: activeID,
            lastAttemptAt: now.addingTimeInterval(-6 * 60),
            lastSuccessAt: nil,
            consecutiveFailures: 1
        )
        XCTAssertEqual(
            SmartFeedRefreshPolicy.orderedDueStates(
                [failingActive],
                activeSmartFeedID: activeID,
                mode: .foreground,
                now: now
            ),
            [],
            "One failure doubles the active-preset interval from five to ten minutes"
        )
        XCTAssertEqual(
            SmartFeedRefreshPolicy.budget(
                isActivePreset: true,
                mode: .foreground,
                lowPower: false
            ),
            SmartFeedRefreshBudget(sourceLimit: 48, maxConcurrent: 6)
        )
        XCTAssertEqual(
            SmartFeedRefreshPolicy.budget(
                isActivePreset: false,
                mode: .background,
                lowPower: true
            ),
            SmartFeedRefreshBudget(sourceLimit: 4, maxConcurrent: 1)
        )
    }

    func testSmartFeedRefreshStatePersistsAttemptsFailuresAndSuccess() async throws {
        let store = try FeedStore(inMemory: true)
        let id = try await store.smartFeedStore.createSmartFeed(
            name: "Persistent Madonna",
            definition: SmartFeedDefinition(
                query: "madonna",
                includeSources: false,
                includeContents: true
            )
        )
        let attemptDate = Date(timeIntervalSince1970: 2_000_000_000)
        try await store.smartFeedStore.markRefreshStarted(
            smartFeedID: id,
            at: attemptDate
        )
        try await store.smartFeedStore.markRefreshFinished(
            smartFeedID: id,
            succeeded: false,
            at: attemptDate
        )
        try await store.smartFeedStore.markRefreshFinished(
            smartFeedID: id,
            succeeded: false,
            at: attemptDate
        )

        var states = try await store.smartFeedStore.refreshStates()
        var state = try XCTUnwrap(states.first { $0.id == id })
        XCTAssertEqual(state.lastAttemptAt, attemptDate)
        XCTAssertNil(state.lastSuccessAt)
        XCTAssertEqual(state.consecutiveFailures, 2)

        let successDate = attemptDate.addingTimeInterval(60)
        try await store.smartFeedStore.markRefreshFinished(
            smartFeedID: id,
            succeeded: true,
            at: successDate
        )
        states = try await store.smartFeedStore.refreshStates()
        state = try XCTUnwrap(states.first { $0.id == id })
        XCTAssertEqual(state.lastSuccessAt, successDate)
        XCTAssertEqual(state.consecutiveFailures, 0)
    }

    func testSmartFeedDefinitionCapturesTheCompleteSearchContext() async throws {
        let previousPreset = Settings.activePreset
        defer { Settings.activePreset = previousPreset }

        let store = try FeedStore(inMemory: true)
        let collectionID = try await store.createSourceCollection(name: "Artists")
        store.activeRegion = "countries/canada"
        store.activeNodeIDs = ["music/pop"]
        store.activeLanguages = ["en"]
        store.activeContentType = .audio
        store.setPreset(.collection(
            collectionID: collectionID,
            collectionName: "Artists"
        ))

        let definition = store.makeSmartFeedDefinition(
            query: "madonna",
            includeSources: false,
            includeContents: true
        )
        XCTAssertEqual(definition.query, "madonna")
        XCTAssertFalse(definition.includeSources)
        XCTAssertTrue(definition.includeContents)
        XCTAssertEqual(definition.region, "countries/canada")
        XCTAssertEqual(definition.taxonomyNodeIDs, ["music/pop"])
        XCTAssertEqual(definition.languages, ["en"])
        XCTAssertEqual(definition.contentType, FeedLoader.ContentType.audio.rawValue)
        XCTAssertEqual(definition.sourceCollectionID, collectionID)

        store.setPreset(.everything)
    }

    func testExcludedTermsMatchWholeWordsAndUnspacedScripts() {
        let coffee = SearchExpression(legacyQuery: "coffee -art")
        XCTAssertTrue(coffee.matchesWords("Coffee cart"))
        XCTAssertFalse(coffee.matchesWords("Coffee-art"))
        XCTAssertFalse(SearchExpression(legacyQuery: "coffee -café").matchesWords("Coffee at the cafe"))
        XCTAssertFalse(SearchExpression(legacyQuery: "coffee -東京").matchesWords("coffee 今日の東京の天気"))
    }

    func testSearchExpressionOnlyTreatsALeadingHyphenAsExclusion() throws {
        let terms = try [
            XCTUnwrap(SearchTerm(input: "post-punk")),
            XCTUnwrap(SearchTerm(input: "Jean-Michel")),
            XCTUnwrap(SearchTerm(input: "-rumor")),
        ]
        let expression = SearchExpression(terms: terms)

        XCTAssertEqual(expression.requiredTerms, ["post-punk", "Jean-Michel"])
        XCTAssertEqual(expression.excludedTerms, ["rumor"])
        XCTAssertTrue(
            expression.matches("A Jean-Michel post-punk retrospective")
        )
        XCTAssertFalse(
            expression.matches("A Jean-Michel post-punk rumor")
        )
        XCTAssertNil(SearchTerm(input: "-"))
    }

    func testComplexContentSearchCombinesTagsAndExclusions() async throws {
        let store = try FeedStore(inMemory: true)
        let matching = FeedItem(
            id: "complex-search-match",
            sourceTitle: "Culture",
            sourceURL: "https://example.com/culture.xml",
            category: "Culture",
            title: "Madonna announces a world tour",
            excerpt: "Confirmed dates arrive tomorrow.",
            url: "https://example.com/match",
            imageURL: nil,
            publishedAt: .now,
            region: "global",
            language: "en"
        )
        let excluded = FeedItem(
            id: "complex-search-excluded",
            sourceTitle: "Culture",
            sourceURL: "https://example.com/culture.xml",
            category: "Culture",
            title: "Madonna tour rumor spreads online",
            excerpt: "Nothing is confirmed.",
            url: "https://example.com/excluded",
            imageURL: nil,
            publishedAt: .now.addingTimeInterval(-10),
            region: "global",
            language: "en"
        )
        let missingTag = FeedItem(
            id: "complex-search-missing",
            sourceTitle: "Culture",
            sourceURL: "https://example.com/culture.xml",
            category: "Culture",
            title: "Madonna announces a movie",
            excerpt: "A new project.",
            url: "https://example.com/missing",
            imageURL: nil,
            publishedAt: .now.addingTimeInterval(-20),
            region: "global",
            language: "en"
        )
        _ = await store.persistFetchedItems([matching, excluded, missingTag])

        let expression = SearchExpression(terms: [
            try XCTUnwrap(SearchTerm(input: "Madonna")),
            try XCTUnwrap(SearchTerm(input: "tour")),
            try XCTUnwrap(SearchTerm(input: "-rumor")),
        ])
        let results = await store.searchEngine.unifiedSearch(
            expression,
            includeSources: false,
            includeContents: true
        )
        XCTAssertEqual(results.localItems.map(\.id), [matching.id])
    }

    func testComplexSmartFeedPersistsTermsAndAppliesExclusions() async throws {
        let store = try FeedStore(inMemory: true)
        let source = FeedSource(
            title: "Music Wire",
            url: "https://example.com/music-wire.xml",
            category: "Music",
            region: "global",
            language: "en"
        )
        store.registry.sources = [source]
        let accepted = FeedItem(
            id: "smart-complex-accepted",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "Madonna confirms a new tour",
            excerpt: "Official dates were published.",
            url: "https://example.com/accepted",
            imageURL: nil,
            publishedAt: .now,
            region: "global",
            language: "en"
        )
        let rejected = FeedItem(
            id: "smart-complex-rejected",
            sourceTitle: source.title,
            sourceURL: source.url,
            category: source.category,
            title: "Madonna tour rumor",
            excerpt: "An anonymous claim.",
            url: "https://example.com/rejected",
            imageURL: nil,
            publishedAt: .now.addingTimeInterval(-10),
            region: "global",
            language: "en"
        )
        _ = await store.persistFetchedItems([accepted, rejected])

        let expression = SearchExpression(terms: [
            try XCTUnwrap(SearchTerm(input: "Madonna")),
            try XCTUnwrap(SearchTerm(input: "tour")),
            try XCTUnwrap(SearchTerm(input: "-rumor")),
        ])
        let smartFeed = try await store.createSmartFeed(
            name: "Madonna tour",
            expression: expression,
            includeSources: false,
            includeContents: true
        )

        XCTAssertEqual(
            smartFeed.definition.requiredSearchTerms,
            ["Madonna", "tour"]
        )
        XCTAssertEqual(smartFeed.definition.excludedSearchTerms, ["rumor"])
        let cached = try await store.smartFeedStore.cachedItems(
            smartFeedID: smartFeed.id
        )
        XCTAssertEqual(cached.map(\.id), [accepted.id])

        let encoded = try JSONEncoder().encode(smartFeed.definition)
        let decoded = try JSONDecoder().decode(
            SmartFeedDefinition.self,
            from: encoded
        )
        XCTAssertEqual(decoded, smartFeed.definition)

        var legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        legacyJSON.removeValue(forKey: "requiredSearchTerms")
        legacyJSON.removeValue(forKey: "excludedSearchTerms")
        legacyJSON["query"] = "Madonna tour"
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let migrated = try JSONDecoder().decode(
            SmartFeedDefinition.self,
            from: legacyData
        )
        XCTAssertEqual(migrated.requiredSearchTerms, ["Madonna", "tour"])
        XCTAssertEqual(migrated.excludedSearchTerms, [])
    }

    // MARK: - Content filters: main-actor vs off-main parity

    /// `applyFiltersAsync` runs on startup, on filter changes and on
    /// append/refresh, so it must hide exactly what the synchronous pass hides.
    /// When the two paths disagree, an item the user just hid through a content
    /// filter comes straight back through the off-main path.
    func testOffMainFilterAppliesContentFiltersLikeMainActorPass() async throws {
        let store = try FeedStore(inMemory: true)
        let sourceURL = "https://blog.example/feed"
        store.registry.sources = [
            FeedSource(title: "Blog", url: sourceURL, category: "News",
                       region: "global", language: "en"),
        ]
        let items = [
            contentFilterItem(id: "crypto",
                              title: "Bitcoin surges past its previous high",
                              sourceURL: sourceURL),
            contentFilterItem(id: "cats",
                              title: "Cat photos go viral",
                              sourceURL: sourceURL),
        ]

        let filters = ContentFilterStore.shared
        let isEnabledBefore = filters.isEnabled
        let idsBefore = Set(filters.filters.map(\.id))
        filters.isEnabled = true
        filters.addCustom(name: "Crypto", keywords: ["bitcoin"])
        let cryptoFilter = try XCTUnwrap(filters.filters.first { !idsBefore.contains($0.id) })
        defer {
            filters.removeCustom(cryptoFilter.id)
            filters.isEnabled = isEnabledBefore
        }

        XCTAssertEqual(store.applyFilters(items).map(\.id), ["cats"],
                       "The main-actor pass hides filtered content")
        let offMain = await store.applyFiltersAsync(items)
        XCTAssertEqual(offMain.map(\.id), ["cats"],
                       "The off-main pass must hide the same items")

        // Changing the filter set must invalidate what the off-main pass cached,
        // otherwise the next pass serves a verdict computed under the old filters.
        filters.removeCustom(cryptoFilter.id)
        filters.addCustom(name: "Cats", keywords: ["cat"])
        let catFilter = try XCTUnwrap(filters.filters.first { !idsBefore.contains($0.id) })
        defer { filters.removeCustom(catFilter.id) }

        let afterChange = await store.applyFiltersAsync(items)
        XCTAssertEqual(afterChange.map(\.id), ["crypto"],
                       "A new filter set must not be served from the previous cache")
    }

    // MARK: - Published presentation freeze

    /// An image that resolves after its card was published must not rewrite it.
    ///
    /// The hero slot is the card's only height difference, so a late image grows
    /// the card and shifts everything below it under the reader. The resolved
    /// image stays in `ImageCache` for the next composition instead. This test
    /// **fails against 1.0 (5)**, where the delegate handler swapped the
    /// published card to `.image` + `.hero`.
    func test_lateImageResolutionDoesNotMutatePublishedCard() throws {
        let store = try FeedStore(inMemory: true)
        let imageURL = "https://late.example/image.jpg"
        let item = FeedItem(
            id: "late-1",
            sourceTitle: "Blog",
            sourceURL: "https://late.example/feed",
            category: "News",
            title: "Text only until the image shows up",
            excerpt: "",
            url: "https://late.example/1",
            imageURL: imageURL,
            publishedAt: Date(),
            region: "global",
            language: "en"
        )
        store.display.publishCards(
            [FeedCardPresentation(item: item, media: .none, layout: .textOnly,
                                  isRead: false, isBookmarked: false)],
            items: [item],
            readItemIDs: [],
            bookmarkItemIDs: [],
            isAppend: false
        )

        // The retry only fires this notification once the image is cached.
        let url = try XCTUnwrap(URL(string: imageURL))
        ImageCache.shared.setImage(Self.onePixelImage(), for: url)

        store.imageResolutionQueue(didResolveImageFor: item.id)

        let cards = store.visibleCards
        XCTAssertEqual(cards.count, 1, "A late image must not insert or drop cards")
        XCTAssertEqual(cards[0].id, item.id, "Ids and order stay put")
        XCTAssertEqual(store.visibleItems.map(\.id), [item.id])
        XCTAssertEqual(cards[0].layout, .textOnly,
                       "A published card keeps the layout it was published with")
        guard case .none = cards[0].media else {
            return XCTFail("A published card must not gain media — the hero slot changes its height")
        }
    }

    /// 1×1 image so the cache has something real to hand back.
    private static func onePixelImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    private func contentFilterItem(id: String, title: String, sourceURL: String) -> FeedItem {
        FeedItem(
            id: id,
            sourceTitle: "Blog",
            sourceURL: sourceURL,
            category: "News",
            title: title,
            excerpt: "",
            url: "https://example.com/\(id)",
            imageURL: nil,
            publishedAt: Date(),
            region: "global",
            language: "en"
        )
    }

    /// The off-main filter pass must see an enablement change immediately. Its
    /// disabled-source snapshot is now cached across calls (it used to be rebuilt per
    /// call, walking the whole catalogue on the main actor), so the cache is only
    /// correct if the registry's revisions invalidate it — this pins that, and the
    /// enablement revision that every toggle funnels through.
    func testFilterPassSeesSourceToggleImmediately() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        await store.registry.loadFromOPML()
        let source = try XCTUnwrap(
            store.registry.enabledSources.first,
            "the bundled catalogue must offer an enabled source"
        )
        let items = [
            contentFilterItem(id: "toggled", title: "Toggle story", sourceURL: source.url)
        ]
        let enabledPass = await store.applyFiltersAsync(items)
        XCTAssertEqual(enabledPass.count, 1, "an enabled source must pass the filter")

        store.registry.toggleSource(source.url)
        let disabledPass = await store.applyFiltersAsync(items)
        XCTAssertTrue(
            disabledPass.isEmpty,
            "a source turned off must stop passing the filter on the very next pass"
        )

        store.registry.toggleSource(source.url)
        let reEnabledPass = await store.applyFiltersAsync(items)
        XCTAssertEqual(reEnabledPass.count, 1, "turning the source back on must restore it")
    }

    /// A filter change must present the matching local articles immediately,
    /// instead of holding them behind the network. The regression this pins: the
    /// local reload published into `visibleItems` but `publishCards` refused to
    /// leave `.preparing` while `loadingState` was `.refreshing`, so `FeedScreen`
    /// kept rendering `InitialFeedLoadingView` — with a slow or unreachable server
    /// the feed showed a spinner while matching articles were already in SQLite.
    func testFilterChangeShowsMatchingLocalArticlesWithoutANetwork() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        // Local articles are only eligible when their source is in the catalogue:
        // `isSourceEnabled` answers false for a URL it does not know, so a made-up
        // source would be filtered out and the test would measure nothing.
        await store.registry.loadFromOPML()
        let sourceURL = try XCTUnwrap(
            store.registry.enabledSources.first?.url,
            "the bundled catalogue must offer an enabled source"
        )
        let articles = (0..<5).map {
            contentFilterItem(
                id: "local-\($0)",
                title: "Local story \($0)",
                sourceURL: sourceURL
            )
        }
        let persisted = await store.persistFetchedItems(articles)
        XCTAssertFalse(persisted.isEmpty, "the local articles must be stored")

        // Apply a filter composition and let the pipeline hydrate from SQLite. No
        // server is reachable from a test, which is the point of this test.
        store.setFilter(region: nil, nodeIDs: [], type: .all, languages: nil)

        var published = false
        let publicationDeadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while Date() < publicationDeadline {
            if !store.visibleItems.isEmpty, case .ready = store.feedDisplayPhase {
                published = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertTrue(
            published,
            "matching local articles must be presented without waiting for the network"
        )
    }

    /// A warm install must publish the page it already holds *before* the bundled
    /// catalogue is parsed. The regression this pins: the cached page used to be
    /// published only after `loadFromOPML()`, the taxonomy load, the filter
    /// restore, the read state and the bookmarks — measured at ~23 s of
    /// "Preparing your feed…" on a warm simulator container, against the release
    /// target of one second for a *local* page.
    func testWarmStartPublishesCachedPageBeforeTheCatalogueLoads() async throws {
        let caches = try XCTUnwrap(
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
            "the app caches its first page in the caches directory"
        )
        func pageCacheFiles() -> [URL] {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: caches, includingPropertiesForKeys: nil
            )) ?? []
            return files.filter { $0.lastPathComponent.hasPrefix("visible-page-cache") }
        }
        // These tests run inside the app's process on this simulator, so the container
        // already holds real state — including a warm-start page cache. Snapshot it and
        // put it back, rather than deleting it: wiping it would destroy the very state a
        // warm-start measurement needs, which is not this test's business.
        let saved = pageCacheFiles().map { ($0, try? Data(contentsOf: $0)) }
        func clearPageCaches() { for file in pageCacheFiles() { try? FileManager.default.removeItem(at: file) } }
        clearPageCaches()
        defer {
            clearPageCaches()
            for (url, data) in saved { if let data { try? data.write(to: url) } }
        }

        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        XCTAssertEqual(store.registry.sourceCount, 0, "the catalogue starts unloaded")

        // Arrange: the page a previous launch leaves behind, written through the
        // real cache path and keyed with the signature `start()` will look for.
        let previousLaunch = FeedDisplayState()
        previousLaunch.setVisibleItems(
            [FeedItem.makeMock(id: "cached-page")],
            readItemIDs: [],
            bookmarkItemIDs: [],
            shouldCache: true,
            filterSignature: store.pageCacheSignature
        )
        // The write is detached — wait until the cache is readable back, rather
        // than assume the file landed.
        var seeded = await previousLaunch.restoreCachedPage(filterSignature: store.pageCacheSignature) != nil
        let seedDeadline = Date().addingTimeInterval(30)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while !seeded, Date() < seedDeadline {
            try await Task.sleep(for: .milliseconds(10))
            seeded = await previousLaunch.restoreCachedPage(filterSignature: store.pageCacheSignature) != nil
        }
        recordWait("\(self.name) page publication", since: waitStart)
        XCTAssertTrue(seeded, "the page cache must be readable before startup")

        // Act: watch the first publication against the catalogue's own progress.
        // Bounded by a spin count rather than the task's completion, which the
        // test cannot poll; `started.value` joins it afterwards either way.
        var sourceCountWhenPublished: Int?
        var spins = 0
        let started = Task { await store.start() }
        while sourceCountWhenPublished == nil, store.registry.sourceCount == 0, spins < 200_000 {
            if case .ready = store.feedDisplayPhase, !store.visibleItems.isEmpty {
                sourceCountWhenPublished = store.registry.sourceCount
            }
            spins += 1
            await Task.yield()
        }
        await started.value

        XCTAssertGreaterThan(
            store.registry.sourceCount, 0,
            "precondition: the bundled catalogue loads in this environment"
        )
        XCTAssertEqual(
            sourceCountWhenPublished, 0,
            "the cached page must be published before the catalogue loads; nil means it was never published early"
        )
    }

    // MARK: - Code review 2026-10-06: Stores slice (S17, S18, S21, S22)

    /// S17: resetAllToggles must republish enablement caches even when the
    /// counts were already current (the common, settled state).
    func testResetAllTogglesPublishesFreshEnablementCaches() {
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(title: "A", url: "https://reset-a.example/feed", category: "News", language: "en"),
            FeedSource(title: "B", url: "https://reset-b.example/feed", category: "News", language: "en"),
        ]
        registry.setCategoryEnabled("News", enabled: false)
        // Settle the caches: this recomputes synchronously and marks counts current.
        XCTAssertEqual(registry.enabledSources.count, 0)
        XCTAssertEqual(registry.activeCount(for: "cat:News"), 0)

        registry.resetAllToggles()

        XCTAssertEqual(registry.enabledSources.count, 2, "reset must refresh the source cache immediately")
        XCTAssertEqual(registry.activeCount(for: "cat:News"), 2, "reset must refresh the counts immediately")
        XCTAssertEqual(registry.languageCountSnapshot().enabled["en"], 2)
    }

    /// S18: a source whose own region *is* the country must not have its country
    /// delta applied twice.
    func testActiveCountCountsCountrySourceOnce() {
        let registry = SourceRegistry()
        registry.sources = [
            FeedSource(title: "Brazil base", url: "https://brazil.example/feed",
                       category: "News", region: "countries/brazil"),
            FeedSource(title: "Sao Paulo", url: "https://sp.example/feed",
                       category: "News", region: "countries/brazil/sao-paulo"),
        ]

        XCTAssertEqual(registry.activeCount(for: "region:countries/brazil"), 2,
                       "one base source plus one sub-region source is two active sources in the country")
        XCTAssertEqual(registry.activeCount(for: "region:countries/brazil/sao-paulo"), 1)
    }

    /// The screen froze for 3.5 seconds at every launch of a reader who had added a source: the whole catalogue was
    /// indexed again for it, on the main thread, and taps were lost.
    func testAnAddedSourceDoesNotIndexTheCatalogueAgain() async throws {
        let registry = SourceRegistry()
        await registry.loadFromOPML()
        let count = registry.sources.count
        let mine = FeedSource(title: "Mine", url: "https://mine.example/feed", category: "Imported", region: "imported")
        let clock = ContinuousClock()
        let time = clock.measure { registry.append([mine, registry.sources[0], mine]) }
        XCTAssertLessThan(time, .milliseconds(700))
        XCTAssertEqual(registry.sources.count, count + 1, "a source already there is not added twice")
        XCTAssertEqual(registry.source(forURL: mine.url)?.title, "Mine")
        XCTAssertTrue(registry.enabledSources.contains { $0.url == mine.url })
        XCTAssertEqual(registry.addedSources.map(\.url), [mine.url], "a search asks for the added ones alone")

        await registry.remove(normalizedURL: OPMLParser.normalizeURL(mine.url))
        XCTAssertEqual(registry.sources.count, count)
        XCTAssertNil(registry.source(forURL: mine.url))
        XCTAssertEqual(registry.addedSources.count, 0)
        print("APPEND \(time)")
    }

    func testWhiteSpaceIsTidiedAndTidyTextIsLeftAlone() {
        for (raw, tidy) in [("a b", "a b"), ("a  b", "a b"), (" a", "a"), ("a ", "a"), ("a\n\tb", "a b"), ("a\u{A0}b", "a b"),
                            ("\u{3000}日 本", "日 本"), ("", ""), ("  ", "")] {
            XCTAssertEqual(FeedTextSanitizer.singleSpaced(raw), tidy, raw.debugDescription)
        }
    }

    /// The columns are read one by one, which is faster: none may be forgotten.
    func testAStoredStoryIsReadBackWhole() throws {
        let database = try DatabaseQueue()
        var record = FeedItemRecord(from: FeedItem(
            id: "e", sourceTitle: "s", sourceURL: "https://s.example/feed", category: "c", title: "t", excerpt: "x",
            url: "https://s.example/1", imageURL: "https://s.example/1.jpg", publishedAt: Date(timeIntervalSince1970: 5),
            audioURL: "https://s.example/1.mp3", duration: 61.5, region: "global", language: "pt"
        ), region: "global", language: "pt")
        (record.isRead, record.openedAt, record.clickedAt, record.consumedAt, record.updatedAt) = (true, 1, 2, 3, 4)
        (record.authors, record.itemCategories, record.rights, record.enclosures) = ("a", "b", "r", "n")
        (record.attributionTitle, record.attributionURL, record.attributionFeedURL) = ("at", "au", "af")
        (record.languageFromFeed, record.alternateLinks) = ("en", "l")
        let columns = Mirror(reflecting: record).children.count
        let stored = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
        XCTAssertEqual(stored?.count, columns, "every column has a value here")
        try database.write { db in
            try db.execute(sql: "CREATE TABLE feed_item (\(stored!.keys.sorted().joined(separator: ", ")))")
            try record.insert(db)
            let back = try XCTUnwrap(FeedItemRecord.fetchOne(db))
            let read = try JSONSerialization.jsonObject(with: JSONEncoder().encode(back)) as? [String: Any]
            XCTAssertEqual(read as NSDictionary?, stored as NSDictionary?)
        }
    }

    /// On the first launch every country is off but the reader's own.
    func testTheReadersCountryIsOnAtFirst() {
        func source(_ region: String) -> FeedSource {
            FeedSource(title: region, url: "https://\(region).example/feed", category: "News", region: region, language: nil)
        }
        let sources = ["global", "countries/brazil", "countries/brazil/bahia", "countries/new-zealand", "countries/japan"].map(source)
        let brazil = SourceRegistry.countriesOffAtFirst(sources, deviceRegion: "BR")
        XCTAssertEqual(brazil, ["region:countries/new-zealand", "region:countries/japan"])
        XCTAssertFalse(SourceRegistry.countriesOffAtFirst(sources, deviceRegion: "NZ").contains("region:countries/new-zealand"))
        XCTAssertEqual(SourceRegistry.countriesOffAtFirst(sources, deviceRegion: nil).count, 4)
    }

    /// Every country of the catalogue must be known by its code, or its reader starts without it.
    func testEveryCountryOfTheCatalogueIsKnownByItsCode() async throws {
        let registry = SourceRegistry()
        await registry.loadFromOPML()
        let countries = Set(registry.sources.filter(\.isCountryFeed).map { $0.region.split(separator: "/").prefix(2).joined(separator: "/") })
        XCTAssertGreaterThan(countries.count, 90)
        XCTAssertEqual(CountryStore.countryFlag(for: "brazil"), "🇧🇷")
        XCTAssertEqual(countries.filter { CountryStore.code(ofRegion: $0) == nil }.sorted(), [])
    }

    /// An episode plays on a tap; its page, or else its podcast's, must still be there to open.
    func testAnEpisodeLeadsToItsPageOrToItsPodcasts() {
        func episode(_ url: String, audio: String? = "https://cdn.example/1.mp3?t=2") -> FeedItem {
            FeedItem(id: "e", sourceTitle: "s", sourceURL: "https://s.example/feed", category: "", title: "t", excerpt: "",
                     url: url, imageURL: nil, publishedAt: Date(), audioURL: audio, region: "global", language: nil)
        }
        let site = "https://s.example/"
        XCTAssertEqual(episode("https://s.example/1").page(sourceSite: site)?.url.absoluteString, "https://s.example/1")
        XCTAssertEqual(episode("https://s.example/1").page(sourceSite: nil)?.isOfPodcast, false)
        for soundOnly in ["https://cdn.example/1.mp3?t=2", "https://cdn.example/other.m4a", "", "tag:1"] {
            XCTAssertEqual(episode(soundOnly).page(sourceSite: site), .init(url: URL(string: site)!, isOfPodcast: true), soundOnly)
            XCTAssertNil(episode(soundOnly).page(sourceSite: nil), soundOnly)
        }
        XCTAssertNil(episode("").page(sourceSite: "javascript:alert(1)"))
        XCTAssertNil(episode("", audio: nil).page(sourceSite: site), "an article without an address is not an episode")
    }

    /// Each kind of story is offered in the app the iPhone has for it, and only a web address may leave FeedMine.
    func testEachKindOfStoryIsOfferedInItsOwnApp() {
        func offers(_ url: String, audio: String? = nil, feed: String = "https://s.example/feed?a=1") -> [String] {
            FeedItem(id: "e", sourceTitle: "s", sourceURL: feed, category: "", title: "t", excerpt: "",
                     url: url, imageURL: nil, publishedAt: Date(), audioURL: audio, region: "global", language: nil)
                .outsideOffers.map { "\($0.app) \($0.url.absoluteString)" }
        }
        let sound = "https://cdn.example/1.mp3"
        XCTAssertEqual(offers("https://s.example/1"), ["browser https://s.example/1"])
        XCTAssertEqual(offers("https://www.youtube.com/watch?v=abc"), ["youTube https://www.youtube.com/watch?v=abc"])
        XCTAssertEqual(offers("https://s.example/1", audio: sound),
                       ["podcasts podcast://s.example/feed?a=1", "browser https://s.example/1"])
        XCTAssertEqual(offers("tag:1", audio: sound), ["podcasts podcast://s.example/feed?a=1"])
        XCTAssertEqual(offers("javascript:alert(1)", audio: sound, feed: "file:///etc/feed"), [])
        XCTAssertEqual(offers("tel:123"), [])
    }

    /// Apple's directory answers a name with many podcasts: only the one with this feed counts, then its episode.
    func testAnEpisodeIsFoundInApplePodcastsByItsFeedAndItsSound() {
        func item(_ title: String, audio: String) -> FeedItem {
            FeedItem(id: "e", sourceTitle: "Show", sourceURL: "https://s.example/feed/", category: "", title: title,
                     excerpt: "", url: "", imageURL: nil, publishedAt: Date(), audioURL: audio, region: "global", language: nil)
        }
        let shows = [ApplePodcasts.Listing(collectionId: 1, feedUrl: "https://other.example/feed"),
                     .init(collectionId: 2, feedUrl: "http://www.s.example/feed")]
        XCTAssertEqual(ApplePodcasts.show(withFeed: "https://s.example/feed/", in: shows)?.collectionId, 2)
        XCTAssertNil(ApplePodcasts.show(withFeed: "https://s.example/another", in: shows))
        let episodes = [ApplePodcasts.Listing(feedUrl: "https://s.example/feed", trackName: "Show"),
                        .init(trackName: "One", trackViewUrl: "1", episodeUrl: "https://cdn.example/1.mp3"),
                        .init(trackName: "Two", trackViewUrl: "2", episodeUrl: "https://cdn.example/2.mp3")]
        XCTAssertEqual(ApplePodcasts.episode(of: item("One", audio: "https://cdn.example/2.mp3"), in: episodes)?.trackViewUrl, "2")
        XCTAssertEqual(ApplePodcasts.episode(of: item(" one", audio: "https://new.example/9.mp3"), in: episodes)?.trackViewUrl, "1")
        XCTAssertNil(ApplePodcasts.episode(of: item("Three", audio: "https://new.example/9.mp3"), in: episodes))
        XCTAssertNotNil(ApplePodcasts.address("https://podcasts.apple.com/us/podcast/x/id1?i=2"))
        XCTAssertNil(ApplePodcasts.address("https://podcasts.apple.com.evil.example/x"))
        XCTAssertNil(ApplePodcasts.address("tel:1"))
    }

    /// A tap leaves FeedMine only for the kinds the reader chose.
    func testATapStaysInFeedMineUntilTheReaderChoosesOtherwise() {
        let keys = OutsideApp.allCases.map(\.key)
        let before = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { zip(keys, before).forEach { UserDefaults.standard.set($1, forKey: $0) } }
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        func item(_ url: String) -> FeedItem {
            FeedItem(id: "e", sourceTitle: "s", sourceURL: "https://s.example/feed", category: "", title: "t", excerpt: "",
                     url: url, imageURL: nil, publishedAt: Date(), region: "global", language: nil)
        }
        let video = item("https://youtu.be/abc"), article = item("https://s.example/1")
        XCTAssertNil(video.chosenOutside)
        XCTAssertNil(article.chosenOutside)
        UserDefaults.standard.set(true, forKey: OutsideApp.youTube.key)
        XCTAssertEqual(video.chosenOutside?.app, .youTube)
        XCTAssertNil(article.chosenOutside, "articles were not chosen")
    }

    /// The source page opened from a card kept no address of the publisher's site.
    func testASourceOpenedFromACardKeepsItsSite() throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        store.registry.sources = [FeedSource(title: "S", url: "https://s.example/feed", category: "News", siteURL: "https://s.example/")]
        let item = contentFilterItem(id: "x", title: "t", sourceURL: "https://s.example/feed")
        XCTAssertEqual(store.sourceReference(for: item).siteURL, "https://s.example/")
    }

    /// A feed that dates its posts with nothing, or with zero, must not put "1969" on a card.
    func testAPostWithoutADateStatesNone() {
        func item(_ date: Date) -> FeedItem {
            FeedItem(id: "d", sourceTitle: "s", sourceURL: "https://s.example/feed", category: "", title: "t",
                     excerpt: "", url: "", imageURL: nil, publishedAt: date, region: "global", language: nil)
        }
        XCTAssertNil(item(Date(timeIntervalSince1970: 0)).statedDate)
        XCTAssertNil(item(Date(timeIntervalSince1970: -3_600)).statedDate)
        let real = Date(timeIntervalSince1970: 800_000_000)
        XCTAssertEqual(item(real).statedDate, real)
    }

    /// "in 1 week" was on a card. A clock a few hours ahead is a time zone, and reads as now.
    func testAPostFromTheFutureStatesNoDate() throws {
        func item(_ date: Date) -> FeedItem {
            FeedItem(id: "d", sourceTitle: "s", sourceURL: "https://s.example/feed", category: "", title: "t",
                     excerpt: "", url: "", imageURL: nil, publishedAt: date, region: "global", language: nil)
        }
        XCTAssertNil(item(Date().addingTimeInterval(7 * 86_400)).statedDate)
        let ahead = try XCTUnwrap(item(Date().addingTimeInterval(3 * 3_600)).statedDate)
        XCTAssertLessThanOrEqual(ahead, Date())
    }

    /// 200 sources, then 2,000, then 20,000, then every one the reader has on.
    func testASearchGoesFurtherInRounds() {
        XCTAssertEqual(FeedStore.searchRound(after: 0, of: 50), 50)
        XCTAssertEqual(FeedStore.searchRound(after: 0, of: 17_000), 200)
        XCTAssertEqual(FeedStore.searchRound(after: 200, of: 17_000), 2_000)
        XCTAssertEqual(FeedStore.searchRound(after: 1_800, of: 17_000), 2_000)
        XCTAssertEqual(FeedStore.searchRound(after: 2_000, of: 17_000), 17_000)
        XCTAssertEqual(FeedStore.searchRound(after: 20_000, of: 70_000), 70_000)
    }

    /// S22: the operation payload decoder must round-trip listID for both wanted
    /// values (the substring scan returned 0).
    func testBookmarkOperationPayloadRoundTripsListID() async throws {
        let store = try FeedStore(inMemory: true)
        let bookmarks = store.bookmarkStore
        let listID = try await bookmarks.createBookmarkList(name: "Round Trip")
        _ = try await bookmarks.setBookmarked(
            itemID: "payload-item-1", wanted: true, operationID: "payload-op-1", listID: listID
        )
        _ = try await bookmarks.setBookmarked(
            itemID: "payload-item-2", wanted: false, operationID: "payload-op-2", listID: listID
        )

        let records = await bookmarks.newestOperationsBySubject()
        let bySubject = Dictionary(uniqueKeysWithValues: records.map { ($0.subjectID, $0) })
        XCTAssertEqual(bySubject["payload-item-1"]?.listID, listID)
        XCTAssertEqual(bySubject["payload-item-1"]?.wanted, true)
        XCTAssertEqual(bySubject["payload-item-2"]?.listID, listID)
        XCTAssertEqual(bySubject["payload-item-2"]?.wanted, false)
    }

    // MARK: - Code review 2026-10-06: FeedStore slice (FS-07, FS-08, FS-09, FS-13, FS-15)

    /// FS-07: a revision for an item the *database* holds but this session never loaded — the relaunch
    /// case — must update the row instead of colliding on the primary key and being skipped, and the
    /// reader's stamps have to survive the update.
    func testAtomRevisionUpdatesPersistedItemUnknownToLoadedSet() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        let sourceURL = "https://revision.example/feed"
        store.registry.sources = [
            FeedSource(title: "Revision", url: sourceURL, category: "News", region: "global", language: "en"),
        ]
        let published = Date()

        let original = FeedItem(
            id: "rev-1", sourceTitle: "Revision", sourceURL: sourceURL, category: "News",
            title: "Original title", excerpt: "", url: "https://revision.example/1", imageURL: nil,
            publishedAt: published, region: "global", language: "en", updatedAt: published
        )
        // The DB holds the item and `loadedIDs` (private) does not — exactly the state after a relaunch,
        // where the id was never loaded into memory this session.
        try await store.db.write { db in
            var record = FeedItemRecord(from: original, region: "global", language: "en")
            record.isRead = true
            record.openedAt = Int(published.timeIntervalSince1970)
            try record.insert(db)
        }

        let revision = FeedItem(
            id: "rev-1", sourceTitle: "Revision", sourceURL: sourceURL, category: "News",
            title: "Revised title", excerpt: "", url: "https://revision.example/1", imageURL: nil,
            publishedAt: published, region: "global", language: "en",
            updatedAt: published.addingTimeInterval(3600)
        )
        _ = await store.persistFetchedItems([revision])

        let stored = try await store.db.read { db in try FeedItemRecord.fetchOne(db, key: "rev-1") }
        let record = try XCTUnwrap(stored)
        XCTAssertEqual(record.title, "Revised title",
                       "a revision of an item the session did not load must still reach the database")
        XCTAssertTrue(record.isRead, "the revision must not un-read the item")
        XCTAssertEqual(record.openedAt, Int(published.timeIntervalSince1970),
                       "the revision must not drop the reader's opened stamp")
    }

    /// FS-08: the content-filter verdict cache is keyed by item id alone, so a revision that changes the
    /// text has to invalidate it — in both directions and for both filter passes.
    func testContentFilterVerdictIsRecomputedWhenItemTextChanges() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        let sourceURL = "https://verdict.example/feed"
        store.registry.sources = [
            FeedSource(title: "Blog", url: sourceURL, category: "News", region: "global", language: "en"),
        ]

        let filters = ContentFilterStore.shared
        let isEnabledBefore = filters.isEnabled
        let idsBefore = Set(filters.filters.map(\.id))
        filters.isEnabled = true
        filters.addCustom(name: "Spam", keywords: ["spam"])
        let spamFilter = try XCTUnwrap(filters.filters.first { !idsBefore.contains($0.id) })
        defer {
            filters.removeCustom(spamFilter.id)
            filters.isEnabled = isEnabledBefore
        }

        // A new item per revision: `searchableText` is computed in `init`, so the text the filter matches
        // has to come from the initializer, not from a mutated copy.
        let now = Date()
        func item(title: String, updatedAt: Date) -> FeedItem {
            FeedItem(
                id: "verdict-1", sourceTitle: "Blog", sourceURL: sourceURL, category: "News",
                title: title, excerpt: "", url: "https://verdict.example/1", imageURL: nil,
                publishedAt: now, region: "global", language: "en", updatedAt: updatedAt
            )
        }

        let clean = item(title: "An ordinary title", updatedAt: now)
        _ = await store.persistFetchedItems([clean])
        XCTAssertEqual(store.applyFilters([clean]).map(\.id), ["verdict-1"],
                       "precondition: the clean item passes, and its verdict is cached")

        // The revision keeps the id and adds the blocked keyword.
        let spoiled = item(title: "Now with spam in the title", updatedAt: now.addingTimeInterval(3600))
        _ = await store.persistFetchedItems([spoiled])
        XCTAssertTrue(store.applyFilters([spoiled]).isEmpty,
                      "the revision must not be served the verdict cached for the pre-revision text")

        // Reverse direction: the revision drops the keyword, so the item must stop being hidden.
        let cleansed = item(title: "The blocked word is gone", updatedAt: now.addingTimeInterval(7200))
        _ = await store.persistFetchedItems([cleansed])
        XCTAssertEqual(store.applyFilters([cleansed]).map(\.id), ["verdict-1"],
                       "a revision that dropped the keyword must stop being hidden")
        let offMain = await store.applyFiltersAsync([cleansed])
        XCTAssertEqual(offMain.map(\.id), ["verdict-1"],
                       "the off-main pass caches the same verdicts and must agree")
    }

    /// FS-13: a content-filter hit is counted at ingestion, not once per persisted revision.
    func testContentFilterHitCountsIngestionNotRevisions() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        let sourceURL = "https://hits.example/feed"
        store.registry.sources = [
            FeedSource(title: "Blog", url: sourceURL, category: "News", region: "global", language: "en"),
        ]

        let filters = ContentFilterStore.shared
        let isEnabledBefore = filters.isEnabled
        let idsBefore = Set(filters.filters.map(\.id))
        filters.isEnabled = true
        filters.addCustom(name: "Spam", keywords: ["spam"])
        let spamFilter = try XCTUnwrap(filters.filters.first { !idsBefore.contains($0.id) })
        defer {
            filters.removeCustom(spamFilter.id)
            filters.isEnabled = isEnabledBefore
        }
        func hiddenCount() -> Int {
            filters.filters.first { $0.id == spamFilter.id }?.hiddenCount ?? -1
        }

        let now = Date()
        func item(id: String, title: String, updatedAt: Date) -> FeedItem {
            FeedItem(
                id: id, sourceTitle: "Blog", sourceURL: sourceURL, category: "News",
                title: title, excerpt: "", url: "https://hits.example/\(id)", imageURL: nil,
                publishedAt: now, region: "global", language: "en", updatedAt: updatedAt
            )
        }

        _ = await store.persistFetchedItems([item(id: "hit-1", title: "first spam", updatedAt: now)])
        XCTAssertEqual(hiddenCount(), 1, "a first ingestion is counted once")

        _ = await store.persistFetchedItems([
            item(id: "hit-1", title: "first spam, revised", updatedAt: now.addingTimeInterval(3600)),
        ])
        XCTAssertEqual(hiddenCount(), 1, "an Atom revision of the same item is not a second ingestion")

        _ = await store.persistFetchedItems([
            item(id: "hit-2", title: "another spam", updatedAt: now.addingTimeInterval(3600)),
        ])
        XCTAssertEqual(hiddenCount(), 2, "a new id is what increments the count")
    }

    /// FS-09: the bookmark indicator is "saved in any list". Removing the item from one list while another
    /// still holds it must not clear it, and the store's aggregate has to follow both directions.
    func testRemovingBookmarkFromOneListKeepsIndicatorWhileAnotherHoldsIt() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        let sourceURL = "https://bookmark-projection.example/feed"
        store.registry.sources = [
            FeedSource(title: "Blog", url: sourceURL, category: "News", region: "global", language: "en"),
        ]
        let item = contentFilterItem(id: "bm-1", title: "Saved story", sourceURL: sourceURL)
        _ = await store.persistFetchedItems([item])
        store.display.publishCards(
            [FeedCardPresentation(item: item, media: .none, layout: .textOnly,
                                  isRead: false, isBookmarked: false)],
            items: [item],
            readItemIDs: [],
            bookmarkItemIDs: [],
            isAppend: false
        )

        let lists = try await store.allBookmarkLists()
        let favorites = try XCTUnwrap(lists.first { $0.isDefault })
        let other = try await store.createBookmarkList(name: "Later")

        try await store.toggleBookmark(itemID: item.id, listID: favorites.id)
        XCTAssertTrue(store.bookmarkedItemIDs.contains(item.id))

        try await store.toggleBookmark(itemID: item.id, listID: other)
        XCTAssertTrue(store.bookmarkedItemIDs.contains(item.id))

        // Remove the copy in Favorites; "Later" still holds it.
        try await store.toggleBookmark(itemID: item.id, listID: favorites.id)
        XCTAssertTrue(store.bookmarkedItemIDs.contains(item.id),
                      "another list still holds the item, so it is still bookmarked")
        XCTAssertEqual(store.visibleItems.first?.isBookmarked, true,
                       "the visible indicator follows the aggregate, not the list that was toggled")

        // Removing the last copy clears it.
        try await store.toggleBookmark(itemID: item.id, listID: other)
        XCTAssertFalse(store.bookmarkedItemIDs.contains(item.id))
        XCTAssertEqual(store.visibleItems.first?.isBookmarked, false)
    }

    /// The box the reader starred is still theirs after a relaunch.
    func testThePreferredBoxSurvivesARelaunch() throws {
        let previous = Settings.preferredBookmarkListID
        defer { Settings.preferredBookmarkListID = previous }
        try FeedStore(inMemory: true).preferredBookmarkListID = 42
        XCTAssertEqual(try FeedStore(inMemory: true).preferredBookmarkListID, 42)
    }

    /// FS-15: the podcast counters must follow ingestion instead of staying at their initial zero.
    func testPodcastCountersFollowIngestion() async throws {
        let store = try FeedStore(inMemory: true)
        defer { store.cancelAllWork() }
        let sourceURL = "https://podcast-counters.example/feed"
        store.registry.sources = [
            FeedSource(title: "Podcast", url: sourceURL, category: "News", region: "global", language: "en"),
        ]
        let episode = FeedItem(
            id: "pod-1", sourceTitle: "Podcast", sourceURL: sourceURL, category: "News",
            title: "Episode 1", excerpt: "", url: "https://podcast-counters.example/1", imageURL: nil,
            publishedAt: Date(), audioURL: "https://podcast-counters.example/ep1.mp3",
            region: "global", language: "en"
        )
        _ = await store.persistFetchedItems([episode])

        let counted = await waitUntil { store.podcastItemCount == 1 && store.podcastSourceCount == 1 }
        XCTAssertTrue(
            counted,
            "the podcast counters must follow ingestion (got items=\(store.podcastItemCount) sources=\(store.podcastSourceCount))"
        )
    }
    func testProductionLaunchArgumentsCannotActivateTestControls() {
        let config = TestConfiguration.parse(
            args: [
                "feedmine",
                "-reset-test-state",
                "-fixture-profile", "heavy",
                "-network-profile", "offline",
                "-UITestSkipOnboarding"
            ],
            isXCTestProcess: false
        )

        XCTAssertFalse(config.isUITesting)
        XCTAssertFalse(config.resetTestState)
        XCTAssertFalse(config.skipOnboarding)
        XCTAssertNil(config.fixtureProfile)
        XCTAssertNil(config.networkProfile)
    }

    func testExplicitUITestLaunchStillActivatesHarnessControls() {
        let config = TestConfiguration.parse(
            args: [
                "feedmine",
                "-ui-testing",
                "-fixture-profile", "typical",
                "-network-profile", "offline",
                "-reset-test-state"
            ],
            isXCTestProcess: false
        )

        XCTAssertTrue(config.isUITesting)
        XCTAssertTrue(config.resetTestState)
        XCTAssertEqual(config.fixtureProfile, "typical")
        XCTAssertEqual(config.networkProfile, "offline")
    }
    func testImportURLBoundaryAcceptsOnlyHTTPAndHTTPS() {
        XCTAssertEqual(
            InputParser.normalizeWebURL("HTTPS://example.com/feed.xml")?.scheme?.lowercased(),
            "https"
        )
        XCTAssertEqual(
            InputParser.normalizeWebURL("example.com/feed")?.absoluteString,
            "https://example.com/feed"
        )

        XCTAssertNil(InputParser.normalizeWebURL("file:///private/var/mobile/secret"))
        XCTAssertNil(InputParser.normalizeWebURL("javascript:alert(1)"))
        XCTAssertNil(InputParser.normalizeWebURL("ftp://example.com/feed.xml"))
        XCTAssertNil(InputParser.normalizeWebURL("mailto:reader@example.com"))
        XCTAssertNil(InputParser.normalizeWebURL("httpx://example.com/feed.xml"))
    }

    func testLocaleResolutionUsesAppOwnedPreferenceBeforeSystemLanguages() {
        XCTAssertEqual(
            LocaleManager.resolveLanguage(
                savedCode: "pt-BR",
                systemPreferences: ["fr-CA", "en"]
            ).code,
            "pt-BR"
        )
    }

    func testLocaleResolutionFallsBackToPublicSystemPreferenceThenEnglish() {
        XCTAssertEqual(
            LocaleManager.resolveLanguage(
                savedCode: "unsupported-language",
                systemPreferences: ["fr-CA", "en"]
            ).code,
            "fr-CA"
        )
        XCTAssertEqual(
            LocaleManager.resolveLanguage(
                savedCode: nil,
                systemPreferences: ["zz-ZZ"]
            ).code,
            "en"
        )
    }

    /// A box is drawn as the reader left it: taking the last post out leaves it empty.
    func testABoxLetsGoOfItsLastPost() throws {
        let store = try FeedStore(inMemory: true)
        let post = FeedItem(id: "only", sourceTitle: "S", sourceURL: "https://coffee.com/feed",
                            category: "Coffee", title: "Only", excerpt: "E",
                            url: "https://coffee.com/1", imageURL: nil, publishedAt: Date(),
                            audioURL: nil, duration: nil, region: "global")
        store.loadBookmarkFeed(items: [post])
        XCTAssertEqual(store.visibleItems.map(\.id), ["only"])
        store.loadBookmarkFeed(items: [])
        XCTAssertEqual(store.visibleItems.map(\.id), [])
    }

    /// Saving a card of the feed takes a moment: a box opened meanwhile shows it when it is stored.
    func testABoxOpenedWhileACardIsBeingSavedShowsIt() async throws {
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        let post = FeedItem(id: "saved", sourceTitle: "S", sourceURL: "https://coffee.com/feed",
                            category: "Coffee", title: "Saved", excerpt: "E",
                            url: "https://coffee.com/1", imageURL: nil, publishedAt: Date(),
                            audioURL: nil, duration: nil, region: "global")
        _ = await store.persistFetchedItems([post])
        let lists = try await store.allBookmarkLists()
        let box = try XCTUnwrap(lists.first?.id)
        loader.selectedBookmarkListID = box
        for _ in 0..<50 where !store.isBookmarkFeed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.visibleItems.map(\.id), [])

        // What the runtime does: it writes the box itself, and then tells the loader.
        try await store.toggleBookmark(itemID: "saved", listID: box)
        await loader.refreshBookmarkState()
        for _ in 0..<50 where store.visibleItems.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.visibleItems.map(\.id), ["saved"])
    }

    /// A box takes no reload, so a filter chosen over it left "Loading your feed" on the screen for good.
    func testChoosingAFilterOverAnOpenBoxShowsTheFeed() async throws {
        try await assertLeavesTheBox { $0.setFilter(region: nil, nodeIDs: [], type: .all, languages: ["pt"]) }
    }

    func testClearingTheFiltersOverAnOpenBoxShowsTheFeed() async throws {
        try await assertLeavesTheBox { $0.clearAllFilters() }
    }

    func testChoosingAPresetOverAnOpenBoxShowsTheFeed() async throws {
        try await assertLeavesTheBox { $0.setPreset(.editorial(.evergreen)) }
    }

    /// Shaking the phone over a box has nothing to ask for: the box stays as it is.
    func testAShakeOverAnOpenBoxLeavesItAlone() async throws {
        let store = try FeedStore(inMemory: true)
        store.selectedBookmarkListID = 1
        store.loadBookmarkFeed(items: [])
        store.shakeToRefresh()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(store.isBookmarkFeed)
        if case .preparing = store.feedDisplayPhase { XCTFail("the box is left loading") }
        XCTAssertNotEqual(store.loadingState, .refreshing)
    }

    private func assertLeavesTheBox(
        by choose: (FeedStore) -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let store = try FeedStore(inMemory: true)
        let post = FeedItem(id: "kept", sourceTitle: "S", sourceURL: "https://coffee.com/feed",
                            category: "Coffee", title: "Kept", excerpt: "E",
                            url: "https://coffee.com/1", imageURL: nil, publishedAt: Date(),
                            audioURL: nil, duration: nil, region: "global")
        store.selectedBookmarkListID = 1
        store.loadBookmarkFeed(items: [post])
        choose(store)
        XCTAssertNil(store.selectedBookmarkListID, "the box is still open", file: file, line: line)
        XCTAssertFalse(store.isBookmarkFeed, file: file, line: line)
        var isPreparing = true
        for _ in 0..<600 where isPreparing {
            try await Task.sleep(for: .milliseconds(10))
            if case .preparing = store.feedDisplayPhase { isPreparing = true } else { isPreparing = false }
        }
        XCTAssertFalse(isPreparing, "the screen never stops loading", file: file, line: line)
        XCTAssertFalse(store.visibleItems.contains { $0.id == "kept" }, file: file, line: line)
    }

    /// The catalogue does not know what the reader added, and the search has to.
    func testSearchFindsASourceTheReaderAdded() async throws {
        let store = try FeedStore(inMemory: true)
        store.registry.sources = [
            FeedSource(title: "Zqxv Status - Incident History", url: "https://status.test/history.rss",
                       category: "Imported", region: "imported"),
            FeedSource(title: "Zqxv news in the catalogue", url: "https://news.test/rss", category: "Tech"),
        ]
        store.search("zqxv", includeContents: false, demandOnlineContent: false)
        for _ in 0..<400 where store.isSearchLoading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.unifiedSearchResults.sources.map(\.feedURL), ["https://status.test/history.rss"])
        store.search("zqxv -incident", includeContents: false, demandOnlineContent: false)
        for _ in 0..<400 where store.isSearchLoading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.unifiedSearchResults.sources.count, 0)
    }

    /// Settings counts, clears and exports what is in every box, not in the first one alone.
    func testClearingBookmarksEmptiesEveryBox() async throws {
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        let posts = ["a", "b"].map { id in
            FeedItem(id: id, sourceTitle: "S", sourceURL: "https://coffee.com/feed", category: "Coffee",
                     title: id, excerpt: "E", url: "https://coffee.com/\(id)", imageURL: nil,
                     publishedAt: Date(), audioURL: nil, duration: nil, region: "global")
        }
        _ = await store.persistFetchedItems(posts)
        let later = try await loader.createBookmarkList(name: "Later")
        try await store.toggleBookmark(itemID: "a", listID: later)
        await loader.refreshBookmarkState()
        XCTAssertEqual(loader.bookmarkedIDs, ["a"], "saved in a box that is not the first")

        await loader.clearAllBookmarks()
        XCTAssertEqual(loader.bookmarkedIDs, [])
        let left = try await store.bookmarkedItems(listID: later)
        XCTAssertEqual(left.map(\.id), [])
    }

    /// The reading numbers are the history's, whichever engine recorded it.
    func testReadingStatsComeFromTheHistory() async throws {
        let store = try FeedStore(inMemory: true)
        let posts = [("a", "Coffee"), ("b", "Tea"), ("c", "Tea"), ("d", "Coffee"), ("e", "Coffee")].map { id, category in
            FeedItem(id: id, sourceTitle: "S", sourceURL: "https://coffee.com/feed", category: category,
                     title: id, excerpt: "E", url: "https://coffee.com/\(id)", imageURL: nil,
                     publishedAt: Date(), audioURL: nil, duration: nil, region: "global")
        }
        _ = await store.persistFetchedItems(posts)
        try await store.db.write { try $0.execute(sql: "UPDATE feed_item SET is_read = 1 WHERE id IN ('a', 'b', 'c')") }
        let stats = await store.readingStats()
        XCTAssertEqual(stats, FeedStore.ReadingStats(read: 3, topCategory: "Tea"))
        await store.clearReadHistory()
        let cleared = await store.readingStats()
        XCTAssertEqual(cleared, FeedStore.ReadingStats(read: 0, topCategory: nil))
    }

    /// "Reset after 4 hours away" counts from when the reader left, also when the app was never closed.
    func testFiltersExpireAfterTimeAway() async throws {
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        let expires = Settings.filterAutoExpire
        defer { Settings.filterAutoExpire = expires; Settings.filterSetAt = 0; store.clearAllFilters() }
        let left = Date()
        store.setFilter(region: nil, nodeIDs: [], type: .video, languages: [])

        Settings.filterAutoExpire = false
        loader.readerLeft(at: left)
        loader.readerCameBack(at: left.addingTimeInterval(5 * 3600))
        XCTAssertEqual(store.activeContentType, .video, "the reader did not ask for it")

        Settings.filterAutoExpire = true
        loader.readerLeft(at: left)
        loader.readerCameBack(at: left.addingTimeInterval(3 * 3600))
        XCTAssertEqual(store.activeContentType, .video, "three hours are not four")
        loader.readerLeft(at: left)
        loader.readerCameBack(at: left.addingTimeInterval(5 * 3600))
        XCTAssertEqual(store.activeContentType, .all)
    }

}

/// The words the reader does not want to see are kept from one launch to the next.
@MainActor
final class ContentFilterStoreTests: XCTestCase {
    private var file: URL!
    private var defaults: UserDefaults!
    private let suite = "content-filter-tests"

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("filters-\(UUID().uuidString).json")
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: file.appendingPathExtension("damaged"))
        defaults.removePersistentDomain(forName: suite)
    }

    private func launch() -> ContentFilterStore { ContentFilterStore(file: file, defaults: defaults) }

    func testFiltersSurviveTwoLaunches() throws {
        let first = launch()
        let templates = first.filters.count
        XCTAssertGreaterThan(templates, 0)
        first.addCustom(name: "Spoilers", keywords: ["finale"])
        first.toggle(first.filters[0].id)
        first.isEnabled = false
        for _ in 0..<2 {
            let next = launch()
            XCTAssertEqual(next.filters.count, templates + 1)
            XCTAssertEqual(next.filters.map(\.id), first.filters.map(\.id))
            XCTAssertEqual(next.filters.first?.isEnabled, true)
            XCTAssertEqual(next.filters.last?.keywords, ["finale"])
            XCTAssertFalse(next.isEnabled)
        }
    }

    /// Earlier versions emptied the list at every launch: the ready-made ones come back, turned off.
    func testAnEmptiedListGetsItsTemplatesBackTurnedOff() throws {
        try Data("[]".utf8).write(to: file)
        let store = launch()
        XCTAssertEqual(store.filters.count, ContentFilterStore.loadBundledTemplates().count)
        XCTAssertFalse(store.filters.contains(where: \.isEnabled))
    }

    func testOneUnreadableFilterDoesNotTakeTheOthersWithIt() throws {
        let kept = try JSONEncoder().encode(ContentFilter(name: "Kept", keywords: ["word"]))
        let damaged = "[" + String(decoding: kept, as: UTF8.self) + ", {\"name\": 3}]"
        try Data(damaged.utf8).write(to: file)
        XCTAssertEqual(launch().filters.first?.name, "Kept")
        XCTAssertEqual(
            try String(contentsOf: file.appendingPathExtension("damaged"), encoding: .utf8), damaged,
            "and what was there is still there"
        )
    }

    /// One switch, one answer: the feed, the search and the followed terms all ask the same list.
    func testTheMainSwitchTurnsEveryFilterOffEverywhere() throws {
        let filters = ContentFilterStore.shared
        let wasEnabled = filters.isEnabled
        filters.isEnabled = true
        filters.addCustom(name: "Zqx", keywords: ["zqxword"])
        let added = try XCTUnwrap(filters.filters.last)
        defer {
            filters.removeCustom(added.id)
            filters.isEnabled = wasEnabled
        }
        func declared() -> [String] { SurfaceContextAdapters.declaredContentFilters.flatMap(\.keywords) }
        XCTAssertTrue(declared().contains("zqxword"))
        let told = expectation(description: "the feed hears of the switch")
        withObservationTracking { _ = declared() } onChange: { told.fulfill() }
        filters.isEnabled = false
        wait(for: [told], timeout: 1)
        XCTAssertEqual(declared(), [])
        XCTAssertEqual(filters.activeFilters.count, 0)
    }
}

/// A transport that waits before answering so a test can observe the Smart
/// Feed's waiting surface and measured arrivals while the refresh is in flight.
private actor SmartFeedRefreshProbeTransport: FeedHTTPTransport {
    private let body: String
    private let delay: Duration

    init(body: String, delay: Duration) {
        self.body = body
        self.delay = delay
    }

    func fetch(_ source: FeedSource, validators: HTTPValidators) async -> FetchHTTPResult {
        try? await Task.sleep(for: delay)
        let data = Data(body.utf8)
        return FetchHTTPResult(
            data: data,
            outcome: .success(data),
            updatedValidators: validators,
            canonicalURL: source.url
        )
    }
}
