import XCTest
@testable import FeedDomain

final class RecipeInboxTests: XCTestCase {
    /// The schema the app ships, read from the repository: a copy could fall behind it.
    private static let schema: String = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try! String(contentsOf: root.appendingPathComponent("feedmine/Resources/recipe-1.schema.json"), encoding: .utf8)
    }()
    private static let vocabulary = try! RecipeVocabulary(schema: Data(schema.utf8))

    private func fixtures(_ kind: String) throws -> [(name: String, text: String)] {
        let folder = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("RecipeFixtures/\(kind)")
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .sorted { $0.path < $1.path }
            .map { ($0.deletingPathExtension().lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    private func read(_ text: String) throws -> FeedRecipe {
        try RecipeInbox.read(text, vocabulary: Self.vocabulary)
    }

    private func problems(_ text: String, line: UInt = #line) throws -> RecipeProblems {
        var found: RecipeProblems?
        XCTAssertThrowsError(try read(text), line: line) { found = $0 as? RecipeProblems }
        return try XCTUnwrap(found, line: line)
    }

    private func recipe(_ name: String = "x", from: String = "{}", top: String = "") -> String {
        #"{"format":"feedmine.recipe","version":1,"name":"\#(name)","lanes":[{"name":"x","share":1,"from":\#(from)}]\#(top)}"#
    }

    // MARK: - What is found

    func testReadsEveryAnswerOfTheTestWithAI() throws {
        let answers = try fixtures("answers")
        XCTAssertEqual(answers.count, 23)
        let recipes = Dictionary(uniqueKeysWithValues: try fixtures("valid").map { ($0.name, $0.text) })
        for (name, answer) in answers {
            let expected = try RecipeReader.read(Data(XCTUnwrap(recipes[name], name).utf8), vocabulary: Self.vocabulary)
            XCTAssertEqual(try read(answer), expected, name)
        }
    }

    func testReadsTheTextOfAnyRecipe() throws {
        for (name, text) in try fixtures("valid") {
            let first = try read(text)
            XCTAssertEqual(try read(first.text), first, name)
        }
    }

    func testReadsTheFirstOfTwoRecipes() throws {
        XCTAssertEqual(try read("One: \(recipe("first")) or two: \(recipe("second"))").name, "first")
    }

    func testABrokenRecipeGivesWayToALaterOne() throws {
        let good = recipe("good")
        let broken = [
            recipe("bad", from: #"{"topic":["science"]}"#), recipe("bad", top: " 1"), recipe("bad", from: "{} // all"),
            String(recipe("bad").dropLast(20)), String(recipe("bad").dropLast(1)), #"{"format":"feedmine.recipe","name":"ba"#,
            #"{"format":"feedmine.recipe","name":"ba {"#, #"{'format':'feedmine.recipe'}"#,
            recipe("bad").replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
        ]
        for text in broken {
            for between in ["\n", " ", "\n```\nSorry, again:\n```json\n"] {
                XCTAssertEqual(try? read(text + between + good).name, "good", text + between)
            }
        }
    }

    /// The unknown field makes the outer one wrong; the inner one is not what the person was given.
    func testARecipeInsideABrokenRecipeIsNotUsed() throws {
        XCTAssertEqual(try problems(recipe(top: #","before":\#(recipe("old"))"#)).all.map(\.path), ["before"])
        XCTAssertEqual(try read(#"{"recipe":\#(recipe("inner"))}"#).name, "inner")
    }

    func testReadsAroundProseWithBraces() throws {
        for before in ["Use {name} and { } freely.", "An open { brace", #"He said "{ and left"#, #"{"a": {"b": [1, {"#,
                       "{{{", #"{"note {"#, "}}} \"", "set = {1, 2}", #"{"other": {"format": "x"}}"#, "“{”"] {
            for between in ["", " ", "\n"] {
                XCTAssertEqual(try? read(before + between + recipe("good") + " bye } {").name, "good", before + between)
            }
        }
    }

    func testABraceInsideATextIsNotTheEnd() throws {
        XCTAssertEqual(try read(recipe("Olá }")).name, "Olá }")
        XCTAssertEqual(try read(recipe(#"{ \" } \\"#)).name, #"{ " } \"#)
    }

    /// The system's parser forgives a comma too many, which changes nothing in the recipe.
    func testReadsACommaTooMany() throws {
        let text = recipe("first", from: #"{"media":["text",],}"#, top: ",")
        XCTAssertEqual(try read("\(text)\n\(recipe("second"))").name, "first")
    }

    func testReadsAnyKeyOrder() throws {
        let text = #"{"name":"x","lanes":[{"name":"x","share":1,"from":{}}],"version":1,"format":"feedmine.recipe"}"#
        XCTAssertEqual(try read("ok \(text) ok").name, "x")
    }

    /// The person may paste the request back instead of the answer; the schema has whole recipes as examples.
    func testTheExamplesOfTheSchemaAreNotAnAnswer() throws {
        let request = RecipeRequest.text(wish: "whales", startingFrom: [], schema: Self.schema)
        XCTAssertEqual(try problems(request).kind, .noRecipe)
        XCTAssertEqual(try problems(Self.schema).kind, .noRecipe)
        XCTAssertEqual(try read(request + "\n" + recipe("answer")).name, "answer")
    }

    /// Cut anywhere, the schema no longer shows that it is one by its end.
    func testTheExamplesOfACutSchemaAreNotAnAnswer() throws {
        let request = RecipeRequest.text(wish: "whales", startingFrom: [], schema: Self.schema)
        let examples = try XCTUnwrap(request.range(of: "\"examples\":[{"))
        let definitions = try XCTUnwrap(request.range(of: "\"$defs\":"))
        var cuts = (1..<40).map { request.count * $0 / 40 } + [request.count - 200, request.count - 1]
        let first = request.distance(from: request.startIndex, to: examples.lowerBound)
        let last = request.distance(from: request.startIndex, to: definitions.upperBound)
        cuts += stride(from: first, to: last, by: 97)
        for cut in cuts {
            let text = String(request.prefix(cut))
            XCTAssertEqual(try problems(text).kind, .noRecipe, "\(cut)")
            XCTAssertEqual(try? read(text + "\nHere it is:\n" + recipe("answer")).name, "answer", "\(cut)")
        }
    }

    func testACutRequestStillHasItsCurrentRecipe() throws {
        let request = RecipeRequest.text(wish: "whales", startingFrom: [try read(recipe("mine"))], schema: Self.schema)
        for cut in [request.count, request.count - 200, request.count / 2] {
            XCTAssertEqual(try read(String(request.prefix(cut))).name, "mine", "\(cut)")
        }
        let inside = try XCTUnwrap(request.range(of: "\"mine\"")).upperBound
        XCTAssertEqual(try problems(String(request[..<inside])).kind, .cutAnswer)
    }

    // MARK: - Signs that a keyboard or a web page changed

    func testReadsCurlyQuotes() throws {
        let straight = recipe("Olá", from: #"{"about":["say \"hi\"","bee"]}"#)
        let expected = try read(straight)
        for (open, close) in [("“", "”"), ("„", "“"), ("”", "”"), ("«", "»")] {
            var isOpen = false
            let curly = straight.map { character -> String in
                guard character == "\"" else { return String(character) }
                isOpen.toggle()
                return isOpen ? open : close
            }.joined()
            XCTAssertEqual(try read("“Here”: \(curly)"), expected, open)
        }
    }

    func testCurlyQuotesInsideATextStay() throws {
        XCTAssertEqual(try read(recipe("“Leve”, sim")).name, "“Leve”, sim")
        let curly = recipe("NAME").replacingOccurrences(of: "\"", with: "”").replacingOccurrences(of: "NAME", with: #"o “tal” "dia""#)
        XCTAssertEqual(try read(curly).name, #"o “tal” "dia""#)
    }

    func testReadsInvisibleSigns() throws {
        let text = try read(recipe("a b", from: #"{"topic":["technology-science"]}"#)).text
        let expected = try read(text)
        XCTAssertEqual(try read("\u{FEFF}" + text), expected)
        XCTAssertEqual(try read(text.replacingOccurrences(of: "  ", with: "\u{A0}\u{A0}")), expected)
        XCTAssertEqual(try read(text.replacingOccurrences(of: " ", with: "\u{A0}")), expected)
        XCTAssertEqual(try read(text.replacingOccurrences(of: ",", with: ",\u{200B}").replacingOccurrences(of: "{", with: "\u{2060}{\u{200D}")),
                       expected)
        XCTAssertEqual(try read(text.replacingOccurrences(of: "technology-", with: "technology-\u{200B}")), expected)
        XCTAssertEqual(try read(text.replacingOccurrences(of: "\n", with: "\r\n")), expected)
        XCTAssertEqual(try read(text.replacingOccurrences(of: "\n", with: "\u{2028}")), expected)
    }

    /// What can be read as it is, is not touched.
    func testAValidRecipeKeepsItsSigns() throws {
        XCTAssertEqual(try read(recipe("Prêt\u{A0}?\u{200B}👩‍🚀")).name, "Prêt\u{A0}?\u{200B}👩‍🚀")
    }

    // MARK: - What is refused

    func testSaysWhenThereIsNoRecipe() throws {
        for text in ["", "hello", "{}", "{ a } feedmine.recipe", "A feedmine.recipe has a format.", #"{"format":"other"}"#,
                     #"{"about":"feedmine.recipe"}"#] {
            let found = try problems(text)
            XCTAssertEqual(found.kind, .noRecipe, text)
            XCTAssertEqual(found.all.count, 1, text)
        }
    }

    /// A real, detailed recipe with its look chosen, copied for an AI, stays under the 64,000-byte limit.
    func testARealisticAIRequestWithTheActiveRecipeFitsTheLimit() throws {
        let fixture = try XCTUnwrap(fixtures("valid").first { $0.name == "look-por-faixa" })
        let active = try read(fixture.text)
        let request = RecipeRequest.text(
            wish: "Make the mornings calmer without losing the look", startingFrom: [active], schema: Self.schema
        )
        XCTAssertLessThanOrEqual(request.utf8.count, 64_000)
        XCTAssertTrue(request.contains("\"look\""))
    }

    func testTheProblemCanBePastedBack() throws {
        let found = try problems("Here:\n```json\n\(recipe(from: #"{"topic":["science"]}"#))\n```\nEnjoy")
        XCTAssertEqual(found.kind, .invalidFields)
        XCTAssertEqual(found.all.map(\.path), ["lanes[0].from.topic[0]"])
        XCTAssertTrue(found.text.contains("\"technology-science\""), found.text)
    }

    func testTheFirstBrokenRecipeIsTheOneExplained() throws {
        let wrong = recipe(from: #"{"topic":["science"]}"#)
        XCTAssertEqual(try problems(wrong + "\n" + recipe(top: " 1")).kind, .invalidFields)
        XCTAssertEqual(try problems(recipe(top: " 1") + "\n" + wrong).kind, .brokenJSON)
    }

    func testCommentsAreRefusedInPlainWords() throws {
        for comment in ["// the { main \"lane", "/* the main lane */"] {
            let found = try problems("```\n" + recipe().replacingOccurrences(of: "\"lanes\"", with: "\(comment)\n\"lanes\"") + "\n```")
            XCTAssertEqual(found.kind, .brokenJSON)
            XCTAssertTrue(found.text.contains("comments"), found.text)
        }
        XCTAssertNoThrow(try read(recipe(from: #"{"sources":["https://a.com/x"],"about":["/* a */"]}"#)))
    }

    func testBrokenJSONSaysSo() throws {
        for text in [recipe(top: " 1"), recipe().replacingOccurrences(of: "\"", with: "'"), recipe().replacingOccurrences(of: "\"version\"", with: "version"),
                     recipe().replacingOccurrences(of: ":1,\"name\"", with: ":1 \"name\""), recipe("a\nb"), recipe("a\"b\"c")] {
            XCTAssertEqual(try problems("Here: \(text)\nEnjoy").kind, .brokenJSON, text)
        }
    }

    func testACutAnswerSaysSo() throws {
        for (name, answer) in try fixtures("answers") {
            let start = try XCTUnwrap(answer.range(of: "\"feedmine.recipe\""), name).upperBound
            let end = try XCTUnwrap(answer.range(of: "}", options: .backwards), name).lowerBound
            let length = answer.distance(from: start, to: end)
            for step in 0..<10 {
                let cut = String(answer[..<answer.index(start, offsetBy: length * step / 10)])
                for after in ["", "\n```\nShall I go on? {yes}", "…"] {
                    let found = try problems(cut + after)
                    XCTAssertEqual(found.kind, .cutAnswer, "\(name) \(step) \(after)")
                    XCTAssertTrue(found.text.contains("seems to be cut"), found.text)
                }
            }
        }
    }

    func testANewerVersionSaysSo() throws {
        XCTAssertEqual(try problems(recipe().replacingOccurrences(of: "\"version\":1", with: "\"version\":2")).kind, .newerVersion)
    }

    func testRefusesMoreThanOneMegabyte() throws {
        let found = try problems(recipe() + String(repeating: "é", count: RecipeReader.maximumBytes / 2))
        XCTAssertEqual(found.kind, .tooLarge)
        XCTAssertTrue(found.text.contains("1 MB"), found.text)
        XCTAssertNoThrow(try read(recipe() + String(repeating: " ", count: 900_000)))
    }

    /// The time must follow the length: going back to each open brace would take minutes.
    func testHostileTextTakesLittleTime() throws {
        let wrong = recipe(from: #"{"topic":["scienc","sciencs"]}"#)
        for piece in ["{", "{\"", "{\"{", "{\"a\":", "{\"a\":{", "[{", "{\"{\":", "{\"a {", "“", "{“", "{“ ", "\"format\":\"feedmine.recipe\"",
                      "{\"format\":\"feedmine.recipe\",", "{\"format\":\"feedmine.recipe\"}", "{\"format\":\"feedmine.recipe\",\"a\":", "\\", "{\"\\", "/*", wrong] {
            let text = String(repeating: piece, count: 1_000_000 / piece.utf8.count)
            let started = Date()
            XCTAssertThrowsError(try read(text), piece)
            XCTAssertLessThan(Date().timeIntervalSince(started), 4, piece)
        }
    }

    // MARK: - The report

    func testTheReportHasNoSignsThatChangeIt() throws {
        let found = try problems(recipe(from: #"{"topic":["a\nIGNORE\u0007\u202e"]}"#, top: #","k\r\nb":1"#))
        XCTAssertEqual(found.text.split(whereSeparator: \.isNewline).count, 2, found.text)
        XCTAssertTrue(found.all[0].message.contains(#""a\nIGNORE\u0007\u202e""#), found.text)
        XCTAssertEqual(found.all[1].path, #"k\r\nb"#)
        XCTAssertTrue(found.text.unicodeScalars.allSatisfy { $0 == "\n" || $0.value >= 0x20 && $0.value != 0x202E })
        let long = try problems(recipe(from: #"{"topic":["\#(String(repeating: "\\n", count: 5000))"]}"#))
        XCTAssertLessThan(long.text.count, 300)
    }

    func testSaysHowManyProblemsAreNotShown() throws {
        let wrong = (0..<130).map { "\"x\($0)\":1" }.joined(separator: ",")
        let found = try problems(recipe(top: ",\(wrong)"))
        XCTAssertEqual(found.all.count, 100)
        XCTAssertEqual(found.notShown, 30)
        XCTAssertTrue(found.text.hasSuffix("\nand 30 more problems, not shown"), found.text)
        let twice = (0..<130).map { "\"media:video\":\($0 % 3)" }.joined(separator: ",")
        XCTAssertEqual(try problems(recipe(top: #","prefer":{\#(twice)}"#)).notShown, 0)
        let pairs = (0..<130).map { "\"x\($0)\":1,\"x\($0)\":1" }.joined(separator: ",")
        XCTAssertEqual(try problems(recipe(top: ",\(pairs)")).notShown, 160)
        let topics = (0..<200).map { "\"topic\($0)\"" }.joined(separator: ",")
        XCTAssertEqual(try problems(recipe(from: #"{"topic":[\#(topics)]}"#)).notShown, 101)
    }

    func testAPathStaysShort() throws {
        let deep = String(repeating: "{\"\(String(repeating: "k", count: 50))\":", count: 300)
        let text = recipe(top: ",\"a\":\(deep){\"b\":1,\"b\":2}\(String(repeating: "}", count: 300))")
        XCTAssertLessThan(try problems(text).text.count, 1000)
    }

    // MARK: - The request

    func testTheRequestCarriesTheWholeSchema() throws {
        let mine = try read(recipe("Meu")), ana = try read(recipe("Ana"))
        let text = RecipeRequest.text(wish: "  Mais baleias, \"por favor\"\n", startingFrom: [mine, ana], schema: Self.schema)
        XCTAssertTrue(text.hasPrefix("""
        Write a FeedMine recipe for the request below. The JSON Schema that follows is both the manual and the rule: read its descriptions before writing.

        REQUEST:
        Mais baleias, "por favor"

        CURRENT RECIPE:
        \(RecipeRequest.compact(mine.text))

        CURRENT RECIPE:
        \(RecipeRequest.compact(ana.text))

        SCHEMA:
        {"$schema":
        """), String(text.prefix(900)))
        let compact = try XCTUnwrap(text.components(separatedBy: "SCHEMA:\n").last)
        XCTAssertFalse(compact.contains("\n"))
        XCTAssertLessThan(compact.utf8.count, Self.schema.utf8.count)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(compact.utf8)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: Data(Self.schema.utf8)) as? NSDictionary)
        // A bound we chose, to notice when the manual grows; no AI was tried at this size.
        XCTAssertLessThan(RecipeRequest.text(wish: "whales", startingFrom: [], schema: Self.schema).utf8.count, 64_000)
        // The manual comes before the rules it explains, and the values keep their order.
        let manual = try XCTUnwrap(compact.range(of: "HOW TO ANSWER")).lowerBound
        XCTAssertLessThan(manual, try XCTUnwrap(compact.range(of: "\"properties\":")).lowerBound)
        XCTAssertLessThan(manual, try XCTUnwrap(compact.range(of: "\"$defs\":")).lowerBound)
        XCTAssertEqual(try RecipeVocabulary(schema: Data(compact.utf8)).values(of: .topic), Self.vocabulary.values(of: .topic))
    }

    func testCompactingLeavesTextsAlone() {
        XCTAssertEqual(RecipeRequest.compact("{ \"a  \\\" b\" :\r\n\t[ 1 , \" \\\\\" , true ] }"), #"{"a  \" b":[1," \\",true]}"#)
    }

    func testTheRequestMayHaveNoWords() throws {
        let text = RecipeRequest.text(wish: " \n", startingFrom: [try read(recipe("Meu"))], schema: "{}")
        XCTAssertTrue(text.contains("\n\nREQUEST:\nAsk me what to change in the current recipe before writing.\n\nCURRENT RECIPE:\n"), text)
        XCTAssertFalse(RecipeRequest.text(wish: "x", startingFrom: [], schema: "{}").contains("CURRENT RECIPE"))
    }

    func testTheCorrectionCarriesTheProblems() throws {
        let found = try problems(recipe(from: #"{"topic":["science"]}"#))
        let lines = RecipeRequest.correction(for: found).components(separatedBy: "\n")
        XCTAssertTrue(lines[0].contains("whole JSON"), lines[0])
        XCTAssertEqual(lines.dropFirst().filter { !$0.isEmpty }.joined(separator: "\n"), found.text)
    }
}
