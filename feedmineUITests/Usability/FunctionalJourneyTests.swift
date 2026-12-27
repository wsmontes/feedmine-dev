import XCTest

/// The journeys a reader takes with their own things: what they save, collect, search for, add, turn off and
/// block. Each one checks what the reader gets at the end, on the real feed, and not that a screen opened.
@MainActor
final class FunctionalJourneyTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() { continueAfterFailure = false }

    override func tearDown() {
        guard testRun?.failureCount ?? 0 > 0 else { return }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "failure"
        shot.lifetime = .keepAlways
        add(shot)
        print("SCREEN \(app.staticTexts.allElementsBoundByIndex.prefix(40).map { $0.label })")
    }

    func testASavedCardIsInItsBoxAndTheFeedComesBack() throws {
        launch()
        let card = try findCard()
        let title = title(of: card)
        card.buttons["card.bookmark"].tap()
        openFirstBox()
        XCTAssertTrue(cardTitled(title).waitForExistence(timeout: 20), "\(title) must be in its box")

        backToTheFeed()
    }

    /// A box already visited shows what was saved after the visit, and lets go of what was unsaved.
    func testABoxVisitedAgainHasWhatWasSavedSince() throws {
        launch()
        let first = try findCard()
        let firstTitle = title(of: first)
        first.buttons["card.bookmark"].tap()
        openFirstBox()
        XCTAssertTrue(cardTitled(firstTitle).waitForExistence(timeout: 20), "\(firstTitle) must be in its box")

        backToTheFeed()
        app.swipeUp()
        app.swipeUp()
        let second = try findCard()
        let secondTitle = title(of: second)
        XCTAssertNotEqual(firstTitle, secondTitle)
        second.buttons["card.bookmark"].tap()
        openFirstBox()
        XCTAssertTrue(cardTitled(secondTitle).waitForExistence(timeout: 20), "\(secondTitle) was saved after the first visit")
        cardTitled(secondTitle).buttons["card.bookmarkBox"].firstMatch.tap()
        tap(app.buttons["Remove from Box"], "Remove from Box")
        XCTAssertTrue(waitUntil(20) { !self.cardTitled(secondTitle).exists }, "\(secondTitle) must leave the box")
        XCTAssertTrue(cardTitled(firstTitle).exists, "and only that one")

        backToTheFeed()
        openFirstBox()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(cardTitled(secondTitle).exists, "\(secondTitle) was taken out of the box")
    }

    /// It stayed on "Loading your feed" for good: the box refused the page the filter asked for.
    func testALanguageChosenOverAnOpenBoxBringsItsFeed() throws {
        launch()
        let card = try findCard()
        let title = title(of: card)
        card.buttons["card.bookmark"].tap()
        openFirstBox()
        XCTAssertTrue(cardTitled(title).waitForExistence(timeout: 20), "\(title) must be in its box")

        tap(app.buttons["filter-button"], "Filters")
        let portuguese = app.buttons["language-pt"]
        for _ in 0..<8 where !portuguese.isHittable { app.swipeUp(velocity: 400) }
        tap(portuguese, "Portuguese")
        tap(app.buttons["filter-done"], "Done")
        XCTAssertTrue(waitUntil(60) { self.cards.count > 1 && !self.cardTitled(title).exists }, "The feed must come")
        XCTAssertFalse(app.staticTexts["Favorites"].exists, "The box is closed")
    }

    func testACollectedSourceHasItsOwnFeedAndFilter() throws {
        launch()
        let card = try findCard()
        let source = source(of: card)
        let name = "Journey \(Int.random(in: 1000...9999))"
        openMenu(of: card, "Add Source to Collection")
        type(name, into: app.textFields["Collection name"])
        tap(app.buttons["Create Collection"], "Create Collection")
        tap(app.navigationBars.buttons["Done"], "Done")

        more("Source Collections")
        tap(app.staticTexts[name], "the collection")
        tap(app.buttons["Open Collection Feed"], "Open Collection Feed")
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ posts' OR label == '1 sources'"))
                .firstMatch.waitForExistence(timeout: 30), "The collection's feed must open"
        )
        tap(app.navigationBars.buttons["Done"].firstMatch, "Done")
        tap(app.navigationBars[name].buttons.firstMatch, "Back")
        tap(app.navigationBars.buttons["Done"].firstMatch, "Done")

        choosePreset(name)
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 }, "The collection must fill the feed")
        XCTAssertEqual(Set(sourcesOnScreen()), [source], "Only the collected source may be in it")
    }

    func testASearchSavedAsASmartBookmarkBecomesAFeed() {
        launch()
        app.buttons["search-button"].firstMatch.tap()
        type("music\n", into: app.textFields["unified-search-field"])
        XCTAssertTrue(app.staticTexts["Stories"].waitForExistence(timeout: 45))
        more("Save as Smart Bookmark")
        tap(app.alerts.buttons["Save"], "Save")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 }, "The saved search must open as a feed")

        app.terminate()
        launch(fresh: false)
        choosePreset("music")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 }, "and must still be there after a relaunch")

        more("Delete Smart Bookmark")
        tap(app.alerts.buttons["Delete"], "Delete")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 1 }, "The feed must come back")
    }

    func testAFeedAddedByAddressCanBeFoundAndRead() {
        launch()
        more("Add Feed")
        let field = app.textFields.firstMatch.waitForExistence(timeout: 10) ? app.textFields.firstMatch : app.textViews.firstMatch
        type("https://www.githubstatus.com/history.rss", into: field)
        tap(app.navigationBars.buttons["Add"], "Add")
        let all = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Import All'")).firstMatch
        if all.waitForExistence(timeout: 30) { all.tap() }
        let done = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'imported' OR label CONTAINS 'already in'"))
        XCTAssertTrue(done.firstMatch.waitForExistence(timeout: 40), "The address must be imported")
        app.navigationBars.buttons.firstMatch.tap()

        app.buttons["search-button"].firstMatch.tap()
        type("GitHub Status\n", into: app.textFields["unified-search-field"])
        let sources = app.buttons["search-sources-toggle"]
        if sources.waitForExistence(timeout: 10), sources.value as? String != "selected" { sources.tap() }
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'source-result-' AND label CONTAINS[c] 'GitHub Status'"))
        tap(row.firstMatch, "the added source", timeout: 30)
        XCTAssertTrue(posts.firstMatch.waitForExistence(timeout: 30), "Its posts must show")
    }

    func testLastClickedShowsWhatWasOpened() throws {
        launch()
        let card = try findCard()
        let title = title(of: card)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.72)).tap()
        tap(app.navigationBars.buttons["Close"], "Close", timeout: 20)
        choosePreset("Last clicked")
        XCTAssertTrue(cardTitled(title).waitForExistence(timeout: 30), "\(title) was the last one opened")
    }

    /// What a new reader opens in: every other journey starts from everything.
    func testTheFeedOpensInHigherQualityAndItCanBeTurnedOff() {
        launch()
        choosePreset("Higher Quality")
        app.terminate()
        launch(fresh: false)
        let first = cards.firstMatch.identifier
        choosePreset("Everything")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 && self.cards.firstMatch.identifier != first }, "Everything has its own page")
        app.terminate()
        launch(fresh: false)
        app.buttons["filter-button"].tap()
        XCTAssertTrue(app.buttons["preset-picker"].waitForExistence(timeout: 10))
        let picker = app.buttons["preset-picker"]
        XCTAssertTrue(picker.staticTexts["Everything"].exists, "Turned off, it stays off")
    }

    /// Its pages are short, ending where only the sources nobody picked are left: the next one must be there in time.
    func testHigherQualityHasNoEnd() {
        launch()
        choosePreset("Higher Quality")
        var seen: Set<String> = []
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 })
        for _ in 1...30 {
            app.swipeUp(velocity: 900)
            for card in cards.allElementsBoundByIndex { seen.insert(card.identifier) }
        }
        XCTAssertTrue(waitUntil(20) {
            self.app.swipeUp()
            for card in self.cards.allElementsBoundByIndex { seen.insert(card.identifier) }
            return seen.count >= 45
        }, "Only \(seen.count) cards")
    }

    func testASourceTurnedOffLeavesTheFeed() throws {
        launch()
        let card = try findCard()
        let source = source(of: card)
        // Papers of one group share their name and their stories: the card itself is what must go.
        let turnedOff = app.descendants(matching: .any)[card.identifier]
        openMenu(of: card, "View Source")
        tap(app.buttons["Disable"], "Disable", timeout: 20)
        XCTAssertTrue(app.buttons["Enable"].waitForExistence(timeout: 10))
        tap(app.navigationBars.buttons["Done"], "Done")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 && !turnedOff.exists },
                      "\(source) was turned off and is still in the feed")
        for _ in 0..<12 {
            app.swipeUp()
            guard sourcesOnScreen().contains(source) else { continue }
            // One source in ten shares its name with another ("BBC News" has twelve): only its page says which it is.
            let named = cards.allElementsBoundByIndex.first { $0.exists && self.source(of: $0) == source }
            openMenu(of: try XCTUnwrap(named), "View Source")
            XCTAssertTrue(app.buttons["Disable"].waitForExistence(timeout: 20), "\(source) was turned off and came back")
            return
        }
    }

    func testABlockedWordHidesItsCards() throws {
        launch()
        let card = try findCard()
        let title = title(of: card)
        let word = try XCTUnwrap(
            title.components(separatedBy: CharacterSet.letters.inverted).max { $0.count < $1.count }
        )
        more("Settings")
        let filters = app.buttons["Content Filters"]
        for _ in 0..<5 where !filters.isHittable { app.swipeUp() }
        tap(filters, "Content Filters")
        let add = app.buttons["Add Keywords…"]
        for _ in 0..<5 where !add.isHittable { app.swipeUp() }
        tap(add, "Add Keywords")
        type("Journey", into: app.alerts.textFields.element(boundBy: 0))
        type(word, into: app.alerts.textFields.element(boundBy: 1))
        tap(app.alerts.buttons["Add"], "Add")
        while app.navigationBars.buttons["Done"].firstMatch.exists { app.navigationBars.buttons["Done"].firstMatch.tap(); sleep(1) }
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 && !self.cardTitled(title).exists },
                      "'\(word)' is blocked and \(title) is still shown")
    }

    func testLinksOpenASourceAndImportAFeed() throws {
        launch()
        app.open(try XCTUnwrap(URL(string: "feedmine://source?url=https://www.githubstatus.com/history.rss")))
        XCTAssertTrue(posts.firstMatch.waitForExistence(timeout: 30), "The link must open the source")
        tap(app.navigationBars.buttons["Done"], "Done")
        app.open(try XCTUnwrap(URL(string: "feedmine://import?url=https://www.githubstatus.com/history.rss")))
        let said = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'imported' OR label CONTAINS 'already'"))
        XCTAssertTrue(said.firstMatch.waitForExistence(timeout: 30), "The reader must be told what happened")
    }

    func testAnExportHasTheReadersSources() {
        launch()
        more("Export")
        app.swipeUp()
        let opml = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '<opml'")).firstMatch
        XCTAssertTrue(opml.waitForExistence(timeout: 30), "The export must have content")
        XCTAssertTrue(opml.label.contains("xmlUrl"), "and the sources in it")
        for _ in 0..<4 where !app.buttons["Copy to Clipboard"].isHittable { app.swipeUp() }
        tap(app.buttons["Copy to Clipboard"], "Copy to Clipboard")
    }

    func testABoxIsMadeRenamedAndDeleted() {
        launch()
        tap(app.buttons["bookmark-boxes-button"], "Bookmarks")
        tap(app.buttons["New Box"], "New Box")
        type("Journey", into: app.alerts.textFields.firstMatch)
        tap(app.alerts.buttons["Create"], "Create")
        let made = app.buttons.matching(NSPredicate(format: "identifier == 'bookmarkBox.row' AND label CONTAINS 'Journey'")).firstMatch
        XCTAssertTrue(made.waitForExistence(timeout: 10), "The new box must be listed")
        made.swipeLeft()
        tap(app.buttons["Rename"], "Rename")
        type(" two", into: app.alerts.textFields.firstMatch)
        tap(app.alerts.buttons["Rename"], "Rename")
        let renamed = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Journey two'")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: 10), "and carry its new name")
        renamed.swipeLeft()
        tap(app.buttons["Delete"], "Delete")
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 10), "and go when it is deleted")
        app.buttons["bookmarkBox.row"].firstMatch.swipeLeft()
        XCTAssertFalse(app.buttons["Delete"].waitForExistence(timeout: 2), "The first box cannot be deleted")
    }

    func testClearingTheReadersDataInSettings() throws {
        launch()
        let card = try findCard()
        card.buttons["card.bookmark"].tap()
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.72)).tap()
        tap(app.navigationBars.buttons["Close"], "Close", timeout: 20)
        more("Settings")
        let clear = app.buttons["Clear All Bookmarks"]
        // Clear of the home indicator, which takes the touches at the edge of the screen.
        for _ in 0..<6 where !clear.isHittable || clear.frame.maxY > app.frame.height - 60 { app.swipeUp() }
        XCTAssertFalse(app.staticTexts["0 articles read"].exists, "An opened article was read")
        XCTAssertFalse(app.staticTexts["Bookmarks: 0"].exists, "A saved card is a bookmark")
        tap(app.buttons["Clear Read History"], "Clear Read History")
        tap(app.buttons["Clear All"].firstMatch, "Clear All")
        XCTAssertTrue(app.staticTexts["0 articles read"].waitForExistence(timeout: 10))
        tap(clear, "Clear All Bookmarks")
        tap(app.buttons["Clear All"].firstMatch, "Clear All")
        XCTAssertTrue(app.staticTexts["Bookmarks: 0"].waitForExistence(timeout: 10))
        tap(app.navigationBars.buttons["Done"], "Done")

        choosePreset("Last clicked")
        XCTAssertTrue(app.staticTexts["Nothing opened yet"].waitForExistence(timeout: 20), "An empty page says why")
        XCTAssertTrue(app.staticTexts["The posts you open are kept here."].exists, "and what fills it")
        choosePreset("Everything")
        XCTAssertTrue(waitUntil(30) { self.cards.count > 1 }, "The feed must come back")
    }

    /// Talking to the news takes no setting up: the shortcuts are there, one tap from being added.
    func testTheAssistantsAreOfferedInSettings() {
        launch()
        more("Settings")
        let entry = app.buttons["Talk to your news"]
        for _ in 0..<6 where !entry.isHittable || entry.frame.maxY > app.frame.height - 60 { app.swipeUp(velocity: 500) }
        tap(entry, "Talk to your news")
        XCTAssertTrue(app.buttons["add-shortcut-ChatGPT"].waitForExistence(timeout: 10))
        tap(app.buttons["add-shortcut-Claude"], "Add shortcut")
        XCTAssertTrue(
            app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS 'go to the assistant'")).firstMatch
                .waitForExistence(timeout: 10), "What leaves the phone is said before it is agreed to"
        )
        tap(app.alerts.buttons["Add shortcut"], "Add shortcut")
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 20), "The shortcut must be on its way to Shortcuts")
    }

    /// Articles open here until the reader chooses their browser in Settings.
    func testAnArticleOpensInTheBrowserWhenTheReaderChoseIt() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The phone's browser is its owner's choice")
        #endif
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        launch()
        func openAnArticle() throws { try findCard().coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.72)).tap() }
        try openAnArticle()
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForExistence(timeout: 10), "It opens in FeedMine")
        XCTAssertNotEqual(safari.state, .runningForeground)
        app.navigationBars.buttons.firstMatch.tap()

        more("Settings")
        let articles = app.switches["settings.outside.articles"]
        for _ in 0..<6 where !articles.isHittable || articles.frame.maxY > app.frame.height - 60 { app.swipeUp(velocity: 500) }
        XCTAssertEqual(articles.value as? String, "0")
        articles.switches.firstMatch.tap()
        XCTAssertTrue(waitUntil(5) { articles.value as? String == "1" })
        defer { app.activate(); if articles.isHittable { articles.switches.firstMatch.tap() } }
        tap(app.navigationBars.buttons["Done"], "Done")
        try openAnArticle()
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15), "It opens in the browser")

        app.activate()
        more("Settings")
        for _ in 0..<6 where !articles.isHittable || articles.frame.maxY > app.frame.height - 60 { app.swipeUp(velocity: 500) }
    }

    /// On a phone that has the other apps, which the simulator does not.
    func testAPodcastAndAVideoOpenInTheirOwnApps() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("The simulator has neither app")
        #endif
        for (kind, item, bundle) in [("podcasts", "Open in Apple Podcasts", "com.apple.podcasts"),
                                     ("videos", "Open in YouTube", "com.google.ios.youtube")] {
            launch()
            tap(app.buttons["filter-button"], "Filters")
            let type = app.buttons["content-type-\(kind)"]
            for _ in 0..<8 where !type.isHittable { app.swipeUp(velocity: 400) }
            tap(type, kind)
            tap(app.buttons["filter-done"], "Done")
            XCTAssertTrue(waitUntil(60) { self.cards.count > 1 })
            sleep(2)
            let card = cards.allElementsBoundByIndex.first { $0.frame.midY > 200 && $0.frame.midY < app.frame.height - 160 }
            openMenu(of: try XCTUnwrap(card), item)
            let other = XCUIApplication(bundleIdentifier: bundle)
            XCTAssertTrue(other.wait(for: .runningForeground, timeout: 20), item)
            sleep(6)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = item
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    /// The introduction opened behind Settings, and the button seemed to do nothing.
    func testTheIntroductionCanBeSeenAgain() {
        launch()
        more("Settings")
        let intro = app.buttons["Re-watch Intro"]
        for _ in 0..<6 where !intro.isHittable { app.swipeUp() }
        tap(intro, "Re-watch Intro")
        let shape = app.buttons["Shape my feed"]
        XCTAssertTrue(shape.waitForExistence(timeout: 10) && waitUntil(5) { shape.isHittable }, "The introduction must be in front")
    }

    /// The share sheet was asked of the screen under the open sheet, which cannot show it.
    func testStatsAreSharedFromSettings() {
        launch()
        more("Settings")
        let share = app.buttons["Share My Stats"]
        for _ in 0..<6 where !share.isHittable { app.swipeUp() }
        tap(share, "Share My Stats")
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 15), "The share sheet must open over Settings")
    }

    func testAnExportIsShared() {
        launch()
        more("Export")
        let share = app.buttons["Share"]
        for _ in 0..<6 where !share.isHittable { app.swipeUp() }
        tap(share, "Share")
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 30), "The share sheet must open over Export")
    }

    func testAnAddedSourceCanBeRemoved() throws {
        launch()
        app.open(try XCTUnwrap(URL(string: "feedmine://import?url=https://www.githubstatus.com/history.rss")))
        let said = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'imported' OR label CONTAINS 'already'"))
        XCTAssertTrue(said.firstMatch.waitForExistence(timeout: 30))
        more("Sources")
        let row = app.switches.matching(NSPredicate(format: "label CONTAINS[c] 'githubstatus'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The reader's own sources come first")
        row.swipeLeft()
        tap(app.buttons["Remove"], "Remove")
        XCTAssertTrue(row.waitForNonExistence(timeout: 20), "The source must go")
        XCTAssertTrue(app.buttons["Import OPML File"].exists, "Importing needs no scrolling")
    }

    func testAPostIsSavedFromItsSourcesPage() throws {
        launch()
        openMenu(of: try findCard(), "View Source")
        let page = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'source-feed-'")
        ).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 20))
        let save = page.buttons.matching(identifier: "card.bookmark").firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 30), "The source's posts must be listed")
        for _ in 0..<4 where !save.isHittable { app.swipeUp(velocity: 400); sleep(1) }
        let before = save.value as? String
        save.tap()
        XCTAssertTrue(waitUntil(10) { save.value as? String != before }, "The button must show that the post was saved")
        XCTAssertEqual(before, "not bookmarked")
    }

    func testACollectionIsRenamedAndDeleted() throws {
        launch()
        let name = "Shelf \(Int.random(in: 1000...9999))"
        more("Source Collections")
        tap(app.buttons["Create source collection"], "Create")
        type(name, into: app.alerts.textFields.firstMatch)
        tap(app.alerts.buttons["Create"], "Create")
        let row = app.staticTexts[name]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The new collection must be listed")
        row.swipeLeft()
        tap(app.buttons["Rename"], "Rename")
        type(" b", into: app.alerts.textFields.firstMatch)
        tap(app.alerts.buttons["Rename"], "Rename")
        let renamed = app.staticTexts[name + " b"]
        XCTAssertTrue(renamed.waitForExistence(timeout: 10), "and carry its new name")
        renamed.swipeLeft()
        tap(app.buttons["Delete"], "Delete")
        tap(app.buttons["Delete Collection"], "Delete Collection")
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 10), "and go when it is deleted")
    }

    func testACuratedFeedIsMadeEditedAndDeleted() {
        launch()
        more("Create Curated Feed")
        let shape = app.buttons["welcome-shape"]
        if shape.waitForExistence(timeout: 10) { shape.tap() }
        tap(app.buttons["composer-open-feed"], "Open feed", timeout: 30)
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 }, "The curated feed must show cards")
        let sources = app.descendants(matching: .any).matching(
            NSPredicate(format: "label MATCHES '.*[0-9,]+ sources.*'")
        ).firstMatch
        XCTAssertTrue(sources.waitForExistence(timeout: 10), "The header must say how many sources there are")
        XCTAssertGreaterThan(Int(sources.label.filter(\.isNumber)) ?? 0, 1_000, "A recipe that prefers nothing has everything")

        more("Open Curated Feed hood")
        type(" mine", into: app.textFields["Feed name"])
        tap(app.navigationBars.buttons["Save"], "Save")
        XCTAssertTrue(app.navigationBars["Curated Feed"].waitForNonExistence(timeout: 15), "Saving closes the editor")

        more("Copy recipe")
        more("Export recipe")
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 20), "The recipe goes to the share sheet as a file")
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.lifetime = .keepAlways
        add(picture)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
        XCTAssertTrue(shareSheet.waitForNonExistence(timeout: 10))

        more("Delete Curated Feed")
        tap(app.alerts.buttons["Delete"], "Delete")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 1 }, "The feed must come back")
    }

    func testCountriesStayOffAfterARelaunch() {
        launch()
        func openCountries() {
            tap(app.buttons["filter-button"], "Filters")
            tap(app.buttons["countries-link"], "Countries")
            XCTAssertTrue(app.switches["country-toggle-all"].waitForExistence(timeout: 20))
        }
        func flip() { app.switches["country-toggle-all"].coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap() }
        openCountries()
        if app.switches["country-toggle-all"].value as? String == "0" {
            flip()
            XCTAssertTrue(waitUntil(20) { self.app.switches["country-toggle-all"].value as? String == "1" })
        }
        flip()
        XCTAssertTrue(waitUntil(20) { self.app.switches["country-toggle-all"].value as? String == "0" })
        tap(app.navigationBars.buttons.firstMatch, "Back")
        XCTAssertTrue(app.staticTexts["0 on"].waitForExistence(timeout: 10), "No country is on")
        tap(app.buttons["filter-done"], "Done")
        XCTAssertTrue(waitUntil(45) { self.cards.count > 0 }, "The feed goes on with the other sources")

        app.terminate()
        launch(fresh: false)
        openCountries()
        XCTAssertEqual(app.switches["country-toggle-all"].value as? String, "0", "The choice must be remembered")
    }

    /// Reopened under a language, the page the reader starts on is the one they stay on: it was covered seconds
    /// later, when the filters were read, and came back from the top.
    func testThePageOpenedUnderALanguageStaysWhereTheReaderScrolled() {
        let portuguese = ["-filterLanguages", "(pt)"]
        launch(with: portuguese)
        XCTAssertTrue(waitUntil(60) { self.cards.count > 2 })
        app.swipeUp()
        sleep(3)
        app.terminate()

        launch(fresh: false, with: portuguese)
        app.swipeUp()
        app.swipeUp()
        sleep(1)
        let here = cards.allElementsBoundByIndex.first { $0.frame.midY > 200 && $0.frame.midY < app.frame.height - 100 }
        guard let here else { return XCTFail("A card must be on screen") }
        // The identifier starts with the card's language, which is only known once the catalogue is.
        let id = here.identifier.components(separatedBy: "-card:").last ?? "", place = here.frame.minY
        let card = cards.matching(NSPredicate(format: "identifier ENDSWITH %@", "-card:" + id)).firstMatch
        for second in 0..<20 {
            XCTAssertTrue(card.exists, "The page left \(second) seconds after the reader scrolled")
            XCTAssertEqual(card.frame.minY, place, accuracy: 40, "and it must not move, at \(second) seconds")
            sleep(1)
        }
    }

    /// What was loaded stays readable without a network.
    func testTheFeedOpensOffline() {
        launch()
        XCTAssertTrue(waitUntil(30) { self.cards.count > 2 })
        app.terminate()
        app.launchArguments += ["-network-profile", "offline"]
        app.launch()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 30), "The saved feed must open without a network")
        app.swipeUp()
        XCTAssertGreaterThan(cards.count, 0)
    }

    // MARK: - What a reader does

    private func launch(fresh: Bool = true, with arguments: [String] = []) {
        app.launchArguments = ["-ui-testing", "-AppleLanguages", "(en)", "-UITestSkipOnboarding"]
            + (fresh ? ["-UITestResetFilters"] : []) + arguments
        app.launch()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 60), "The feed must show cards")
    }

    private func openFirstBox() {
        tap(app.buttons["bookmark-boxes-button"], "Bookmarks")
        tap(app.buttons["bookmarkBox.row"].firstMatch, "a box")
    }

    private func backToTheFeed() {
        tap(app.buttons["bookmark-boxes-button"], "Bookmarks")
        tap(app.buttons["All Articles"], "All Articles")
        XCTAssertTrue(waitUntil(30) { self.cards.count > 1 }, "The feed must come back")
    }

    private func more(_ item: String) {
        tap(app.buttons["more-menu"], "More")
        tap(app.buttons[item], item)
    }

    private func choosePreset(_ name: String) {
        tap(app.buttons["filter-button"], "Filters")
        tap(app.buttons["preset-picker"], "the preset picker")
        let option = app.buttons[name]
        for _ in 0..<6 where !option.isHittable {
            // The menu is the narrower list: a swipe on the sheet behind it closes the menu.
            app.collectionViews.allElementsBoundByIndex.min { $0.frame.width < $1.frame.width }?.swipeUp(velocity: 500)
        }
        tap(option, name)
        tap(app.buttons["filter-done"], "Done")
    }

    private func openMenu(of card: XCUIElement, _ item: String) {
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.72)).press(forDuration: 1.2)
        tap(app.buttons[item], item)
    }

    private func type(_ text: String, into field: XCUIElement) {
        tap(field, "the text field")
        field.typeText(text)
    }

    private func tap(_ element: XCUIElement, _ name: String, timeout: TimeInterval = 10) {
        // A sheet that is still leaving covers what is under it.
        XCTAssertTrue(
            element.waitForExistence(timeout: timeout) && waitUntil(5) { element.isHittable },
            "\(name) must be on screen"
        )
        element.tap()
    }

    // MARK: - What a reader sees

    private var shareSheet: XCUIElement { app.otherElements["ActivityListView"] }

    private var cards: XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'feed-item-'"))
    }

    /// The posts of a source's own page.
    private var posts: XCUIElementQuery {
        app.staticTexts.matching(NSPredicate(format: "label MATCHES '[1-9][0-9]* posts'"))
    }

    /// An article whose text is on screen.
    private func findCard() throws -> XCUIElement {
        for _ in 0..<25 {
            for card in cards.allElementsBoundByIndex.prefix(5)
            where card.exists && card.frame.midY > 190 && card.frame.midY < app.frame.height - 160 {
                if !card.staticTexts["Podcast"].exists, !card.staticTexts["Video"].exists,
                   card.buttons["card.bookmark"].isHittable,
                   card.buttons["card.bookmark"].value as? String == "not bookmarked" { return card }
            }
            app.swipeUp(velocity: 500)
            sleep(1)
        }
        throw XCTSkip("No article in 25 screens of feed")
    }

    /// A card's label is "title from source".
    private func title(of card: XCUIElement) -> String {
        card.label.range(of: " from ", options: .backwards).map { String(card.label[..<$0.lowerBound]) } ?? card.label
    }

    private func source(of card: XCUIElement) -> String {
        card.label.range(of: " from ", options: .backwards).map { String(card.label[$0.upperBound...]) } ?? ""
    }

    private func sourcesOnScreen() -> [String] { cards.allElementsBoundByIndex.filter { $0.exists }.map { source(of: $0) } }

    private func cardTitled(_ title: String) -> XCUIElement {
        cards.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return condition()
    }
}
