import Foundation

/// The complete algorithm of one feed, as the reader sees, edits and shares it. What each field means is
/// written once, in the descriptions of `recipe-1.schema.json`.
public struct FeedRecipe: Hashable, Sendable {
    public static let format = "feedmine.recipe"
    public static let version = 1

    public var name: String
    /// Empty: every language.
    public var languages: [String]
    /// In order of priority: a story that fits two lanes belongs to the first.
    public var lanes: [Lane]
    /// "kind:value" to a weight from -3 to 3.
    public var prefer: [String: Double]
    /// Nil: 0.5.
    public var discovery: Double?
    public var exclude: Exclusion
    /// Nil: the app's.
    public var look: FeedLook? { didSet { look = look.unless(FeedLook()) } }

    public init(
        name: String, languages: [String] = [], lanes: [Lane], prefer: [String: Double] = [:],
        discovery: Double? = nil, exclude: Exclusion = Exclusion(), look: FeedLook? = nil
    ) {
        self.name = name
        self.languages = languages
        self.lanes = lanes
        self.prefer = prefer
        self.discovery = discovery
        self.exclude = exclude
        self.look = look.unless(FeedLook())
    }

    public struct Lane: Hashable, Sendable {
        public var name: String
        /// Relative to the other lanes; the shares need not add up to 100.
        public var share: Double
        public var from: Condition
        /// Empty: the feed's.
        public var languages: [String]
        /// Added to the feed's.
        public var exclude: Exclusion
        /// Added to the feed's.
        public var prefer: [String: Double]
        /// Nil: the feed's.
        public var discovery: Double?
        /// What it says replaces the feed's. Nil: the feed's.
        public var look: FeedLook? { didSet { look = look.unless(FeedLook()) } }

        public init(
            name: String, share: Double, from: Condition = Condition(), languages: [String] = [],
            exclude: Exclusion = Exclusion(), prefer: [String: Double] = [:], discovery: Double? = nil,
            look: FeedLook? = nil
        ) {
            self.name = name
            self.share = share
            self.from = from
            self.languages = languages
            self.exclude = exclude
            self.prefer = prefer
            self.discovery = discovery
            self.look = look.unless(FeedLook())
        }
    }

    public struct Exclusion: Hashable, Sendable {
        /// Nil drops nothing; an empty condition drops everything.
        public var matching: Condition?
        public var words: [String]

        public init(matching: Condition? = nil, words: [String] = []) {
            self.matching = matching
            self.words = words
        }
    }

    /// Values in one list mean any of them; several fields mean all of them. With no field it accepts everything.
    public struct Condition: Hashable, Sendable {
        public var names: [String]
        public var topic: [String]
        public var tags: [String]
        public var region: [String]
        public var language: [String]
        public var media: [String]
        public var nature: [String]
        public var activity: [String]
        public var sources: [String]
        public var about: [String]
        public var minQuality: Int?
        public var maxAgeHours: Int?
        public var all: [Condition]
        public var any: [Condition]
        /// A struct cannot hold itself, so the one condition is kept in an array.
        private var negated: [Condition]
        public var not: Condition? {
            get { negated.first }
            set { negated = newValue.map { [$0] } ?? [] }
        }

        public init(
            names: [String] = [], topic: [String] = [], tags: [String] = [], region: [String] = [],
            language: [String] = [], media: [String] = [], nature: [String] = [], activity: [String] = [],
            sources: [String] = [], about: [String] = [], minQuality: Int? = nil, maxAgeHours: Int? = nil,
            all: [Condition] = [], any: [Condition] = [], not: Condition? = nil
        ) {
            self.names = names
            self.topic = topic
            self.tags = tags
            self.region = region
            self.language = language
            self.media = media
            self.nature = nature
            self.activity = activity
            self.sources = sources
            self.about = about
            self.minQuality = minQuality
            self.maxAgeHours = maxAgeHours
            self.all = all
            self.any = any
            self.negated = not.map { [$0] } ?? []
        }
    }
}

/// One thing wrong with a recipe. Read by a person, who may paste it back to the AI that wrote the recipe.
public struct RecipeProblem: Error, Hashable, Sendable {
    /// As in `lanes[0].from.topic[1]`. Empty when it is about the file as a whole.
    public let path: String
    public let message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

public struct RecipeProblems: Error, Sendable {
    /// What went wrong as a whole, for the app to say it in the reader's language.
    public enum Kind: String, CaseIterable, Sendable {
        /// The text has no recipe in it.
        case noRecipe
        /// The recipe stops before its end.
        case cutAnswer
        /// Made for a version of the format this app does not know.
        case newerVersion
        /// More than 1 MB.
        case tooLarge
        /// There is a recipe, but it is not JSON: a comment, a comma too many.
        case brokenJSON
        /// The JSON is good and `all` says which of its fields are not.
        case invalidFields
    }

    public let kind: Kind
    public let all: [RecipeProblem]
    /// How many more there are than `all` lists.
    public let notShown: Int

    public init(all: [RecipeProblem], kind: Kind = .invalidFields, notShown: Int = 0) {
        self.all = all
        self.kind = kind
        self.notShown = notShown
    }

    /// One problem per line.
    public var text: String {
        var lines = all.map { $0.path.isEmpty ? $0.message : "\($0.path): \($0.message)" }
        if notShown > 0 { lines.append("and \(notShown) more problem\(notShown == 1 ? "" : "s"), not shown") }
        return lines.joined(separator: "\n")
    }
}
