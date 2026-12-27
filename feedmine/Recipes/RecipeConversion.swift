import FeedDomain
import Foundation

/// The feeds made before recipes were open, written as recipes.
enum RecipeConversion {
    /// What a recipe has no room for. Whoever converts a feed must be able to say it.
    enum LeftOut: Hashable, Sendable {
        /// Addresses of the collection: past the most a recipe holds, not of the web, or with a password in them.
        case sources(Int)
        case requiredTerms([String])
        case excludedWords([String])
        case topics([String])
        case region(String)
        case languages([String])
    }

    /// The most a recipe holds, as its schema says.
    private enum Limit {
        static let name = 80, laneName = 60, text = 2...80, phrase = 2...120
        static let languages = 30, values = 50, tags = 50, words = 200, group = 20, sources = 500, preferences = 100
        /// Far more than anybody types, and with room to spare in the 300 conditions of a recipe.
        static let terms = 100
    }

    static let mostPreferences = Limit.preferences

    // MARK: - Curated feeds

    /// - Parameter mediaTypes: the formats the reader left on in the composer. One that is off stays off, whatever
    ///   the openings have added to its weight.
    static func recipe(
        name: String, from profile: CuratedProfileDefinition, vocabulary: RecipeVocabulary,
        mediaTypes: Set<MediaType>? = nil
    ) -> FeedRecipe {
        let off = formatsOff(in: profile, mediaTypes)
        var from = FeedRecipe.Condition()
        if !off.isEmpty { from.not = FeedRecipe.Condition(media: off) }

        let languages = spoken(profile.languages, vocabulary)
        if languages.count > Limit.languages {
            let lists = chunks(languages, Limit.values).map { FeedRecipe.Condition(language: $0) }
            if lists.count == 1 { from.language = languages } else { from.any = lists }
        }
        return FeedRecipe(
            name: label(name, Limit.name),
            languages: languages.count > Limit.languages ? [] : languages,
            lanes: [FeedRecipe.Lane(name: label(name, Limit.laneName), share: 100, from: from)],
            prefer: strongest(weights(of: profile, vocabulary, mediaTypes).exact.mapValues(weight)),
            discovery: rounded(min(1, max(0, profile.discoveryLevel)))
        )
    }

    /// The weights a profile becomes, before they are rounded, and how much they were shrunk to stay within 3.
    static func weights(
        of profile: CuratedProfileDefinition, _ vocabulary: RecipeVocabulary, _ mediaTypes: Set<MediaType>?
    ) -> (exact: [String: Double], scale: Double) {
        // Four times the weight the old engine gives each key: the same for all, so no source changes place.
        func weight(_ key: String) -> Double { profile.weight(for: key) * (1 + 3 * profile.confidence(for: key)) }
        var weights = Dictionary(uniqueKeysWithValues: profile.weights.keys.map { ($0, weight($0)) })
        for media in formatsOff(in: profile, mediaTypes) { weights["media:\(media)"] = nil }
        // Every source is either of a country or global, so the difference between the two says it all.
        weights["region:global", default: 0] += 0.5 * (weight("scope:global") - weight("scope:regional"))
        weights = weights.filter { abs($0.value) >= 0.05 && isPreference($0.key, vocabulary) }
        let scale = scale(for: weights)
        return (weights.mapValues { $0 * scale }, scale)
    }

    /// Cutting each weight at 3 would make equals of what the reader likes most. Shrinking all of them together
    /// keeps the order.
    static func scale(for weights: [String: Double]) -> Double {
        let most = weights.values.map(abs).max() ?? 0
        return most > 3 ? 3 / most : 1
    }

    /// The part of an old weight that no opening nor comparison gave. Nil when there is none to speak of.
    /// - Parameter composer: the level chosen when the feed was made, which older versions often forgot.
    static func askedByHand(
        _ key: String, in profile: CuratedProfileDefinition, composer: PreferenceLevel?
    ) -> Double? {
        let weight = profile.weight(for: key), count = max(0, profile.evidenceCounts[key, default: 0])
        guard count > 0 else { return abs(weight) < 0.005 ? nil : weight }
        // At the limit the openings have covered the choice.
        if abs(weight) >= 3, let composer, composer.profileWeight * weight > 0 { return composer.profileWeight }

        let seen = profile.evidence.filter { $0.affectedKeys.contains(key) }
        let answers = seen.filter { $0.outcome != .opened }
        let steps = 0.055 * Double(max(0, count - answers.count))
            + answers.reduce(0) { $0 + $1.weightChanges[key, default: 0] }
        let byHand = weight - min(3, max(-3, steps))
        // Only the latest 80 are kept, and the oldest answers do not say how much they changed.
        let isAllKnown = seen.count >= count && answers.allSatisfy { $0.weightChanges[key] != nil }
        guard abs(byHand) > (isAllKnown ? 0.05 : 0.5) else { return nil }
        // A number set after some openings replaced them and left their count, so what is inferred can be too large, or
        // the opposite of what was asked. Only the side the weight is on is certain.
        guard byHand * weight > 0 else { return nil }
        return abs(weight) < abs(byHand) ? weight : byHand
    }

    private static func formatsOff(in profile: CuratedProfileDefinition, _ on: Set<MediaType>?) -> [String] {
        MediaKind.allValues.filter { media in
            let type: MediaType? = switch media {
            case MediaKind.text.rawValue: .article
            case MediaKind.audio.rawValue: .podcast
            case MediaKind.video.rawValue: .video
            default: nil
            }
            if let on, let type, !on.contains(type) { return true }
            return profile.weight(for: "media:\(media)") <= FeedRecipeResolver.excludedWeight
        }
    }

    /// The recipe as the old engine reads it. That engine knows no lanes: of several it sees the feed's preferences
    /// and the formats that none of them takes.
    static func profile(from recipe: FeedRecipe) -> CuratedProfileDefinition {
        let only = recipe.lanes.count == 1 ? recipe.lanes.first : nil
        var weights = recipe.prefer.merging(only?.prefer ?? [:], uniquingKeysWith: +)
        for media in MediaKind.allValues {
            let key = "media:\(media)"
            if recipe.lanes.allSatisfy({ refuses(media, $0.from) }) {
                weights[key] = FeedRecipeResolver.excludedWeight
            } else if let weight = weights[key] {
                // At -3 the old engine leaves the format out, which a preference never does.
                weights[key] = max(weight, FeedRecipeResolver.excludedWeight + 0.01)
            }
        }
        let languages = recipe.lanes.map { $0.languages.isEmpty ? recipe.languages : $0.languages }
        return CuratedProfileDefinition(
            languages: languages.contains([]) ? [] : languages.flatMap { $0 },
            weights: weights,
            discoveryLevel: only?.discovery ?? recipe.discovery ?? 0.5,
            learningEnabled: false
        )
    }

    /// Whether the condition by itself keeps a whole format out.
    private static func refuses(_ media: String, _ condition: FeedRecipe.Condition) -> Bool {
        if !condition.media.isEmpty, !condition.media.contains(media) { return true }
        guard let not = condition.not, not.media.contains(media) else { return false }
        return not == FeedRecipe.Condition(media: not.media)
    }

    // MARK: - Smart Feeds

    /// - Parameters:
    ///   - collection: the addresses of its collection, which has no meaning outside of this phone.
    ///   - topics: its taxonomy nodes, as the recipe's schema names topics.
    static func recipe(
        from smart: SmartFeed, collection: [String], topics: [String], vocabulary: RecipeVocabulary
    ) -> (recipe: FeedRecipe, leftOut: [LeftOut]) {
        let definition = smart.definition
        var leftOut: [LeftOut] = []
        var from = FeedRecipe.Condition()
        // Without what it was asked to follow, a feed would show the whole catalogue instead of nothing.
        var isEmpty = false

        if let region = definition.region {
            if let known = knownRegion(region, vocabulary) { from.region = [known] } else { leftOut.append(.region(region)) }
        }
        switch FeedLoader.ContentType(rawValue: definition.contentType) ?? .all {
        case .all: break
        case .text: from.media = [MediaKind.text.rawValue]
        case .video: from.media = [MediaKind.video.rawValue]
        case .audio: from.media = [MediaKind.audio.rawValue]
        case .forum: from.media = [MediaKind.forum.rawValue]
        }

        let known = unique(topics.filter { vocabulary.accepts($0, for: .topic) })
        // A topic holds its subtopics.
        let filed = known.filter { topic in !known.contains { topic.hasPrefix($0 + "/") } }
        from.topic = Array(filed.prefix(Limit.values))
        let unfiled = topics.filter { !vocabulary.accepts($0, for: .topic) } + filed.dropFirst(Limit.values)
        if !unfiled.isEmpty { leftOut.append(.topics(unfiled)) }
        if topics.isEmpty, !definition.taxonomyNodeIDs.isEmpty { leftOut.append(.topics(definition.taxonomyNodeIDs)) }

        if definition.sourceCollectionID != nil || !collection.isEmpty {
            let wanted = unique(collection)
            from.sources = Array(wanted.lazy.filter { isAddress($0, vocabulary) }.prefix(Limit.sources))
            if wanted.count > from.sources.count { leftOut.append(.sources(wanted.count - from.sources.count)) }
            isEmpty = from.sources.isEmpty
        }

        let required = unique(definition.requiredSearchTerms, by: RecipeWords.normalized)
        let terms = Array(required.filter { fits($0, Limit.text) }.prefix(Limit.terms))
        if terms.count < required.count { leftOut.append(.requiredTerms(required.filter { !terms.contains($0) })) }
        if terms.isEmpty {
            isEmpty = true
        } else if definition.includeSources, !definition.includeContents {
            from.any = named(terms)
        } else {
            from.all = grouped(terms.map { FeedRecipe.Condition(about: [$0]) }) { FeedRecipe.Condition(all: $0) }
        }
        if isEmpty { from.not = FeedRecipe.Condition() }

        let languages = spoken(definition.languages, vocabulary)
        if languages.count > Limit.languages {
            leftOut.append(.languages(Array(languages.dropFirst(Limit.languages))))
        }
        let (feed, lane, unsaid) = exclusions(of: definition)
        if !unsaid.isEmpty { leftOut.append(.excludedWords(unsaid)) }
        return (
            FeedRecipe(
                name: label(smart.name, Limit.name), languages: Array(languages.prefix(Limit.languages)),
                lanes: [FeedRecipe.Lane(
                    name: label(smart.name, Limit.laneName), share: 100, from: from, exclude: lane
                )],
                exclude: feed
            ),
            leftOut
        )
    }

    /// A search among the sources: those called by the terms, or with all of them as tags.
    private static func named(_ terms: [String]) -> [FeedRecipe.Condition] {
        // "nerd cast" also names NerdCast.
        let names = unique([terms.joined(separator: " "), terms.joined()], by: RecipeWords.normalized)
            .filter { fits($0, Limit.phrase) }
        let tagged = terms.map { FeedRecipe.Condition(tags: [$0]) }
        let tags = tagged.count == 1
            ? tagged[0] : FeedRecipe.Condition(all: grouped(tagged) { FeedRecipe.Condition(all: $0) })
        return (names.isEmpty ? [] : [FeedRecipe.Condition(names: names)]) + [tags]
    }

    /// The lane's own words take what the feed's list has no room for. Past both, `matching` drops the same stories
    /// and also the sources dedicated to a word, which is no loss: the reader wants none of it.
    private static func exclusions(
        of definition: SmartFeedDefinition
    ) -> (feed: FeedRecipe.Exclusion, lane: FeedRecipe.Exclusion, unsaid: [String]) {
        let wanted = unique(
            (definition.excludedSearchTerms + definition.excludedKeywords)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            by: RecipeWords.normalized
        )
        let lists = chunks(wanted.filter { fits($0, Limit.text) }, Limit.words)
        let extra = lists.dropFirst(2).prefix(Limit.group).map { FeedRecipe.Condition(about: $0) }
        var unsaid = wanted.filter { !fits($0, Limit.text) } + lists.dropFirst(2 + Limit.group).flatMap { $0 }

        // `words` never looks at the source, and a search among the sources did.
        var sources: [FeedRecipe.Condition] = []
        if definition.includeSources {
            let terms = definition.excludedSearchTerms.filter { fits($0, Limit.text) }
            let named = Array(terms.prefix(Limit.words))
            unsaid += terms.dropFirst(Limit.words).filter { !unsaid.contains($0) }
            if !named.isEmpty {
                sources = [FeedRecipe.Condition(names: named)]
                    + chunks(named, Limit.tags).map { FeedRecipe.Condition(tags: $0) }
            }
        }
        let matching = grouped(sources + extra) { FeedRecipe.Condition(any: $0) }
        return (
            FeedRecipe.Exclusion(
                matching: matching.isEmpty ? nil : FeedRecipe.Condition(any: matching), words: lists.first ?? []
            ),
            FeedRecipe.Exclusion(words: lists.dropFirst().first ?? []),
            unsaid
        )
    }

    // MARK: - Values

    /// Whether a weight may be written under the key. "General interests" says nothing of what a reader likes.
    static func isPreference(_ key: String, _ vocabulary: RecipeVocabulary) -> Bool {
        guard key != CuratedTopic.generalInterests.featureKey, vocabulary.accepts(preference: key) else { return false }
        // The pattern of the keys takes any topic and any country.
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let field = RecipeVocabulary.Field(rawValue: parts[0]) else { return true }
        return vocabulary.accepts(parts[1], for: field)
    }

    /// As a recipe writes a computed weight: two decimals, from -3 to 3.
    static func weight(_ value: Double) -> Double { rounded(min(3, max(-3, value))) }

    static func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// The weights that count most, as many as a recipe holds. Those in `kept` never make room for others.
    static func strongest(_ weights: [String: Double], keeping kept: Set<String> = []) -> [String: Double] {
        let written = weights.filter { $0.value != 0 }
        guard written.count > Limit.preferences else { return written }
        let ranked = written.sorted {
            let first = (kept.contains($0.key), abs($0.value)), second = (kept.contains($1.key), abs($1.value))
            if first.0 != second.0 { return first.0 }
            return first.1 == second.1 ? $0.key < $1.key : first.1 > second.1
        }
        return Dictionary(uniqueKeysWithValues: ranked.prefix(Limit.preferences).map { ($0.key, $0.value) })
    }

    private static func spoken(_ languages: [String], _ vocabulary: RecipeVocabulary) -> [String] {
        unique(languages.compactMap(CuratedPreferenceEngine.baseLanguage))
            .filter { vocabulary.accepts($0, for: .language) }
    }

    /// The region, or the nearest one around it: the schema has countries and not their states.
    private static func knownRegion(_ region: String, _ vocabulary: RecipeVocabulary) -> String? {
        var parts = region.split(separator: "/")
        while !parts.isEmpty {
            let known = parts.joined(separator: "/")
            if vocabulary.accepts(known, for: .region) { return known }
            parts.removeLast()
        }
        return nil
    }

    /// The reader itself is asked, so that what is an address is written in one place. One with a name and a password
    /// in it stays on the phone: recipes are shared.
    private static func isAddress(_ text: String, _ vocabulary: RecipeVocabulary) -> Bool {
        let host = text.components(separatedBy: "://").dropFirst().joined(separator: "://").prefix { !"/?#".contains($0) }
        guard !host.contains("@") else { return false }
        let lane = FeedRecipe.Lane(name: "-", share: 1, from: FeedRecipe.Condition(sources: [text]))
        let recipe = FeedRecipe(name: "-", lanes: [lane])
        return (try? RecipeReader.read(Data(recipe.text.utf8), vocabulary: vocabulary)) != nil
    }

    private static func label(_ name: String, _ most: Int) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "My Feed".shown }
        return String(String.UnicodeScalarView(name.unicodeScalars.prefix(most)))
    }

    private static func fits(_ text: String, _ length: ClosedRange<Int>) -> Bool {
        length.contains(text.unicodeScalars.count)
    }

    private static func unique(_ texts: [String], by key: (String) -> String = { $0 }) -> [String] {
        var seen = Set<String>()
        return texts.filter { seen.insert(key($0)).inserted }
    }

    private static func chunks<Value>(_ values: [Value], _ size: Int) -> [[Value]] {
        stride(from: 0, to: values.count, by: size).map { Array(values[$0..<min($0 + size, values.count)]) }
    }

    /// As many conditions as one list takes, the ones past that inside others.
    private static func grouped(
        _ conditions: [FeedRecipe.Condition], _ group: ([FeedRecipe.Condition]) -> FeedRecipe.Condition
    ) -> [FeedRecipe.Condition] {
        conditions.count <= Limit.group ? conditions : chunks(conditions, Limit.group).map(group)
    }
}

extension MediaKind {
    fileprivate static let allValues = [MediaKind.text, .audio, .video, .forum].map(\.rawValue)
}
