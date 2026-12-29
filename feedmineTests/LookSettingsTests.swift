import FeedDomain
import XCTest
@testable import feedmine

@MainActor
final class LookSettingsTests: XCTestCase {

    func testANewInstallOpensAsAMagazine() {
        let decision = LookSettings.first(hasSeenOnboarding: false, saved: nil)
        XCTAssertEqual(decision.look, .magazine)
        XCTAssertFalse(decision.invites)
    }

    func testAnUpdateStaysWithCardsAndIsInvited() {
        let decision = LookSettings.first(hasSeenOnboarding: true, saved: nil)
        XCTAssertEqual(decision.look, .cards)
        XCTAssertTrue(decision.invites)
        let saved = FeedLook(image: 0.9)
        let kept = LookSettings.first(hasSeenOnboarding: true, saved: saved)
        XCTAssertEqual(kept.look, saved)
        XCTAssertFalse(kept.invites)
    }

    func testTheInviteAppearsOnce() {
        for action in ["accept", "decline", "dismiss"] {
            let defaults = UserDefaults(suiteName: "look-invite-\(action)-\(UUID().uuidString)")!
            defaults.set(true, forKey: "hasSeenOnboarding")
            let settings = LookSettings(defaults: defaults)
            XCTAssertEqual(settings.appLook, .cards, action)
            XCTAssertTrue(settings.showsInvite, action)
            switch action {
            case "accept": settings.acceptInvite()
            case "decline": settings.declineInvite()
            default: settings.dismissInvite()
            }
            XCTAssertFalse(settings.showsInvite, action)
            let again = LookSettings(defaults: defaults)
            XCTAssertFalse(again.showsInvite, action)
            XCTAssertEqual(again.appLook, action == "accept" ? .magazine : .cards, action)
        }
    }

    func testAnUpdaterKeepsCardsEvenIfOnboardingIsCleared() {
        let defaults = UserDefaults(suiteName: "look-updater-\(UUID().uuidString)")!
        defaults.set(true, forKey: "hasSeenOnboarding")
        let settings = LookSettings(defaults: defaults)
        XCTAssertEqual(settings.appLook, .cards)
        XCTAssertTrue(settings.showsInvite)
        XCTAssertNotNil(defaults.data(forKey: LookSettings.appLookKey), "the updater's cards are saved at once")
        defaults.set(false, forKey: "hasSeenOnboarding")
        let later = LookSettings(defaults: defaults)
        XCTAssertEqual(later.appLook, .cards, "clearing onboarding does not turn the updater into a new install")
        XCTAssertTrue(later.showsInvite)
    }

    func testAReadyLookReplacesTheWholeLookAndAJsonDeletionStaysDeleted() {
        let defaults = UserDefaults(suiteName: "look-whole-\(UUID().uuidString)")!
        defaults.set(false, forKey: "hasSeenOnboarding")
        let settings = LookSettings(defaults: defaults)
        let calm = LookSettings.ready.first { $0.id == "calm" }!.look
        settings.setAppLook(calm)
        XCTAssertFalse(settings.appLook.never.isEmpty)
        settings.setAppLook(.magazine)
        XCTAssertEqual(settings.appLook, .magazine)
        XCTAssertTrue(settings.appLook.never.isEmpty, "Magazine does not keep Calm's bans")
        settings.setAppLook(calm)
        XCTAssertNil(settings.apply(text: #"{"base":"magazine"}"#))
        XCTAssertEqual(settings.appLook.base, .magazine)
        XCTAssertTrue(settings.appLook.never.isEmpty, "deleting never in JSON does not bring it back")
        XCTAssertTrue(settings.appLook.rules.isEmpty)
        XCTAssertTrue(settings.appLook.forms.isEmpty)
        XCTAssertTrue(settings.appLook.custom.isEmpty)
        XCTAssertEqual(LookSettings(defaults: defaults).appLook, settings.appLook)
    }

    func testANewInstallRememberingMagazineIsNotAnUpdate() {
        let defaults = UserDefaults(suiteName: "look-new-\(UUID().uuidString)")!
        defaults.set(false, forKey: "hasSeenOnboarding")
        let settings = LookSettings(defaults: defaults)
        XCTAssertEqual(settings.appLook, .magazine)
        XCTAssertFalse(settings.showsInvite)
        defaults.set(true, forKey: "hasSeenOnboarding")
        let later = LookSettings(defaults: defaults)
        XCTAssertEqual(later.appLook, .magazine, "the new reader keeps the magazine after onboarding")
        XCTAssertFalse(later.showsInvite)
    }

    func testAFeedWithoutLookFollowsTheApp() async throws {
        let settings = LookSettings.shared
        let savedLook = settings.appLook
        let savedPreset = Settings.activePreset
        addTeardownBlock { @MainActor in
            settings.setAppLook(savedLook)
            Settings.activePreset = savedPreset
        }
        settings.setAppLook(.magazine)
        func look(_ preset: PresetSelector, feed: FeedRecipe? = nil) async throws -> FeedLook {
            Settings.activePreset = feed == nil ? preset : .everything
            let store = try FeedStore(inMemory: true)
            if let feed {
                let made = try await store.createCuratedFeed(feed)
                store.setPreset(.curatedFeed(curatedFeedID: made.id, curatedFeedName: made.name))
            }
            let loader = FeedLoader(store: store)
            return SurfaceContextAdapters(clock: FixedSurfaceClock(milliseconds: 1_760_000_000_000))
                .mainFeedInputs(loader: loader).look
        }
        let recipe = FeedRecipe(name: "Mine", lanes: [.init(name: "All", share: 1)])
        let everything = try await look(.everything)
        let filter = try await look(.editorial(.highQuality))
        let search = try await look(.smartFeed(smartFeedID: 1, smartFeedName: "Search"))
        let source = try await look(.collection(collectionID: 1, collectionName: "Sources"))
        let mine = try await look(.curatedFeed(curatedFeedID: 1, curatedFeedName: "Mine"), feed: recipe)
        XCTAssertEqual(everything, .magazine)
        XCTAssertEqual(filter, .magazine)
        XCTAssertEqual(search, .magazine)
        XCTAssertEqual(source, .magazine)
        XCTAssertEqual(mine, .magazine)

        var withLook = recipe
        withLook.look = FeedLook(base: .cards)
        let own = try await look(.curatedFeed(curatedFeedID: 1, curatedFeedName: "Mine"), feed: withLook)
        XCTAssertEqual(own.base, .cards, "a feed's own look goes over the app's")
        XCTAssertEqual(own.image, 0.6, "what it leaves out comes from the app")

        settings.setAppLook(.cards)
        let cards = try await look(.everything)
        XCTAssertEqual(cards, .cards)
    }

    /// Changing the look makes a new page in the same place; coming back gives the same page again.
    func testChangingTheLookKeepsWhatWasRead() throws {
        let settings = LookSettings.shared
        let savedLook = settings.appLook
        let savedPreset = Settings.activePreset
        addTeardownBlock { @MainActor in
            settings.setAppLook(savedLook)
            Settings.activePreset = savedPreset
        }
        Settings.activePreset = .everything
        let store = try FeedStore(inMemory: true)
        let loader = FeedLoader(store: store)
        let adapters = SurfaceContextAdapters(clock: FixedSurfaceClock(milliseconds: 1_760_000_000_000))

        settings.setAppLook(.magazine)
        let magazine = adapters.mainFeed(loader: loader)
        settings.setAppLook(.cards)
        let cards = adapters.mainFeed(loader: loader)
        settings.setAppLook(.magazine)
        let back = adapters.mainFeed(loader: loader)

        XCTAssertEqual(magazine.contextKeyText, cards.contextKeyText, "the reader stays in the same place")
        XCTAssertEqual(magazine.editionID, cards.editionID)
        XCTAssertNotEqual(magazine.plan.editorialRevision, cards.plan.editorialRevision, "a new page under the new look")
        XCTAssertEqual(back.plan.editorialRevision, magazine.plan.editorialRevision, "the page read before is the same")
        XCTAssertEqual(back.contextKeyText, magazine.contextKeyText)
    }

    func testAnInvalidTextIsNotSaved() throws {
        let defaults = UserDefaults(suiteName: "look-text-\(UUID().uuidString)")!
        defaults.set(false, forKey: "hasSeenOnboarding")
        let settings = LookSettings(defaults: defaults)
        let before = settings.appLook
        let problems = settings.apply(text: #"{"image": 2}"#)
        let problem = try XCTUnwrap(problems)
        XCTAssertTrue(problem.text.contains("look.image"), problem.text)
        XCTAssertEqual(settings.appLook, before, "the previous look stays")
        XCTAssertEqual(LookSettings(defaults: defaults).appLook, before)

        XCTAssertNil(settings.apply(text: #"{"base": "magazine", "image": 0.3}"#))
        XCTAssertEqual(settings.appLook.base, .magazine)
        XCTAssertEqual(settings.appLook.image, 0.3)
        XCTAssertEqual(LookSettings(defaults: defaults).appLook.image, 0.3)
    }

    func testALookGoesOutInTheRecipeAndTheAIRequest() throws {
        let recipe = FeedRecipe(name: "Mine", lanes: [.init(name: "All", share: 1)], look: .magazine)
        let text = recipe.text
        let vocabulary = try XCTUnwrap(OPMLParser.recipeVocabulary)
        let read = try RecipeReader.read(Data(text.utf8), vocabulary: vocabulary)
        XCTAssertEqual(read.look, .magazine, "the exported recipe keeps its look")
        let request = RecipeRequest.text(wish: "More pictures", startingFrom: [recipe], schema: "{}")
        XCTAssertTrue(request.contains("\"look\""), "the AI request carries the look it has")
        XCTAssertTrue(request.contains("\"base\":\"magazine\""), request)
    }

    func testARuleThatCanNeverRunIsSaidInWords() {
        let look = FeedLook(
            forms: ["plates": 1], never: ["plates"],
            rules: [.init(when: StoryCondition(), use: ["plates"]), .init(when: StoryCondition(media: ["audio"]), use: ["dates"])]
        )
        let notices = LookSettings.summary(of: look)
        XCTAssertEqual(notices.count, 1)
        XCTAssertFalse(notices[0].text.isEmpty)
    }
}
