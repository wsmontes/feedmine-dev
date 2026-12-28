import Foundation

/// What a recipe asks about a publication.
public struct RecipeSource: Sendable {
    /// `EditorialSourceKey.catalogIdentity`.
    public let key: String
    public let title: String
    /// The catalogue's path, "countries/brazil".
    public let region: String
    public let media: String
    public let topic: String?
    public let language: String?
    public let nature: String?
    public let activity: String?
    public let tags: [String]
    /// Any of "reference", "specialist" and "distinctive".
    public let styles: Set<String>
    public let quality: Int?
    /// What its country speaks, for a source that does not state its language. Empty: not known.
    public let likelyLanguages: Set<String>

    public init(
        key: String, title: String, region: String, media: String, topic: String? = nil, language: String? = nil,
        nature: String? = nil, activity: String? = nil, tags: [String] = [], styles: Set<String> = [],
        quality: Int? = nil, likelyLanguages: Set<String> = []
    ) {
        self.key = key
        self.title = title
        self.region = region
        self.media = media
        self.topic = topic
        self.language = language
        self.nature = nature
        self.activity = activity
        self.tags = tags
        self.styles = styles
        self.quality = quality
        self.likelyLanguages = likelyLanguages
    }
}

/// What a recipe asks about a story.
public struct RecipeStory: Sendable {
    public let sourceKey: String
    /// The title and the summary, never the name of the source.
    public let text: String
    public let publishedAt: Date
    public let now: Date
    /// Called at most once, and only when the source does not state its language and the answer depends on it.
    public let language: @Sendable () -> String?

    public init(
        sourceKey: String, text: String, publishedAt: Date, now: Date, language: @escaping @Sendable () -> String?
    ) {
        self.sourceKey = sourceKey
        self.text = text
        self.publishedAt = publishedAt
        self.now = now
        self.language = language
    }
}

/// A recipe set against the catalogue: everything the sources alone decide is decided once, here, and a story is
/// only read where they leave a doubt.
public struct CompiledRecipe: Sendable {
    public struct Lane: Sendable {
        /// The name, with "#2", "#3" for the ones that repeat it.
        public let key: String
        public let name: String
        /// A fraction of 1.
        public let share: Double
        /// How much a preference weighs against chance.
        public let strength: Double
        /// What a draw among all the sources of the lane brings on average, in preference.
        public let leaning: Double
        /// False when the reader said how much of a format they want here.
        public let alternatesKinds: Bool
        public let look: FeedLook?
        /// Sources that enter by themselves; only an excluded word still drops one of their stories. A source whose
        /// every story belongs to an earlier lane is in neither this nor `byStory`.
        public let whole: Set<String>
        /// Sources whose stories are judged one by one.
        public let byStory: Set<String>
        /// Those of either that are dedicated to a term of `about`.
        public let dedicated: Set<String>
    }

    public let lanes: [Lane]
    public let look: FeedLook?

    /// A cards-only feed needs no analysis, even when the app normally makes pages.
    public func composes(over app: FeedLook) -> Bool {
        let top = look?.filled(over: app) ?? app
        return lanes.isEmpty ? top.composes : lanes.contains {
            ($0.look?.filledAsLane(over: top) ?? top).composes
        }
    }

    /// Names that no source has, as the recipe writes them.
    public let missingNames: [String]
    /// Addresses the recipe wants and the catalogue does not have, as the recipe writes them. One that is only
    /// refused is left out: nobody should be asked to add it.
    public let unknownSources: [String]
    /// Preferences that no source answers to.
    public let unknownPreferences: [String]

    private let facts: RecipeFacts
    private let words: RecipeTermIndex
    private let rules: [Rule]
    /// The feed's own exclusion, apart from the lanes so that it is judged once and not once for each.
    private let excluded: RecipeTest?
    private let excludedVerdicts: [RecipeVerdict]
    private let excludedWords: Set<Int>

    /// What decides a lane, beside what is shown of it.
    private struct Rule: Sendable {
        let accepted: RecipeTest
        let refused: RecipeTest?
        let refusedWords: Set<Int>
        let verdicts: [RecipeVerdict]
        let weights: RecipeWeights
    }

    /// - Parameter address: writes an address of the recipe as `RecipeSource.key` is written.
    public init(_ recipe: FeedRecipe, sources: [RecipeSource], address: (String) -> String = { $0 }) {
        var seen = Set<String>()
        let sources = sources.filter { seen.insert($0.key).inserted }
        let mentions = RecipeMentions(recipe)
        let facts = RecipeFacts(sources)
        let words = RecipeTermIndex(mentions.about + mentions.excludedWords)
        let lookup = RecipeLookup(mentions, sources: sources, facts: facts, words: words, address: address)
        let excluded = recipe.exclude.matching.map { RecipeTest($0, lookup) }
        let excludedVerdicts = facts.keys.indices.map { source in
            excluded?.verdict(of: source, facts, nil) ?? .no
        }
        let excludedWords = lookup.ids(of: recipe.exclude.words)
        let total = recipe.lanes.reduce(0) { $0 + $1.share }

        var lanes: [Lane] = [], rules: [Rule] = []
        var keys = Set<String>()
        // Lanes that read stories often read those of the same sources, most of the catalogue: one set serves them all.
        var keySets: [[Int]: Set<String>] = [:]
        func keySet(_ sources: [Int]) -> Set<String> {
            if let known = keySets[sources] { return known }
            let set = Set(sources.map { facts.keys[$0] })
            keySets[sources] = set
            return set
        }
        // Sources that lanes so far took whole, by the words those lanes refuse.
        var taken: [Set<Int>: [Bool]] = [:]
        for lane in recipe.lanes {
            let from = lane.languages.isEmpty
                ? lane.from.speaking(recipe.languages)
                : FeedRecipe.Condition(language: lane.languages, all: [lane.from])
            let accepted = RecipeTest(from, lookup)
            let refused = lane.exclude.matching.map { RecipeTest($0, lookup) }
            let refusedWords = excludedWords.union(lookup.ids(of: lane.exclude.words))
            let verdicts = facts.keys.indices.map { source in
                Self.verdict(of: source, accepted, refused, facts, nil)
            }

            // An earlier lane leaves only the stories with a word it refuses, and this one may refuse them too.
            let spent = taken.filter { $0.key.isSubset(of: refusedWords) }.map(\.value)
            var mine = taken[refusedWords] ?? [Bool](repeating: false, count: verdicts.count)
            var whole: [Int] = [], byStory: [Int] = [], dedicated: [Int] = []
            let subjects = lookup.dedicated(to: lane.from.wantedAbout)
            for source in verdicts.indices {
                let verdict = min(verdicts[source], excludedVerdicts[source].opposite)
                if verdict == .no || spent.contains(where: { $0[source] }) { continue }
                if verdict == .yes { whole.append(source) } else { byStory.append(source) }
                if subjects.contains(source) { dedicated.append(source) }
                if verdict == .yes { mine[source] = true }
            }
            taken[refusedWords] = mine

            let prefer = recipe.prefer.merging(lane.prefer, uniquingKeysWith: +).filter { $0.value != 0 }
            let discovery = lane.discovery ?? recipe.discovery ?? 0.5
            let strength = 5 * (1 - discovery) + 0.2
            let weights = RecipeWeights(prefer, facts)
            let leaning = prefer.isEmpty ? 0 : Self.leaning(
                of: [whole, byStory].joined().map { weights.sum(for: $0, facts) }, strength: strength
            )
            var key = lane.name, copy = 1
            while !keys.insert(key).inserted {
                copy += 1
                key = "\(lane.name)#\(copy)"
            }
            lanes.append(Lane(
                key: key, name: lane.name, share: total > 0 ? lane.share / total : 0,
                strength: strength, leaning: leaning,
                alternatesKinds: !prefer.keys.contains { $0.hasPrefix("media:") },
                look: lane.look, whole: keySet(whole), byStory: keySet(byStory), dedicated: keySet(dedicated)
            ))
            rules.append(Rule(
                accepted: accepted, refused: refused, refusedWords: refusedWords, verdicts: verdicts,
                weights: weights
            ))
        }

        self.lanes = lanes
        self.look = recipe.look
        self.rules = rules
        self.facts = facts
        self.words = words
        self.excluded = excluded
        self.excludedVerdicts = excludedVerdicts
        self.excludedWords = excludedWords
        missingNames = lookup.missingNames
        unknownSources = lookup.unknownSources
        let preferences = recipe.lanes.reduce(into: Set(recipe.prefer.filter { $0.value != 0 }.keys)) {
            $0.formUnion($1.prefer.filter { $0.value != 0 }.keys)
        }
        unknownPreferences = preferences.filter { !facts.answers(to: $0) }.sorted()
    }

    /// The first lane that takes the story.
    public func lane(of story: RecipeStory) -> Int? {
        guard let source = facts.index[story.sourceKey], excludedVerdicts[source] != .yes else { return nil }
        let reading = RecipeReading(story, words)
        let lane = rules.firstIndex { rule in
            switch rule.verdicts[source] {
            case .no: return false
            case .yes: break
            case .depends:
                guard Self.verdict(of: source, rule.accepted, rule.refused, facts, reading) == .yes else { return false }
            }
            return rule.refusedWords.isEmpty || !reading.mentions(rule.refusedWords)
        }
        // Asked last, and once: what the feed refuses no other lane would take.
        guard lane != nil, excludedVerdicts[source] == .depends else { return lane }
        return excluded?.verdict(of: source, facts, reading) == .yes ? nil : lane
    }

    /// The weights of the feed and of the lane that the source answers to, added up.
    public func preference(of sourceKey: String, in lane: Int) -> Double {
        facts.index[sourceKey].map { rules[lane].weights.sum(for: $0, facts) } ?? 0
    }

    /// The average preference of what is drawn, when the odds of each source are e to `strength` times its own.
    public static func leaning(of preferences: [Double], strength: Double) -> Double {
        var sum = 0.0, odds = 0.0
        for preference in preferences {
            let mine = exp(strength * preference)
            sum += mine * preference
            odds += mine
        }
        return odds > 0 ? sum / odds : 0
    }

    /// The luck of one of `count` sources that are preferred as much, best first. Picking the highest sum of a weight and
    /// this is a draw with odds of e to the weight. Equals share the luck out evenly instead of each trying its own, so
    /// that even a few picks lean as much as the preferences say.
    ///
    /// - Parameter start: a number between 0 and 1 for all of them, by chance.
    public static func luck(_ index: Int, of count: Int, start: Double) -> Double {
        -log(-log1p(-(Double(index) + min(max(start, 0x1p-30), 1 - 0x1p-30)) / Double(count)))
    }

    private static func verdict(
        of source: Int, _ accepted: RecipeTest, _ refused: RecipeTest?, _ facts: RecipeFacts,
        _ story: RecipeReading?
    ) -> RecipeVerdict {
        let verdict = accepted.verdict(of: source, facts, story)
        guard verdict != .no, let refused else { return verdict }
        return min(verdict, refused.verdict(of: source, facts, story).opposite)
    }
}

// MARK: - The sources

/// One fact of every source. The catalogue has few different values, so a rule is worked out once for each value.
private struct RecipeColumn<Value: Hashable & Sendable>: Sendable {
    private(set) var values: [Value] = []
    private var ids: [Int32] = []

    init(_ facts: some Collection<Value>) {
        var known: [Value: Int32] = [:]
        ids.reserveCapacity(facts.count)
        for value in facts {
            if let id = known[value] {
                ids.append(id)
            } else {
                known[value] = Int32(values.count)
                ids.append(Int32(values.count))
                values.append(value)
            }
        }
    }

    func value<Answer>(_ answers: [Answer], of source: Int) -> Answer { answers[Int(ids[source])] }
}

/// The fields of a condition that hold one value for each source.
private enum RecipeField: String, CaseIterable, Sendable {
    case topic, region, media, nature, activity

    func value(of source: RecipeSource) -> String {
        switch self {
        case .topic: source.topic ?? ""
        case .region: source.region
        case .media: source.media
        case .nature: source.nature ?? ""
        case .activity: source.activity ?? "unknown"
        }
    }

    /// A topic holds its subtopics and a region what is inside it; "global" is all that is not in a country.
    func matches(_ value: String, _ wanted: String) -> Bool {
        let value = value.lowercased()
        return switch self {
        case .region where wanted == "global": !value.hasPrefix("countries/")
        case .topic, .region: value == wanted || value.hasPrefix(wanted + "/")
        case .media, .nature, .activity: value == wanted
        }
    }
}

private struct RecipeSpeech: Hashable, Sendable {
    let stated: String?
    let likely: Set<String>
}

private struct RecipeFacts: Sendable {
    let keys: [String]
    let index: [String: Int]
    let columns: [RecipeField: RecipeColumn<String>]
    let speech: RecipeColumn<RecipeSpeech>
    let styles: RecipeColumn<Set<String>>
    let quality: [Int?]

    init(_ sources: [RecipeSource]) {
        keys = sources.map(\.key)
        index = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, $0) })
        columns = Dictionary(uniqueKeysWithValues: RecipeField.allCases.map { field in
            (field, RecipeColumn(sources.map(field.value)))
        })
        speech = RecipeColumn(sources.map {
            let stated = $0.language.flatMap(RecipeTest.code)
            return RecipeSpeech(stated: stated, likely: stated == nil ? $0.likelyLanguages : [])
        })
        styles = RecipeColumn(sources.map(\.styles))
        quality = sources.map(\.quality)
    }

    func answers(to preference: String) -> Bool {
        guard let (kind, wanted) = Self.parts(of: preference) else { return false }
        if kind == "editorial" { return styles.values.contains { $0.contains(wanted) } }
        guard let field = RecipeField(rawValue: kind) else { return false }
        return columns[field]!.values.contains { field.matches($0, wanted) }
    }

    /// "media:video" is the kind and the value.
    static func parts(of preference: String) -> (kind: String, value: String)? {
        guard let colon = preference.firstIndex(of: ":") else { return nil }
        return (String(preference[..<colon]), String(preference[preference.index(after: colon)...]))
    }
}

private struct RecipeWeights: Sendable {
    private let columns: [(column: RecipeColumn<String>, weights: [Double])]
    private let styles: [Double]

    init(_ prefer: [String: Double], _ facts: RecipeFacts) {
        // In a fixed order, so that a sum of fractions is always the same number.
        let wanted = prefer.sorted { $0.key < $1.key }.compactMap { key, weight in
            RecipeFacts.parts(of: key).map { (kind: $0.kind, value: $0.value, weight: weight) }
        }
        columns = RecipeField.allCases.compactMap { field in
            let mine = wanted.filter { $0.kind == field.rawValue }
            guard !mine.isEmpty, let column = facts.columns[field] else { return nil }
            return (column, column.values.map { value in
                mine.reduce(0) { $0 + (field.matches(value, $1.value) ? $1.weight : 0) }
            })
        }
        styles = facts.styles.values.map { styles in
            wanted.reduce(0) { $0 + ($1.kind == "editorial" && styles.contains($1.value) ? $1.weight : 0) }
        }
    }

    func sum(for source: Int, _ facts: RecipeFacts) -> Double {
        columns.reduce(facts.styles.value(styles, of: source)) { $0 + $1.column.value($1.weights, of: source) }
    }
}

// MARK: - What the recipe names

/// Everything a recipe looks up in the catalogue, gathered so that the catalogue is read once.
private struct RecipeMentions {
    var names: [String] = []
    var tags: [String] = []
    var about: [String] = []
    var addresses: [(text: String, isWanted: Bool)] = []
    let excludedWords: [String]

    init(_ recipe: FeedRecipe) {
        excludedWords = recipe.exclude.words + recipe.lanes.flatMap(\.exclude.words)
        for lane in recipe.lanes {
            add(lane.from, isWanted: true)
            if let matching = lane.exclude.matching { add(matching, isWanted: false) }
        }
        if let matching = recipe.exclude.matching { add(matching, isWanted: false) }
    }

    private mutating func add(_ condition: FeedRecipe.Condition, isWanted: Bool) {
        names += condition.names
        tags += condition.tags
        about += condition.about
        addresses += condition.sources.map { ($0, isWanted) }
        for part in condition.all + condition.any { add(part, isWanted: isWanted) }
        if let not = condition.not { add(not, isWanted: !isWanted) }
    }
}

private final class RecipeLookup {
    let facts: RecipeFacts
    let missingNames: [String]
    let unknownSources: [String]
    private let address: [String: String]
    private let named: [String: [Int]]
    private let tagged: [String: [Int]]
    /// Equal lists of names or tags share their marks.
    private var marksOfNames: [[String]: [Bool]] = [:]
    private var marksOfTags: [[String]: [Bool]] = [:]
    private let dedicated: [Int: Set<Int>]
    /// By the term as the recipe writes it.
    private let termIDs: [String: Int]

    init(
        _ mentions: RecipeMentions, sources: [RecipeSource], facts: RecipeFacts, words: RecipeTermIndex,
        address: (String) -> String
    ) {
        self.facts = facts
        var addresses: [String: String] = [:]
        for mention in mentions.addresses where addresses[mention.text] == nil {
            addresses[mention.text] = address(mention.text)
        }
        self.address = addresses
        var seen = Set<String>()
        unknownSources = mentions.addresses.compactMap { text, isWanted in
            guard isWanted, let key = addresses[text], facts.index[key] == nil else { return nil }
            return seen.insert(key).inserted ? text : nil
        }

        let ids = Dictionary(uniqueKeysWithValues: words.terms.enumerated().map { ($1, $0) })
        var termIDs: [String: Int] = [:]
        for term in mentions.about + mentions.excludedWords where termIDs[term] == nil {
            termIDs[term] = ids[RecipeWords.normalized(term)]
        }
        self.termIDs = termIDs
        let names = Set(mentions.names.map(RecipeWords.normalized))
        let tags = Set(mentions.tags.map(RecipeWords.normalized))
        let about = Set(mentions.about.compactMap { termIDs[$0] })
        var named: [String: [Int]] = [:], tagged: [String: [Int]] = [:], dedicated: [Int: Set<Int>] = [:]
        for (index, source) in sources.enumerated() {
            if !names.isEmpty || !about.isEmpty {
                let title = RecipeWords.normalized(source.title)
                if !names.isEmpty {
                    for name in RecipeWords.names(ofTitle: title) where names.contains(name) {
                        named[name, default: []].append(index)
                    }
                }
                if !about.isEmpty {
                    let found = words.found(in: title).filter(about.contains)
                    // Many titles have no term, so their tags are left alone.
                    let subjects = found.isEmpty ? [] : Set(source.tags.map(RecipeWords.normalized))
                    for id in found where title == words.terms[id] || subjects.contains(words.terms[id]) {
                        dedicated[id, default: []].insert(index)
                    }
                }
            }
            if !tags.isEmpty {
                for tag in source.tags {
                    let tag = RecipeWords.normalized(tag)
                    if tags.contains(tag) { tagged[tag, default: []].append(index) }
                }
            }
        }
        self.named = named
        self.tagged = tagged
        self.dedicated = dedicated
        var said = Set<String>()
        missingNames = mentions.names.filter {
            let name = RecipeWords.normalized($0)
            return named[name] == nil && said.insert(name).inserted
        }
    }

    func ids(of terms: [String]) -> Set<Int> { Set(terms.compactMap { termIDs[$0] }) }

    func dedicated(to terms: [String]) -> Set<Int> {
        ids(of: terms).reduce(into: []) { $0.formUnion(dedicated[$1] ?? []) }
    }

    func named(_ names: [String]) -> [Bool] { marks(names, named, &marksOfNames) }

    func tagged(_ tags: [String]) -> [Bool] { marks(tags, tagged, &marksOfTags) }

    func addressed(_ addresses: [String]) -> [Bool] {
        marks(addresses.compactMap { address[$0].flatMap { facts.index[$0] } })
    }

    private func marks(
        _ texts: [String], _ sources: [String: [Int]], _ known: inout [[String]: [Bool]]
    ) -> [Bool] {
        let texts = Set(texts.map(RecipeWords.normalized)).sorted()
        if let marks = known[texts] { return marks }
        let marks = marks(texts.flatMap { sources[$0] ?? [] })
        known[texts] = marks
        return marks
    }

    private func marks(_ sources: [Int]) -> [Bool] {
        var marks = [Bool](repeating: false, count: facts.keys.count)
        for source in sources { marks[source] = true }
        return marks
    }
}

extension FeedRecipe.Condition {
    /// The condition with the feed's languages, which a `language` of its own replaces: that is how a French lane is
    /// written inside an English feed. In an `any`, only the parts that say a language leave the feed's.
    func speaking(_ languages: [String]) -> Self {
        guard !languages.isEmpty, language.isEmpty else { return self }
        var condition = self
        if all.contains(where: \.saysLanguage) {
            condition.all = all.map { $0.saysLanguage ? $0.speaking(languages) : $0 }
        } else if any.contains(where: \.saysLanguage) {
            condition.any = any.map { $0.speaking(languages) }
        } else {
            condition.language = languages
        }
        return condition
    }

    /// Refusing a language chooses none.
    var saysLanguage: Bool { !language.isEmpty || (all + any).contains(where: \.saysLanguage) }

    /// The terms that bring stories in, and not those under a `not`.
    fileprivate var wantedAbout: [String] { about + (all + any).flatMap(\.wantedAbout) }
}

// MARK: - The conditions

private enum RecipeVerdict: UInt8, Comparable, Sendable {
    case no, depends, yes

    static func < (first: Self, second: Self) -> Bool { first.rawValue < second.rawValue }

    var opposite: Self {
        switch self {
        case .no: .yes
        case .depends: .depends
        case .yes: .no
        }
    }
}

/// A story being judged: its text is read and its language asked at most once, and only if something needs them.
private final class RecipeReading {
    let story: RecipeStory
    private let words: RecipeTermIndex
    private var found: [Int]?
    private var language: String??

    init(_ story: RecipeStory, _ words: RecipeTermIndex) {
        self.story = story
        self.words = words
    }

    func mentions(_ terms: Set<Int>) -> Bool {
        let found = found ?? words.found(in: RecipeWords.normalized(story.text))
        self.found = found
        return found.contains(where: terms.contains)
    }

    func spoken() -> String? {
        if let language { return language }
        let answer = story.language().flatMap(RecipeTest.code)
        language = .some(answer)
        return answer
    }
}

/// A condition with its values already looked up. A class because it is asked millions of times, and copying a struct of
/// arrays each time costs more than the answer.
private final class RecipeTest: Sendable {
    private enum Speech: Sendable {
        case no, yes
        /// The story says, or else its country.
        case story(countryFits: Bool)
    }

    private let columns: [(column: RecipeColumn<String>, accepted: [Bool])]
    /// The sources with one of the names, one of the tags, one of the addresses.
    private let members: [[Bool]]
    private let minQuality: Int?
    private let languages: Set<String>
    private let speech: [Speech]?
    private let about: (terms: Set<Int>, dedicated: Set<Int>)?
    private let maxAge: TimeInterval?
    private let all: [RecipeTest]
    private let any: [RecipeTest]
    /// None or one.
    private let not: [RecipeTest]

    init(_ condition: FeedRecipe.Condition, _ lookup: RecipeLookup) {
        let facts = lookup.facts
        let fields: [(RecipeField, [String])] = [
            (.topic, condition.topic), (.region, condition.region), (.media, condition.media),
            (.nature, condition.nature), (.activity, condition.activity),
        ]
        columns = fields.filter { !$0.1.isEmpty }.map { field, wanted in
            let column = facts.columns[field]!
            return (column, column.values.map { value in wanted.contains { field.matches(value, $0) } })
        }
        var members: [[Bool]] = []
        if !condition.names.isEmpty { members.append(lookup.named(condition.names)) }
        if !condition.tags.isEmpty { members.append(lookup.tagged(condition.tags)) }
        if !condition.sources.isEmpty { members.append(lookup.addressed(condition.sources)) }
        self.members = members
        minQuality = condition.minQuality
        let languages = Set(condition.language.compactMap(Self.code))
        self.languages = languages
        speech = condition.language.isEmpty ? nil : facts.speech.values.map { speech in
            if let stated = speech.stated { return languages.contains(stated) ? .yes : .no }
            let fits = speech.likely.contains { Self.code($0).map(languages.contains) == true }
            return fits || speech.likely.isEmpty ? .story(countryFits: fits) : .no
        }
        about = condition.about.isEmpty
            ? nil : (lookup.ids(of: condition.about), lookup.dedicated(to: condition.about))
        maxAge = condition.maxAgeHours.map { Double($0) * 3600 }
        all = condition.all.map { RecipeTest($0, lookup) }
        any = condition.any.map { RecipeTest($0, lookup) }
        not = condition.not.map { [RecipeTest($0, lookup)] } ?? []
    }

    /// Without a story, `depends` where only one could tell. With it, always yes or no.
    func verdict(of source: Int, _ facts: RecipeFacts, _ story: RecipeReading?) -> RecipeVerdict {
        for (column, accepted) in columns where !column.value(accepted, of: source) { return .no }
        for marks in members where !marks[source] { return .no }
        if let minQuality, (facts.quality[source] ?? -1) < minQuality { return .no }

        // What needs the story's text or language comes last, for it costs more.
        var verdict = RecipeVerdict.yes
        if let maxAge {
            if let story = story?.story {
                if story.now.timeIntervalSince(story.publishedAt) > maxAge { return .no }
            } else {
                verdict = .depends
            }
        }
        for test in all {
            verdict = min(verdict, test.verdict(of: source, facts, story))
            if verdict == .no { return .no }
        }
        for test in not {
            verdict = min(verdict, test.verdict(of: source, facts, story).opposite)
            if verdict == .no { return .no }
        }
        if !any.isEmpty {
            var best = RecipeVerdict.no
            for test in any where best != .yes { best = max(best, test.verdict(of: source, facts, story)) }
            verdict = min(verdict, best)
            if verdict == .no { return .no }
        }
        if let about, !about.dedicated.contains(source) {
            if story == nil {
                verdict = .depends
            } else if story?.mentions(about.terms) != true {
                return .no
            }
        }
        if let speech {
            switch facts.speech.value(speech, of: source) {
            case .no: return .no
            case .yes: break
            case .story(let countryFits):
                if story == nil {
                    verdict = .depends
                } else if let spoken = story?.spoken() {
                    if !languages.contains(spoken) { return .no }
                } else if !countryFits {
                    return .no
                }
            }
        }
        return verdict
    }

    /// Two letters where the catalogue may write "pt-BR", and today's code for the ones ISO 639 replaced.
    /// Nil where the language is not known, also when that is written as "und".
    static func code(_ language: String) -> String? {
        let code = language.lowercased().prefix { $0 != "-" && $0 != "_" }
        return switch code {
        case "", "und": nil
        case "in": "id"
        case "iw": "he"
        case "ji": "yi"
        case "mo": "ro"
        case "tl": "fil"
        case "nb", "nn": "no"
        default: String(code)
        }
    }
}
