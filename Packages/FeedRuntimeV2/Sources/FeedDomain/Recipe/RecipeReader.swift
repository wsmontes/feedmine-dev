import Foundation

/// Reads a recipe and says everything that is wrong with it.
///
/// The JSON is walked by hand because `Codable` ignores unknown fields and stops at the first error, and a rule
/// that is ignored in silence is the one thing a recipe must never have. `scripts/recipe_check.py` applies the
/// same rules with the schema alone.
public enum RecipeReader {
    static let maximumBytes = 1 << 20
    static let maximumLanes = 50
    static let maximumAddresses = 500
    /// In the whole recipe. Each one is asked of every source of the catalogue.
    static let maximumConditions = 300
    static let maximumDepth = 5
    /// Beyond this nobody reads the report, and a hostile file could make it as long as it likes.
    static let maximumProblems = 100

    /// - Parameter isStored: the recipe is already the reader's own. A topic or region that has since left the
    ///   catalogue is then kept, and its lane is empty, rather than losing the whole feed.
    /// - Throws: `RecipeProblems`.
    public static func read(_ data: Data, vocabulary: RecipeVocabulary, isStored: Bool = false) throws -> FeedRecipe {
        // What the app wrote itself may have grown past the limit by its line breaks, and must still open.
        guard isStored || data.count <= maximumBytes else {
            throw RecipeProblems(all: [RecipeProblem(path: "", message: "the file is larger than 1 MB")], kind: .tooLarge)
        }
        // The parser would also take UTF-16, where looking for repeated keys byte by byte finds nothing.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw RecipeProblems(all: [RecipeProblem(path: "", message: "the file is not UTF-8 text")], kind: .brokenJSON)
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            let detail = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String
            let message = "this is not valid JSON" + (detail.map { ". \($0)" } ?? "")
            throw RecipeProblems(all: [RecipeProblem(path: "", message: message)], kind: .brokenJSON)
        }
        guard let object = parsed as? NSDictionary else {
            throw RecipeProblems(all: [RecipeProblem(path: "", message: "a recipe is one JSON object, { }")], kind: .brokenJSON)
        }
        // A newer format may hold anything, so nothing else in it is judged.
        if let version = number(object["version"]), version >= Double(FeedRecipe.version + 1) {
            throw RecipeProblems(all: [
                RecipeProblem(path: "version", message: "this recipe is from a newer version of FeedMine"),
            ], kind: .newerVersion)
        }
        var walk = RecipeWalk(vocabulary: vocabulary, isStored: isStored)
        let repeated = RecipeRepeatedKeys.paths(in: data, most: maximumProblems)
        for path in repeated.first { walk.say(path, "written twice") }
        walk.notShown += repeated.count - repeated.first.count
        let recipe = walk.recipe(object)
        guard walk.problems.isEmpty else { throw RecipeProblems(all: walk.problems, notShown: walk.notShown) }
        return recipe
    }

    /// JSON tells true from 1, `NSNumber` does not.
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    static func flag(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func join(_ path: String, _ key: String) -> String {
        path.isEmpty ? shortened(key) : "\(path).\(shortened(key))"
    }

    static func quoted(_ value: String) -> String { "\"\(shortened(value))\"" }

    /// Sorted, so that the same file always gives the same report.
    static func keys(_ object: NSDictionary) -> [String] {
        object.allKeys.compactMap { $0 as? String }.sorted()
    }
}

/// What it returns is only good when `problems` is empty.
///
/// Objects stay `NSDictionary`: turning one into a Swift dictionary stops the app when two keys differ only in how
/// an accent is encoded.
///
/// The look of a feed or lane is read in LookReader.swift.
struct RecipeWalk {
    let vocabulary: RecipeVocabulary
    let isStored: Bool
    private(set) var problems: [RecipeProblem] = []
    /// Found after `problems` was full.
    var notShown = 0
    private var addresses = 0
    private var saidTooManyAddresses = false
    private var conditions = 0
    /// The names of the forms the feed itself declares, which its lanes may use too.
    private(set) var formsOfTheFeed: Set<String> = []

    init(vocabulary: RecipeVocabulary, isStored: Bool) {
        self.vocabulary = vocabulary
        self.isStored = isStored
    }

    // MARK: - The document

    mutating func recipe(_ object: NSDictionary) -> FeedRecipe {
        if let format = object["format"] {
            if format as? String != FeedRecipe.format { say("format", "must be \"\(FeedRecipe.format)\"") }
        } else {
            say("format", "missing; it must be \"\(FeedRecipe.format)\"")
        }
        if let version = object["version"] {
            if RecipeReader.number(version) != Double(FeedRecipe.version) {
                say("version", "must be the number \(FeedRecipe.version)")
            }
        } else {
            say("version", "missing; it must be \(FeedRecipe.version)")
        }
        formsOfTheFeed = Set(((object["look"] as? NSDictionary)?["custom"] as? NSDictionary).map(keys) ?? [])
        let name = name(object, "", most: 80)
        let languages = values(object, "languages", "", .language, most: 30)
        let lanes = items(object, "lanes", "", most: RecipeReader.maximumLanes, isRequired: true)
            .map { lane($0.value, $0.path) }
        let recipe = FeedRecipe(
            name: name, languages: languages, lanes: lanes, prefer: prefer(object, ""),
            discovery: number(object, "discovery", "", 0...1), exclude: exclude(object, ""),
            look: look(object, "", isLane: false)
        )
        checkFields(object, "", ["format", "version", "name", "languages", "lanes", "prefer", "discovery", "exclude", "look"])
        return recipe
    }

    private mutating func lane(_ value: Any, _ path: String) -> FeedRecipe.Lane {
        var lane = FeedRecipe.Lane(name: "", share: 0)
        guard let object = object(value, path) else { return lane }
        lane.name = name(object, path, most: 60)
        let sharePath = join(path, "share")
        if let value = object["share"] {
            if let share = RecipeReader.number(value) {
                lane.share = share
                if !(share > 0 && share <= 1000) { say(sharePath, "must be more than 0 and at most 1000") }
            } else {
                say(sharePath, "must be a number")
            }
        } else {
            say(sharePath, "missing; it is the size of the lane, a number")
        }
        if let from = object["from"] {
            lane.from = condition(from, join(path, "from"), level: 1)
        } else {
            say(join(path, "from"), "missing; use {} to accept everything")
        }
        lane.languages = values(object, "languages", path, .language, most: 30)
        lane.exclude = exclude(object, path)
        lane.prefer = prefer(object, path)
        lane.discovery = number(object, "discovery", path, 0...1)
        lane.look = look(object, path, isLane: true)
        checkFields(object, path, ["name", "share", "from", "languages", "exclude", "prefer", "discovery", "look"])
        return lane
    }

    private mutating func condition(_ value: Any, _ path: String, level: Int) -> FeedRecipe.Condition {
        var condition = FeedRecipe.Condition()
        guard let object = object(value, path), mayRead(path, level: level) else { return condition }
        condition.names = texts(object, "names", path, most: 200, longest: 120)
        condition.topic = values(object, "topic", path, .topic, most: 50)
        condition.tags = texts(object, "tags", path, most: 50, longest: 80)
        condition.region = values(object, "region", path, .region, most: 50)
        condition.language = values(object, "language", path, .language, most: 50)
        condition.media = values(object, "media", path, .media, most: 50)
        condition.nature = values(object, "nature", path, .nature, most: 50)
        condition.activity = values(object, "activity", path, .activity, most: 50)
        condition.minQuality = integer(object, "minQuality", path, 0...100)
        condition.sources = sources(object, path)
        condition.about = texts(object, "about", path, most: 200, longest: 80)
        condition.maxAgeHours = integer(object, "maxAgeHours", path, 1...8760)
        // `not` before the lists: the addresses and conditions are counted in the order of recipe_check.py.
        condition.not = object["not"].map { self.condition($0, join(path, "not"), level: level + 1) }
        condition.all = items(object, "all", path, most: 20).map { self.condition($0.value, $0.path, level: level + 1) }
        condition.any = items(object, "any", path, most: 20).map { self.condition($0.value, $0.path, level: level + 1) }
        checkFields(object, path, [
            "names", "topic", "tags", "region", "language", "media", "nature", "activity", "minQuality", "sources",
            "about", "maxAgeHours", "all", "any", "not",
        ])
        return condition
    }

    /// Whether one more condition is within the limits, which are the same for sources and for the look.
    mutating func mayRead(_ path: String, level: Int) -> Bool {
        guard level <= RecipeReader.maximumDepth else {
            say(path, "conditions nest more than \(RecipeReader.maximumDepth) levels")
            return false
        }
        conditions += 1
        if conditions == RecipeReader.maximumConditions + 1 {
            say(path, "more than \(RecipeReader.maximumConditions) conditions in the recipe")
        }
        return conditions <= RecipeReader.maximumConditions
    }

    private mutating func exclude(_ owner: NSDictionary, _ path: String) -> FeedRecipe.Exclusion {
        let path = join(path, "exclude")
        guard let value = owner["exclude"], let object = object(value, path) else { return FeedRecipe.Exclusion() }
        if object.count == 0 { say(path, "is empty; leave it out, or give it \"matching\" or \"words\"") }
        let matching = object["matching"].map { condition($0, join(path, "matching"), level: 1) }
        let words = texts(object, "words", path, most: 200, longest: 80)
        checkFields(object, path, ["matching", "words"])
        return FeedRecipe.Exclusion(matching: matching, words: words)
    }

    private mutating func prefer(_ owner: NSDictionary, _ path: String) -> [String: Double] {
        let path = join(path, "prefer")
        guard let value = owner["prefer"], let object = object(value, path) else { return [:] }
        if object.count > 100 { say(path, "has \(object.count) entries; the most is 100") }
        let vocabulary = vocabulary
        var weights: [String: Double] = [:]
        for key in keys(object) {
            let place = join(path, key)
            guard vocabulary.accepts(preference: key) else {
                say(place, Self.preferenceAdvice(key, vocabulary))
                continue
            }
            // No weight and a weight of zero are the same recipe.
            if let weight = number(object, key, path, -3...3), weight != 0 { weights[key] = weight }
        }
        return weights
    }

    private mutating func sources(_ owner: NSDictionary, _ path: String) -> [String] {
        let place = join(path, "sources")
        let count = (owner["sources"] as? NSArray)?.count ?? 0
        addresses += count
        if addresses > RecipeReader.maximumAddresses, !saidTooManyAddresses {
            saidTooManyAddresses = true
            // A list that is too long by itself says so already.
            if count <= RecipeReader.maximumAddresses {
                say(place, "more than \(RecipeReader.maximumAddresses) addresses in the recipe")
            }
        }
        return texts(owner, "sources", path, most: RecipeReader.maximumAddresses) {
            RecipeVocabulary.matches($0, Self.address)
        } advice: {
            "\(quoted($0)) is not a complete http:// or https:// address"
        }
    }

    /// With a host and no spaces. The same expression is in recipe_check.py.
    private static let address = ##"^https?://([^\s\x00-\x20/?#@]*@)?(\[[0-9A-Fa-f:.]+\]|[^\s\x00-\x20/?#@:\[\]<>"%{}|\\^`]+)(:[0-9]*)?([/?#][^\s\x00-\x20]*)?$"##

    // MARK: - Fields

    private mutating func name(_ owner: NSDictionary, _ path: String, most: Int) -> String {
        if owner["name"] == nil { say(join(path, "name"), "missing") }
        return text(owner, "name", path, most: most) ?? ""
    }

    mutating func text(_ owner: NSDictionary, _ key: String, _ path: String, most: Int) -> String? {
        guard let value = owner[key] else { return nil }
        guard let text = value as? String else {
            say(join(path, key), "must be text")
            return nil
        }
        if !(1...most).contains(text.unicodeScalars.count) { say(join(path, key), "must have 1 to \(most) characters") }
        return text
    }

    mutating func number(
        _ owner: NSDictionary, _ key: String, _ path: String, _ range: ClosedRange<Int>
    ) -> Double? {
        guard let value = owner[key] else { return nil }
        guard let number = RecipeReader.number(value),
              number >= Double(range.lowerBound), number <= Double(range.upperBound) else {
            say(join(path, key), "must be a number from \(range.lowerBound) to \(range.upperBound)")
            return nil
        }
        return number
    }

    mutating func integer(
        _ owner: NSDictionary, _ key: String, _ path: String, _ range: ClosedRange<Int>
    ) -> Int? {
        guard let value = owner[key] else { return nil }
        guard let number = RecipeReader.number(value), let whole = Int(exactly: number), range.contains(whole) else {
            say(join(path, key), "must be a whole number from \(range.lowerBound) to \(range.upperBound)")
            return nil
        }
        return whole
    }

    /// Free text.
    mutating func texts(
        _ owner: NSDictionary, _ key: String, _ path: String, most: Int, longest: Int
    ) -> [String] {
        texts(owner, key, path, most: most) {
            (2...longest).contains($0.unicodeScalars.count)
        } advice: {
            "\(quoted($0)) must have 2 to \(longest) characters"
        }
    }

    /// Values from the schema.
    mutating func values(
        _ owner: NSDictionary, _ key: String, _ path: String, _ field: RecipeVocabulary.Field, most: Int
    ) -> [String] {
        // Only these two follow the catalogue; the others are part of the format.
        let mayBeGone = isStored && (field == .topic || field == .region)
        return texts(owner, key, path, most: most) { [vocabulary] in
            mayBeGone || vocabulary.accepts($0, for: field)
        } advice: { [vocabulary] in
            Self.advice($0, field, vocabulary)
        }
    }

    /// - Parameter advice: what to say of a value that is not accepted. Costly, so only asked for what is shown.
    mutating func texts(
        _ owner: NSDictionary, _ key: String, _ path: String, most: Int, isRequired: Bool = false,
        accepts: (String) -> Bool, advice: (String) -> String
    ) -> [String] {
        var values: [String] = []
        // Bytes, not `String`: Swift takes two encodings of an accent for one text, the schema does not.
        var seen: Set<[UInt8]> = []
        var saidRepeated = false
        for item in items(owner, key, path, most: most, isRequired: isRequired) {
            guard let value = item.value as? String else {
                say(item.path, "must be text")
                continue
            }
            if !accepts(value) { say(item.path, advice(value)) }
            if !seen.insert(Array(value.utf8)).inserted, !saidRepeated {
                saidRepeated = true
                say(join(path, key), "\(quoted(value)) is repeated")
            }
            values.append(value)
        }
        return values
    }

    mutating func items(
        _ owner: NSDictionary, _ key: String, _ path: String, most: Int, isRequired: Bool = false
    ) -> [(value: Any, path: String)] {
        let place = join(path, key)
        guard let value = owner[key] else {
            if isRequired { say(place, "missing") }
            return []
        }
        guard let list = value as? NSArray else {
            say(place, "must be a list, [ ]")
            return []
        }
        if list.count == 0 { say(place, isRequired ? "needs at least one" : "is empty; leave it out") }
        if list.count > most { say(place, "has \(list.count) items; the most is \(most)") }
        return list.enumerated().map { ($0.element, "\(place)[\($0.offset)]") }
    }

    mutating func object(_ value: Any, _ path: String) -> NSDictionary? {
        if let object = value as? NSDictionary { return object }
        say(path, "must be an object, { }")
        return nil
    }

    mutating func checkFields(_ object: NSDictionary, _ path: String, _ known: [String]) {
        for key in keys(object) where !known.contains(key) {
            say(join(path, key), Self.fieldAdvice(key, known))
        }
    }

    /// "topics" or "Topic" for "topic"; anything further away gets the whole list.
    private static func fieldAdvice(_ key: String, _ known: [String]) -> String {
        let folded = key.lowercased()
        let close = known.first { folded == $0.lowercased() || folded == $0.lowercased() + "s" || folded + "s" == $0 }
        return "unknown field. " + (close.map { "Did you mean \"\($0)\"?" }
            ?? "The fields here are \(known.joined(separator: ", "))")
    }

    // MARK: - Words

    private var isFull: Bool { problems.count >= RecipeReader.maximumProblems }

    mutating func say(_ path: String, _ message: @autoclosure () -> String) {
        guard !isFull else {
            notShown += 1
            return
        }
        // Only nesting that no recipe has makes a path this long.
        let path = path.unicodeScalars.count > 300 ? String(path.unicodeScalars.prefix(300)) + "…" : path
        problems.append(RecipeProblem(path: path, message: message()))
    }

    private static func advice(
        _ value: String, _ field: RecipeVocabulary.Field, _ vocabulary: RecipeVocabulary
    ) -> String {
        let all = vocabulary.values(of: field)
        if all.isEmpty {
            let base = String(value.lowercased().prefix { $0 != "-" && $0 != "_" })
            let example = base != value && vocabulary.accepts(base, for: field) ? base : nil
            return "\(quoted(value)) is not a \(field.rawValue) code. "
                + (example.map { "Did you mean \"\($0)\"?" } ?? "Write it as in \"en\" or \"pt\", without the country")
        }
        let unknown = "\(quoted(value)) is not a known \(field.rawValue). "
        if all.count <= 10 { return unknown + "Use \(listed(all))" }
        let close = vocabulary.closest(to: value, in: field)
        return unknown + (close.isEmpty
            ? "Use one of the values listed in the schema under \"\(field.rawValue)\"" : "Did you mean \(listed(close))?")
    }

    private static func preferenceAdvice(_ key: String, _ vocabulary: RecipeVocabulary) -> String {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 2, let field = RecipeVocabulary.Field(rawValue: parts[0]) {
            let close = vocabulary.closest(to: parts[1], in: field).map { "\(field.rawValue):\($0)" }
                .filter(vocabulary.accepts(preference:))
            if !close.isEmpty { return "unknown preference. Did you mean \(listed(close))?" }
        }
        return "unknown preference. Keys are written \"topic:sports\", \"media:video\", \"nature:evergreen\", "
            + "\"region:global\" or \"editorial:reference\", with the values listed in the schema"
    }

    static func listed(_ values: [String]) -> String {
        let quoted = values.map { "\"\($0)\"" }
        guard let last = quoted.last, quoted.count > 1 else { return quoted.first ?? "" }
        return quoted.dropLast().joined(separator: ", ") + " or " + last
    }
}

private func keys(_ object: NSDictionary) -> [String] { RecipeReader.keys(object) }

private func join(_ path: String, _ key: String) -> String { RecipeReader.join(path, key) }

private func quoted(_ value: String) -> String { RecipeReader.quoted(value) }

/// Fit to be shown: short, and with signs that would break the line or not be seen written as JSON writes them.
private func shortened(_ value: String) -> String {
    var shown = ""
    for scalar in value.unicodeScalars.prefix(60) {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            switch scalar {
            case "\n": shown += "\\n"
            case "\r": shown += "\\r"
            case "\t": shown += "\\t"
            default:
                for unit in String(scalar).utf16 {
                    let hex = String(unit, radix: 16)
                    shown += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                }
            }
        default: shown.unicodeScalars.append(scalar)
        }
    }
    return value.unicodeScalars.dropFirst(60).isEmpty ? shown : shown + "…"
}
