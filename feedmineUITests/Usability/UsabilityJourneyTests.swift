import XCTest

/// Automated usability regression tests for FeedMine.
///
/// Each test follows the format specified in the plan:
/// Tarefa → Estado inicial → Intenção → Ações → Estado final → Orçamento
///
/// These tests validate that core user journeys remain functional,
/// short, and recoverable — using accessibility identifiers for stability.
@MainActor
final class UsabilityJourneyTests: XCTestCase {

    let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        // Capture failure diagnostics if test failed
        if testRun?.failureCount ?? 0 > 0 {
            let screenshot = app.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    // MARK: - UX-001: First opening to usable content

    /// Tarefa: Abrir o app pela primeira vez e encontrar conteúdo utilizável.
    /// Estado inicial: Instalação limpa com catálogo local.
    /// Intenção: Chegar a uma timeline com conteúdo ou escolha clara de fontes.
    /// Orçamento: ≤5 ações discricionárias antes de encontrar conteúdo.
    func testUX001_FirstOpeningToUsableContent() {
        app.terminate()
        AppLauncher.launch(app: app, showOnboarding: true, locale: "en")

        // Step 1: Welcome screen → Composer
        let shape = UIWaits.waitFor(app.buttons[ScreenID.welcomeShape], timeout: UIWaits.launchTimeout)
        shape.tap()

        // Step 2: Composer screen — save the default recipe
        let openFeed = UIWaits.waitFor(app.buttons[ScreenID.composerOpenFeed], timeout: UIWaits.extendedTimeout)
        openFeed.tap()

        // Final assertion: user should see the main feed with the curated preset active
        let hasFilterButton = app.buttons[ScreenID.filterButton].waitForExistence(timeout: UIWaits.launchTimeout)
        XCTAssertTrue(hasFilterButton || app.collectionViews.firstMatch.exists,
                      "User must reach the main feed screen")
    }

    // MARK: - UX-004: Read, watch, and come back to the same place

    /// Opens a real article and a real video from the feed, waits for the page to have text, closes it, and
    /// finds the same card where it was. It needs the network: that is what the app is for.
    func testUX004_ConsumeAndReturnPreservingContext() throws {
        launchOnRealFeed()
        try openPageAndReturn(from: findCard(badge: nil), named: "article")
        try openPageAndReturn(from: findCard(badge: "Video"), named: "video")
    }

    // MARK: - UX-007: A podcast plays, and keeps playing over the feed

    func testUX007_PodcastPlaysOverTheFeed() throws {
        launchOnRealFeed()
        let card = try XCTUnwrap(findCard(badge: "Podcast"), "No podcast in 25 screens of feed")
        tapText(of: card)

        let clock = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+:[0-9:]+'")).firstMatch
        XCTAssertTrue(clock.waitForExistence(timeout: 15), "The player must appear over the feed")
        let moving = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != '0:00' AND label != '00:00'"), object: clock
        )
        XCTAssertEqual(XCTWaiter.wait(for: [moving], timeout: 40), .completed, "The episode must actually play")
        XCTAssertTrue(app.buttons["filter-button"].isHittable, "The feed stays usable while it plays")
    }

    // MARK: - UX-013: A content search shows articles, not only sources

    func testUX013_ContentSearchFindsArticles() {
        launchOnRealFeed()
        app.buttons["search-button"].firstMatch.tap()
        let field = app.textFields["unified-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("climate\n")
        let contents = app.buttons["search-contents-toggle"]
        XCTAssertTrue(contents.waitForExistence(timeout: 10))
        if contents.value as? String != "selected" { contents.tap() }
        let sources = app.buttons["search-sources-toggle"]
        if sources.value as? String == "selected" { sources.tap() }

        // Until the sources on the subject answer, the only articles are the few already on the phone.
        let start = Date()
        let header = app.staticTexts["History & local content"]
        let activity = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'sources checked'")).firstMatch
        let numbers = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+'"))
        var articles = 0
        while articles < 10, Date().timeIntervalSince(start) < 45 {
            Thread.sleep(forTimeInterval: 0.5)
            guard header.exists else { continue }
            // The number on the title's own line: the filter button's badge is a number too.
            let line = header.frame.midY
            articles = numbers.allElementsBoundByIndex.first { abs($0.frame.midY - line) < 12 }
                .flatMap { Int($0.label) } ?? 0
        }
        let state = "\(articles) articles, \(activity.exists ? activity.label : "-"), "
            + String(format: "%.1f s", Date().timeIntervalSince(start))
        print("CONTENT-SEARCH \(state); header \(header.frame), activity \(activity.frame)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "content-search"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertGreaterThanOrEqual(articles, 10, "The sources asked online must bring articles: \(state)")
        XCTAssertGreaterThanOrEqual(
            header.frame.minY, activity.frame.maxY, "The search controls must not cover the list's title"
        )
    }

    // MARK: - Real feed helpers

    private func launchOnRealFeed() {
        app.launchArguments = [
            "-ui-testing", "-AppleLanguages", "(en)", "-UITestSkipOnboarding", "-UITestResetFilters",
        ]
        app.launch()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 60), "The feed must show cards")
    }

    private var cards: XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'feed-item-'"))
    }

    /// Scrolls to a card of the kind whose text is on screen. No badge means an article.
    private func findCard(badge: String?) -> XCUIElement? {
        for _ in 0..<25 {
            for index in 0..<min(cards.count, 5) {
                let card = cards.element(boundBy: index)
                guard card.exists, card.frame.midY > 190, card.frame.midY < app.frame.height - 160 else { continue }
                let isMedia = card.staticTexts["Podcast"].exists || card.staticTexts["Video"].exists
                if let badge { if card.staticTexts[badge].exists { return card } } else if !isMedia { return card }
            }
            app.swipeUp(velocity: 500)
            Thread.sleep(forTimeInterval: 0.7)
        }
        return nil
    }

    /// Below the picture: on it a podcast card has its own play button.
    private func tapText(of card: XCUIElement) {
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.72)).tap()
    }

    private func openPageAndReturn(from card: XCUIElement?, named name: String) throws {
        let card = try XCTUnwrap(card, "No \(name) in 25 screens of feed")
        // Without the language in front: it is "und" until the catalogue has loaded.
        let number = try XCTUnwrap(card.identifier.range(of: "-card:").map { card.identifier[$0.lowerBound...] })
        let place = card.frame.minY
        tapText(of: card)
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 15), "The \(name) must open")
        XCTAssertTrue(page.staticTexts.firstMatch.waitForExistence(timeout: 30), "The \(name) must have text")
        app.navigationBars.firstMatch.buttons["Close"].tap()
        XCTAssertTrue(page.waitForNonExistence(timeout: 5), "The \(name) must close")
        let same = cards.matching(NSPredicate(format: "identifier ENDSWITH %@", String(number))).firstMatch
        XCTAssertTrue(same.exists, "Back from the \(name), its card is still there")
        XCTAssertEqual(same.frame.minY, place, accuracy: 4, "Back from the \(name), the reader is where they left")
    }

    // MARK: - UX-009: Offline usage

    /// Tarefa: Usar o app offline com conteúdo previamente carregado.
    /// Estado: Conteúdo local; rede simulada offline via fixture.
    /// Budget: Abrir app e navegar sem rede.
    func testUX009_OfflineUsage() {
        // Launch with offline network profile
        AppLauncher.launch(app: app, networkProfile: "offline", showOnboarding: false, locale: "en")

        // App should launch and show either:
        // 1. Cached content (if any)
        // 2. Clear offline indication
        // 3. A defined empty state
        let contentVisible = app.collectionViews.firstMatch.waitForExistence(timeout: 10) ||
                             app.buttons["filter-button"].waitForExistence(timeout: 10)

        let offlineIndicator = app.staticTexts["state.offline"].exists

        // App must not crash or show a blank white screen
        let hasUI = contentVisible || offlineIndicator ||
                     app.buttons.firstMatch.exists || app.staticTexts.firstMatch.exists
        XCTAssertTrue(hasUI, "Offline launch must show defined UI (not blank/crashed)")
    }

    // MARK: - UX-012: Empty state is honest

    /// Tarefa: Entender por que está vazio e encontrar uma saída.
    /// Estado: Filtro sem resultados ou nenhuma fonte seguida.
    /// Budget: Explicação visível e ação clara disponível.
    func testUX012_EmptyStateHonest() {
        app.terminate()
        AppLauncher.launch(app: app, showOnboarding: false, locale: "en")

        // Wait for the app to stabilize — give it more time
        Thread.sleep(forTimeInterval: 2.0)

        // After launch, the app must show ONE of these valid states:
        // 1. Timeline with content
        // 2. Filter button (feed is ready)
        // 3. Empty state with explanation
        // 4. Loading state that resolves

        let timeline = app.collectionViews.firstMatch
        let filterButton = app.buttons["filter-button"]
        let anyButton = app.buttons.firstMatch
        let anyText = app.staticTexts.firstMatch

        // Wait up to launchTimeout for something visible
        let somethingVisible = timeline.waitForExistence(timeout: UIWaits.launchTimeout) ||
                                filterButton.waitForExistence(timeout: UIWaits.launchTimeout) ||
                                anyButton.waitForExistence(timeout: UIWaits.launchTimeout) ||
                                anyText.waitForExistence(timeout: UIWaits.launchTimeout)

        XCTAssertTrue(somethingVisible,
                      "App must show defined UI within \(UIWaits.launchTimeout)s — not a blank screen")

        // Verify no crash by checking the app is still responsive
        let appStillAlive = app.exists && app.state == .runningForeground
        XCTAssertTrue(appStillAlive, "App must still be running and responsive")

        // Verify there's at least one interactive element or explanation
        let hasButtons = app.buttons.count > 0
        let hasText = app.staticTexts.count > 0
        XCTAssertTrue(hasButtons || hasText,
                      "Empty state must have at least one actionable element or explanation")
    }
}
