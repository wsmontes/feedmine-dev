import FeedDomain
import Foundation

// MARK: - Explicit preference levels

/// A three-state explicit preference used by the Composer.
///
/// The UI translates each level per context: topics display "Normal" while
/// source balance displays "Balanced" — both are `.neutral` internally.
enum PreferenceLevel: String, Codable, Sendable, CaseIterable {
    case less
    case neutral
    case more

    /// UI label for topic rows (Less / Normal / More)
    var topicLabel: String {
        switch self {
        case .less: return String(localized: "Less")
        case .neutral: return String(localized: "Normal")
        case .more: return String(localized: "More")
        }
    }

    /// UI label for source balance rows (Less / Balanced / More)
    var balanceLabel: String {
        switch self {
        case .less: return String(localized: "Less")
        case .neutral: return String(localized: "Balanced")
        case .more: return String(localized: "More")
        }
    }

    /// Maps to profile weight
    var profileWeight: Double {
        switch self {
        case .less: return -1.5
        case .neutral: return 0
        case .more: return 1.5
        }
    }

    /// The level nearest to a weight.
    init(weight: Double) {
        self = weight >= 0.75 ? .more : weight <= -0.75 ? .less : .neutral
    }

    /// Cycle to next state: neutral → more → less → neutral
    func next() -> PreferenceLevel {
        switch self {
        case .neutral: return .more
        case .more: return .less
        case .less: return .neutral
        }
    }
}

// MARK: - Content media types

enum MediaType: String, Codable, Sendable, CaseIterable {
    case article
    case podcast
    case video

    var displayName: String {
        switch self {
        case .article: return String(localized: "Articles")
        case .podcast: return String(localized: "Podcasts")
        case .video: return String(localized: "Video")
        }
    }

    var featureKey: String { "media:\(rawValue)" }
}

// MARK: - Explicit feed recipe

/// What the Composer shows on screen, in its three levels. The feed itself is a `FeedRecipe`.
///
/// It is `Codable` to read the choices that older versions kept beside a feed.
struct FeedRecipeDefinition: Codable, Sendable, Hashable {
    var languages: [String]
    var discoveryLevel: Double
    var topicPreferences: [String: PreferenceLevel]
    var editorialPreferences: [String: PreferenceLevel]
    var mediaTypes: Set<MediaType>
    var adjustFromOpens: Bool
    var modelVersion: Int

    static let currentModelVersion = 1

    init(
        languages: [String] = [],
        discoveryLevel: Double = 0.5,
        topicPreferences: [String: PreferenceLevel] = [:],
        editorialPreferences: [String: PreferenceLevel] = [:],
        mediaTypes: Set<MediaType> = [.article, .podcast, .video],
        adjustFromOpens: Bool = false,
        modelVersion: Int = FeedRecipeDefinition.currentModelVersion
    ) {
        self.languages = Array(Set(languages.map {
            $0.lowercased().split(separator: "-").first.map(String.init) ?? $0.lowercased()
        })).sorted()
        self.discoveryLevel = min(1, max(0, discoveryLevel))
        self.topicPreferences = topicPreferences
        self.editorialPreferences = editorialPreferences
        self.mediaTypes = mediaTypes.isEmpty
            ? [.article, .podcast, .video]
            : mediaTypes
        self.adjustFromOpens = adjustFromOpens
        self.modelVersion = modelVersion
    }

    /// The neutral, broad recipe used by "Start broad" and "Reset to neutral."
    /// Languages default to device language at call site.
    static func neutral(languages: [String]) -> FeedRecipeDefinition {
        FeedRecipeDefinition(
            languages: languages,
            discoveryLevel: 0.55,
            topicPreferences: [:],
            editorialPreferences: [:],
            mediaTypes: [.article, .podcast, .video],
            adjustFromOpens: false,
            modelVersion: currentModelVersion
        )
    }

    // MARK: - The recipe

    /// Nil when the Composer has no control for what the recipe does: several lanes, or a condition other than the format.
    init?(recipe: FeedRecipe) {
        guard recipe.lanes.count == 1, let refused = recipe.refusedFormats else { return nil }
        let media = Set(MediaType.allCases.filter { !refused.contains($0.format) })
        guard !media.isEmpty else { return nil }
        let weights = recipe.allPreferences
        func levels(_ keys: [String]) -> [String: PreferenceLevel] {
            Dictionary(uniqueKeysWithValues: keys.map { ($0, PreferenceLevel(weight: weights[$0, default: 0])) })
                .filter { $0.value != .neutral }
        }
        self.init(
            languages: recipe.allLanguages,
            discoveryLevel: recipe.discoveryLevel,
            topicPreferences: levels(CuratedTopic.allCases.map(\.featureKey)),
            editorialPreferences: levels(CuratedEditorialStyle.allCases.map(\.featureKey)),
            mediaTypes: media
        )
    }

    /// The recipe with what the person changed on screen, and only that: a weight of 0.9 shows as "More", and stays 0.9
    /// until its level is changed.
    func applying(to recipe: FeedRecipe) -> FeedRecipe {
        guard let shown = FeedRecipeDefinition(recipe: recipe) else { return recipe }
        var next = recipe
        if languages != shown.languages { next.setLanguages(languages) }
        if discoveryLevel != shown.discoveryLevel { next.setDiscovery(discoveryLevel) }
        for (levels, before) in [
            (topicPreferences, shown.topicPreferences), (editorialPreferences, shown.editorialPreferences),
        ] {
            for key in Set(levels.keys).union(before.keys).sorted() {
                let level = levels[key, default: .neutral]
                if level != before[key, default: .neutral] { next.setPreference(key, level.profileWeight) }
            }
        }
        if mediaTypes != shown.mediaTypes {
            let others = (recipe.refusedFormats ?? []).subtracting(MediaType.allCases.map(\.format))
            next.refuse(others.union(MediaType.allCases.filter { !mediaTypes.contains($0) }.map(\.format)))
        }
        return next
    }

    /// A new feed with these choices.
    func recipe(named name: String) -> FeedRecipe {
        applying(to: FeedRecipe(
            name: FeedRecipe.fitting(name, 80), lanes: [FeedRecipe.Lane(name: FeedRecipe.fitting(name, 60), share: 100)],
            discovery: RecipeConversion.rounded(discoveryLevel)
        ))
    }
}

extension MediaType {
    /// As sources and recipes name it.
    fileprivate var format: String {
        switch self {
        case .article: MediaKind.text.rawValue
        case .podcast: MediaKind.audio.rawValue
        case .video: MediaKind.video.rawValue
        }
    }
}

// MARK: - A recipe on a screen of simple controls

/// A feed of one lane may keep a value in the feed or in its lane. These read both as one, and write it where it counts.
extension FeedRecipe {
    private static let formats = [MediaKind.text, .audio, .video, .forum].map(\.rawValue)
    /// The most a list of languages, and one of a condition, may hold.
    private static let mostLanguages = 30, mostInCondition = 50

    static func fitting(_ name: String, _ most: Int) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(String.UnicodeScalarView(name.unicodeScalars.prefix(most)))
    }

    /// The languages of every lane together. Empty: at least one lane takes any language.
    var allLanguages: [String] {
        let each = lanes.map { lane in
            let own = lane.from.statedLanguages ?? lane.languages
            return own.isEmpty ? languages : own
        }
        return each.contains([]) ? [] : Array(Set(each.flatMap { $0 })).sorted()
    }

    /// With several lanes each may have languages of its own, and one list would mix them.
    var canSetLanguages: Bool { lanes.count == 1 }

    mutating func setLanguages(_ wanted: [String]) {
        guard canSetLanguages else { return }
        let wanted = Array(Set(wanted.filter { OPMLParser.recipeVocabulary?.accepts($0, for: .language) ?? true })).sorted()
        languages = wanted.count > Self.mostLanguages ? [] : wanted
        lanes[0].languages = []
        if lanes[0].from.statedLanguages != nil {
            if lanes[0].from.language.isEmpty { lanes[0].from.any = [] }
            lanes[0].from.language = []
        }
        // More than a feed's own list holds go in the condition.
        guard wanted.count > Self.mostLanguages else { return }
        let lists = stride(from: 0, to: wanted.count, by: Self.mostInCondition).map {
            Condition(language: Array(wanted[$0..<min($0 + Self.mostInCondition, wanted.count)]))
        }
        if lists.count == 1 {
            lanes[0].from.language = wanted
        } else if lanes[0].from.any.isEmpty {
            lanes[0].from.any = lists
        } else {
            lanes[0].from.all.append(Condition(any: lists))
        }
    }

    var discoveryLevel: Double { (lanes.count == 1 ? lanes[0].discovery : nil) ?? discovery ?? 0.5 }

    mutating func setDiscovery(_ level: Double) {
        discovery = RecipeConversion.rounded(min(1, max(0, level)))
        if lanes.count == 1 { lanes[0].discovery = nil }
    }

    var allPreferences: [String: Double] {
        lanes.count == 1 ? prefer.merging(lanes[0].prefer) { min(3, max(-3, $0 + $1)) } : prefer
    }

    mutating func setPreference(_ key: String, _ weight: Double) {
        if lanes.count == 1 { lanes[0].prefer[key] = nil }
        prefer[key] = RecipeConversion.weight(weight)
        prefer = RecipeConversion.strongest(prefer, keeping: [key])
    }

    /// This recipe, with the weights that `stored` has now wherever the reader left the ones of `loaded` as they were.
    func keepingLearned(in stored: FeedRecipe, since loaded: FeedRecipe) -> FeedRecipe {
        func merged(_ mine: [String: Double], _ now: [String: Double], _ before: [String: Double]) -> [String: Double] {
            let touched = Set(mine.keys).union(before.keys).filter { mine[$0] != before[$0] }
            var weights = now
            for key in touched { weights[key] = mine[key] }
            return RecipeConversion.strongest(weights, keeping: touched)
        }
        var recipe = self
        recipe.prefer = merged(prefer, stored.prefer, loaded.prefer)
        guard lanes.count == stored.lanes.count, lanes.count == loaded.lanes.count else { return recipe }
        for lane in lanes.indices {
            recipe.lanes[lane].prefer = merged(lanes[lane].prefer, stored.lanes[lane].prefer, loaded.lanes[lane].prefer)
        }
        return recipe
    }

    /// The formats the only lane keeps out. Nil when its condition asks for anything else, besides languages.
    fileprivate var refusedFormats: Set<String>? {
        guard lanes.count == 1 else { return nil }
        let from = lanes[0].from
        var rest = from
        if from.statedLanguages != nil {
            if from.language.isEmpty { rest.any = [] }
            rest.language = []
        }
        rest.media = []
        rest.not = nil
        guard rest == Condition() else { return nil }
        var refused = Set(from.media.isEmpty ? [] : Self.formats.filter { !from.media.contains($0) })
        if let not = from.not {
            guard !not.media.isEmpty, not == Condition(media: not.media) else { return nil }
            refused.formUnion(not.media)
        }
        return refused
    }

    fileprivate mutating func refuse(_ formats: Set<String>) {
        lanes[0].from.media = []
        lanes[0].from.not = formats.isEmpty ? nil : Condition(media: Self.formats.filter(formats.contains))
    }
}

extension FeedRecipe.Condition {
    /// The languages it asks for: its own list, or several lists, any of them. Nil when it names none.
    fileprivate var statedLanguages: [String]? {
        if !language.isEmpty { return language }
        guard !any.isEmpty, any.allSatisfy({ !$0.language.isEmpty && $0 == FeedRecipe.Condition(language: $0.language) })
        else { return nil }
        return any.flatMap(\.language)
    }
}
