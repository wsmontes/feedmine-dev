import Foundation

/// Finds keys written twice in one object. The JSON parser keeps one of the two and says nothing, so a rule the
/// reader wrote would be lost in silence.
///
/// One pass over text that is already known to be valid JSON, with its own stack: nesting cannot exhaust the real one.
enum RecipeRepeatedKeys {
    private struct Level {
        let isObject: Bool
        var isKeyNext: Bool
        var key = ""
        var index = 0
        /// How often each key came, by its bytes: Swift takes two encodings of an accent for one text, JSON does not.
        var counts: [[UInt8]: Int] = [:]
    }

    /// The path of each repeated key, once, up to `most` of them, and how many there are in all.
    static func paths(in json: Data, most: Int) -> (first: [String], count: Int) {
        let bytes = [UInt8](json)
        var levels: [Level] = []
        var found: [String] = [], repeated = 0
        var position = 0
        while position < bytes.count {
            switch bytes[position] {
            case UInt8(ascii: "{"):
                levels.append(Level(isObject: true, isKeyNext: true))
            case UInt8(ascii: "["):
                levels.append(Level(isObject: false, isKeyNext: false))
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                _ = levels.popLast()
            case UInt8(ascii: ",") where !levels.isEmpty:
                levels[levels.count - 1].index += 1
                levels[levels.count - 1].isKeyNext = levels[levels.count - 1].isObject
            case UInt8(ascii: "\""):
                let start = position
                position += 1
                while position < bytes.count, bytes[position] != UInt8(ascii: "\"") {
                    position += bytes[position] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard position < bytes.count, let last = levels.indices.last, levels[last].isKeyNext else { break }
                let key = unescaped(bytes[start...position])
                levels[last].isKeyNext = false
                levels[last].key = key
                let count = levels[last].counts[Array(key.utf8), default: 0] + 1
                levels[last].counts[Array(key.utf8)] = count
                if count == 2 {
                    repeated += 1
                    if found.count < most { found.append(path(levels)) }
                }
            default:
                break
            }
            position += 1
        }
        return (found, repeated)
    }

    /// `quoted` with its quotation marks.
    private static func unescaped(_ quoted: ArraySlice<UInt8>) -> String {
        if quoted.contains(UInt8(ascii: "\\")),
           let key = try? JSONSerialization.jsonObject(with: Data(quoted), options: .fragmentsAllowed) as? String {
            return key
        }
        return String(decoding: quoted.dropFirst().dropLast(), as: UTF8.self)
    }

    private static func path(_ levels: [Level]) -> String {
        levels.reduce("") { $1.isObject ? RecipeReader.join($0, $1.key) : "\($0)[\($1.index)]" }
    }
}
