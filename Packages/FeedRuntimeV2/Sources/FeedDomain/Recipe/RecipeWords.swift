import Foundation

/// How a recipe compares words: whole words or phrases, ignoring case and accents, with no idea of what they mean.
/// The rules are those of the app's search, so that a term finds the same stories in both.
public enum RecipeWords {
    /// As texts are compared: small letters, no accents, straight apostrophes and single spaces.
    public static func normalized(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf8.count)
            for byte in text.utf8 {
                if byte == 0x20 || (0x09...0x0D).contains(byte) {
                    if let last = bytes.last, last != 0x20 { bytes.append(0x20) }
                } else {
                    bytes.append((0x41...0x5A).contains(byte) ? byte + 0x20 : byte)
                }
            }
            if bytes.last == 0x20 { bytes.removeLast() }
            return String(decoding: bytes, as: UTF8.self)
        }
        // Texts are searched byte by byte, so a letter must always be written the same way.
        return text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
            .replacing("’", with: "'").replacing("‘", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// - Parameter normalizedText: what `normalized` returned.
    public static func contains(_ term: String, in normalizedText: String) -> Bool {
        !RecipeTermIndex([term]).found(in: RecipeText(normalized: normalizedText)).isEmpty
    }

    /// The names a title answers to: all of it, and what comes before each separator.
    static func names(ofTitle normalizedTitle: String) -> [String] {
        [normalizedTitle] + separators.flatMap { separator in
            offsets(of: separator, in: normalizedTitle).map { offset in
                String(decoding: normalizedTitle.utf8.prefix(offset), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
            }
        }
    }

    private static let separators = [" | ", " - ", " – ", " — ", ": "]

    private static func offsets(of needle: String, in text: String) -> [Int] {
        var offsets: [Int] = [], start = 0
        while let offset = offset(of: needle, in: text, from: start) {
            offsets.append(offset)
            start = offset + 1
        }
        return offsets
    }

    /// Many times quicker than comparing characters, and the same where both texts are normalised.
    static func offset(of needle: String, in text: String, from start: Int = 0) -> Int? {
        var needle = needle, text = text
        return needle.withUTF8 { needle in
            text.withUTF8 { text in
                guard let base = text.baseAddress, let wanted = needle.baseAddress, start < text.count,
                      let found = memmem(base + start, text.count - start, wanted, needle.count)
                else { return nil }
                return UnsafeRawPointer(found) - UnsafeRawPointer(base)
            }
        }
    }
}

/// A text ready to be looked into.
struct RecipeText {
    let text: String
    let words: [String]
    let isASCII: Bool

    init(normalized text: String) {
        self.text = text
        isASCII = text.utf8.allSatisfy { $0 < 0x80 }
        words = if isASCII {
            text.utf8.split { !((0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || (0x41...0x5A).contains($0)) }
                .map { String(Substring($0)) }
        } else {
            text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
    }
}

/// Finds which of many terms are in a text by reading the text once, however many the terms.
struct RecipeTermIndex: Sendable {
    private struct Term: Sendable {
        let id: Int
        let text: String
        let words: [String]
        /// The word is the whole term, as in "whale" and not in "c++".
        let isOneWord: Bool
    }

    /// Normalised; a term's place is its id.
    let terms: [String]
    private let byFirstWord: [String: [Term]]
    /// Other scripts do not space their words, or attach particles to them, and an emoji is no word: there it is
    /// enough that the text has the term.
    private let unspaced: [Term]

    init(_ terms: some Sequence<String>) {
        var seen = Set<String>()
        self.terms = terms.map(RecipeWords.normalized).filter { !$0.isEmpty && seen.insert($0).inserted }
        var byFirstWord: [String: [Term]] = [:], unspaced: [Term] = []
        for (id, text) in self.terms.enumerated() {
            let words = RecipeText(normalized: text).words
            let term = Term(id: id, text: text, words: words, isOneWord: words == [text])
            if let first = words.first, !text.contains(/[\p{L}--\p{Latin}--\p{Greek}--\p{Cyrillic}]/) {
                byFirstWord[first, default: []].append(term)
            } else {
                unspaced.append(term)
            }
        }
        self.byFirstWord = byFirstWord
        self.unspaced = unspaced
    }

    /// The ids of the terms in the text. One may come more than once.
    func found(in text: RecipeText) -> [Int] {
        var found: [Int] = []
        if !byFirstWord.isEmpty {
            for (place, word) in text.words.enumerated() {
                for term in byFirstWord[word] ?? [] where term.isOneWord
                    || text.words[place...].starts(with: term.words) && isWritten(term, in: text) {
                    found.append(term.id)
                }
            }
        }
        for term in unspaced where isWritten(term, in: text) { found.append(term.id) }
        return found
    }

    /// The same words may be parted by something else: "Amazon, rainforest" is not the phrase.
    private func isWritten(_ term: Term, in text: RecipeText) -> Bool {
        RecipeWords.offset(of: term.text, in: text.text) != nil
    }
}
