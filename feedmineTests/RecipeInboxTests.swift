import FeedDomain
import XCTest
@testable import feedmine

@MainActor
final class RecipeInboxTests: XCTestCase {
    private let recipe = FeedRecipe(name: "Paper", lanes: [.init(name: "Reading", share: 1)])

    func testPreviewWithNothingStored() async throws {
        let loader = FeedLoader(store: .empty())
        let source = FeedSource(title: "One", url: "https://one.example/feed", category: "News", region: "global")
        loader.sourceRegistry.sources = [source]
        let preview = await loader.previewRecipe(recipe)
        XCTAssertEqual(preview.lanes.first?.sources, 1)
        XCTAssertEqual(preview.lanes.first?.stories, 0)
        XCTAssertTrue(preview.rows.isEmpty)
        loader.sourceRegistry.toggleSource(source.url)
        let after = await loader.previewRecipe(recipe)
        XCTAssertEqual(after.lanes.first?.sources, 0)
    }

    func testAnUnknownAddressNeedsAYes() async throws {
        let loader = FeedLoader(store: .empty())
        let address = "https://new.example/feed"
        var incoming = recipe
        incoming.lanes[0].from = .init(sources: [address])
        let preview = await loader.previewRecipe(incoming)
        XCTAssertEqual(preview.unknownSources, [address])
        let saved = try await loader.saveRecipe(incoming, adding: ["https://other.example/feed"])
        XCTAssertTrue(loader.addedSources.isEmpty)
        XCTAssertEqual(saved.recipe, incoming)
    }

    func testSavingDoesNotOpenTheFeed() async throws {
        let loader = FeedLoader(store: .empty())
        let before = loader.activePreset
        let saved = try await loader.saveRecipe(recipe, adding: [])
        XCTAssertEqual(loader.activePreset, before)
        XCTAssertFalse(saved.adjustsFromOpens)
        let again = try await loader.saveRecipe(recipe, adding: [])
        XCTAssertNotEqual(saved.id, again.id)
        XCTAssertNotEqual(saved.name, again.name)
        let exported = try await loader.exportedRecipe(curatedFeedID: saved.id)
        XCTAssertEqual(exported.text, recipe.text)
    }

    func testEveryProblemHasAnExplanation() {
        for kind in RecipeProblems.Kind.allCases {
            XCTAssertFalse(RecipeProblems(all: [], kind: kind).localizedTitle.isEmpty)
        }
    }
}
