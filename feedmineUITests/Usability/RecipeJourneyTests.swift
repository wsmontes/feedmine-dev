import UIKit
import XCTest

@MainActor
final class RecipeJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private var cards: XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'feed-item-'"))
    }

    private func tap(_ id: String, scroll: Bool = false) {
        let control = app.buttons[id].firstMatch
        if scroll {
            for _ in 0..<15 where !control.isHittable { app.swipeUp(velocity: 520) }
        }
        XCTAssertTrue(control.waitForExistence(timeout: 15), id)
        control.tap()
    }

    private func paste() {
        tap("more-menu")
        tap("recipe-paste")
        tap("recipe-receive")
    }

    func testRecipeRoundTrip() {
        continueAfterFailure = false
        // A second run on the same phone must not trigger FeedMine's duplicate-name suffix.
        let name = "Manhã sem barulho " + String(UUID().uuidString.prefix(6))
        let json = """
        {
          "format": "feedmine.recipe",
          "version": 1,
          "name": "\(name)",
          "lanes": [
            {
              "name": "Ciência",
              "share": 30,
              "from": {
                "topic": ["technology-science"]
              }
            },
            {
              "name": "Cultura",
              "share": 25,
              "from": {
                "topic": ["arts-culture"]
              }
            },
            {
              "name": "Natureza",
              "share": 15,
              "from": {
                "topic": ["nature-animals"]
              }
            },
            {
              "name": "Outras",
              "share": 30,
              "from": {}
            }
          ]
        }
        """
        app.launchArguments = ["-ui-testing", "-AppleLanguages", "(en)", "-UITestSkipOnboarding", "-UITestResetFilters"]
        app.launch()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 60))
        UIPasteboard.general.string = "Here is your recipe.\n" + json + "\nEnjoy!"
        paste()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 45))
        for lane in ["Ciência", "Cultura", "Natureza", "Outras"] {
            let row = app.descendants(matching: .any)["recipe-lane-" + lane]
            for _ in 0..<4 where !row.exists { app.swipeUp(velocity: 360) }
            XCTAssertTrue(row.exists, lane)
        }
        tap("recipe-save", scroll: true)
        tap("recipe-open-now")
        XCTAssertTrue(app.buttons["recipe-open-now"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 60))
        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(300)
        while seen.count < 100 && Date() < deadline {
            for card in cards.allElementsBoundByIndex where card.exists && card.isHittable {
                seen.insert(card.identifier)
            }
            app.swipeUp(velocity: 550)
        }
        XCTAssertGreaterThanOrEqual(seen.count, 100)
        tap("more-menu")
        tap("Copy recipe")
        XCTAssertTrue(app.staticTexts["Recipe copied"].waitForExistence(timeout: 10))
        // Paste again through the system control, then go back to inspect the exact original clipboard text.
        paste()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 45))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let editor = app.textViews["recipe-json"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, json)
    }
}
