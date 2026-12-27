import Foundation

/// How a recipe compares words: whole words or phrases, ignoring case and accents, with no idea of what they mean.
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
        // Texts are compared scalar by scalar, so a letter must always be written the same way. U+FE0F only says that
        // the sign before it is drawn in colour.
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value != 0xFE0F })).lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
            .replacing("’", with: "'").replacing("‘", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// - Parameter normalizedText: what `normalized` returned.
    public static func contains(_ term: String, in normalizedText: String) -> Bool {
        !RecipeTermIndex([term]).found(in: normalizedText).isEmpty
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

/// Finds which of many terms are in a text by reading the text once, however many the terms.
struct RecipeTermIndex: Sendable {
    private struct Term: Sendable {
        let id: Int
        /// Nothing may run into the term at this end.
        let isClosedAtStart: Bool
        let isClosedAtEnd: Bool
    }

    /// Normalised; a term's place is its id.
    let terms: [String]
    /// A tree of the terms' letters: from a place in it and the next letter to the place after. Zero is the root.
    private var steps: [UInt64: UInt32] = [:]
    /// The terms by the place where they end.
    private var ends: [UInt32: Term] = [:]

    init(_ terms: some Sequence<String>) {
        var seen = Set<String>()
        self.terms = terms.map(RecipeWords.normalized).filter { !$0.isEmpty && seen.insert($0).inserted }
        var places: UInt32 = 0
        for (id, term) in self.terms.enumerated() {
            let scalars = Array(term.unicodeScalars)
            var place: UInt32 = 0
            for scalar in scalars {
                let step = Self.step(from: place, scalar)
                if let next = steps[step] {
                    place = next
                } else {
                    places += 1
                    steps[step] = places
                    place = places
                }
            }
            // Other scripts do not space their words, or attach particles to them, and an emoji is no word: there it
            // is enough that the text has the term.
            let isUnspaced = scalars.contains { Self.isLetter($0) && !Self.isSpaced($0) }
                || !scalars.contains(where: Self.isSpaced)
            ends[place] = Term(
                id: id,
                // ".net" is not in "site.net", but "c++" is in "c++20".
                isClosedAtStart: !isUnspaced,
                isClosedAtEnd: !isUnspaced && scalars.last.map(Self.isSpaced) == true
            )
        }
    }

    /// The ids of the terms in a normalised text. One may come more than once.
    func found(in text: String) -> [Int] {
        guard !ends.isEmpty else { return [] }
        let scalars = Array(text.unicodeScalars)
        var found: [Int] = []
        for start in scalars.indices {
            var place: UInt32 = 0, end = start
            while end < scalars.count, let next = steps[Self.step(from: place, scalars[end])] {
                place = next
                end += 1
                guard let term = ends[place] else { continue }
                if term.isClosedAtStart, start > 0, Self.isSpaced(scalars[start - 1]) { continue }
                if term.isClosedAtEnd, end < scalars.count, Self.isSpaced(scalars[end]) { continue }
                found.append(term.id)
            }
        }
        return found
    }

    private static func step(from place: UInt32, _ scalar: Unicode.Scalar) -> UInt64 {
        UInt64(place) << 32 | UInt64(scalar.value)
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }

    /// Whether a scalar belongs to a word that spaces set apart: Latin, Greek, Cyrillic or a number. Such a word ends
    /// at anything else, also at a letter of another script, as in "新型iPhoneを".
    private static func isSpaced(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.properties.isAlphabetic || (0x30...0x39).contains(scalar.value) }
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return isLetter(scalar) && spacedScripts.contains { $0.contains(scalar.value) }
        }
    }

    /// Where Unicode keeps the letters of the three scripts.
    private static let spacedScripts: [ClosedRange<UInt32>] = [
        0x80...0x52F, 0x1C80...0x1C8F, 0x1D00...0x1FFF, 0x2071...0x209C, 0x2100...0x218F, 0x2C60...0x2C7F,
        0x2DE0...0x2DFF, 0xA640...0xA69F, 0xA720...0xA7FF, 0xAB30...0xAB6F, 0xFB00...0xFB06, 0xFF21...0xFF5A,
        0x10780...0x107BF, 0x1DF00...0x1DFFF,
    ]
}
