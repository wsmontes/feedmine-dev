import Foundation

/// The values a recipe may use, taken from the schema itself so that there is no second list to keep up.
public struct RecipeVocabulary: Sendable {
    /// The fields of a condition whose values are not free text, named as in the schema's `$defs`.
    public enum Field: String, CaseIterable, Sendable {
        case topic, region, language, media, nature, activity
    }

    private enum Accepted: Sendable {
        case values([String], Set<String>)
        case pattern(String)
    }

    private let accepted: [Field: Accepted]
    private let preference: String

    public init(schema: Data) throws {
        let root = try JSONSerialization.jsonObject(with: schema) as? [String: Any]
        let definitions = root?["$defs"] as? [String: Any] ?? [:]
        func definition(_ name: String) -> [String: Any] { definitions[name] as? [String: Any] ?? [:] }

        var accepted: [Field: Accepted] = [:]
        for field in Field.allCases {
            let rule = definition(field.rawValue)
            let values = (rule["oneOf"] as? [[String: Any]])?.compactMap { $0["const"] as? String }
                ?? rule["enum"] as? [String] ?? []
            if !values.isEmpty {
                accepted[field] = .values(values, Set(values))
            } else if let pattern = rule["pattern"] as? String, Self.isValid(pattern) {
                accepted[field] = .pattern(pattern)
            } else {
                throw RecipeProblem(path: "$defs.\(field.rawValue)", message: "the schema does not say its values")
            }
        }
        let patterns = definition("prefer")["patternProperties"] as? [String: Any] ?? [:]
        guard patterns.count == 1, let preference = patterns.keys.first, Self.isValid(preference) else {
            throw RecipeProblem(path: "$defs.prefer", message: "the schema does not say its keys")
        }
        self.accepted = accepted
        self.preference = preference
    }

    /// In the schema's order. Empty for a field described by a pattern, as `language` is.
    public func values(of field: Field) -> [String] {
        if case .values(let values, _) = accepted[field] { values } else { [] }
    }

    public func accepts(_ value: String, for field: Field) -> Bool {
        switch accepted[field] {
        case .values(_, let values): values.contains(value)
        case .pattern(let pattern): Self.matches(value, pattern)
        case nil: false
        }
    }

    /// Whether `key` is written as `prefer` wants it, "media:video".
    public func accepts(preference key: String) -> Bool {
        Self.matches(key, preference)
    }

    /// Up to three accepted values that `value` may have meant, the likeliest first.
    func closest(to value: String, in field: Field) -> [String] {
        Self.closest(to: value, among: values(of: field))
    }

    static func closest(to value: String, among accepted: [String]) -> [String] {
        let wanted = words(value)
        guard !wanted.isEmpty, wanted.count <= 80 else { return [] }
        let ranked = accepted.compactMap { candidate -> (rank: Int, value: String)? in
            let whole = words(candidate)
            let last = words(String(candidate.split(separator: "/").last ?? ""))
            if wanted == whole || wanted == last { return (0, candidate) }
            if "-\(whole)-".contains("-\(wanted)-") { return (1, candidate) }
            let distance = min(distance(wanted, whole), distance(wanted, last))
            return distance <= max(1, wanted.count / 4) ? (1 + distance, candidate) : nil
        }
        return ranked
            .sorted { ($0.rank, $0.value.count, $0.value) < ($1.rank, $1.value.count, $1.value) }
            .prefix(3).map(\.value)
    }

    // MARK: - Text

    private static func isValid(_ pattern: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern)) != nil
    }

    /// In a schema `$` is the end of the text; here it would also match before a final line break.
    static func matches(_ value: String, _ pattern: String) -> Bool {
        let pattern = pattern.hasSuffix("$") ? pattern.dropLast() + "\\z" : pattern
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    /// "Technology & Science" and "technology-science" are the same words.
    private static func words(_ value: String) -> String {
        value.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: "-")
    }

    /// How many letters must change to turn one text into the other.
    private static func distance(_ first: String, _ second: String) -> Int {
        let first = Array(first.unicodeScalars), second = Array(second.unicodeScalars)
        var row = Array(0...second.count)
        for (i, a) in first.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, b) in second.enumerated() {
                let change = diagonal + (a == b ? 0 : 1)
                diagonal = row[j + 1]
                row[j + 1] = min(change, row[j] + 1, diagonal + 1)
            }
        }
        return row[second.count]
    }
}
