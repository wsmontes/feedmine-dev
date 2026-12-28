import Foundation

/// The looks of a feed made of several. Each lane keeps being drawn as it was: what its feed says for it goes down
/// into it, under names no other lane gives to another form, and only what every lane then says alike goes back up.
extension FeedLook {
    /// A lane's look saying by itself all that its feed's says for it, but what belongs to the whole feed.
    ///
    /// `never` and `rules` may come from one each, and one look may not ban every form of its own rule: such a rule
    /// never drew anything, and is left out.
    func standingAlone(over feed: FeedLook) -> FeedLook {
        var look = filledAsLane(over: feed).ofALane
        let banned = Set(look.never)
        look.rules.removeAll { !$0.use.isEmpty && banned.isSuperset(of: $0.use) }
        return look
    }

    /// Takes out of the lanes what all of them say alike.
    static func raising(from lanes: inout [FeedLook]) -> FeedLook {
        var top = FeedLook()
        guard let first = lanes.first else { return top }

        func raise<Value: Equatable>(_ field: WritableKeyPath<FeedLook, Value>, unless nothing: Value) {
            let value = first[keyPath: field]
            guard value != nothing, lanes.allSatisfy({ $0[keyPath: field] == value }) else { return }
            top[keyPath: field] = value
            for index in lanes.indices { lanes[index][keyPath: field] = nothing }
        }
        raise(\.base, unless: nil)
        raise(\.image, unless: nil)
        raise(\.density, unless: nil)
        raise(\.boldness, unless: nil)
        raise(\.never, unless: [])
        raise(\.rules, unless: [])

        func raise<Value: Equatable>(_ field: WritableKeyPath<FeedLook, [String: Value]>, where isKept: (Value) -> Bool) {
            for (key, value) in first[keyPath: field]
            where isKept(value) && lanes.allSatisfy({ $0[keyPath: field][key] == value }) {
                top[keyPath: field][key] = value
                for index in lanes.indices { lanes[index][keyPath: field][key] = nil }
            }
        }
        // A weight of 0 is only written in a lane.
        raise(\.forms) { $0 != 0 }
        raise(\.prefer) { $0 != 0 }
        raise(\.custom) { _ in true }
        return top
    }

    /// Conditions, counted one by one as the reader does.
    var conditions: Int {
        rules.reduce(0) { $0 + $1.when.size } + custom.values.reduce(0) { $0 + ($1.needs?.size ?? 0) }
    }

    fileprivate func renaming(_ names: [String: String]) -> FeedLook {
        func renamed(_ name: String) -> String { names[name] ?? name }
        var look = self
        look.forms = Dictionary(forms.map { (renamed($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        look.never = never.map(renamed)
        look.rules = rules.map { Rule(when: $0.when, use: $0.use.map(renamed)) }
        look.custom = Dictionary(custom.map { (renamed($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        return look
    }
}

extension StoryCondition {
    fileprivate var size: Int { (all + any + [not].compactMap { $0 }).reduce(1) { $0 + $1.size } }
}

/// Gives each of the readers' own forms a name of its own in the whole mix: the first to come keeps the one it had, and
/// another form under it becomes "faces-2".
struct OwnFormNames {
    private struct Original: Hashable {
        let name: String
        let form: CustomForm
    }

    private var given: [Original: String] = [:]
    private var used: Set<String> = []
    /// No new name may be one of these: the app's, and every one the recipes already use.
    private var taken = FormName.all

    init(of recipes: [FeedRecipe]) {
        for recipe in recipes {
            for look in [recipe.look] + recipe.lanes.map(\.look) { taken.formUnion((look?.custom ?? [:]).keys) }
        }
    }

    mutating func apply(to look: FeedLook) -> FeedLook {
        var names: [String: String] = [:]
        // Sorted, so that the same recipes always give the same mix.
        for (name, form) in look.custom.sorted(by: { $0.key < $1.key }) {
            let original = Original(name: name, form: form)
            let new = given[original] ?? (used.contains(name) ? free(like: name) : name)
            given[original] = new
            used.insert(new)
            names[name] = new
        }
        return names.isEmpty ? look : look.renaming(names)
    }

    private mutating func free(like name: String) -> String {
        var number = 2
        while true {
            let ending = "-\(number)"
            let new = name.prefix(RecipeWalk.longestFormName - ending.count) + ending
            if taken.insert(String(new)).inserted { return String(new) }
            number += 1
        }
    }
}
