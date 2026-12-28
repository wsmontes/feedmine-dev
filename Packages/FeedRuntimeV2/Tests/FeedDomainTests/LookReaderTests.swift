import XCTest
@testable import FeedDomain

final class LookReaderTests: XCTestCase {
    /// The schema the app ships, read from the repository: a copy could fall behind it.
    private static let schema: Data = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try! Data(contentsOf: root.appendingPathComponent("feedmine/Resources/recipe-1.schema.json"))
    }()
    private static let vocabulary = try! RecipeVocabulary(schema: schema)

    /// What is said of each fixture under `refused/`. Where it is said is in the fixture itself.
    private static let messages = [
        "look-unknown-field.json": "The fields here are base, image, density, boldness, variety, rhythm, sets, forms, never, "
            + "rules, custom, prefer",
        "look-image-out-of-range.json": "must be a number from 0 to 1",
        "look-form-weight-out-of-range.json": "must be a number from -3 to 3",
        "look-never-misspelled.json": "\"plate\" is not a form; did you mean \"plates\"?",
        "look-rule-without-its-form.json": "\"my-faces\" is not a form",
        "look-unknown-condition.json": "The fields here are topic, media, picture, shape, shows, names, titleOver, titleUnder, "
            + "longerThan, all, any, not",
        "look-too-many-own-forms.json": "has 21 entries; the most is 20",
        "look-too-many-rules.json": "has 31 items; the most is 30",
        "look-reach-too-far.json": "must be a whole number from 1 to 120",
        "look-own-form-named-as-the-apps.json": "already exists",
        "look-rhythm-in-a-lane.json": "belongs to the whole feed",
        "look-sets-in-a-lane.json": "belongs to the whole feed",
        "look-variety-in-a-lane.json": "belongs to the whole feed",
        "look-background-address.json": "paper, picture, black, white",
        "look-title-over-no-picture.json": "\"picture\" is false",
        "look-duration-of-articles.json": "have no duration",
        "look-columns-without-a-grid.json": "\"arrange\": \"grid\"",
        "look-empty-list.json": "is empty; leave it out",
        "look-empty-part.json": "is empty; leave it out",
        "look-rule-without-when.json": "missing; use {} for every story",
        "look-rule-that-uses-nothing.json": "needs at least one",
        "look-unknown-trait.json": "\"lead:picture\", \"lead:type\"",
        "look-own-form-badly-named.json": "lowercase letters, digits and hyphens",
        "look-form-of-another-lane.json": "\"mine\" is not a form",
        "look-unknown-media.json": "\"podcast\" is not a known media. Use \"text\", \"audio\", \"video\" or \"forum\"",
        "look-unknown-picture-shape.json": "must be one of: own, 1:1, 4:5, 3:2, 16:9, 2:1, circle",
        "look-never-the-card.json": "\"card\" is what a story gets when nothing else fits; it cannot be banned",
        "look-never-the-fallback-in-a-lane.json": "it cannot be banned",
        "look-rule-whose-forms-are-banned.json": "\"never\" bans",
        "look-title-of-no-length.json": "no title has more than 40 and fewer than 41 characters",
        "look-duration-in-no-branch.json": "have no duration",
        "look-condition-too-deep.json": "conditions nest more than 5 levels",
        "look-too-many-conditions.json": "more than 300 conditions in the recipe",
    ]

    private func fixtures(_ kind: String) throws -> [(name: String, data: Data)] {
        let folder = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("RecipeFixtures/\(kind)")
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("look-") }
            .map { ($0.lastPathComponent, try Data(contentsOf: $0)) }
    }

    private func read(_ text: String, isStored: Bool = false) throws -> FeedRecipe {
        try RecipeReader.read(Data(text.utf8), vocabulary: Self.vocabulary, isStored: isStored)
    }

    private func problems(_ text: String) -> [RecipeProblem] {
        do {
            _ = try read(text)
            return []
        } catch {
            return (error as? RecipeProblems)?.all ?? []
        }
    }

    private func recipe(look: String? = nil, lane: String? = nil) -> String {
        let inner = lane.map { #","look":\#($0)"# } ?? "", outer = look.map { #","look":\#($0)"# } ?? ""
        return #"{"format":"feedmine.recipe","version":1,"name":"x","lanes":[{"name":"x","share":1,"from":{}\#(inner)}]\#(outer)}"#
    }

    private func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), as: UTF8.self)
    }

    private func definitions() throws -> [String: [String: Any]] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.schema) as? [String: Any])
        return try XCTUnwrap(root["$defs"] as? [String: [String: Any]])
    }

    // MARK: - The fixtures

    func testReadsEveryValidLook() throws {
        let valid = try fixtures("valid")
        XCTAssertEqual(valid.count, 8)
        for (name, data) in valid {
            let recipe = try RecipeReader.read(data, vocabulary: Self.vocabulary)
            XCTAssertNotNil(recipe.look, name)
            XCTAssertEqual(try read(recipe.text), recipe, name)
        }
    }

    func testSaysWhatIsWrongAndWhere() throws {
        let refused = try fixtures("refused")
        XCTAssertEqual(Set(refused.map(\.name)), Set(Self.messages.keys))
        for (name, data) in refused {
            let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let found = problems(try json(XCTUnwrap(fixture["recipe"])))
            XCTAssertEqual(found.map(\.path), [fixture["at"] as? String], name)
            let expected = try XCTUnwrap(Self.messages[name])
            XCTAssertTrue(found.first?.message.contains(expected) == true, "\(name): \(found)")
        }
    }

    // MARK: - What is read

    func testReadsEachField() throws {
        let look = try XCTUnwrap(read(recipe(look: #"""
        {"base":"magazine","image":0,"density":0.5,"boldness":1,"variety":0.8,
         "rhythm":{"opening":1,"rest":0.4,"settleAfter":0,"peakEvery":40},"sets":{"reach":120},
         "forms":{"plates":1.5,"mine":-3},"never":["comic"],
         "rules":[{"when":{"topic":["sports"],"media":["video"],"picture":["own"],"shape":["tall"],"shows":["face"],
                           "names":["Aeon"],"titleOver":10,"titleUnder":70,"longerThan":0,
                           "all":[{"shape":["wide"]}],"any":[{"shows":["food"]}],"not":{}},"use":["mine","card"]}],
         "custom":{"mine":{"name":"Mine","arrange":"grid","count":6,"columns":3,"lead":true,
                           "picture":{"shape":"16:9","focus":"subject","size":"half","frame":"round","tilt":-10},
                           "title":{"place":"over","size":"descending","align":"right"},"background":"#F2c14e",
                           "measure":"date","energy":1,"weight":100,"needs":{"picture":["own"]},"why":"because"},
                   "bare":{"picture":false}},
         "prefer":{"lead:type":-0.5}}
        """#)).look)
        XCTAssertEqual(look, FeedLook(
            base: .magazine, image: 0, density: 0.5, boldness: 1, variety: 0.8,
            rhythm: .init(opening: 1, rest: 0.4, settleAfter: 0, peakEvery: 40), reach: 120,
            forms: ["plates": 1.5, "mine": -3], never: ["comic"],
            rules: [.init(
                when: .init(
                    topic: ["sports"], media: ["video"], picture: ["own"], shape: ["tall"], shows: ["face"],
                    names: ["Aeon"], titleOver: 10, titleUnder: 70, longerThan: 0, all: [.init(shape: ["wide"])],
                    any: [.init(shows: ["food"])], not: .init()),
                use: ["mine", "card"])],
            custom: [
                "mine": CustomForm(
                    name: "Mine", arrange: .grid, count: 6, columns: 3, lead: true,
                    picture: .styled(.init(shape: .video, focus: .subject, size: .half, frame: .round, tilt: -10)),
                    title: .init(place: .over, size: .descending, align: .right), background: "#F2c14e", measure: .date,
                    energy: 1, weight: 100, needs: .init(picture: ["own"]), why: "because"),
                "bare": CustomForm(picture: .noPicture),
            ],
            prefer: ["lead:type": -0.5]))
    }

    func testAZeroWeightStaysOnlyInALane() throws {
        let zeros = #"{"forms":{"plates":0},"prefer":{"tone:bold":0}}"#
        let read = try read(recipe(look: zeros, lane: zeros))
        XCTAssertNil(read.look)
        XCTAssertEqual(read.lanes[0].look, FeedLook(forms: ["plates": 0], prefer: ["tone:bold": 0]))
    }

    func testALaneMayUseTheFeedsOwnForms() throws {
        let top = #"{"custom":{"mine":{"count":2}}}"#
        let lane = #"{"forms":{"mine":1},"never":["mine"],"rules":[{"when":{},"use":["mine","card"]}]}"#
        XCTAssertEqual(problems(recipe(look: top, lane: lane)), [])
        XCTAssertEqual(problems(recipe(lane: lane)).map(\.path), [
            "lanes[0].look.forms.mine", "lanes[0].look.never[0]", "lanes[0].look.rules[0].use[0]",
        ])
    }

    func testAMistakeInTheArrangementIsSaidOnce() {
        let form = #"{"custom":{"mine":{"arrange":"grids","columns":2}}}"#
        XCTAssertEqual(problems(recipe(look: form)).map(\.path), ["look.custom.mine.arrange"])
        // Not said at all, it is not known to be a grid.
        XCTAssertEqual(problems(recipe(look: #"{"custom":{"mine":{"columns":2}}}"#)).map(\.path), ["look.custom.mine.columns"])
    }

    func testADurationIsAskedOnlyOfWhatHasOne() {
        func found(_ media: String) -> [String] {
            problems(recipe(look: #"{"custom":{"mine":{"measure":"duration","needs":{"media":\#(media)}}}}"#)).map(\.path)
        }
        XCTAssertEqual(found(#"["text","audio"]"#), [])
        XCTAssertEqual(found(#"["forum","text"]"#), ["look.custom.mine.measure"])
        func branches(_ needs: String) -> [String] {
            problems(recipe(look: #"{"custom":{"mine":{"measure":"duration","needs":\#(needs)}}}"#)).map(\.path)
        }
        // One branch of `any` with a duration is enough; `all` needs it in each.
        XCTAssertEqual(branches(#"{"any":[{"media":["text"]},{"media":["audio"]}]}"#), [])
        XCTAssertEqual(branches(#"{"any":[{"media":["text"]},{}]}"#), [])
        XCTAssertEqual(branches(#"{"all":[{"media":["text"]},{"titleUnder":9}]}"#), ["look.custom.mine.measure"])
        XCTAssertEqual(branches(#"{"not":{"media":["text"]}}"#), [])
    }

    func testARuleNeedsOneFormThatIsNotBanned() {
        func found(look: String? = nil, lane: String? = nil) -> [String] {
            problems(recipe(look: look, lane: lane)).map(\.path)
        }
        let rules = #""rules":[{"when":{},"use":["plates","mural"]}]"#
        XCTAssertEqual(found(look: #"{"never":["plates"],\#(rules)}"#), [])
        XCTAssertEqual(found(lane: #"{"never":["mural","plates"],\#(rules)}"#), ["lanes[0].look.rules[0].use"])
        // Between a lane and its feed it is not a mistake of the file.
        XCTAssertEqual(found(look: #"{"never":["plates","mural"]}"#, lane: "{\(rules)}"), [])
        // A name that does not exist says so, and nothing more.
        XCTAssertEqual(found(look: #"{"never":["platz"],"rules":[{"when":{},"use":["platz"]}]}"#),
                       ["look.never[0]", "look.rules[0].use[0]"])
    }

    /// What else a list with something other than text holds is not known, so nothing is concluded from it.
    func testAValueThatIsNotTextIsTheOnlyProblem() {
        func found(_ look: String) -> [String] { problems(recipe(look: look)).map(\.path) }
        XCTAssertEqual(found(#"{"never":["plates"],"rules":[{"when":{},"use":["plates",5]}]}"#), ["look.rules[0].use[1]"])
        for (needs, at) in [
            (#"{"media":["text",5]}"#, "media[1]"), (#"{"all":[{"media":[5,"text"]}]}"#, "all[0].media[0]"),
            (#"{"any":[{"media":["text"]},{"media":["forum",null]}]}"#, "any[1].media[1]"),
        ] {
            XCTAssertEqual(found(#"{"custom":{"mine":{"measure":"duration","needs":\#(needs)}}}"#), ["look.custom.mine.needs.\(at)"])
        }
    }

    func testATitleHasRoomForOneLength() {
        func found(_ over: Int, _ under: Int) -> [String] {
            problems(recipe(look: #"{"rules":[{"when":{"titleOver":\#(over),"titleUnder":\#(under)},"use":["card"]}]}"#)).map(\.path)
        }
        XCTAssertEqual(found(40, 42), [])
        XCTAssertEqual(found(40, 41), ["look.rules[0].when.titleUnder"])
        XCTAssertEqual(found(80, 40), ["look.rules[0].when.titleUnder"])
    }

    func testAMisspelledBanIsNotToldToBanTheCard() {
        let found = problems(recipe(look: #"{"never":["cards"]}"#))
        XCTAssertEqual(found.map(\.path), ["look.never[0]"])
        XCTAssertFalse(found[0].message.contains("\"card\""), found[0].message)
    }

    /// Looking for the name that was meant must cost little, however many or long the reader's own names are.
    func testAFloodOfOwnFormsStaysShort() {
        let own = (0..<2_000).map { "\"my-very-own-form-with-long-name-\($0)\":{}" }.joined(separator: ",")
        let wrong = (0..<100).map { "\"mi-vary-one-from-wiht-lnog-nmae-\($0)\"" }.joined(separator: ",")
        let long = "\"\(String(repeating: "a-", count: 100_000))\":{}"
        for (name, custom) in [("many", own), ("long", long)] {
            let started = Date()
            let found = problems(recipe(look: "{\"custom\":{\(custom)},\"never\":[\(wrong)]}"))
            XCTAssertLessThan(Date().timeIntervalSince(started), 5, name)
            XCTAssertEqual(found.count, RecipeReader.maximumProblems, name)
        }
        let started = Date()
        let lanes = Array(repeating: #"{"name":"x","share":1,"from":{},"look":{"never":["frm"]}}"#, count: 5_000)
        let text = #"{"format":"feedmine.recipe","version":1,"name":"x","lanes":[\#(lanes.joined(separator: ","))],"look":{"custom":{\#(own)}}}"#
        XCTAssertEqual(problems(text).count, RecipeReader.maximumProblems)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testAnOwnNameIsStillSuggested() {
        let text = recipe(look: #"{"custom":{"my-faces":{}}}"#, lane: #"{"never":["my-face"],"custom":{"my-dogs":{}},"forms":{"my-dog":1}}"#)
        let found = problems(text)
        XCTAssertEqual(found.map(\.path), ["lanes[0].look.forms.my-dog", "lanes[0].look.never[0]"])
        XCTAssertTrue(found.first?.message.contains("\"my-dogs\"") == true, "\(found)")
        XCTAssertTrue(found.last?.message.contains("\"my-faces\"") == true, "\(found)")
    }

    func testNoPartIsReadAsAnotherType() {
        for (part, path) in [
            ("null", "look"), ("[]", "look"), ("{}", "look"), (#"{"base":true}"#, "look.base"),
            (#"{"image":true}"#, "look.image"), (#"{"rhythm":1}"#, "look.rhythm"), (#"{"sets":{}}"#, "look.sets"),
            (#"{"rhythm":{"peakEvery":1.5}}"#, "look.rhythm.peakEvery"), (#"{"never":"comic"}"#, "look.never"),
            (#"{"rules":[1]}"#, "look.rules[0]"), (#"{"custom":[]}"#, "look.custom"),
            (#"{"custom":{"mine":1}}"#, "look.custom.mine"), (#"{"custom":{"mine":{"lead":1}}}"#, "look.custom.mine.lead"),
            (#"{"custom":{"mine":{"picture":true}}}"#, "look.custom.mine.picture"),
            (#"{"custom":{"mine":{"picture":0}}}"#, "look.custom.mine.picture"),
            (#"{"custom":{"mine":{"picture":{}}}}"#, "look.custom.mine.picture"),
            (#"{"custom":{"mine":{"title":{}}}}"#, "look.custom.mine.title"),
            (#"{"custom":{"mine":{"title":{"size":"xl"}}}}"#, "look.custom.mine.title.size"),
            (#"{"custom":{"mine":{"name":""}}}"#, "look.custom.mine.name"),
            (##"{"custom":{"mine":{"background":"#fff"}}}"##, "look.custom.mine.background"),
            (##"{"custom":{"mine":{"background":"#f2c14e\n"}}}"##, "look.custom.mine.background"),
            (#"{"custom":{"mine\n":{}}}"#, #"look.custom.mine\n"#),
        ] {
            XCTAssertEqual(problems(recipe(look: part)).map(\.path), [path], part)
        }
    }

    func testAKeyWrittenTwiceIsRefused() {
        XCTAssertEqual(problems(recipe(look: #"{"image":1,"image":0}"#)).map(\.path), ["look.image"])
    }

    func testAStoredLookKeepsATopicThatIsGone() throws {
        let text = recipe(look: #"{"rules":[{"when":{"topic":["gone"]},"use":["card"]}]}"#)
        XCTAssertEqual(try read(text, isStored: true).look?.rules.first?.when.topic, ["gone"])
        XCTAssertEqual(problems(text).map(\.path), ["look.rules[0].when.topic[0]"])
    }

    // MARK: - The schema and the reader agree

    func testTheFormsAreTheOnesInTheSchema() throws {
        let listed = try XCTUnwrap(definitions()["form"]?["oneOf"] as? [[String: String]])
        XCTAssertEqual(listed.count, 58)
        XCTAssertEqual(Set(listed.compactMap { $0["const"] }), FormName.all)
        let never = try XCTUnwrap(definitions()["look"]?["properties"] as? [String: [String: Any]])["never"]
        let refused = try XCTUnwrap((never?["items"] as? [String: Any])?["not"] as? [String: [String]])["enum"]
        XCTAssertEqual(Set(refused ?? []), FormName.always)
        for name in FormName.all {
            XCTAssertEqual(problems(recipe(look: "{\"never\":[\"\(name)\"]}")).isEmpty, !FormName.always.contains(name), name)
        }
    }

    /// Every closed list and every limit the schema tells an AI, tried on the reader.
    func testValuesAndLimitsAreTheOnesInTheSchema() throws {
        let definitions = try definitions()
        let look = try XCTUnwrap(definitions["look"]?["properties"] as? [String: [String: Any]])
        var checked = 0

        /// - Parameter whole: the look with `value` where `rule` holds.
        func check(_ rule: [String: Any], _ name: String, _ whole: (Any) -> Any) throws {
            func isAccepted(_ value: Any) throws -> Bool { problems(recipe(look: try json(whole(value)))).isEmpty }
            func expect(_ value: Any, _ expected: Bool) throws {
                XCTAssertEqual(try isAccepted(value), expected, "\(name): \(value)")
                checked += 1
            }
            if let values = rule["enum"] as? [String] {
                for value in values { try expect(value, true) }
                try expect("something-else", false)
            }
            if let least = rule["minimum"] as? Int, let most = rule["maximum"] as? Int {
                for (value, expected) in [(least, true), (most, true), (least - 1, false), (most + 1, false)] {
                    try expect(value, expected)
                }
                if rule["type"] as? String == "number" { try expect(Double(least) + 0.5, true) }
                if rule["type"] as? String == "integer" { try expect(Double(least) + 0.5, false) }
            }
            if let shortest = rule["minLength"] as? Int, let longest = rule["maxLength"] as? Int {
                for (count, expected) in [(shortest, true), (longest, true), (shortest - 1, false), (longest + 1, false)] {
                    try expect(String(repeating: "a", count: count), expected)
                }
            }
            if let items = rule["items"] as? [String: Any], items["enum"] != nil || items["minLength"] != nil {
                try expect([String](), false)
                try check(items, name + "[]") { whole([$0]) }
            }
            for (key, inner) in rule["properties"] as? [String: [String: Any]] ?? [:] where key != "columns" {
                try check(inner, "\(name).\(key)") { whole([key: $0]) }
            }
            for option in rule["oneOf"] as? [[String: Any]] ?? [] { try check(option, name, whole) }
        }

        for (key, rule) in look where !["custom", "rules"].contains(key) {
            try check(rule, key) { [key: $0] }
        }
        let custom = try XCTUnwrap((look["custom"]?["patternProperties"] as? [String: [String: Any]])?.values.first)
        try check(custom, "custom") { ["custom": ["mine": $0]] }
        let columns = try XCTUnwrap((custom["properties"] as? [String: [String: Any]])?["columns"])
        try check(columns, "columns") { ["custom": ["mine": ["arrange": "grid", "columns": $0]]] }
        try check(try XCTUnwrap(definitions["story"]), "story") { ["custom": ["mine": ["needs": $0]]] }
        let traits = try XCTUnwrap((look["prefer"]?["patternProperties"] as? [String: Any])?.keys.first)
        for trait in ["lead", "size", "company", "tone"].flatMap({ kind in
            ["picture", "type", "large", "small", "alone", "grouped", "bold", "quiet"].map { "\(kind):\($0)" }
        }) {
            let isAccepted = try problems(recipe(look: json(["prefer": [trait: 1]]))).isEmpty
            XCTAssertEqual(isAccepted, RecipeVocabulary.matches(trait, traits), trait)
        }
        XCTAssertEqual(look["rules"]?["maxItems"] as? Int, 30)
        XCTAssertEqual(look["custom"]?["maxProperties"] as? Int, 20)
        // Fewer means that a part of the schema is no longer walked.
        XCTAssertGreaterThanOrEqual(checked, 169)
    }

    /// The schema teaches by example, "- a wish: {the look}", and an AI copies what it reads.
    func testTheGuidesLooksAreRead() throws {
        let guide = try XCTUnwrap(definitions()["look"]?["description"] as? String)
        let examples = guide.split(separator: "\n").filter { $0.hasPrefix("- ") && $0.hasSuffix("}") }
        XCTAssertEqual(examples.count, 7)
        for example in examples {
            let look = String(example[try XCTUnwrap(example.range(of: ": {")).upperBound...])
            XCTAssertEqual(problems(recipe(look: "{" + look)), [], String(example))
        }
    }
}
