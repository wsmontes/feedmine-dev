import Foundation

extension FeedLook {
    /// Keep old cards editions valid. Changes to learned weights take effect on the next page.
    var revisionSuffix: String {
        var visible = self
        visible.prefer = [:]
        guard visible != .cards else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(visible) else { return "" }
        return "|look:" + EditorialSHA256.hex(of: data)
    }
}

extension FeedLook {
    /// The look block as the recipe writes it, for editing it by hand.
    public var text: String { RecipeWriter.text(of: self) }
}

extension FeedRecipe {
    /// Keep the full digest as the compilation cache key, including all weights.
    public var editorialDigest: String {
        var value = self
        value.look?.prefer = [:]
        for i in value.lanes.indices { value.lanes[i].look?.prefer = [:] }
        return value.digest
    }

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
        case flag(Bool)
        case list([Node])
        case object([(key: String, value: Node)])

        var isPlain: Bool {
            switch self {
            case .number, .text, .flag: true
            case .list, .object: false
            }
        }
    }

    static func text(of look: FeedLook) -> String {
        var written = ""
        if case .object(let body)? = Self.look(look).first?.value {
            write(.object(body), indent: "", into: &written)
        }
        return written
    }

    static func text(of recipe: FeedRecipe, named: Bool) -> String {
        var fields: [(key: String, value: Node)] = [
            ("format", .text(FeedRecipe.format)), ("version", .number(Double(FeedRecipe.version))),
        ]
        if named { fields.append(("name", .text(recipe.name))) }
        fields += texts("languages", recipe.languages)
        fields.append(("lanes", .list(recipe.lanes.map(node))))
        fields += weights("prefer", recipe.prefer)
        fields += number("discovery", recipe.discovery)
        fields += exclusion(recipe.exclude)
        fields += look(recipe.look)
        var written = ""
        write(.object(fields), indent: "", into: &written)
        return written
    }

    private static func node(_ lane: FeedRecipe.Lane) -> Node {
        .object(
            [("name", .text(lane.name)), ("share", .number(lane.share)), ("from", node(lane.from))]
                + texts("languages", lane.languages) + exclusion(lane.exclude) + weights("prefer", lane.prefer)
                + number("discovery", lane.discovery) + look(lane.look?.ofALane, keepingZeros: true)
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
        fields += number("minQuality", condition.minQuality)
        fields += texts("sources", condition.sources)
        fields += texts("about", condition.about)
        fields += number("maxAgeHours", condition.maxAgeHours)
        if !condition.all.isEmpty { fields.append(("all", .list(condition.all.map(node)))) }
        if !condition.any.isEmpty { fields.append(("any", .list(condition.any.map(node)))) }
        if let not = condition.not { fields.append(("not", node(not))) }
        return .object(fields)
    }

    /// `keepingZeros` in a lane, where a weight of 0 cancels the feed's.
    private static func look(_ look: FeedLook?, keepingZeros: Bool = false) -> [(key: String, value: Node)] {
        guard let look else { return [] }
        var fields = text("base", look.base?.rawValue)
        fields += number("image", look.image)
        fields += number("density", look.density)
        fields += number("boldness", look.boldness)
        fields += number("variety", look.variety)
        fields += object(
            "rhythm",
            number("opening", look.rhythm.opening) + number("rest", look.rhythm.rest)
                + number("settleAfter", look.rhythm.settleAfter) + number("peakEvery", look.rhythm.peakEvery)
        )
        fields += object("sets", number("reach", look.reach))
        fields += weights("forms", look.forms, keepingZeros: keepingZeros)
        fields += texts("never", look.never)
        if !look.rules.isEmpty {
            fields.append(("rules", .list(look.rules.map { rule in
                // Both halves always: an empty one still says what the rule does.
                .object([("when", node(rule.when)), ("use", .list(rule.use.map(Node.text)))])
            })))
        }
        fields += object("custom", look.custom.sorted { $0.key < $1.key }.map { ($0.key, node($0.value)) })
        fields += weights("prefer", look.prefer, keepingZeros: keepingZeros)
        return object("look", fields)
    }

    private static func node(_ condition: StoryCondition) -> Node {
        var fields = texts("topic", condition.topic)
        fields += texts("media", condition.media)
        fields += texts("picture", condition.picture)
        fields += texts("shape", condition.shape)
        fields += texts("shows", condition.shows)
        fields += texts("names", condition.names)
        fields += number("titleOver", condition.titleOver)
        fields += number("titleUnder", condition.titleUnder)
        fields += number("longerThan", condition.longerThan)
        if !condition.all.isEmpty { fields.append(("all", .list(condition.all.map(node)))) }
        if !condition.any.isEmpty { fields.append(("any", .list(condition.any.map(node)))) }
        if let not = condition.not { fields.append(("not", node(not))) }
        return .object(fields)
    }

    private static func node(_ form: CustomForm) -> Node {
        var fields = text("name", form.name)
        fields += text("arrange", form.arrange?.rawValue)
        fields += number("count", form.count)
        fields += number("columns", form.columns)
        fields += flag("lead", form.lead)
        switch form.picture {
        case nil: break
        case .noPicture: fields += flag("picture", false)
        case .styled(let style):
            var pieces = text("shape", style.shape?.rawValue)
            pieces += text("focus", style.focus?.rawValue)
            pieces += text("size", style.size?.rawValue)
            pieces += text("frame", style.frame?.rawValue)
            pieces += number("tilt", style.tilt)
            fields += object("picture", pieces)
        }
        if let title = form.title {
            fields += object(
                "title",
                text("place", title.place?.rawValue) + text("size", title.size?.rawValue)
                    + text("align", title.align?.rawValue)
            )
        }
        fields += text("background", form.background)
        fields += text("measure", form.measure?.rawValue)
        fields += number("energy", form.energy)
        fields += number("weight", form.weight)
        if let needs = form.needs { fields.append(("needs", node(needs))) }
        fields += text("why", form.why)
        return .object(fields)
    }

    /// Left out when nothing is in it.
    private static func object(_ key: String, _ fields: [(key: String, value: Node)]) -> [(key: String, value: Node)] {
        fields.isEmpty ? [] : [(key, .object(fields))]
    }

    private static func text(_ key: String, _ value: String?) -> [(key: String, value: Node)] {
        value.map { [(key, .text($0))] } ?? []
    }

    private static func flag(_ key: String, _ value: Bool?) -> [(key: String, value: Node)] {
        value.map { [(key, .flag($0))] } ?? []
    }

    private static func texts(_ key: String, _ values: [String]) -> [(key: String, value: Node)] {
        values.isEmpty ? [] : [(key, .list(values.map(Node.text)))]
    }

    private static func number(_ key: String, _ value: Double?) -> [(key: String, value: Node)] {
        value.map { [(key, .number($0))] } ?? []
    }

    private static func number(_ key: String, _ value: Int?) -> [(key: String, value: Node)] {
        number(key, value.map(Double.init))
    }

    private static func weights(
        _ key: String, _ weights: [String: Double], keepingZeros: Bool = false
    ) -> [(key: String, value: Node)] {
        let entries = weights.filter { keepingZeros || $0.value != 0 }.sorted { $0.key < $1.key }
        return object(key, entries.map { ($0.key, .number($0.value)) })
    }

    private static func exclusion(_ exclude: FeedRecipe.Exclusion) -> [(key: String, value: Node)] {
        let fields = (exclude.matching.map { [("matching", node($0))] } ?? []) + texts("words", exclude.words)
        return object("exclude", fields)
    }

    private static func write(_ node: Node, indent: String, into text: inout String) {
        let inner = indent + "  "
        switch node {
        case .number(let value):
            // The shortest form that reads back as the same number, without a trailing ".0".
            text += value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .text(let value):
            write(value, into: &text)
        case .flag(let value):
            text += String(value)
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
