import Foundation

/// What a person copies to any AI. In English whatever the app's language, as the manual is; the AI answers in the
/// language of the wish.
public enum RecipeRequest {
    /// - Parameters:
    ///   - wish: the person's own words. May be empty, and the AI then asks for them.
    ///   - schema: the text of `recipe-1.schema.json`.
    public static func text(wish: String, startingFrom recipes: [FeedRecipe], schema: String) -> String {
        var wish = wish.trimmingCharacters(in: .whitespacesAndNewlines)
        if wish.isEmpty {
            wish = recipes.isEmpty ? "Ask me what I want to follow before writing."
                : "Ask me what to change in the current recipe\(recipes.count > 1 ? "s" : "") before writing."
        }
        var parts = [
            "Write a FeedMine recipe for the request below. The JSON Schema that follows is both the manual and the "
                + "rule: read its descriptions before writing.",
            "REQUEST:\n\(wish)",
        ]
        // A recipe written for a person is pretty-printed; the AI only needs the JSON. Compacting here leaves
        // room for the active recipe under the 64,000-byte limit without losing a field.
        parts += recipes.map { "CURRENT RECIPE:\n\(compact($0.text))" }
        parts.append("SCHEMA:\n\(compact(schema))")
        return parts.joined(separator: "\n\n")
    }

    /// What the person pastes back when the app refused the answer.
    public static func correction(for problems: RecipeProblems) -> String {
        "Correct the recipe, which FeedMine refused for the reasons below, and answer again with the whole JSON.\n\n"
            + problems.text
    }

    /// The same JSON without the spaces between its parts. Cut from the text and not written anew, so that the keys
    /// keep their order: the manual is to be read before the rules.
    static func compact(_ json: String) -> String {
        var kept: [UInt8] = []
        kept.reserveCapacity(json.utf8.count)
        var isText = false, isEscaped = false
        for byte in json.utf8 {
            if isText {
                if isEscaped {
                    isEscaped = false
                } else if byte == UInt8(ascii: "\\") {
                    isEscaped = true
                } else if byte == UInt8(ascii: "\"") {
                    isText = false
                }
            } else if byte == UInt8(ascii: "\"") {
                isText = true
            } else if [0x20, 0x09, 0x0A, 0x0D].contains(byte) {
                continue
            }
            kept.append(byte)
        }
        return String(decoding: kept, as: UTF8.self)
    }
}
