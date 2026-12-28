import XCTest
@testable import FeedDomain

final class FeedLookTests: XCTestCase {
    /// The digest of each recipe under `RecipeFixtures/valid` before a recipe could say how it looks.
    private static let digestsWithoutLook = [
        "schema-climate-and-the-amazon.json": "b622d63afb80684c",
        "schema-ideas-slowly.json": "a4d2fe183614f8c8",
        "schema-manha-sem-barulho.json": "31510dc1885cd94d",
        "schema-world-news-fast.json": "ca2d3bc72083f4a3",
        "t1-01-vago.json": "5a140188e1ee1c20",
        "t1-02-tom.json": "6d1cbef45e367f4d",
        "t1-03-nomes.json": "beb89c2f03a191b8",
        "t1-04-nicho.json": "c54e8a2f0c5cda20",
        "t1-05-duas-ideias.json": "c15f975c209d4efe",
        "t1-06-duracao.json": "916ab1c873495a6c",
        "t1-07-editar.json": "f36cbc90f10ccad3",
        "t1-08-misturar.json": "a705454251a877ee",
        "t1-09-complexo.json": "2ba1af381f0427a9",
        "t1-10-sobre-pais.json": "5ac0a292fa5329f7",
        "t2-02-tom.json": "1f4436e53877825f",
        "t2-03-nomes.json": "902f345955bce91f",
        "t2-05-duas-ideias.json": "0e40db2cb2affabd",
        "t2-07-editar.json": "bc1d22df51c4b74b",
        "t2-08-misturar.json": "1ea2dfb382a6312b",
        "t2-09-complexo.json": "018ee842abfe6955",
        "t2-10-sobre-pais.json": "facc46515ee10dbc",
        "t2-11-novo-familia.json": "c89c18abba718da3",
        "t2-12-novo-so-podcast.json": "4378f797eec9a675",
        "t2-13-novo-estudo.json": "104d3c97fe031b49",
        "t3-02-tom.json": "4f6e85860a70cfa1",
        "t3-11-novo-familia.json": "d0ba837611ad3c0e",
        "t3-12-novo-so-podcast.json": "3ebf695f98667c9e",
    ]

    private func recipe(look: FeedLook? = nil, lane: FeedLook? = nil) -> FeedRecipe {
        FeedRecipe(
            name: "x", lanes: [.init(name: "x", share: 1, look: lane)], prefer: ["media:video": 1],
            discovery: 0.5, exclude: .init(words: ["spoiler"]), look: look
        )
    }

    private var full: FeedLook {
        FeedLook(
            base: .magazine, image: 0, density: 0.5, boldness: 0.6, variety: 0.8,
            rhythm: .init(opening: 1, rest: 0.4, settleAfter: 4, peakEvery: 7), reach: 60,
            forms: ["plates": 1.5, "headline": -1, "comic": 0], never: ["comic"],
            rules: [.init(when: .init(picture: ["own"], shows: ["face"]), use: ["faces"])],
            custom: [
                "faces": CustomForm(
                    name: "Faces", arrange: .grid, count: 3, columns: 3, lead: true,
                    picture: .styled(.init(shape: .circle, focus: .face, size: .half, frame: .shadow, tilt: -2)),
                    title: .init(place: .over, size: .descending, align: .right), background: "#f2c14e",
                    measure: .duration, energy: 0.6, weight: 82,
                    needs: .init(
                        topic: ["arts"], media: ["video"], names: ["Ana"], titleOver: 1, titleUnder: 70,
                        longerThan: 0, all: [.init(shape: ["tall"])], any: [.init(shows: ["food"])],
                        not: .init(picture: ["none"])
                    ),
                    why: "faces up close"
                ),
                "bare": CustomForm(picture: .noPicture),
            ],
            prefer: ["lead:picture": 0.6, "company:grouped": 0.3, "tone:bold": 0]
        )
    }

    func testLookIsWrittenAfterPreferInTheManualsOrder() {
        XCTAssertEqual(recipe(look: full).text, """
        {
          "format": "feedmine.recipe",
          "version": 1,
          "name": "x",
          "lanes": [
            {
              "name": "x",
              "share": 1,
              "from": {}
            }
          ],
          "prefer": {
            "media:video": 1
          },
          "discovery": 0.5,
          "exclude": {
            "words": ["spoiler"]
          },
          "look": {
            "base": "magazine",
            "image": 0,
            "density": 0.5,
            "boldness": 0.6,
            "variety": 0.8,
            "rhythm": {
              "opening": 1,
              "rest": 0.4,
              "settleAfter": 4,
              "peakEvery": 7
            },
            "sets": {
              "reach": 60
            },
            "forms": {
              "headline": -1,
              "plates": 1.5
            },
            "never": ["comic"],
            "rules": [
              {
                "when": {
                  "picture": ["own"],
                  "shows": ["face"]
                },
                "use": ["faces"]
              }
            ],
            "custom": {
              "bare": {
                "picture": false
              },
              "faces": {
                "name": "Faces",
                "arrange": "grid",
                "count": 3,
                "columns": 3,
                "lead": true,
                "picture": {
                  "shape": "circle",
                  "focus": "face",
                  "size": "half",
                  "frame": "shadow",
                  "tilt": -2
                },
                "title": {
                  "place": "over",
                  "size": "descending",
                  "align": "right"
                },
                "background": "#f2c14e",
                "measure": "duration",
                "energy": 0.6,
                "weight": 82,
                "needs": {
                  "topic": ["arts"],
                  "media": ["video"],
                  "names": ["Ana"],
                  "titleOver": 1,
                  "titleUnder": 70,
                  "longerThan": 0,
                  "all": [
                    {
                      "shape": ["tall"]
                    }
                  ],
                  "any": [
                    {
                      "shows": ["food"]
                    }
                  ],
                  "not": {
                    "picture": ["none"]
                  }
                },
                "why": "faces up close"
              }
            },
            "prefer": {
              "company:grouped": 0.3,
              "lead:picture": 0.6
            }
          }
        }
        """)
    }

    func testALaneWritesItsLookLast() {
        XCTAssertTrue(recipe(lane: FeedLook(base: .cards)).text.contains("""
              "from": {},
              "look": {
                "base": "cards"
              }
            }
        """))
    }

    func testAShapeIsWrittenAsTheDesignSpellsIt() {
        XCTAssertEqual(
            CustomForm.PictureStyle.Shape.allCases.map(\.rawValue),
            ["own", "1:1", "4:5", "3:2", "16:9", "2:1", "circle"]
        )
    }

    /// A picture left unsaid, one refused and one described are three different things.
    func testAFormTellsNoPictureFromAPictureNotSaid() {
        func written(_ form: CustomForm) -> String { recipe(look: FeedLook(custom: ["a": form])).text }
        XCTAssertTrue(written(CustomForm()).contains(#""a": {}"#))
        XCTAssertTrue(written(CustomForm(picture: .noPicture)).contains(#""picture": false"#))
        XCTAssertTrue(written(CustomForm(picture: .styled(.init(size: .full)))).contains(#""size": "full""#))
    }

    func testPartsThatSayNothingAreNotWritten() {
        let form = CustomForm(title: .init(), needs: StoryCondition())
        XCTAssertTrue(recipe(look: FeedLook(custom: ["a": form])).text.contains(#""a": {}"#))
        // A rule keeps both its halves: a `when` that accepts everything is still the rule's condition.
        let rule = FeedLook.Rule(when: .init(), use: ["card"])
        XCTAssertTrue(recipe(look: FeedLook(rules: [rule])).text.contains(#""when": {},"#))
        // `not` of everything refuses everything, so an empty one is kept.
        let nothing = FeedLook.Rule(when: .init(not: .init()), use: ["card"])
        XCTAssertTrue(recipe(look: FeedLook(rules: [nothing])).text.contains(#""not": {}"#))
    }

    func testARecipeWithoutLookIsWrittenAsBefore() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let vocabulary = try RecipeVocabulary(
            schema: Data(contentsOf: root.appendingPathComponent("feedmine/Resources/recipe-1.schema.json")))
        let folder = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("RecipeFixtures/valid")
        for (name, digest) in Self.digestsWithoutLook {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            let recipe = try RecipeReader.read(data, vocabulary: vocabulary)
            XCTAssertEqual(recipe.digest, digest, name)
        }
    }

    func testALookWithNothingSaidIsNoLook() {
        let empty = recipe(look: FeedLook(forms: ["plates": 0], prefer: ["tone:bold": 0]), lane: FeedLook())
        XCTAssertEqual(empty.text, recipe().text)
        XCTAssertEqual(empty.digest, recipe().digest)
    }

    func testTheLookIsPartOfTheDigest() {
        XCTAssertNotEqual(recipe(look: .cards).digest, recipe().digest)
        XCTAssertNotEqual(recipe(look: .cards).digest, recipe(look: .magazine).digest)
        XCTAssertNotEqual(recipe(lane: .cards).digest, recipe().digest)
        XCTAssertNotEqual(recipe(look: FeedLook(prefer: ["tone:bold": 1])).digest, recipe().digest)
    }

    func testTheMagazine() {
        XCTAssertEqual(FeedLook.magazine, FeedLook(
            base: .magazine, image: 0.6, density: 0.5, boldness: 0.6, variety: 0.8,
            rhythm: .init(opening: 1, rest: 0.4, settleAfter: 4, peakEvery: 7), reach: 60))
        XCTAssertEqual(FeedLook.cards, FeedLook(base: .cards))
    }

    func testLaneLookReplacesOnlyWhatItDeclares() {
        let lane = FeedLook(image: 1).filled(over: .magazine)
        XCTAssertEqual(lane.image, 1)
        XCTAssertEqual(lane.density, 0.5)
        var expected = FeedLook.magazine
        expected.image = 1
        XCTAssertEqual(lane, expected)
    }

    func testEveryDeclaredFieldWins() {
        XCTAssertEqual(full.filled(over: .cards), full)
        XCTAssertEqual(FeedLook().filled(over: full), full)
        let rhythm = FeedLook(rhythm: .init(rest: 0)).filled(over: .magazine).rhythm
        XCTAssertEqual(rhythm, .init(opening: 1, rest: 0, settleAfter: 4, peakEvery: 7))
    }

    func testListsAreReplacedAndKeyedOnesAreMerged() {
        let below = FeedLook(
            forms: ["plates": 1, "comic": 2], never: ["comic"],
            rules: [.init(when: .init(media: ["video"]), use: ["plates"])],
            custom: ["a": CustomForm(name: "below"), "b": CustomForm(name: "kept")],
            prefer: ["tone:bold": 1, "size:large": 1])
        let above = FeedLook(
            forms: ["plates": -1], never: ["headline"],
            rules: [.init(when: .init(media: ["podcast"]), use: ["a"])],
            custom: ["a": CustomForm(count: 2)], prefer: ["tone:bold": -2])
        let filled = above.filled(over: below)
        XCTAssertEqual(filled.forms, ["plates": -1, "comic": 2])
        XCTAssertEqual(filled.never, ["headline"])
        XCTAssertEqual(filled.rules, above.rules)
        // A form is taken whole: the pieces of the one below do not leak into it.
        XCTAssertEqual(filled.custom, ["a": CustomForm(count: 2), "b": CustomForm(name: "kept")])
        XCTAssertEqual(filled.prefer, ["tone:bold": -2, "size:large": 1])
    }

    func testALaneUndoesAWeightOfTheFeedWithAZero() {
        let feed = FeedLook(forms: ["plates": 1.5], prefer: ["tone:bold": 1])
        for lane in [FeedLook(forms: ["plates": 0]), FeedLook(prefer: ["tone:bold": 0])] {
            let undone = recipe(look: feed, lane: lane)
            XCTAssertNotEqual(undone.text, recipe(look: feed).text)
            XCTAssertNotEqual(undone.digest, recipe(look: feed).digest)
        }
        let lane = FeedLook(forms: ["plates": 0], prefer: ["tone:bold": 0])
        XCTAssertTrue(recipe(look: feed, lane: lane).text.contains("""
              "look": {
                "forms": {
                  "plates": 0
                },
                "prefer": {
                  "tone:bold": 0
                }
              }
        """))
        let filled = lane.filledAsLane(over: feed)
        XCTAssertEqual(filled.forms, ["plates": 0])
        XCTAssertEqual(filled.prefer, ["tone:bold": 0])
    }

    func testALaneDoesNotWriteWhatBelongsToTheWholeFeed() {
        let lane = FeedLook(image: 1, variety: 0.1, rhythm: .init(opening: 0.2), reach: 5)
        XCTAssertEqual(recipe(lane: lane).text, recipe(lane: FeedLook(image: 1)).text)
        let onlyTheFeeds = FeedLook(variety: 0.1, rhythm: .init(rest: 0.2), reach: 5)
        XCTAssertEqual(recipe(lane: onlyTheFeeds).text, recipe().text)
    }

    func testALaneDoesNotChangeWhatBelongsToTheWholeFeed() {
        let lane = FeedLook(image: 1, variety: 0.1, rhythm: .init(opening: 0.2), reach: 5)
        var expected = FeedLook.magazine
        expected.image = 1
        XCTAssertEqual(lane.filledAsLane(over: .magazine), expected)
        // Not even where the feed leaves them unsaid.
        XCTAssertEqual(lane.filledAsLane(over: .cards), FeedLook(base: .cards, image: 1))
        // The feed's own look over the app's does change them.
        let feed = lane.filled(over: .magazine)
        XCTAssertEqual(feed.variety, 0.1)
        XCTAssertEqual(feed.rhythm.opening, 0.2)
        XCTAssertEqual(feed.reach, 5)
    }

    func testAnEmptyPartIsOneNotSaid() {
        XCTAssertEqual(recipe(look: FeedLook(), lane: FeedLook()), recipe())
        let empty = CustomForm(picture: .styled(.init()), title: .init(), needs: StoryCondition())
        XCTAssertEqual(empty, CustomForm())
        XCTAssertNil(empty.picture)
        XCTAssertNil(empty.title)
        XCTAssertNil(empty.needs)
    }

    func testAPartEmptiedLaterIsOneNotSaid() {
        var changed = recipe(look: FeedLook(image: 1), lane: FeedLook(image: 1))
        changed.look?.image = nil
        changed.lanes[0].look?.image = nil
        XCTAssertEqual(changed, recipe())
        var form = CustomForm(
            picture: .styled(.init(tilt: 1)), title: .init(size: .huge), needs: .init(media: ["video"]))
        form.picture = .styled(.init())
        form.title?.size = nil
        form.needs?.media = []
        XCTAssertEqual(form, CustomForm())
        form.picture = .noPicture
        form.needs = StoryCondition(not: StoryCondition())
        XCTAssertEqual(form.picture, .noPicture)
        XCTAssertNotNil(form.needs)
    }

    func testCardsWithoutRulesDoNotCompose() {
        XCTAssertFalse(FeedLook.cards.composes)
        XCTAssertTrue(FeedLook.magazine.composes)
        let rule = FeedLook.Rule(when: .init(), use: ["plates"])
        XCTAssertTrue(FeedLook(base: .cards, rules: [rule]).composes)
    }

    func testAPublishedFormIsStoredAndReadBack() throws {
        let stored = try JSONEncoder().encode(full)
        XCTAssertEqual(try JSONDecoder().decode(FeedLook.self, from: stored), full)
    }
}
