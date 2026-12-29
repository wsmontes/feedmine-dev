import UIKit
import XCTest

@MainActor
final class RecipeJourneyTests: XCTestCase {
    private let app = XCUIApplication()

    override func tearDown() {
        guard testRun?.failureCount ?? 0 > 0 else { return }
        print("SCREEN \(app.staticTexts.allElementsBoundByIndex.prefix(40).map { $0.label })")
    }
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

    /// A reader who updated is invited once; the magazine scrolls, a story opens and comes back to the same place,
    /// and the cards are one tap away in Appearance.
    func testTheLookInvitationLeadsToTheMagazineAndBackToCards() {
        continueAfterFailure = false
        app.launchArguments = [
            "-ui-testing", "-AppleLanguages", "(en)", "-UITestSkipOnboarding", "-UITestResetFilters", "-UITestLookUpdate"
        ]
        app.launch()
        let invite = app.buttons["look-invite-magazine"]
        XCTAssertTrue(invite.waitForExistence(timeout: 45), "the updated reader is invited")
        XCTAssertTrue(app.buttons["look-invite-cards"].exists)
        invite.tap()
        XCTAssertTrue(invite.waitForNonExistence(timeout: 10), "the invitation is gone after accepting")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 60), "the magazine shows stories")
        let magazinePage = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'page-' AND identifier != 'page-card'")
        ).firstMatch
        XCTAssertTrue(magazinePage.waitForExistence(timeout: 20), "the accepted look draws magazine pages")
        var seen = Set<String>()
        for _ in 0..<20 {
            for card in cards.allElementsBoundByIndex where card.exists && card.isHittable {
                seen.insert(card.identifier)
            }
            app.swipeUp(velocity: 480)
        }
        XCTAssertGreaterThanOrEqual(seen.count, 20, "20 pages of the magazine were scrolled")
        let card = cards.allElementsBoundByIndex.first { $0.exists && $0.isHittable }!
        let same = card.identifier
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.72)).tap()
        let close = app.navigationBars.buttons["Close"].firstMatch
        if close.waitForExistence(timeout: 20) { close.tap() } else { app.buttons["Close"].firstMatch.tap() }
        XCTAssertTrue(
            waitUntil(10) { self.app.descendants(matching: .any)[same].exists },
            "the same story is still on screen after closing it"
        )
        app.buttons["more-menu"].firstMatch.tap()
        tap("Settings")
        let look = app.descendants(matching: .any).matching(identifier: "settings.look").firstMatch
        for _ in 0..<6 where !look.exists { app.swipeUp() }
        XCTAssertTrue(look.waitForExistence(timeout: 10))
        look.tap()
        let cardsChoice = app.buttons["look-ready-cards"].firstMatch
        XCTAssertTrue(cardsChoice.waitForExistence(timeout: 15))
        cardsChoice.tap()
        app.navigationBars.buttons.firstMatch.tap()
        if app.buttons["Done"].firstMatch.waitForExistence(timeout: 5) { app.buttons["Done"].firstMatch.tap() }
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(
            app.descendants(matching: .any)["page-card"].firstMatch.waitForExistence(timeout: 20),
            "choosing Cards leaves the magazine pages behind"
        )
    }

    private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        return condition()
    }
}
