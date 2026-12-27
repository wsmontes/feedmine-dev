import Foundation

extension FeedRecipe {
    /// The recipe as JSON, always written the same way: the manual's field order, nothing that has no effect.
    public var text: String { RecipeWriter.text(of: self, named: true) }

    /// Tells one algorithm from another. The name is left out: renaming a feed does not change what it shows.
    public var digest: String {
        String(EditorialSHA256.hex(of: Data(RecipeWriter.text(of: self, named: false).utf8)).prefix(16))
    }
}

enum RecipeWriter {
    /// `JSONEncoder` cannot keep a chosen field order, hence this small tree.
    private indirect enum Node {
        case number(Double)
        case text(String)
        case list([Node])
        case object([(key: String, value: Node)])

        var isPlain: Bool {
            switch self {
            case .number, .text: true
            case .list, .object: false
            }
        }
    }

    static func text(of recipe: FeedRecipe, named: Bool) -> String {
        var fields: [(key: String, value: Node)] = [
            ("format", .text(FeedRecipe.format)), ("version", .number(Double(FeedRecipe.version))),
        ]
        if named { fields.append(("name", .text(recipe.name))) }
        fields += texts("languages", recipe.languages)
        fields.append(("lanes", .list(recipe.lanes.map(node))))
        fields += weights(recipe.prefer)
        fields += number("discovery", recipe.discovery)
        fields += exclusion(recipe.exclude)
        var written = ""
        write(.object(fields), indent: "", into: &written)
        return written
    }

    private static func node(_ lane: FeedRecipe.Lane) -> Node {
        .object(
            [("name", .text(lane.name)), ("share", .number(lane.share)), ("from", node(lane.from))]
                + texts("languages", lane.languages) + exclusion(lane.exclude) + weights(lane.prefer)
                + number("discovery", lane.discovery)
        )
    }

    private static func node(_ condition: FeedRecipe.Condition) -> Node {
        var fields = texts("names", condition.names)
        fields += texts("topic", condition.topic)
        fields += texts("tags", condition.tags)
        fields += texts("region", condition.region)
        fields += texts("language", condition.language)
        fields += texts("media", condition.media)
        fields += texts("nature", condition.nature)
        fields += texts("activity", condition.activity)
        fields += number("minQuality", condition.minQuality.map(Double.init))
        fields += texts("sources", condition.sources)
        fields += texts("about", condition.about)
        fields += number("maxAgeHours", condition.maxAgeHours.map(Double.init))
        if !condition.all.isEmpty { fields.append(("all", .list(condition.all.map(node)))) }
        if !condition.any.isEmpty { fields.append(("any", .list(condition.any.map(node)))) }
        if let not = condition.not { fields.append(("not", node(not))) }
        return .object(fields)
    }

    private static func texts(_ key: String, _ values: [String]) -> [(key: String, value: Node)] {
        values.isEmpty ? [] : [(key, .list(values.map(Node.text)))]
    }

    private static func number(_ key: String, _ value: Double?) -> [(key: String, value: Node)] {
        value.map { [(key, .number($0))] } ?? []
    }

    private static func weights(_ prefer: [String: Double]) -> [(key: String, value: Node)] {
        let entries = prefer.filter { $0.value != 0 }.sorted { $0.key < $1.key }
        return entries.isEmpty ? [] : [("prefer", .object(entries.map { ($0.key, .number($0.value)) }))]
    }

    private static func exclusion(_ exclude: FeedRecipe.Exclusion) -> [(key: String, value: Node)] {
        let fields = (exclude.matching.map { [("matching", node($0))] } ?? []) + texts("words", exclude.words)
        return fields.isEmpty ? [] : [("exclude", .object(fields))]
    }

    private static func write(_ node: Node, indent: String, into text: inout String) {
        let inner = indent + "  "
        switch node {
        case .number(let value):
            // The shortest form that reads back as the same number, without a trailing ".0".
            text += value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .text(let value):
            write(value, into: &text)
        case .list(let items) where items.allSatisfy(\.isPlain):
            // Plain values share a line: a recipe is read on a phone.
            text += "["
            for (index, item) in items.enumerated() {
                if index > 0 { text += ", " }
                write(item, indent: inner, into: &text)
            }
            text += "]"
        case .list(let items):
            text += "["
            for (index, item) in items.enumerated() {
                text += (index > 0 ? ",\n" : "\n") + inner
                write(item, indent: inner, into: &text)
            }
            text += "\n\(indent)]"
        case .object(let fields) where fields.isEmpty:
            text += "{}"
        case .object(let fields):
            text += "{"
            for (index, field) in fields.enumerated() {
                text += (index > 0 ? ",\n" : "\n") + inner
                write(field.key, into: &text)
                text += ": "
                write(field.value, indent: inner, into: &text)
            }
            text += "\n\(indent)}"
        }
    }

    private static func write(_ value: String, into text: inout String) {
        text += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": text += "\\\""
            case "\\": text += "\\\\"
            case "\n": text += "\\n"
            case "\r": text += "\\r"
            case "\t": text += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                text += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: text.unicodeScalars.append(scalar)
            }
        }
        text += "\""
    }
}
