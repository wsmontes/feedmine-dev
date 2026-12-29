import FeedDomain
import FeedStorage
import Foundation

struct RecipePreview: Sendable {
    struct Lane: Identifiable, Sendable {
        let id: String
        let name: String
        let share: Double
        let sources: Int
        let stories: Int
        let readsStories: Bool
    }

    let lanes: [Lane]
    let missingNames: [String]
    let unknownSources: [String]
    let unknownPreferences: [String]
    let rows: [MainFeedRow]
    let incomplete: Bool
}

extension FeedLoader {
    /// The preview reads the supply already on this phone. It never asks an address in the file.
    func previewRecipe(_ recipe: FeedRecipe) async -> RecipePreview {
        let catalogue = sourceRegistry.sources
        let off = sourceRegistry.lookupSnapshot().explicitlyDisabledURLs
        let rows = runtimePage?() ?? []
        let database = recipeSupply
        let blocked = SurfaceContextAdapters.declaredContentFilters.flatMap(\.keywords).map { $0.lowercased() }
        let work = Task.detached(priority: .userInitiated) {
            let compiled = await RecipeCatalogue.compile(recipe, sources: catalogue)
            let now = Date()
            var counts = Array(repeating: 0, count: compiled.lanes.count)
            var incomplete = false
            if let database {
                let supply = SelectionSupplyRepository()
                var cursor: Int64?
                do {
                    repeat {
                        try Task.checkCancellation()
                        let page = try supply.page(
                            SupplyPageRequest(sourceSelection: [], after: cursor, newestFirst: true, windowRows: 512),
                            in: database
                        )
                        for candidate in page.candidates {
                            let key = candidate.sourceKey.catalogIdentity
                            guard !off.contains(key) else { continue }
                            if !blocked.isEmpty {
                                let text = candidate.searchableText
                                if blocked.contains(where: { text.contains($0) }) { continue }
                            }
                            let story = RecipeStory(
                                sourceKey: key, text: candidate.filterText, publishedAt: candidate.sortDate, now: now
                            ) { RecipeCatalogue.language(headline: candidate.headline ?? "", text: candidate.filterText) }
                            if let lane = compiled.lane(of: story) { counts[lane] += 1 }
                        }
                        cursor = page.nextCursor
                    } while cursor != nil
                } catch { incomplete = true }
            }
            var examples: [MainFeedRow] = []
            var represented = Set<Int>()
            var more: [MainFeedRow] = []
            for row in rows {
                let item = row.item
                let key = OPMLParser.normalizeURL(item.sourceURL)
                guard !off.contains(key), !blocked.contains(where: { item.searchableText.contains($0) }) else { continue }
                let story = RecipeStory(
                    sourceKey: key, text: item.title + "\n" + item.excerpt, publishedAt: item.publishedAt, now: now
                ) { FeedStore.resolvedLanguage(title: item.title, excerpt: item.excerpt) }
                guard let lane = compiled.lane(of: story) else { continue }
                if database == nil { counts[lane] += 1 }
                if represented.insert(lane).inserted { examples.append(row) }
                else if more.count < 3 { more.append(row) }
            }
            let lanes = compiled.lanes.enumerated().map { index, lane in
                RecipePreview.Lane(
                    id: lane.key, name: lane.name, share: lane.share,
                    sources: lane.whole.subtracting(off).count + lane.byStory.subtracting(off).count,
                    stories: counts[index], readsStories: !lane.byStory.isEmpty && lane.whole.isEmpty
                )
            }
            return RecipePreview(
                lanes: lanes, missingNames: compiled.missingNames, unknownSources: compiled.unknownSources,
                unknownPreferences: compiled.unknownPreferences, rows: Array((examples + more).prefix(3)),
                incomplete: incomplete
            )
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    func saveRecipe(_ recipe: FeedRecipe, adding sources: [String]) async throws -> CuratedFeed {
        guard let vocabulary = OPMLParser.recipeVocabulary else { throw CuratedFeedError.invalidDefinition }
        let checked = try RecipeReader.read(Data(recipe.text.utf8), vocabulary: vocabulary)
        if !sources.isEmpty {
            // Only addresses actually requested by a lane can be offered for verification.
            let compiled = await RecipeCatalogue.compile(checked, sources: sourceRegistry.sources)
            let accepted = Set(sources)
            let addresses = compiled.unknownSources.filter { accepted.contains($0) }
            if !addresses.isEmpty {
                let result = await importFeeds(urls: addresses)
                let failed = result.items.compactMap { item -> String? in
                    switch item.status {
                    case .invalid, .unreachable: item.url
                    case .imported, .duplicate: nil
                    }
                }
                if !failed.isEmpty {
                    // The preview only saves as one feed: take back the addresses this same attempt added.
                    for item in result.items {
                        if case .imported = item.status { await removeAddedSource(item.url) }
                    }
                    throw RecipeSourceFailure(addresses: failed)
                }
            }
        }
        return try await createCuratedFeed(checked, adjustsFromOpens: false)
    }
}

struct RecipeSourceFailure: Error {
    let addresses: [String]
}
