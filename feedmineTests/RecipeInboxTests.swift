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

    func testTheMixMeasuresEachLaneAlone() async throws {
        let sources = (0..<12).map { index in
            FeedSource(title: "Site \(index)", url: "https://site\(index).example/feed", category: "News",
                       language: "en", topic: index == 0 ? "food-drink" : "sports")
        }
        let broad = FeedRecipe(name: "Wide", lanes: [
            .init(name: "Dining", share: 10, from: .init(topic: ["food-drink"])),
            .init(name: "Wide", share: 90, from: .init(language: ["en"]))
        ])
        let narrow = FeedRecipe(name: "Sports", lanes: [
            .init(name: "Sports", share: 100, from: .init(topic: ["sports"]))
        ])
        let mix = try await RecipeCatalogue.mix([(broad, 60), (narrow, 40)], name: "Both", sources: sources)
        // In the original recipe Wide has only 11 left and would win the tie against Sports.
        XCTAssertEqual(mix.lanes.map(\.name), ["Dining", "Sports", "Wide"])
        XCTAssertEqual(mix.lanes.map(\.share), [6, 40, 54])
        XCTAssertEqual(mix.lanes.map(\.share).reduce(0, +), 100, accuracy: 0.01)
    }

    /// A received recipe with its own look keeps it through preview, save and export.
    func testAReceivedRecipeWithALookGoesThroughPreviewSaveAndExport() async throws {
        let loader = FeedLoader(store: .empty())
        let source = FeedSource(title: "One", url: "https://one.example/feed", category: "News", region: "global")
        loader.sourceRegistry.sources = [source]
        var incoming = FeedRecipe(name: "Looked", lanes: [.init(name: "Reading", share: 1)], look: .magazine)
        incoming.lanes[0].from = .init(sources: [source.url])
        let preview = await loader.previewRecipe(incoming)
        XCTAssertEqual(preview.lanes.first?.sources, 1)
        let saved = try await loader.saveRecipe(incoming, adding: [])
        let exported = try await loader.exportedRecipe(curatedFeedID: saved.id)
        XCTAssertEqual(exported.look?.base, .magazine)
        XCTAssertTrue(exported.text.contains("\"look\""))
    }

    /// One bad address takes back the addresses the same save attempt added.
    func testOneFailedAddressTakesBackTheAddedOnes() async throws {
        let loader = FeedLoader(store: .empty())
        let good = "https://good.example/feed"
        let bad = "https://bad.example/feed"
        loader.importPipeline = ImportPipeline(probe: { url in
            url.contains("good.example") ? .success(title: "Good") : .unreachable
        })
        var incoming = FeedRecipe(name: "Two", lanes: [.init(name: "Both", share: 1)])
        incoming.lanes[0].from = .init(sources: [good, bad])
        let preview = await loader.previewRecipe(incoming)
        XCTAssertEqual(Set(preview.unknownSources), [good, bad])
        do {
            _ = try await loader.saveRecipe(incoming, adding: [good, bad])
            XCTFail("the save must fail while one address failed")
        } catch is RecipeSourceFailure {
            // expected
        }
        XCTAssertTrue(loader.addedSources.isEmpty)
        XCTAssertFalse(loader.sourceRegistry.sources.contains { $0.url.contains("good.example") })
    }

    func testAnOutsideFileAsksBeforeReplacingUnsavedText() {
        let loader = FeedLoader(store: .empty())
        let existing = RecipeEntry(.paste)
        loader.incomingRecipe = existing
        loader.recipeEditorDirty = true
        let incoming = RecipeEntry(.file(URL(fileURLWithPath: "/tmp/recipe.feedmine")))
        loader.requestIncomingRecipe(incoming)
        XCTAssertEqual(loader.incomingRecipe?.id, existing.id)
        XCTAssertEqual(loader.pendingIncomingRecipe?.id, incoming.id)
        loader.declinePendingIncomingRecipe()
        XCTAssertNil(loader.pendingIncomingRecipe)
        XCTAssertEqual(loader.incomingRecipe?.id, existing.id)
        loader.requestIncomingRecipe(incoming)
        loader.acceptPendingIncomingRecipe()
        XCTAssertEqual(loader.incomingRecipe?.id, incoming.id)
    }

    func testEveryProblemHasAnExplanation() {
        for kind in RecipeProblems.Kind.allCases {
            XCTAssertFalse(RecipeProblems(all: [], kind: kind).localizedTitle.isEmpty)
        }
    }
}
