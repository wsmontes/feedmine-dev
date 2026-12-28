import Foundation

extension FeedRecipe {
    /// One feed made of several, "60% mine, 40% Ana's", by the rule under "HOW TO COMBINE RECIPES" in the schema.
    ///
    /// Every lane accepts what it accepted in its own recipe; only a story that an earlier lane also takes is now
    /// that lane's. So what a recipe says for the whole feed goes down into its lanes, and only what every lane ends
    /// up with stays on top. Lanes keep their names, repeated or not; lanes alike in everything but their share are
    /// one, with the shares added up.
    ///
    /// A lane's share becomes its fraction of its own recipe times the recipe's part, out of 100, with two decimals
    /// and never less than 0.01. Weights of one key are added; where one passes -3 or 3, all the weights of that lane
    /// shrink together, so that the same sources still go first.
    ///
    /// Each lane is drawn as it was: its recipe's `look` goes down into it too. `rhythm`, `sets` and `variety`, which no
    /// lane can have, are those of the largest part. Two different forms of the readers' own under one name are both
    /// kept, the second as "faces-2".
    ///
    /// Each recipe's lanes stay in their order, and the lists are merged: the next lane is the narrowest of those the
    /// recipes have next, the first recipe's when they are alike. Listing one recipe after the other would let a broad
    /// lane of the first take everything from the second. Only the next lanes are compared, so a narrow lane that its
    /// own recipe puts after a broad one can still lose stories to a lane of another.
    ///
    /// - Parameters:
    ///   - parts: each recipe and how much of the feed it is, on any scale: 6 and 4 is 60 and 40.
    ///   - breadth: how much a lane takes, such as its number of sources, by the position of its recipe in `parts` and
    ///     of the lane in it. Without it only two things are told apart: a lane naming sources is narrow, and one that
    ///     asks for nothing but a language is broad. A topic is then not seen to be broader than its subtopic.
    /// - Throws: `RecipeProblems`, in words for the reader, when a part is not more than zero, a recipe has no lanes
    ///   or the result would pass a limit of the reader. Nothing is ever cut off to make it fit.
    public static func combining(
        _ parts: [(recipe: FeedRecipe, part: Double)], name: String,
        breadth: ((_ recipe: Int, _ lane: Int) -> Int)? = nil
    ) throws -> FeedRecipe {
        var problems: [RecipeProblem] = []
        func say(_ message: String) { problems.append(RecipeProblem(path: "", message: message)) }
        if parts.isEmpty { say("There is no recipe to mix.") }
        for item in parts {
            if !(item.part > 0 && item.part.isFinite) { say("The part of “\(item.recipe.name)” must be more than 0.") }
            if item.recipe.lanes.isEmpty { say("“\(item.recipe.name)” has no lanes.") }
        }
        if !(1...80).contains(name.unicodeScalars.count) { say("The name of the mix must have 1 to 80 characters.") }
        guard problems.isEmpty else { throw RecipeProblems(all: problems) }

        // Against the largest first, so that adding very large parts cannot reach infinity.
        let largest = parts.map(\.part).max() ?? 1
        let whole = parts.reduce(0) { $0 + $1.part / largest }
        var ownForms = OwnFormNames(of: parts.map(\.recipe))
        var queues: [[(lane: Lane, breadth: Int, recipe: String)]] = parts.enumerated().map { position, item in
            let shares = item.recipe.lanes.reduce(0) { $0 + $1.share }
            return item.recipe.lanes.enumerated().map { index, original in
                var lane = original.standingAlone(in: item.recipe)
                lane.look = lane.look.map { ownForms.apply(to: $0) }
                lane.share = original.share / shares * (item.part / largest / whole) * 100
                return (lane, breadth?(position, index) ?? original.from.guessedBreadth, item.recipe.name)
            }
        }

        let looks = zip(parts, queues).map { (recipe: $0.recipe.name, lanes: $1.compactMap(\.lane.look)) }

        var lanes: [Lane] = []
        // The recipe each lane comes from, to name it when something is wrong with it.
        var recipes: [String] = []
        var places: [Lane: Int] = [:]
        // `min` gives the first of those alike, which is the first recipe's.
        while let next = queues.indices.filter({ !queues[$0].isEmpty })
            .min(by: { queues[$0][0].breadth < queues[$1][0].breadth }) {
            let entry = queues[next].removeFirst()
            var alike = entry.lane
            alike.share = 0
            if let place = places[alike] {
                lanes[place].share += entry.lane.share
            } else {
                places[alike] = lanes.count
                lanes.append(entry.lane)
                recipes.append(entry.recipe)
            }
        }
        for index in lanes.indices { lanes[index].share = max((lanes[index].share * 100).rounded() / 100, 0.01) }

        var combined = FeedRecipe(name: name, lanes: lanes)
        combined.raiseWhatIsTheSame()
        // `max` gives the first of those alike.
        let feed = parts.max { $0.part < $1.part }?.recipe.look
        var look = combined.look ?? FeedLook()
        look.rhythm = feed?.rhythm ?? FeedLook.Rhythm()
        look.reach = feed?.reach
        look.variety = feed?.variety
        combined.look = look
        problems = combined.pastTheLimits(recipes: recipes, originals: parts.map(\.recipe), looks: looks)
        guard problems.isEmpty else { throw RecipeProblems(all: problems) }
        return combined
    }

    /// Moves to the top what all lanes say alike, where it means the same.
    private mutating func raiseWhatIsTheSame() {
        guard let first = lanes.first else { return }

        // A language inside `from` replaces the feed's, not the lane's: with one anywhere, the lanes keep theirs.
        if !first.languages.isEmpty, lanes.allSatisfy({
            Set($0.languages) == Set(first.languages) && !$0.from.saysLanguage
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

        var looks = lanes.map { $0.look ?? FeedLook() }
        look = FeedLook.raising(from: &looks)
        for index in lanes.indices { lanes[index].look = looks[index] }
    }

    /// What `RecipeReader` would refuse in a recipe put together from ones it accepted, said for the reader.
    /// - Parameter looks: those of each recipe's lanes, with all that their feed says for them.
    private func pastTheLimits(
        recipes: [String], originals: [FeedRecipe], looks: [(recipe: String, lanes: [FeedLook])]
    ) -> [RecipeProblem] {
        var problems: [RecipeProblem] = []
        func say(_ message: String) { problems.append(RecipeProblem(path: "", message: message)) }
        let copied = " What a recipe blocks for the whole feed, sources and words, is copied into each of its lanes."
        let lookCopied = " The look of a whole recipe is copied into each of its lanes: fewer rules or forms in it would do."

        if lanes.count > RecipeReader.maximumLanes {
            say("The mix would have \(lanes.count) lanes and a feed takes at most \(RecipeReader.maximumLanes).")
        }
        func check(_ exclude: Exclusion, _ prefer: [String: Double], _ place: String) {
            if let matching = exclude.matching, matching.depth > RecipeReader.maximumDepth {
                say("Too many conditions inside one another in \(place): what the recipe and the lane each leave out "
                    + "cannot be put together.")
            }
            if exclude.words.count > 200 {
                say("\(place) would block \(exclude.words.count) words and the most is 200." + copied)
            }
            if prefer.count > 100 {
                say("\(place) would have \(prefer.count) preferences and the most is 100. "
                    + "The preferences of a whole recipe are copied into each of its lanes.")
            }
        }
        check(exclude, prefer, "The mix")
        for (lane, recipe) in zip(lanes, recipes) {
            check(lane.exclude, lane.prefer, "“\(lane.name)” of “\(recipe)”")
        }

        // Different ones in the whole mix, wherever they are.
        func limit<Kind: Hashable>(_ most: Int, _ name: String, _ found: ([FeedLook]) -> Set<Kind>) {
            let count = found(looks.flatMap(\.lanes)).count
            guard count > most else { return }
            let each = looks.map { ($0.recipe, found($0.lanes).count) }.filter { $0.1 > 0 }
                .map { "\($0.1) of “\($0.0)”" }.joined(separator: ", ")
            say("The mix would have \(count) \(name) and the most is \(most): \(each). "
                + "Take some out of the look of one of them.")
        }
        limit(RecipeWalk.maximumOwnForms, "own forms") { Set($0.flatMap(\.custom.keys)) }
        limit(RecipeWalk.maximumRules, "rules for the look") { Set($0.flatMap(\.rules)) }

        // Over the whole recipe. The copies are to blame when the recipes as they were would fit.
        func total(_ recipes: [FeedRecipe], _ count: (Condition) -> Int) -> Int {
            recipes.reduce(0) { sum, recipe in
                let conditions = [recipe.exclude.matching].compactMap { $0 }
                    + recipe.lanes.flatMap { [$0.from] + [$0.exclude.matching].compactMap { $0 } }
                return sum + conditions.reduce(0) { $0 + count($1) }
            }
        }
        func drawing(_ recipes: [FeedRecipe]) -> Int {
            recipes.reduce(0) { $0 + ([$1.look] + $1.lanes.map(\.look)).reduce(0) { $0 + ($1?.conditions ?? 0) } }
        }
        let choosing = (before: total(originals, \.size), now: total([self], \.size))
        let drawn = (before: drawing(originals), now: drawing([self]))
        if choosing.now + drawn.now > RecipeReader.maximumConditions {
            say("The mix would need \(choosing.now + drawn.now) conditions and the most is "
                + "\(RecipeReader.maximumConditions)."
                + (choosing.before + drawn.before > RecipeReader.maximumConditions ? ""
                    : (choosing.now > choosing.before ? copied : "") + (drawn.now > drawn.before ? lookCopied : "")))
        }
        let addresses = total([self], \.addresses)
        if addresses > RecipeReader.maximumAddresses {
            say("The mix would list \(addresses) addresses and the most is \(RecipeReader.maximumAddresses)."
                + (total(originals, \.addresses) > RecipeReader.maximumAddresses ? "" : copied))
        }
        if problems.isEmpty, text.utf8.count > RecipeReader.maximumBytes {
            say("The mix would be larger than 1 MB." + copied + (originals.contains { $0.look != nil } ? lookCopied : ""))
        }
        return problems
    }
}

extension FeedRecipe.Condition {
    private var parts: [Self] { all + any + [not].compactMap { $0 } }
    fileprivate var depth: Int { 1 + (parts.map(\.depth).max() ?? 0) }
    fileprivate var size: Int { parts.reduce(1) { $0 + $1.size } }
    fileprivate var addresses: Int { parts.reduce(sources.count) { $0 + $1.addresses } }

    /// What can be told of a lane's breadth without the catalogue; less is narrower.
    fileprivate var guessedBreadth: Int {
        if !names.isEmpty || !sources.isEmpty { return 0 }
        return self == Self(language: language) ? 2 : 1
    }
}

extension FeedRecipe.Lane {
    /// The lane saying by itself all that its recipe says for it.
    fileprivate func standingAlone(in recipe: FeedRecipe) -> Self {
        var lane = self
        if lane.languages.isEmpty, !recipe.languages.isEmpty {
            // `languages` of a lane adds to a language inside `from`, where the feed's gives way to it.
            if from.saysLanguage {
                lane.from = from.speaking(recipe.languages)
            } else {
                lane.languages = recipe.languages
            }
        }
        lane.discovery = discovery ?? recipe.discovery
        let weights = recipe.prefer.merging(prefer, uniquingKeysWith: +).filter { $0.value != 0 }
        let strongest = weights.values.map(abs).max() ?? 0
        // Held within 3 also after the division, which may land a hair past it.
        lane.prefer = strongest > 3 ? weights.mapValues { min(max($0 * 3 / strongest, -3), 3) } : weights
        lane.exclude.matching = Self.either(recipe.exclude.matching, exclude.matching)
        var seen = Set<[UInt8]>()
        lane.exclude.words = (recipe.exclude.words + exclude.words).filter { seen.insert(Array($0.utf8)).inserted }
        lane.look = (look ?? FeedLook()).standingAlone(over: recipe.look ?? FeedLook())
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
