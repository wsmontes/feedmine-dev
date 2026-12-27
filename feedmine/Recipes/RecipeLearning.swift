import FeedDomain
import Foundation

/// What the reader opened in a feed. It stays on the phone, beside the recipe and never in it.
struct OpenHistory: Codable, Sendable, Hashable {
    /// How many times each sign was seen, "media:video" or "scope:global".
    var counts: [String: Int] = [:]
    var evidence: [CuratedEvidence] = []
}

enum RecipeLearning {
    /// The recipe after one more story of the source is opened. Only the step of this opening is added, to whatever
    /// number is there, so a weight changed by hand is respected.
    static func opened(
        _ source: FeedSource, title: String, recipe: FeedRecipe, history: OpenHistory
    ) -> (FeedRecipe, OpenHistory) {
        // A key the reader of recipes refuses would cost the whole feed.
        guard let vocabulary = OPMLParser.recipeVocabulary,
              let topic = CuratedPreferenceEngine.topic(for: source) else { return (recipe, history) }
        let signs = CuratedPreferenceEngine.featureKeys(for: source, topic: topic).filter {
            $0.hasPrefix("scope:") || RecipeConversion.isPreference($0, vocabulary)
        }
        var next = history
        for sign in signs { next.counts[sign] = max(0, next.counts[sign, default: 0]) + 1 }

        var recipe = recipe
        // The side of the world has no key of its own in a recipe: it leans on "global".
        let keys = signs.filter { !$0.hasPrefix("scope:") }.union(["region:global"])
        for key in keys {
            let step = learned(key, next.counts) - learned(key, history.counts)
            recipe.prefer[key] = RecipeConversion.weight(recipe.prefer[key, default: 0] + step)
        }
        recipe.prefer = RecipeConversion.strongest(recipe.prefer, keeping: keys)

        next.evidence.append(CuratedEvidence(
            leftTitle: title, leftSource: source.title, rightTitle: "", rightSource: "", outcome: .opened,
            affectedKeys: Array(signs)
        ))
        next.evidence = Array(next.evidence.suffix(80))
        return (recipe, next)
    }

    /// All that the openings so far have given a key. It is this total that is rounded, and a step is the difference
    /// of two totals: what one opening loses to rounding, a later one gives back.
    private static func learned(_ key: String, _ counts: [String: Int]) -> Double {
        func total(_ sign: String, _ each: Double) -> Double {
            let count = Double(max(0, counts[sign, default: 0]))
            return each * count * (1 + 3 * (1 - exp(-count / 3.5)))
        }
        var sum = total(key, 0.055)
        if key == "region:global" { sum += 0.5 * (total("scope:global", 0.03) - total("scope:regional", 0.03)) }
        return RecipeConversion.rounded(sum)
    }
}
