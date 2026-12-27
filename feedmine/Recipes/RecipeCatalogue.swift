import FeedDomain
import Foundation

/// The recipe of a feed set against the catalogue. That takes a moment, so it is done once for each pair of them, away
/// from the main actor.
@MainActor
final class RecipeCatalogue {
    private var latest: (digest: String, revision: UInt64, work: Task<CompiledRecipe, Never>)?

    /// Sources that are off are here too: turning one off or on is not worth reading the catalogue again.
    func compiled(_ recipe: FeedRecipe, registry: SourceRegistry) async -> CompiledRecipe {
        let digest = recipe.digest, revision = registry.sourceRevision
        if let latest, latest.digest == digest, latest.revision == revision { return await latest.work.value }
        let sources = registry.sources
        let work = Task.detached(priority: .userInitiated) { await Self.compile(recipe, sources: sources) }
        latest = (digest, revision, work)
        return await work.value
    }

    nonisolated static func compile(_ recipe: FeedRecipe, sources: [FeedSource]) async -> CompiledRecipe {
        let end = FeedMetrics.beginInterval("Recipe.compile")
        defer { end() }
        let started = ContinuousClock.now
        // Judging the style reads the whole description of a source, and few recipes ask for it.
        let asksForStyle = ([recipe.prefer] + recipe.lanes.map(\.prefer)).contains { weights in
            weights.keys.contains { $0.hasPrefix("editorial:") }
        }
        let known = Self.sources(sources, withStyles: asksForStyle)
        let read = ContinuousClock.now
        let compiled = CompiledRecipe(recipe, sources: known, address: OPMLParser.normalizeURL)
        FeedMetrics.stopwatch("recipe compiled sources \(read - started) recipe \(ContinuousClock.now - read)")
        return compiled
    }

    nonisolated static func sources(_ sources: [FeedSource], withStyles: Bool = true) -> [RecipeSource] {
        let spoken = CountryLanguages(sources)
        var codes: [String: String?] = [:]
        return sources.map { source in
            RecipeSource(
                key: source.id, title: source.title, region: source.region,
                media: (source.isYouTube ? .video : source.mediaKind).rawValue, topic: source.topic,
                language: source.language.flatMap { raw in
                    if let known = codes[raw] { return known }
                    let code = known(FeedStore.normalizedLanguageCode(raw))
                    codes[raw] = .some(code)
                    return code
                },
                nature: source.nature, activity: source.activity, tags: source.tags,
                styles: withStyles ? styles(of: source) : [], quality: source.qualityScore,
                likelyLanguages: source.language == nil ? spoken.likely(of: source) : []
            )
        }
    }

    /// What a story of the feed is written in, when its source does not say.
    nonisolated static func language(headline: String, text: String) -> String? {
        known(FeedStore.resolvedLanguage(title: headline, excerpt: String(text.dropFirst(headline.count))))
    }

    /// "und" is how some feeds say that they do not know.
    nonisolated private static func known(_ code: String?) -> String? { code == "und" || code == "" ? nil : code }

    nonisolated private static func styles(of source: FeedSource) -> Set<String> {
        Set(CuratedPreferenceEngine.editorialAssessment(for: source).featureKeys.map {
            String($0.dropFirst("editorial:".count))
        })
    }
}

/// What a source that does not say its language likely speaks: the languages of its country, or English when it has
/// none.
struct CountryLanguages: Sendable {
    /// A language counts when at least one in five of the country's sources that say theirs has it.
    private let ofCountry: [String: Set<String>]

    init(_ catalogue: [FeedSource]) {
        var speakers: [String: [String: Int]] = [:]
        var codes: [String: String] = [:]
        for source in catalogue {
            guard let raw = source.language, let country = Self.country(source) else { continue }
            let code = codes[raw] ?? FeedStore.normalizedLanguageCode(raw) ?? raw
            codes[raw] = code
            speakers[country, default: [:]][code, default: 0] += 1
        }
        ofCountry = speakers.mapValues { counts in
            let total = counts.values.reduce(0, +)
            return Set(counts.filter { $0.value * 5 >= total }.keys)
        }
    }

    /// Empty when nobody knows, as for what the reader added.
    func likely(of source: FeedSource) -> Set<String> {
        if source.region == "imported" { return [] }
        return Self.country(source).map { ofCountry[$0] ?? [] } ?? ["en"]
    }

    private static func country(_ source: FeedSource) -> String? {
        let parts = source.region.split(separator: "/", maxSplits: 2)
        return parts.count > 1 && parts[0] == "countries" ? String(parts[1]) : nil
    }
}

/// The recipe a page is made by, under the name its plan has for it.
struct RecipeOfFeed: Sendable {
    let identity: String
    let compiled: CompiledRecipe
}

extension PresetSelector {
    /// What the page is of. The digest makes an edited recipe another page in the same place.
    func identity(digest: String?) -> String { digest.map { "\(cacheKey)|\($0)" } ?? cacheKey }

    static func isRecipe(_ identity: String) -> Bool { identity.hasPrefix("curatedFeed:") && identity.contains("|") }
}
