import FeedDomain
import Foundation

/// What the reader opened in a feed. It stays on the phone, beside the recipe and never in it.
struct OpenHistory: Codable, Sendable, Hashable {
    /// How many times each sign was seen, "media:video" or "scope:global".
    var counts: [String: Int] = [:]
    var evidence: [CuratedEvidence] = []
    /// The recipe's weights as they were before rounding: the feed's, then those of each lane. One that no longer
    /// rounds to what the recipe says was changed by hand, and the recipe's is the good one.
    var weights: [[String: Double]] = []
    /// How much the weights were shrunk so far to stay within 3. An opening counts by as much, or the latest ones
    /// would weigh more than all before them.
    var scale = 1.0
}

extension OpenHistory {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        counts = try container.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
        evidence = try container.decodeIfPresent([CuratedEvidence].self, forKey: .evidence) ?? []
        weights = try container.decodeIfPresent([[String: Double]].self, forKey: .weights) ?? []
        scale = try container.decodeIfPresent(Double.self, forKey: .scale) ?? 1
    }

    /// What a feed made before recipes had learned, to go with the recipe converted from the same profile.
    init(from profile: CuratedProfileDefinition, mediaTypes: Set<MediaType>? = nil) {
        self.init(counts: profile.evidenceCounts, evidence: profile.evidence)
        guard let vocabulary = OPMLParser.recipeVocabulary else { return }
        let converted = RecipeConversion.weights(of: profile, vocabulary, mediaTypes)
        weights = [converted.exact]
        scale = converted.scale
    }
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

        let written = [recipe.prefer] + recipe.lanes.map(\.prefer)
        var exact = written.enumerated().map { place, weights in
            unrounded(weights, history.weights.indices.contains(place) ? history.weights[place] : [:])
        }
        // Nothing left of what was learned: the reader began again, and so does the scale.
        let isAsLeft = exact.contains { $0.values.contains(where: \.isLearned) }
        if !isAsLeft { next.scale = 1 }

        // The side of the world has no key of its own in a recipe: it leans on "global".
        let keys = signs.filter { !$0.hasPrefix("scope:") }.union(["region:global"])
        for key in keys {
            let step = learned(key, next.counts) - learned(key, history.counts)
            exact[0][key, default: (0, true)].value += step * next.scale
        }
        let shrink = exact.map { RecipeConversion.scale(for: $0.mapValues(\.value)) }.min() ?? 1
        next.scale *= shrink
        next.weights = exact.map { $0.mapValues { $0.value * shrink } }

        /// What nothing has touched stays as it is written, however many decimals it has.
        func rewritten(_ place: Int, touched: Set<String>) -> [String: Double] {
            var weights = next.weights[place].mapValues(RecipeConversion.weight)
            if shrink == 1 {
                for (key, weight) in written[place] where !touched.contains(key) { weights[key] = weight }
            }
            return RecipeConversion.strongest(weights, keeping: touched)
        }
        var recipe = recipe
        recipe.prefer = rewritten(0, touched: keys)
        for lane in recipe.lanes.indices { recipe.lanes[lane].prefer = rewritten(lane + 1, touched: []) }

        next.evidence.append(CuratedEvidence(
            leftTitle: title, leftSource: source.title, rightTitle: "", rightSource: "", outcome: .opened,
            affectedKeys: Array(signs)
        ))
        next.evidence = Array(next.evidence.suffix(80))
        return (recipe, next)
    }

    /// The weights as the recipe has them now, with the decimals that rounding took from those nobody changed since.
    private static func unrounded(
        _ written: [String: Double], _ known: [String: Double]
    ) -> [String: (value: Double, isLearned: Bool)] {
        var weights = written.mapValues { (value: $0, isLearned: false) }
        for (key, value) in known {
            // Too small to be written is not the same as taken out by hand.
            let now = written[key, default: 0]
            if now == value || now == RecipeConversion.weight(value) { weights[key] = (value, now != 0) }
        }
        return weights
    }

    /// All that the openings so far have given a key.
    private static func learned(_ key: String, _ counts: [String: Int]) -> Double {
        func total(_ sign: String, _ each: Double) -> Double {
            let count = Double(max(0, counts[sign, default: 0]))
            return each * count * (1 + 3 * (1 - exp(-count / 3.5)))
        }
        let sum = total(key, 0.055)
        guard key == "region:global" else { return sum }
        return sum + 0.5 * (total("scope:global", 0.03) - total("scope:regional", 0.03))
    }
}
