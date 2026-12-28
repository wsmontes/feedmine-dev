import XCTest
@testable import FeedDomain

final class FeedRecipeTests: XCTestCase {
    /// The schema the app ships, read from the repository: a copy could fall behind it.
    private static let schema: Data = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try! Data(contentsOf: root.appendingPathComponent("feedmine/Resources/recipe-1.schema.json"))
    }()
    private static let vocabulary = try! RecipeVocabulary(schema: schema)

    private func fixtures(_ kind: String) throws -> [(name: String, data: Data)] {
        let folder = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("RecipeFixtures/\(kind)")
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.path < $1.path }
            .map { ($0.lastPathComponent, try Data(contentsOf: $0)) }
    }

    private func read(_ text: String, isStored: Bool = false) throws -> FeedRecipe {
        try RecipeReader.read(Data(text.utf8), vocabulary: Self.vocabulary, isStored: isStored)
    }

    private func problems(_ data: Data, isStored: Bool = false) -> [RecipeProblem] {
        do {
            _ = try RecipeReader.read(data, vocabulary: Self.vocabulary, isStored: isStored)
            return []
        } catch let problems as RecipeProblems {
            return problems.all
        } catch {
            XCTFail("not a RecipeProblems: \(error)")
            return []
        }
    }

    private func problems(_ text: String, isStored: Bool = false) -> [RecipeProblem] {
        problems(Data(text.utf8), isStored: isStored)
    }

    /// One lane that takes everything, unless told otherwise.
    private func recipe(from: String = "{}", lane: String = "", top: String = "", version: String = "1") -> String {
        #"{"format":"feedmine.recipe","version":\#(version),"name":"x","lanes":[{"name":"x","share":1,"from":\#(from)\#(lane)}]\#(top)}"#
    }

    /// Fifteen conditions of twenty each: 14 lanes and the feed's exclusion.
    private func manyConditions(andOneMore: Bool) -> String {
        let twenty = #"{"any":[\#(Array(repeating: "{}", count: 19).joined(separator: ","))]"#
        let lanes = Array(repeating: #"{"name":"x","share":1,"from":\#(twenty)}}"#, count: 14).joined(separator: ",")
        return #"{"format":"feedmine.recipe","version":1,"name":"x","lanes":[\#(lanes)],"#
            + #""exclude":{"matching":\#(twenty)\#(andOneMore ? #","not":{}"# : "")}}}"#
    }

    private func nested(_ levels: Int) -> String {
        String(repeating: #"{"not":"#, count: levels - 1) + #"{"media":["video"]}"# + String(repeating: "}", count: levels - 1)
    }

    // MARK: - The schema and the reader agree

    func testAcceptsWhatTheSchemaAccepts() throws {
        let valid = try fixtures("valid")
        XCTAssertEqual(valid.count, 35)
        for (name, data) in valid { XCTAssertEqual(problems(data), [], name) }
    }

    func testRefusesWhatTheSchemaRefuses() throws {
        let refused = try fixtures("refused")
        XCTAssertEqual(refused.count, 50)
        for (name, data) in refused {
            let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let at = try XCTUnwrap(fixture["at"] as? String)
            let found = problems(try JSONSerialization.data(withJSONObject: XCTUnwrap(fixture["recipe"])))
            XCTAssertTrue(found.contains { $0.path.hasPrefix(at) }, "\(name): \(found)")
        }
    }

    /// The numbers written in the reader are the ones the schema tells an AI.
    func testLimitsAreTheOnesInTheSchema() throws {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.schema) as? [String: Any])
        let definitions = try XCTUnwrap(root["$defs"] as? [String: [String: Any]])
        let condition = try XCTUnwrap(definitions["condition"]?["properties"] as? [String: [String: Any]])
        let exclude = try XCTUnwrap(definitions["exclude"]?["properties"] as? [String: [String: Any]])

        func values(_ key: String, _ count: Int) -> [String] {
            if let field = RecipeVocabulary.Field(rawValue: key), !Self.vocabulary.values(of: field).isEmpty {
                return Array(Self.vocabulary.values(of: field).prefix(count))
            }
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            return (0..<count).map { index in
                switch key {
                case "language": "\(letters[index / 26])\(letters[index % 26])"
                case "sources": "https://example.com/\(index)"
                default: "term \(index)"
                }
            }
        }
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }

        var checked = 0
        for (key, rule) in condition.merging(exclude, uniquingKeysWith: { first, _ in first }) {
            func at(_ value: Any) throws -> [RecipeProblem] {
                exclude[key] == nil
                    ? problems(recipe(from: try json([key: value])))
                    : problems(recipe(top: #","exclude":\#(try json([key: value]))"#))
            }
            if let most = rule["maxItems"] as? Int {
                let isNested = key == "all" || key == "any"
                func list(_ count: Int) -> Any {
                    isNested ? Array(repeating: [String: Any](), count: count) as Any : values(key, count)
                }
                let available = (list(most + 1) as? [Any])?.count ?? 0
                if available > most {
                    XCTAssertEqual(try at(list(most)), [], key)
                    XCTAssertEqual(try at(list(most + 1)).count, 1, key)
                    checked += 1
                }
                XCTAssertEqual(try at([Any]()).count, 1, key)
                if let item = rule["items"] as? [String: Any], let shortest = item["minLength"] as? Int,
                   let longest = item["maxLength"] as? Int {
                    XCTAssertEqual(try at([String(repeating: "a", count: shortest)]), [], key)
                    XCTAssertEqual(try at([String(repeating: "a", count: shortest - 1)]).count, 1, key)
                    XCTAssertEqual(try at([String(repeating: "a", count: longest)]), [], key)
                    XCTAssertEqual(try at([String(repeating: "a", count: longest + 1)]).count, 1, key)
                }
            } else if let least = rule["minimum"] as? Int, let most = rule["maximum"] as? Int {
                XCTAssertEqual(try at(least), [], key)
                XCTAssertEqual(try at(most), [], key)
                XCTAssertEqual(try at(least - 1).count, 1, key)
                XCTAssertEqual(try at(most + 1).count, 1, key)
                checked += 1
            }
        }
        // names, topic, tags, region, language, sources, about, all, any, words, minQuality, maxAgeHours.
        XCTAssertEqual(checked, 12)
    }

    func testLimitsOfTheFeedAndItsLanesAreTheOnesInTheSchema() throws {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.schema) as? [String: Any])
        let definitions = try XCTUnwrap(root["$defs"] as? [String: [String: Any]])
        let feed = try XCTUnwrap(root["properties"] as? [String: [String: Any]])
        let lane = try XCTUnwrap(definitions["lane"]?["properties"] as? [String: [String: Any]])
        let prefer = try XCTUnwrap(definitions["prefer"])
        let weight = try XCTUnwrap((prefer["patternProperties"] as? [String: [String: Any]])?.values.first)
        func limit(_ rule: [String: Any]?, _ key: String) throws -> Double {
            try XCTUnwrap((rule?[key] as? NSNumber)?.doubleValue, key)
        }

        /// The same field in the feed and in its lane.
        func check(_ key: String, _ value: Any, inLane: Bool, isAccepted: Bool, line: UInt = #line) throws {
            var inner: [String: Any] = ["name": "x", "share": 1, "from": [String: Any]()]
            if inLane { inner[key] = value }
            var outer: [String: Any] = ["format": "feedmine.recipe", "version": 1, "name": "x", "lanes": [inner]]
            if !inLane { outer[key] = value }
            let found = problems(try JSONSerialization.data(withJSONObject: outer))
            XCTAssertEqual(found.count, isAccepted ? 0 : 1, "\(key), lane \(inLane): \(found)", line: line)
        }

        let codes: [String] = ["a", "b"].flatMap { first in "abcdefghijklmnopqrstuvwxyz".map { "\(first)\($0)" } }
        for (rules, inLane) in [(feed, false), (lane, true)] {
            let shortest = Int(try limit(rules["name"], "minLength")), longest = Int(try limit(rules["name"], "maxLength"))
            for (length, isAccepted) in [(shortest, true), (shortest - 1, false), (longest, true), (longest + 1, false)] {
                try check("name", String(repeating: "a", count: length), inLane: inLane, isAccepted: isAccepted)
            }
            let fewest = Int(try limit(rules["languages"], "minItems")), most = Int(try limit(rules["languages"], "maxItems"))
            for (count, isAccepted) in [(fewest, true), (fewest - 1, false), (most, true), (most + 1, false)] {
                try check("languages", Array(codes.prefix(count)), inLane: inLane, isAccepted: isAccepted)
            }
            let least = try limit(rules["discovery"], "minimum"), highest = try limit(rules["discovery"], "maximum")
            for (value, isAccepted) in [(least, true), (least - 0.01, false), (highest, true), (highest + 0.01, false)] {
                try check("discovery", value, inLane: inLane, isAccepted: isAccepted)
            }
            let lightest = try limit(weight, "minimum"), heaviest = try limit(weight, "maximum")
            for (value, isAccepted) in [(lightest, true), (lightest - 0.01, false), (heaviest, true), (heaviest + 0.01, false)] {
                try check("prefer", ["media:video": value], inLane: inLane, isAccepted: isAccepted)
            }
            let entries = Int(try limit(prefer, "maxProperties"))
            for (count, isAccepted) in [(entries, true), (entries + 1, false)] {
                let weights = Dictionary(uniqueKeysWithValues: (0..<count).map { ("topic:t\($0)", 1) })
                try check("prefer", weights, inLane: inLane, isAccepted: isAccepted)
            }
        }
        let above = try limit(lane["share"], "exclusiveMinimum"), largest = try limit(lane["share"], "maximum")
        for (value, isAccepted) in [(above, false), (above + 0.01, true), (largest, true), (largest + 0.01, false)] {
            try check("share", value, inLane: true, isAccepted: isAccepted)
        }
        let one: [String: Any] = ["name": "x", "share": 1, "from": [String: Any]()]
        let fewest = Int(try limit(feed["lanes"], "minItems")), most = Int(try limit(feed["lanes"], "maxItems"))
        for (count, isAccepted) in [(fewest, true), (fewest - 1, false), (most, true), (most + 1, false)] {
            try check("lanes", Array(repeating: one, count: count), inLane: false, isAccepted: isAccepted)
        }
    }

    // MARK: - Writing

    func testWritingAndReadingGivesTheSameText() throws {
        for (name, data) in try fixtures("valid") {
            let first = try RecipeReader.read(data, vocabulary: Self.vocabulary)
            let second = try read(first.text)
            XCTAssertEqual(second, first, name)
            XCTAssertEqual(second.text, first.text, name)
        }
    }

    /// Compared as plain JSON, so that a field both the reader and the writer forgot is still missed.
    func testWritingLosesNothing() throws {
        for (name, data) in try fixtures("valid") {
            let text = try RecipeReader.read(data, vocabulary: Self.vocabulary).text
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: data) as? NSDictionary, name)
        }
    }

    func testKeysComeInTheOrderOfTheManual() throws {
        let everything = FeedRecipe.Condition(
            names: ["Aeon"], topic: ["sports"], tags: ["chess"], region: ["global"], language: ["pt"], media: ["text"],
            nature: ["evergreen"], activity: ["active"], sources: ["https://a.com/\"x\""], about: ["whale"],
            minQuality: 70, maxAgeHours: 24, all: [.init()], any: [.init(media: ["audio"])], not: .init(media: ["video"])
        )
        let recipe = FeedRecipe(
            name: "Manhã \"calma\"\n", languages: ["pt", "en"],
            lanes: [.init(name: "A", share: 45, from: everything, languages: ["fr"], exclude: .init(words: ["BBB"]),
                          prefer: ["media:video": -1], discovery: 0)],
            prefer: ["nature:evergreen": 1.5, "media:video": -0.8, "media:audio": 2], discovery: 0.4,
            exclude: .init(matching: .init(), words: ["cupom"])
        )
        XCTAssertEqual(recipe.text, #"""
        {
          "format": "feedmine.recipe",
          "version": 1,
          "name": "Manhã \"calma\"\n",
          "languages": ["pt", "en"],
          "lanes": [
            {
              "name": "A",
              "share": 45,
              "from": {
                "names": ["Aeon"],
                "topic": ["sports"],
                "tags": ["chess"],
                "region": ["global"],
                "language": ["pt"],
                "media": ["text"],
                "nature": ["evergreen"],
                "activity": ["active"],
                "minQuality": 70,
                "sources": ["https://a.com/\"x\""],
                "about": ["whale"],
                "maxAgeHours": 24,
                "all": [
                  {}
                ],
                "any": [
                  {
                    "media": ["audio"]
                  }
                ],
                "not": {
                  "media": ["video"]
                }
              },
              "languages": ["fr"],
              "exclude": {
                "words": ["BBB"]
              },
              "prefer": {
                "media:video": -1
              },
              "discovery": 0
            }
          ],
          "prefer": {
            "media:audio": 2,
            "media:video": -0.8,
            "nature:evergreen": 1.5
          },
          "discovery": 0.4,
          "exclude": {
            "matching": {},
            "words": ["cupom"]
          }
        }
        """#)
        XCTAssertEqual(try read(recipe.text), recipe)
    }

    func testNumbersSurviveTheTrip() throws {
        for share in ["0.1", "33.3", "16.67", "0.0001", "999.999", "1000", "14.285714285714286"] {
            let text = recipe().replacingOccurrences(of: #""share":1"#, with: #""share":\#(share)"#)
            let first = try read(text)
            XCTAssertEqual(first.lanes[0].share, Double(share))
            XCTAssertEqual(try read(first.text), first)
        }
        XCTAssertTrue(try read(recipe(top: #","discovery":-0.0"#)).text.contains("\"discovery\": 0\n"))
    }

    func testAZeroWeightIsNoWeight() throws {
        let zero = try read(recipe(top: #","prefer":{"media:video":0}"#))
        let none = try read(recipe(top: #","prefer":{}"#))
        XCTAssertEqual(zero, none)
        XCTAssertEqual(zero.text, none.text)
        XCTAssertFalse(zero.text.contains("prefer"))
        var set = none
        set.prefer = ["media:video": 0]
        XCTAssertEqual(set.text, none.text)
    }

    func testTheNameIsNotTheAlgorithm() throws {
        let first = try read(recipe())
        var second = first
        second.name = "another"
        XCTAssertNotEqual(first.text, second.text)
        XCTAssertEqual(first.digest, second.digest)
        XCTAssertNotNil(first.digest.range(of: "^[0-9a-f]{16}$", options: .regularExpression))
        second.lanes[0].share = 2
        XCTAssertNotEqual(first.digest, second.digest)
    }

    // MARK: - Problems

    func testTellsEveryProblemAtOnce() {
        let text = #"{"format":"feedmine.recipe","version":1,"name":"x","lanes":[{"name":"x","share":0,"from":{"topic":["science"]}}]}"#
        let found = problems(text)
        XCTAssertEqual(found.map(\.path), ["lanes[0].share", "lanes[0].from.topic[0]"])
        XCTAssertTrue(found[1].message.contains("\"technology-science\""), found[1].message)
        XCTAssertEqual(RecipeProblems(all: found).text, found.map { "\($0.path): \($0.message)" }.joined(separator: "\n"))
    }

    func testNamesCloseValues() throws {
        func message(_ from: String) throws -> String { try XCTUnwrap(problems(recipe(from: from)).first).message }
        XCTAssertTrue(try message(#"{"region":["brazil"]}"#).contains("\"countries/brazil\""))
        XCTAssertTrue(try message(#"{"region":["countries/brasil"]}"#).contains("\"countries/brazil\""))
        XCTAssertTrue(try message(#"{"topic":["Technology & Science"]}"#).contains("\"technology-science\""))
        XCTAssertTrue(try message(#"{"media":["podcast"]}"#).contains("\"audio\""))
        XCTAssertTrue(try message(#"{"language":["pt-BR"]}"#).contains("\"pt\""))
        XCTAssertTrue(try message(#"{"topics":["sports"]}"#).contains("\"topic\""))
        let weight = try XCTUnwrap(problems(recipe(top: #","prefer":{"region:brazil":1}"#)).first)
        XCTAssertTrue(weight.message.contains("\"region:countries/brazil\""), weight.message)
    }

    func testANewerVersionSaysSo() {
        for text in [recipe(version: "2"), recipe(from: nested(6), top: #","mood":"calm""#, version: "2")] {
            XCTAssertEqual(problems(text), [
                RecipeProblem(path: "version", message: "this recipe is from a newer version of FeedMine"),
            ])
        }
        for version in ["true", "0", "\"1\"", "null", "1.5"] {
            XCTAssertEqual(problems(recipe(version: version)).map(\.path), ["version"], version)
        }
    }

    func testAStoredRecipeKeepsATopicThatIsGone() throws {
        let text = recipe(from: #"{"topic":["old-topic"],"region":["countries/atlantis"]}"#)
        XCTAssertEqual(try read(text, isStored: true).lanes[0].from.topic, ["old-topic"])
        XCTAssertEqual(problems(text).map(\.path), ["lanes[0].from.topic[0]", "lanes[0].from.region[0]"])
        XCTAssertEqual(problems(recipe(from: #"{"media":["smell"]}"#), isStored: true).count, 1)
    }

    func testRefusesMoreThanOneMegabyte() {
        let found = problems(Data(repeating: UInt8(ascii: "x"), count: RecipeReader.maximumBytes + 1))
        XCTAssertEqual(found.map(\.path), [""])
        XCTAssertTrue(found[0].message.contains("1 MB"), found[0].message)
        XCTAssertEqual(problems(recipe() + String(repeating: " ", count: 900_000)), [])
    }

    func testWhatIsNotARecipe() {
        for text in ["", "hello", "[]", "3", "{\"a\":", String(repeating: "[", count: 100_000)] {
            XCTAssertEqual(problems(text).map(\.path), [""], String(text.prefix(20)))
        }
        XCTAssertEqual(problems("{}").map(\.path), ["format", "version", "name", "lanes"])
        for value in ["null", "3", "true", "\"x\"", "[3]", "{\"x\":null}"] {
            XCTAssertFalse(problems(recipe(from: value)).isEmpty, value)
            XCTAssertFalse(problems(recipe(top: #","exclude":\#(value)"#)).isEmpty, value)
            XCTAssertFalse(problems(recipe(top: #","prefer":\#(value)"#)).isEmpty, value)
        }
        XCTAssertEqual(problems(recipe(lane: #","discovery":true"#)).map(\.path), ["lanes[0].discovery"])
        XCTAssertEqual(problems(recipe(from: #"{"minQuality":70.5}"#)).map(\.path), ["lanes[0].from.minQuality"])
        XCTAssertEqual(problems(recipe(from: #"{"maxAgeHours":1e300}"#)).map(\.path), ["lanes[0].from.maxAgeHours"])
    }

    func testPatternsCoverTheWholeText() {
        XCTAssertEqual(problems(recipe(top: #","languages":["pt\n"]"#)).map(\.path), ["languages[0]"])
        XCTAssertEqual(problems(recipe(top: #","prefer":{"media:video\n":1}"#)).count, 1)
    }

    func testAnAddressIsARealOne() throws {
        for address in ["http://", "https://a b", "https://a.com/x y", "https:///feed", #"https://a.com/\n"#,
                        "https://?q=1", "https://:80/", "ftp://a.com", "https://user@/x"] {
            XCTAssertEqual(problems(recipe(from: #"{"sources":["\#(address)"]}"#)).map(\.path),
                           ["lanes[0].from.sources[0]"], address)
        }
        for address in ["http://a.com", "https://a.com:8080/feed.xml?a=1&b=c#d", "https://user:pw@a.com/",
                        "https://[::1]/x", "https://münchen.de/ação"] {
            XCTAssertEqual(problems(recipe(from: #"{"sources":["\#(address)"]}"#)), [], address)
            XCTAssertNotNil(URL(string: address)?.host, address)
        }
    }

    func testConditionsAreCountedOverTheWholeRecipe() {
        XCTAssertEqual(problems(manyConditions(andOneMore: false)), [])
        for isStored in [false, true] {
            XCTAssertEqual(problems(manyConditions(andOneMore: true), isStored: isStored), [
                RecipeProblem(path: "exclude.matching.any[18]", message: "more than 300 conditions in the recipe"),
            ])
        }
    }

    func testTheDepthLimitAlsoHoldsForExclusions() {
        XCTAssertEqual(problems(recipe(from: nested(5), top: #","exclude":{"matching":\#(nested(5))}"#)), [])
        XCTAssertEqual(problems(recipe(top: #","exclude":{"matching":\#(nested(6))}"#)).map(\.path),
                       ["exclude.matching.not.not.not.not.not"])
        XCTAssertFalse(problems(recipe(from: nested(400))).isEmpty)
        XCTAssertFalse(problems(recipe(from: nested(5000))).isEmpty)
    }

    func testARepeatedValueIsRefused() {
        XCTAssertEqual(problems(recipe(from: #"{"media":["video","video"]}"#)).map(\.path), ["lanes[0].from.media"])
        // Two spellings of one letter are two values to the schema.
        XCTAssertEqual(problems(recipe(from: #"{"about":["caf\u00e9","cafe\u0301"]}"#)), [])
    }

    /// The JSON parser keeps one of the two and says nothing.
    func testAKeyWrittenTwiceIsRefused() {
        func written(_ text: String) -> [String] {
            problems(text).filter { $0.message.contains("written twice") }.map(\.path)
        }
        XCTAssertEqual(problems(recipe(from: #"{"topic":["sports"],"topic":["sports"]}"#)).map(\.path), ["lanes[0].from.topic"])
        XCTAssertEqual(written(recipe(from: #"{"topic":["sports"],"t\u006fpic":["sports"]}"#)), ["lanes[0].from.topic"])
        XCTAssertEqual(written(recipe(from: #"{"any":[{},{"not":{},"media":["text"],"not":{},"not":{}}]}"#)),
                       ["lanes[0].from.any[1].not"])
        XCTAssertEqual(written(recipe(top: #","name":"y""#)), ["name"])
        XCTAssertEqual(written(recipe(top: #","prefer":{"media:video":1,"media:video":2}"#)), ["prefer.media:video"])
        // The same key in two objects, and text that only looks like keys.
        XCTAssertEqual(problems(recipe(from: #"{"any":[{"media":["text"]},{"media":["text"]}]}"#)), [])
        XCTAssertEqual(problems(recipe(from: #"{"about":["a\",\"b\":{","\\\\","[{,","media"],"media":["text"]}"#)), [])
    }

    func testAFloodOfRepeatedKeysStaysShort() {
        let keys = (0..<50_000).map { "\"k\($0 / 2)\":1" }.joined(separator: ",")
        let started = Date()
        XCTAssertEqual(problems(recipe(from: "{\(keys)}")).count, RecipeReader.maximumProblems)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testOnlyUTF8IsRead() throws {
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf32BigEndian] {
            XCTAssertEqual(problems(try XCTUnwrap(recipe().data(using: encoding))).map(\.path), [""])
        }
        XCTAssertEqual(problems(Data([0xEF, 0xBB, 0xBF]) + Data(recipe().utf8)), [])
    }

    /// Two keys that Swift takes for one text must be reported, not stop the app.
    func testKeysThatLookTheSameAreHarmless() {
        XCTAssertEqual(problems(recipe(top: #","\u00e9":1,"e\u0301":2"#)).count, 2)
    }

    /// A hostile file must not cost seconds nor give a report nobody can read.
    func testAFloodOfProblemsStaysShort() {
        let wrong = (0..<60_000).map { "\"topic\($0)\"" }.joined(separator: ",")
        let started = Date()
        let found = problems(recipe(from: #"{"topic":[\#(wrong)]}"#))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(found.count, RecipeReader.maximumProblems)
        let long = problems(recipe(top: #","\#(String(repeating: "k", count: 100_000))":1"#))
        XCTAssertLessThan(RecipeProblems(all: long).text.count, 400)
    }

    // MARK: - Vocabulary

    func testVocabularyComesFromTheSchema() {
        XCTAssertEqual(Self.vocabulary.values(of: .topic).count, 73)
        XCTAssertEqual(Self.vocabulary.values(of: .region).count, 102)
        XCTAssertEqual(Self.vocabulary.values(of: .media), ["text", "audio", "video", "forum"])
        XCTAssertEqual(Self.vocabulary.values(of: .language), [])
        XCTAssertTrue(Self.vocabulary.accepts("pt", for: .language))
        XCTAssertFalse(Self.vocabulary.accepts("pt-BR", for: .language))
        XCTAssertTrue(Self.vocabulary.accepts("sports", for: .topic))
        XCTAssertFalse(Self.vocabulary.accepts("sport", for: .topic))
        XCTAssertThrowsError(try RecipeVocabulary(schema: Data("{}".utf8)))
    }
}
