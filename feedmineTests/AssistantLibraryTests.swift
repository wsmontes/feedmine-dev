import FeedDomain
import FeedRuntime
import XCTest
@testable import feedmine

/// What Siri, Spotlight and the assistants are told: the reader's stories, and nothing the reader put away.
@MainActor
final class AssistantLibraryTests: XCTestCase {
    private func item(_ id: String, _ title: String, source: String = "https://a.com/feed") -> FeedItem {
        FeedItem(id: id, sourceTitle: "Paper", sourceURL: source, category: "News", title: title, excerpt: "Excerpt",
                 url: "https://a.com/\(id)", imageURL: nil, publishedAt: Date(), audioURL: nil, duration: nil, region: "global")
    }

    private func library(_ store: FeedStore, blocked: [String] = []) -> AssistantLibrary {
        AssistantLibrary(loader: FeedLoader(store: store), database: nil, blockedWords: { blocked }, languages: { ["en"] })
    }

    func testAQuestionFindsTheStoriesWithMostOfItsWords() async throws {
        let store = try FeedStore(inMemory: true)
        _ = await store.persistFetchedItems([
            item("1", "Housing crisis grows in Canada"), item("2", "Canada wins at hockey"), item("3", "Rain in Lisbon")
        ])
        let found = await library(store).stories(about: "What is happening with the housing crisis in Canada?")
        XCTAssertEqual(found.first?.id, "1")
        XCTAssertFalse(found.contains { $0.id == "3" })
    }

    func testWhatTheReaderBlockedOrTurnedOffIsNotTold() async throws {
        let store = try FeedStore(inMemory: true)
        _ = await store.persistFetchedItems([
            item("1", "Budget vote today"), item("2", "Budget and crypto"), item("3", "Budget abroad", source: "https://off.com/feed")
        ])
        store.registry.append([FeedSource(title: "Off", url: "https://off.com/feed", category: "News", region: "global")])
        store.registry.toggleSource("https://off.com/feed")
        defer { store.registry.toggleSource("https://off.com/feed") }
        let found = await library(store, blocked: ["crypto"]).stories(about: "budget")
        XCTAssertEqual(found.map(\.id), ["1"])
    }

    /// Siri can ask before any screen has loaded the catalogue, and with it what the reader turned off.
    func testNothingIsToldBeforeWhatTheReaderTurnedOffIsKnown() async throws {
        let store = try FeedStore(inMemory: true)
        _ = await store.persistFetchedItems([
            item("1", "Budget vote today"), item("2", "Budget abroad", source: "https://off.com/feed")
        ])
        defer { if !store.registry.isSourceEnabled("https://off.com/feed") { store.registry.toggleSource("https://off.com/feed") } }
        let library = AssistantLibrary(
            loader: FeedLoader(store: store), database: nil, blockedWords: { [] }, languages: { ["en"] },
            prepare: {
                await Task.yield()
                guard store.registry.sources.isEmpty else { return }
                store.registry.append([
                    FeedSource(title: "Off", url: "https://off.com/feed", category: "News", region: "global")
                ])
                store.registry.toggleSource("https://off.com/feed")
            }
        )
        let found = await library.stories(about: "budget")
        XCTAssertEqual(found.map(\.id), ["1"])
    }

    func testSavedStoriesComeFromEveryBoxTheLatestFirst() async throws {
        let store = try FeedStore(inMemory: true)
        _ = await store.persistFetchedItems([item("1", "First"), item("2", "Second"), item("3", "Never saved")])
        let trips = try await store.createBookmarkList(name: "Trips")
        try await store.toggleBookmark(itemID: "1")
        try await Task.sleep(for: .milliseconds(1_100))
        try await store.toggleBookmark(itemID: "2", listID: trips)
        let saved = await library(store).saved()
        XCTAssertEqual(saved.map(\.id), ["2", "1"])
        let same = await library(store).stories(ids: ["1", "gone", "2"])
        XCTAssertEqual(same.map(\.id), ["1", "2"], "and the system finds them again by id")
    }

    /// What the reader clears leaves the phone's own search then, and not when the app next goes away.
    func testClearingWhatWasReadOrSavedIsToldAtOnce() async throws {
        let loader = FeedLoader(store: try FeedStore(inMemory: true))
        var told = 0
        loader.onReaderDataCleared = { told += 1 }
        await loader.clearReadHistory()
        await loader.clearAllBookmarks()
        XCTAssertEqual(told, 2)
    }

    func testTheBriefHasTheQuestionAndItsStories() async throws {
        let store = try FeedStore(inMemory: true)
        _ = await store.persistFetchedItems([item("1", "Housing crisis grows in Canada")])
        let brief = await library(store).brief(for: "housing crisis")
        for part in ["Question: housing crisis", "1. Housing crisis grows in Canada (Paper", "https://a.com/1"] {
            XCTAssertTrue(brief.contains(part), "\(part) is missing in\n\(brief)")
        }
        let empty = await library(store).brief(for: "volcano")
        XCTAssertTrue(empty.contains("(none)"))
    }

    /// What the feed downloaded today, read straight from its database, and found again by the ids it gave.
    func testTodayReadsWhatTheFeedDownloaded() async throws {
        let plan = try FeedPlanResolver(clock: SystemEditorialClock())
            .resolve(MainFeedPlan.plan(MainFeedPlan.Inputs(scopeKey: "preset=latest|box=-")), projections: .empty)
        let hourAgo = Date(timeIntervalSinceNow: -3_600).formatted(.iso8601)
        let fixture = try await RunningFixture(plan: plan, englishDate: "", spanishDate: hourAgo)
        defer { fixture.close() }
        await fixture.full.watch(descriptors: fixture.descriptors, sources: fixture.sources) { _ in }
        let store = try FeedStore(inMemory: true)
        let library = AssistantLibrary(
            loader: FeedLoader(store: store), database: fixture.database, blockedWords: { [] }, languages: { ["es"] }
        )
        var today: [FeedItem] = []
        for _ in 0..<40 where today.isEmpty {
            today = await library.today()
            try await Task.sleep(for: .milliseconds(50))
        }
        let stored = await library.stories(about: "example")
        XCTAssertEqual(stored.map(\.title), ["Example post in English"], "the undated one is there")
        XCTAssertEqual(
            today.map(\.title), ["Una noticia de ejemplo en español"],
            "and may be years old: it is not today's"
        )
        let brief = await library.brief(for: "volcano")
        XCTAssertTrue(brief.contains("(none)"), "today's news about something else do not answer it:\n\(brief)")
        XCTAssertFalse(brief.contains("Una noticia"))
        let again = await library.stories(ids: today.map(\.id))
        XCTAssertEqual(again.map(\.title), today.map(\.title))
        await fixture.full.teardown()
    }
}

/// The ready-made shortcuts go with the app, and name an action the app has.
@MainActor
final class AssistantShortcutsTests: XCTestCase {
    func testTheShortcutsAreInTheApp() {
        for name in ["FeedMine Claude", "FeedMine ChatGPT"] {
            XCTAssertNotNil(Bundle.main.url(forResource: name, withExtension: "shortcut"), name)
        }
        XCTAssertEqual(PrepareQuestionIntent.persistentIdentifier, "PrepareQuestionIntent")
    }
}
