import Foundation

/// Finds the recipe in whatever a person pastes: the whole answer of an AI, a message from a friend, a file.
public enum RecipeInbox {
    /// Nobody pastes this many by hand, and each one costs a reading.
    private static let maximumRecipes = 50

    /// The first good recipe in the text.
    ///
    /// - Throws: `RecipeProblems`, about the first recipe when none is good.
    public static func read(_ text: String, vocabulary: RecipeVocabulary) throws -> FeedRecipe {
        guard text.utf8.count <= RecipeReader.maximumBytes else {
            throw RecipeProblems(all: [RecipeProblem(path: "", message: "the text is larger than 1 MB")], kind: .tooLarge)
        }
        let scalars = Array(text.unicodeScalars)
        var scan = RecipeScan(scalars)
        scan.findObjects()

        var first: (start: Int, problems: RecipeProblems)?
        for block in scan.recipes.prefix(maximumRecipes) {
            do {
                return try read(block, scan, vocabulary)
            } catch let problems as RecipeProblems {
                if first == nil { first = (block.start, problems) }
            }
        }
        if let start = scan.startOfBrokenRecipe(), start < first?.start ?? .max {
            return try readBroken(from: start, scalars, vocabulary)
        }
        throw first?.problems ?? RecipeProblems(all: [
            RecipeProblem(path: "", message: "there is no FeedMine recipe in this text"),
        ], kind: .noRecipe)
    }

    /// As it was written if that is good, so that nothing in it changes; otherwise with its signs put right.
    private static func read(
        _ block: RecipeScan.Block, _ scan: RecipeScan, _ vocabulary: RecipeVocabulary
    ) throws -> FeedRecipe {
        let written = scan.text[block.start..<block.end], cleaned = scan.cleaned[block.cleaned]
        do {
            return try RecipeReader.read(data(written), vocabulary: vocabulary)
        } catch where !written.elementsEqual(cleaned) {
            return try RecipeReader.read(data(cleaned), vocabulary: vocabulary)
        }
    }

    /// Says why the recipe that starts here could not be found as JSON.
    private static func readBroken(
        from start: Int, _ text: [Unicode.Scalar], _ vocabulary: RecipeVocabulary
    ) throws -> FeedRecipe {
        // With a quotation mark missing, one of the two still finds the end.
        for isTextOneLine in [false, true] {
            var scan = RecipeScan(text)
            guard let end = scan.findEnd(from: start, isTextOneLine: isTextOneLine) else { continue }
            if end.hasComment {
                throw RecipeProblems(all: [
                    RecipeProblem(path: "", message: "the recipe has comments (// or /* */), which JSON does not allow; "
                        + "take them out"),
                ], kind: .brokenJSON)
            }
            return try RecipeReader.read(data(scan.cleaned[...]), vocabulary: vocabulary)
        }
        throw RecipeProblems(all: [
            RecipeProblem(path: "", message: "the answer seems to be cut: the recipe stops before its last }"),
        ], kind: .cutAnswer)
    }

    private static func data(_ scalars: ArraySlice<Unicode.Scalar>) -> Data {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return Data(String(view).utf8)
    }
}

/// One walk over the text, which never goes back further than the last text between quotation marks: however many
/// braces are left open, the time stays in proportion to the length.
private struct RecipeScan {
    struct Block {
        let start: Int
        let end: Int
        /// The same block in the scan's `cleaned`.
        let cleaned: Range<Int>
    }

    private struct Level {
        enum Key { case format, examples, other }
        enum Next { case firstKey, key, colon, firstValue, value, comma }
        let start: Int
        let cleanedStart: Int
        let isObject: Bool
        /// Inside the `examples` or `$defs` of the schema, whose recipes nobody asked for.
        let isExample: Bool
        var next: Next
        var key = Key.other
        var isRecipe = false
    }

    let text: [Unicode.Scalar]
    /// What was walked, with straight quotation marks and plain spaces.
    private(set) var cleaned: [Unicode.Scalar] = []
    /// In the order of the text, none inside another.
    private(set) var recipes: [Block] = []
    /// Whole objects in which a broken recipe is not to be looked for.
    private var settled: [Range<Int>] = []
    private var position = 0
    /// The last brace seen inside a text.
    private var braceInText: Int?

    private static let format = Array(FeedRecipe.format.unicodeScalars)
    private static let formatKey = Array("format".unicodeScalars)
    private static let exampleKeys = ["examples", "$defs"].map { Array($0.unicodeScalars) }

    init(_ text: [Unicode.Scalar]) {
        self.text = text
        cleaned.reserveCapacity(text.count)
    }

    // MARK: - Whole objects

    mutating func findObjects() {
        while position < text.count {
            guard text[position] == "{" else {
                position += 1
                continue
            }
            braceInText = nil
            guard !walkObject() else { continue }
            // In `he said "{ and left {"format"…` the quotation marks were paired wrongly, and the brace that
            // matters was taken for part of a text.
            if let brace = braceInText { position = brace }
        }
    }

    /// From a brace to its pair. False, at the sign that does not belong, when this is not JSON.
    private mutating func walkObject() -> Bool {
        var levels: [Level] = []
        // The request may be pasted back cut, and its schema then has no end.
        defer { if let example = levels.first(where: \.isExample) { settle(from: example.start, to: braceInText ?? position) } }
        while position < text.count {
            let scalar = text[position]
            if let plain = Self.plain(scalar) {
                if let plain { cleaned.append(plain) }
                position += 1
                continue
            }
            let next = levels.last?.next ?? .value
            switch scalar {
            case "{", "[":
                guard next == .value || next == .firstValue else { return false }
                if !levels.isEmpty { levels[levels.count - 1].next = .comma }
                let isObject = scalar == "{"
                let isExample = levels.last.map { $0.isExample || $0.isObject && $0.key == .examples } ?? false
                levels.append(Level(start: position, cleanedStart: cleaned.count, isObject: isObject, isExample: isExample,
                                    next: isObject ? .firstKey : .firstValue))
                take(scalar)
            case "}", "]":
                guard let level = levels.last, level.isObject == (scalar == "}"),
                      // With a comma too many as well, which the system's parser forgives.
                      next != .colon, !(level.isObject && next == .value) else { return false }
                take(scalar)
                levels.removeLast()
                close(level)
                if levels.isEmpty { return true }
            case ",":
                guard next == .comma, let level = levels.last else { return false }
                levels[levels.count - 1].next = level.isObject ? .key : .value
                take(scalar)
            case ":":
                guard next == .colon else { return false }
                levels[levels.count - 1].next = .value
                take(scalar)
            case _ where Self.isQuote(scalar):
                guard next != .comma, next != .colon else { return false }
                let start = cleaned.count
                guard takeText(isOneLine: true) else { return false }
                let content = cleaned[(start + 1)..<(cleaned.count - 1)]
                let last = levels.count - 1
                if next == .key || next == .firstKey {
                    levels[last].next = .colon
                    levels[last].key = content.elementsEqual(Self.formatKey) ? .format
                        : Self.exampleKeys.contains { content.elementsEqual($0) } ? .examples : .other
                } else {
                    levels[last].next = .comma
                    if levels[last].isObject, levels[last].key == .format, content.elementsEqual(Self.format) {
                        levels[last].isRecipe = true
                    }
                }
            default:
                // A number, true, false or null; whether it is one is for the reader to say.
                guard next == .value || next == .firstValue, Self.isWord(scalar) else { return false }
                while position < text.count, Self.isWord(text[position]) { take(text[position]) }
                levels[levels.count - 1].next = .comma
            }
        }
        return false
    }

    /// What is inside a recipe is part of it.
    private mutating func close(_ level: Level) {
        guard level.isRecipe else { return }
        while let last = recipes.last, last.start > level.start { recipes.removeLast() }
        settle(from: level.start, to: position)
        guard !level.isExample else { return }
        recipes.append(Block(start: level.start, end: position, cleaned: level.cleanedStart..<cleaned.count))
    }

    private mutating func settle(from start: Int, to end: Int) {
        while let last = settled.last, last.lowerBound >= start { settled.removeLast() }
        if start < end { settled.append(start..<end) }
    }

    // MARK: - Broken recipes

    /// The brace before the first `"format": "feedmine.recipe"` that is in no whole object already judged.
    func startOfBrokenRecipe() -> Int? {
        var open: [Int] = []
        var index = 0
        var ranges = settled[...]
        while index < text.count {
            if let range = ranges.first, index >= range.lowerBound {
                index = max(index, range.upperBound)
                ranges.removeFirst()
                continue
            }
            switch text[index] {
            case "{": open.append(index)
            case "}": _ = open.popLast()
            case "f":
                if let start = open.last, text[index...].starts(with: Self.format), isValueOfFormat(index) { return start }
            default: break
            }
            index += 1
        }
        return nil
    }

    /// Whether `format` comes before, with whatever quotation marks and spaces.
    private func isValueOfFormat(_ index: Int) -> Bool {
        var end = index
        while end > 0, index - end < 20, !Self.isWord(text[end - 1]) { end -= 1 }
        return end < index && text[..<end].suffix(Self.formatKey.count).elementsEqual(Self.formatKey)
    }

    /// Pairs the braces and forgives everything else. Leaves the block in `cleaned`; nil when it has no end.
    mutating func findEnd(from start: Int, isTextOneLine: Bool) -> (position: Int, hasComment: Bool)? {
        position = start
        var depth = 0, hasComment = false
        while position < text.count {
            let scalar = text[position]
            if let plain = Self.plain(scalar) {
                if let plain { cleaned.append(plain) }
                position += 1
            } else if Self.isQuote(scalar) {
                _ = takeText(isOneLine: isTextOneLine)
            } else if isFence(position) {
                return nil
            } else if scalar == "/", position + 1 < text.count, text[position + 1] == "/" || text[position + 1] == "*" {
                hasComment = true
                skipComment()
            } else {
                take(scalar)
                if scalar == "{" { depth += 1 }
                if scalar == "}" { depth -= 1 }
                if depth == 0 { return (position, hasComment) }
            }
        }
        return nil
    }

    private mutating func skipComment() {
        let isLine = text[position + 1] == "/"
        position += 2
        while position < text.count {
            if isLine, Self.isLineBreak(text[position]) { return }
            if !isLine, text[position] == "/", text[position - 1] == "*" {
                position += 1
                return
            }
            position += 1
        }
    }

    /// The end of a block of code: what follows is the AI talking again.
    private func isFence(_ index: Int) -> Bool {
        text[index] == "`" && text[index...].prefix(3).elementsEqual(["`", "`", "`"])
    }

    // MARK: - Signs

    private mutating func take(_ scalar: Unicode.Scalar) {
        cleaned.append(scalar)
        position += 1
    }

    /// From one quotation mark to the next. False, before the sign that stopped it, when there is no next.
    private mutating func takeText(isOneLine: Bool) -> Bool {
        let isCurly = text[position] != "\""
        take("\"")
        while position < text.count {
            let scalar = text[position]
            switch scalar {
            case "\\":
                take(scalar)
                guard position < text.count, !Self.isLineBreak(text[position]) else { continue }
                take(isCurly && Self.isQuote(text[position]) ? "\"" : text[position])
            case "\"" where !isCurly:
                take(scalar)
                return true
            case _ where isCurly && Self.isQuote(scalar):
                if endsText(position) {
                    take("\"")
                    return true
                }
                if scalar == "\"" { cleaned.append("\\") }
                take(scalar)
            case _ where Self.isLineBreak(scalar) && isOneLine, "`" where !isOneLine && isFence(position):
                return false
            case "\u{200B}", "\u{2060}", "\u{FEFF}":
                position += 1
            case "\u{A0}", "\u{202F}":
                take(" ")
            default:
                if scalar == "{" { braceInText = position }
                take(scalar)
            }
        }
        return false
    }

    /// A keyboard makes every quotation mark curly, also those inside a text. The one that ends it is followed by
    /// what JSON has after a text.
    private func endsText(_ index: Int) -> Bool {
        var index = index + 1
        while index < text.count, Self.plain(text[index]) != nil { index += 1 }
        return index == text.count || [":", ",", "}", "]"].contains(text[index])
    }

    /// What a sign between the parts stands for: a space, a line break, or nothing at all. Nil for any other sign.
    private static func plain(_ scalar: Unicode.Scalar) -> Unicode.Scalar?? {
        switch scalar {
        case " ", "\t", "\n", "\r": .some(scalar)
        case "\u{85}", "\u{2028}", "\u{2029}": .some("\n")
        case "\u{A0}", "\u{1680}", "\u{2000}"..."\u{200A}", "\u{202F}", "\u{205F}", "\u{3000}": .some(" ")
        case "\u{AD}", "\u{200B}"..."\u{200F}", "\u{202A}"..."\u{202E}", "\u{2060}"..."\u{2069}", "\u{FEFF}": .some(nil)
        default: nil
        }
    }

    private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool { scalar == "\n" || scalar == "\r" }

    private static func isQuote(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\"", "“", "”", "„", "‟", "«", "»", "＂": true
        default: false
        }
    }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "+", "-", ".": true
        default: false
        }
    }
}
