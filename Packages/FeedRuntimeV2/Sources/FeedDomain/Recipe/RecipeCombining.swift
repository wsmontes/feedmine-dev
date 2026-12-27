import Foundation

extension FeedRecipe {
    /// One feed made of several, "60% mine, 40% Ana's", by the rule under "HOW TO COMBINE RECIPES" in the schema.
    ///
    /// Every lane accepts what it accepted in its own recipe; only a story that an earlier lane also takes is now
    /// that lane's. So what a recipe says for the whole feed goes down into its lanes, and only what every lane ends
    /// up with stays on top. The lanes come in the order of the recipes and keep their names, repeated or not.
    ///
    /// A lane's share becomes its fraction of its own recipe times the recipe's part, out of 100, with two decimals
    /// and never less than 0.01. Weights of one key are added and then cut at -3 and 3.
    ///
    /// - Parameter parts: each recipe and how much of the feed it is, on any scale: 6 and 4 is 60 and 40.
    /// - Throws: `RecipeProblems` when a part is not more than zero, or the result would pass a limit of the reader.
    ///   Nothing is ever cut off to make it fit.
    public static func combining(_ parts: [(recipe: FeedRecipe, part: Double)], name: String) throws -> FeedRecipe {
        var problems: [RecipeProblem] = []
        if parts.isEmpty { problems.append(RecipeProblem(path: "parts", message: "needs at least one recipe")) }
        for (index, item) in parts.enumerated() where !(item.part > 0 && item.part.isFinite) {
            problems.append(RecipeProblem(path: "parts[\(index)]", message: "must be more than 0"))
        }
        if !(1...80).contains(name.unicodeScalars.count) {
            problems.append(RecipeProblem(path: "name", message: "must have 1 to 80 characters"))
        }
        guard problems.isEmpty else { throw RecipeProblems(all: problems) }

        // Against the largest first, so that adding very large parts cannot reach infinity.
        let largest = parts.map(\.part).max() ?? 1
        let whole = parts.reduce(0) { $0 + $1.part / largest }
        let lanes = parts.flatMap { item in
            let shares = item.recipe.lanes.reduce(0) { $0 + $1.share }
            return item.recipe.lanes.map { lane in
                var lane = lane.standingAlone(in: item.recipe)
                let share = lane.share / shares * (item.part / largest / whole) * 100
                lane.share = max((share * 100).rounded() / 100, 0.01)
                return lane
            }
        }
        var combined = FeedRecipe(name: name, lanes: lanes)
        combined.raiseWhatIsTheSame()
        problems = combined.pastTheLimits()
        guard problems.isEmpty else { throw RecipeProblems(all: problems) }
        return combined
    }

    /// Moves to the top what all lanes say alike, where it means the same.
    private mutating func raiseWhatIsTheSame() {
        guard let first = lanes.first else { return }

        // A language inside `from` replaces the feed's, not the lane's: with one anywhere, the lanes keep theirs.
        if !first.languages.isEmpty, lanes.allSatisfy({
            Set($0.languages) == Set(first.languages) && !$0.from.choosesLanguage
        }) {
            languages = first.languages
            for index in lanes.indices { lanes[index].languages = [] }
        }
        if let value = first.discovery, lanes.allSatisfy({ $0.discovery == value }) {
            discovery = value
            for index in lanes.indices { lanes[index].discovery = nil }
        }
        prefer = first.prefer.filter { entry in lanes.allSatisfy { $0.prefer[entry.key] == entry.value } }
        if let matching = first.exclude.matching, lanes.allSatisfy({ $0.exclude.matching == matching }) {
            exclude.matching = matching
            for index in lanes.indices { lanes[index].exclude.matching = nil }
        }
        let others = lanes.dropFirst().map { Set($0.exclude.words.map { Array($0.utf8) }) }
        exclude.words = first.exclude.words.filter { word in others.allSatisfy { $0.contains(Array(word.utf8)) } }

        let raised = Set(exclude.words.map { Array($0.utf8) })
        for index in lanes.indices {
            for key in prefer.keys { lanes[index].prefer[key] = nil }
            lanes[index].exclude.words.removeAll { raised.contains(Array($0.utf8)) }
        }
    }

    /// What `RecipeReader` would refuse in a recipe put together from ones it accepted.
    private func pastTheLimits() -> [RecipeProblem] {
        var problems: [RecipeProblem] = []
        var conditions = 0
        var addresses = 0
        func say(_ path: String, _ message: String) {
            problems.append(RecipeProblem(path: path, message: message))
        }
        func count(_ condition: Condition) -> Int {
            conditions += 1
            addresses += condition.sources.count
            let parts = condition.all + condition.any + (condition.not.map { [$0] } ?? [])
            return 1 + (parts.map(count).max() ?? 0)
        }
        func check(_ exclude: Exclusion, _ prefer: [String: Double], _ path: String) {
            if let matching = exclude.matching, count(matching) > RecipeReader.maximumDepth {
                say(
                    RecipeReader.join(path, "exclude.matching"),
                    "joining the two exclusions nests more than \(RecipeReader.maximumDepth) levels of conditions"
                )
            }
            if exclude.words.count > 200 {
                say(
                    RecipeReader.join(path, "exclude.words"),
                    "has \(exclude.words.count) words once joined; the most is 200"
                )
            }
            if prefer.count > 100 {
                say(RecipeReader.join(path, "prefer"), "has \(prefer.count) entries once joined; the most is 100")
            }
        }

        if lanes.count > RecipeReader.maximumLanes {
            say("lanes", "the mix has \(lanes.count) lanes; the most is \(RecipeReader.maximumLanes)")
        }
        check(exclude, prefer, "")
        for (index, lane) in lanes.enumerated() {
            _ = count(lane.from)
            check(lane.exclude, lane.prefer, "lanes[\(index)]")
        }
        if conditions > RecipeReader.maximumConditions {
            say("", "the mix has \(conditions) conditions; the most is \(RecipeReader.maximumConditions)")
        }
        if addresses > RecipeReader.maximumAddresses {
            say("", "the mix has \(addresses) addresses; the most is \(RecipeReader.maximumAddresses)")
        }
        if problems.isEmpty, text.utf8.count > RecipeReader.maximumBytes {
            say("", "the mix is larger than 1 MB")
        }
        return problems
    }
}

extension FeedRecipe.Lane {
    /// The lane saying by itself all that its recipe says for it.
    fileprivate func standingAlone(in recipe: FeedRecipe) -> Self {
        var lane = self
        if lane.languages.isEmpty, !recipe.languages.isEmpty {
            // `languages` of a lane adds to a language inside `from`, where the feed's gives way to it.
            if from.choosesLanguage {
                lane.from = from.choosing(recipe.languages)
            } else {
                lane.languages = recipe.languages
            }
        }
        lane.discovery = discovery ?? recipe.discovery
        lane.prefer = recipe.prefer.merging(prefer, uniquingKeysWith: +)
            .filter { $0.value != 0 }
            .mapValues { min(max($0, -3), 3) }
        lane.exclude.matching = Self.either(recipe.exclude.matching, exclude.matching)
        var seen = Set<[UInt8]>()
        lane.exclude.words = (recipe.exclude.words + exclude.words).filter { seen.insert(Array($0.utf8)).inserted }
        return lane
    }

    /// What passes one condition or the other. An `any` that is nothing else is opened up, so as not to nest deeper.
    private static func either(
        _ first: FeedRecipe.Condition?, _ second: FeedRecipe.Condition?
    ) -> FeedRecipe.Condition? {
        guard let first, let second, first != second else { return first ?? second }
        let parts = [first, second].flatMap { condition in
            !condition.any.isEmpty && condition == FeedRecipe.Condition(any: condition.any)
                ? condition.any : [condition]
        }
        var unique: [FeedRecipe.Condition] = []
        for part in parts where !unique.contains(part) { unique.append(part) }
        // The most one list holds.
        return FeedRecipe.Condition(any: unique.count <= 20 ? unique : [first, second])
    }
}

/// How `CompiledRecipe` lays the feed's languages over a condition; the two must agree.
extension FeedRecipe.Condition {
    /// Refusing a language, under `not`, chooses none.
    fileprivate var choosesLanguage: Bool { !language.isEmpty || (all + any).contains(where: \.choosesLanguage) }

    fileprivate func choosing(_ languages: [String]) -> Self {
        guard language.isEmpty else { return self }
        var condition = self
        if all.contains(where: \.choosesLanguage) {
            condition.all = all.map { $0.choosesLanguage ? $0.choosing(languages) : $0 }
        } else if any.contains(where: \.choosesLanguage) {
            condition.any = any.map { $0.choosing(languages) }
        } else {
            condition.language = languages
        }
        return condition
    }
}
