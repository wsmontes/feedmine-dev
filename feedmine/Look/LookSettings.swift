import FeedDomain
import Foundation
import Observation

/// One thing the reader should know about a look before using it.
struct LookNotice: Identifiable, Hashable, Sendable {
    let id: String
    let text: String
}

/// The app's own look, the ready looks, and the one-time invitation for a reader who updated.
@MainActor
@Observable
final class LookSettings {
    static let shared = LookSettings()

    static let appLookKey = "look.app"
    static let inviteSeenKey = "look.inviteSeen"
    static let invitePendingKey = "look.invitePending"
    private static let onboardingKey = "hasSeenOnboarding"

    private let defaults: UserDefaults

    var appLook: FeedLook {
        didSet {
            guard appLook != oldValue else { return }
            save()
        }
    }

    /// True while the invitation should be shown at the top of the feed.
    private(set) var showsInvite: Bool

    /// The looks ready to choose. Cards is always the second, one tap away.
    static let ready: [(id: String, look: FeedLook)] = [
        ("magazine", .magazine),
        ("cards", .cards),
        ("calm", FeedLook(
            base: .magazine, image: 0.65, density: 0.35, boldness: 0.15, variety: 0.7,
            rhythm: .init(opening: 0.6, rest: 0.25, settleAfter: 2, peakEvery: 12), reach: 60,
            never: ["comic", "questions", "slanted", "headline"]
        )),
        ("compact", FeedLook(
            base: .magazine, image: 0.35, density: 1, boldness: 0.4, variety: 0.7,
            rhythm: .init(opening: 0.6, rest: 0.3, settleAfter: 1, peakEvery: 9), reach: 60
        )),
        ("pictures", FeedLook(
            base: .magazine, image: 1, density: 0.2, boldness: 0.8, variety: 0.8,
            rhythm: .init(opening: 1, rest: 0.7, settleAfter: 6, peakEvery: 4), reach: 60
        )),
    ]

    /// The look a reader starts with and whether the invitation is theirs to see.
    static func first(hasSeenOnboarding: Bool, saved: FeedLook?) -> (look: FeedLook, invites: Bool) {
        if let saved { return (saved, false) }
        return hasSeenOnboarding ? (.cards, true) : (.magazine, false)
    }

    /// Rules that cannot show a story here, in words. A rule whose every form is banned or not drawn cannot act.
    static func summary(of look: FeedLook) -> [LookNotice] {
        let drawn = PageForm.drawnKeys.union(look.custom.keys)
        return look.rules.enumerated().compactMap { index, rule in
            let usable = rule.use.filter { drawn.contains($0) && !look.never.contains($0) }
            guard usable.isEmpty else { return nil }
            return LookNotice(
                id: "rule-\(index)",
                text: String(localized: "Rule \(index + 1) asks for forms that cannot be drawn here.")
            )
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.appLookKey)
            .flatMap { try? JSONDecoder().decode(FeedLook.self, from: $0) }
        let seen = defaults.bool(forKey: Self.inviteSeenKey)
        if let saved {
            appLook = saved
            showsInvite = defaults.bool(forKey: Self.invitePendingKey) && !seen
        } else if defaults.bool(forKey: Self.onboardingKey) {
            // An updater keeps the cards at once, and the invitation has its own pending flag: clearing or
            // repeating onboarding must not turn the same reader into a new install later.
            appLook = .cards
            defaults.set(true, forKey: Self.invitePendingKey)
            showsInvite = !seen
            save()
        } else {
            appLook = .magazine
            defaults.set(false, forKey: Self.invitePendingKey)
            showsInvite = false
            save()
        }
    }

    /// The reader picked a look on purpose.
    func setAppLook(_ look: FeedLook) {
        appLook = look
        if showsInvite { endInvite() }
    }

    func acceptInvite() {
        appLook = .magazine
        endInvite()
    }

    func declineInvite() {
        appLook = .cards
        endInvite()
    }

    /// Closed without choosing: stays on the cards, and the invitation never comes back.
    func dismissInvite() {
        if appLook.base == nil || appLook.base == .cards { appLook = .cards }
        endInvite()
    }

    /// Reads the look written as JSON by the reader. Returns the problems with their place, or nil when saved.
    @discardableResult
    func apply(text: String) -> RecipeProblems? {
        do {
            let look = try Self.look(fromText: text)
            setAppLook(look)
            return nil
        } catch let problems as RecipeProblems {
            return problems
        } catch {
            return RecipeProblems(all: [RecipeProblem(path: "look", message: "could not read this look")])
        }
    }

    /// The look block as JSON, checked as the recipe reader checks it, so the message says where.
    static func look(fromText text: String) throws -> FeedLook {
        guard let vocabulary = OPMLParser.recipeVocabulary else {
            throw RecipeProblems(all: [RecipeProblem(path: "", message: "the schema of recipes is missing")])
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1 << 20 else {
            throw RecipeProblems(all: [RecipeProblem(path: "look", message: "write the look as a JSON object")], kind: .brokenJSON)
        }
        let wrapped = #"{"format":"feedmine.recipe","version":1,"name":"Look","lanes":[{"name":"All","share":1,"from":{}}],"look":\#(trimmed)}"#
        let recipe = try RecipeReader.read(Data(wrapped.utf8), vocabulary: vocabulary)
        return recipe.look ?? FeedLook()
    }

    private func endInvite() {
        showsInvite = false
        defaults.set(true, forKey: Self.inviteSeenKey)
        defaults.set(false, forKey: Self.invitePendingKey)
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(appLook), forKey: Self.appLookKey)
    }
}
