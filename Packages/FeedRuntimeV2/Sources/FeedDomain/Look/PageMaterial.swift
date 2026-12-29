import Foundation

/// A look with its forms and rules ready to be asked, once for all the stories that have it.
struct PreparedLook {
    struct Rule {
        /// Its place in the look.
        let index: Int
        let when: PreparedCondition
        /// Positions in `choices`.
        let use: [Int]
    }

    let look: FeedLook
    let isMagazine: Bool
    /// The reader's own forms and the app's, without the banned ones.
    let choices: [FormChoice]
    /// What the look adds to or takes from each choice, whatever the page before.
    let bonus: [Double]
    /// Only those that can act: a rule left without a form must not hide the next.
    let rules: [Rule]

    /// - Parameter limit: a form of more stories than this cannot come out at all.
    init(_ look: FeedLook, limit: Int, conditions: [PreparedCondition]? = nil) {
        self.look = look
        isMagazine = look.base != .cards
        let banned = Set(look.never).subtracting([PageForm.card])
        let own = look.custom.filter { !FormName.all.contains($0.key) }.sorted { $0.key < $1.key }
        let choices = (own.map { FormChoice($0.key, $0.value) } + PageForm.allDrawn).filter {
            !banned.contains($0.key) && $0.page.count <= limit
        }
        self.choices = choices
        bonus = choices.map { choice in
            choice.page.orderedTraits.reduce((look.forms[choice.key] ?? 0) * 22) { $0 + (look.prefer[$1] ?? 0) * 22 }
        }
        rules = look.rules.enumerated().compactMap { index, rule in
            let use = choices.indices.filter { rule.use.contains(choices[$0].key) }
            return use.isEmpty ? nil : Rule(index: index, when: conditions?[index] ?? PreparedCondition(rule.when), use: use)
        }
    }

    /// The controls, for the few places that need a number whatever the look says.
    var image: Double { look.image ?? 0.6 }
    var density: Double { look.density ?? 0.5 }
    var variety: Double { look.variety ?? 0.8 }

    /// How many stories ahead a page may be made of. Under cards `sets` says nothing, but a rule still has to look for
    /// the rest of its page.
    var reach: Int { isMagazine ? max(1, look.reach ?? Self.usualReach) : Self.usualReach }
    private static let usualReach = 60

    var settleAfter: Double { Double(look.rhythm.settleAfter ?? 4) }

    /// How strong a page should be with this many screens already read.
    func strength(at screen: Double) -> Double {
        let opening = look.rhythm.opening ?? 1, rest = look.rhythm.rest ?? 0.4
        let boldness = 0.55 + 0.75 * (look.boldness ?? 0.6)
        if screen < settleAfter { return min(1, opening * boldness) }
        let since = screen - settleAfter, every = Double(look.rhythm.peakEvery ?? 7)
        if every > 0, since.truncatingRemainder(dividingBy: every) / every > 1 - 1 / every {
            return min(1, opening * 0.95 * boldness)
        }
        return min(1, (rest + (opening - rest) * 0.5 * max(0, 1 - since / 6)) * boldness)
    }
}

/// The stories offered, those still waiting, and the pages that could be made of them now.
struct PageMaterial {
    /// A page that could come next.
    struct Candidate {
        let look: Int
        let choice: Int
        /// Positions in `stories`.
        let stories: [Int]
        /// How many of them a rule wants in this form.
        let asked: Int
    }

    /// What is asked of a story again and again.
    private struct Reading {
        let look: Int
        let source: Int
        let topic: Int?
        /// The position, in the look, of the first rule that is for it.
        let rule: Int?
        let fits: [Bool]
    }

    let stories: [StoryFacts]
    private(set) var looks: [PreparedLook] = []
    private(set) var queue: [Int]
    /// By story: how many pages took a story from further behind.
    private(set) var passedOver: [Int]
    /// By story: how many stories from further behind came out first.
    private(set) var overtaken: [Int]
    private let limit: Int
    /// Of the stories up to where the pages have looked so far.
    // Several lanes can inherit the same long list. Compare the shared arrays separately, and
    // resolve the names of their forms in the lane, where a form may have been banned.
    private struct RuleSet {
        let rules: [FeedLook.Rule]
        let conditions: [PreparedCondition]
    }

    private struct LookKey: Hashable {
        let settings: FeedLook
        let rules: Int
        let custom: Int
    }

    private var ruleSets: [RuleSet] = []
    private var customSets: [[String: CustomForm]] = []
    private var knownLooks: [LookKey: Int] = [:]
    var ruleSetCount: Int { ruleSets.count }

    private mutating func index(of look: FeedLook) -> Int {
        let rules = ruleSets.firstIndex { $0.rules == look.rules } ?? ruleSets.count
        if rules == ruleSets.count {
            ruleSets.append(RuleSet(rules: look.rules, conditions: look.rules.map { PreparedCondition($0.when) }))
        }
        let custom = customSets.firstIndex(of: look.custom) ?? customSets.count
        if custom == customSets.count { customSets.append(look.custom) }
        var settings = look
        settings.rules = []
        settings.custom = [:]
        let key = LookKey(settings: settings, rules: rules, custom: custom)
        if let index = knownLooks[key] { return index }
        knownLooks[key] = looks.count
        looks.append(PreparedLook(look, limit: limit, conditions: ruleSets[rules].conditions))
        return looks.count - 1
    }

    private var readings: [Reading] = []
    private var names: [String: Int] = [:]

    init(_ stories: [StoryFacts], limit: Int) {
        self.stories = stories
        self.limit = limit
        queue = Array(stories.indices)
        passedOver = Array(repeating: 0, count: stories.count)
        overtaken = passedOver
    }

    func source(of story: Int) -> Int { readings[story].source }
    func topic(of story: Int) -> Int? { readings[story].topic }

    /// A number for a name, the same for all of this call.
    mutating func number(of name: String) -> Int {
        if let known = names[name] { return known }
        names[name] = names.count
        return names.count - 1
    }

    /// What the next page may look at, already read: the first stories waiting, of those that may come out.
    mutating func window(_ isOpen: ((Int) -> Bool)? = nil) -> ArraySlice<Int> {
        guard let head = queue.first(where: { isOpen?($0) ?? true }) else { return [] }
        read(through: head)
        let reach = looks[readings[head].look].reach
        let window = isOpen.map { isOpen in ArraySlice(queue.lazy.filter { isOpen($0) }.prefix(reach)) }
            ?? queue.prefix(reach)
        if let last = window.last { read(through: last) }
        return window
    }

    mutating func take(_ taken: [Int], from window: ArraySlice<Int>) {
        // Stories are numbered in order of arrival.
        for story in window {
            let behind = taken.count { $0 > story }
            if behind == 0 { break }
            passedOver[story] += 1
            overtaken[story] += behind
        }
        queue.removeAll(where: taken.contains)
    }

    private mutating func read(through last: Int) {
        while readings.count <= last {
            let story = stories[readings.count]
            let look = index(of: story.look)
            let prepared = looks[look], called = story.plainNames
            readings.append(Reading(
                look: look, source: number(of: story.source), topic: story.topic.map { number(of: $0) },
                rule: prepared.rules.firstIndex { $0.when.holds(for: story, called: called) },
                fits: prepared.choices.map { $0.fits(story, called: called) }
            ))
        }
    }

    // MARK: - Candidates

    /// The stories of one look that one form could take.
    private struct Pool {
        /// Those a rule wants in this form.
        var asked: [Int] = []
        /// Those no rule holds.
        var free: [Int] = []
    }

    /// - Parameter room: how many stories may still come out.
    func candidates(in window: ArraySlice<Int>, room: Int) -> [Candidate] {
        guard let head = window.first else { return [] }
        // Cards come in order of arrival, so with one at the head there is no other page to make.
        let first = readings[head].look
        let wanted = looks[first].isMagazine ? looks.indices.filter { looks[$0].isMagazine } : [first]
        return wanted.flatMap { look in
            let prepared = looks[look]
            let pools = pools(of: look, in: window)
            return prepared.choices.indices.flatMap { index -> [Candidate] in
                let count = prepared.choices[index].page.count, pool = pools[index]
                guard count <= room else { return [] }
                let houseKey = prepared.choices[index].houseKey
                if !houseKey.isEmpty {
                    let asked = pool.asked, free = pool.free
                    let candidates = asked.isEmpty ? free : asked + free
                    let poolStories = candidates.map { stories[$0] }
                    let pickedStories = (!asked.isEmpty ? HouseForms.pick(houseKey, from: asked.map { stories[$0] }) : nil)
                        ?? HouseForms.pick(houseKey, from: poolStories)
                    guard let pickedStories else { return [] }
                    let picked = pickedStories.compactMap { pickedStory in
                        candidates.first { stories[$0].id == pickedStory.id }
                    }
                    guard picked.count == count else { return [] }
                    if !prepared.isMagazine && picked.first != head { return [] }
                    let atHead = asked.isEmpty ? 0 : picked.count { asked.contains($0) }
                    return [Candidate(look: look, choice: index, stories: picked, asked: atHead)]
                }
                guard prepared.isMagazine else {
                    // A rule further down the queue says nothing about its head.
                    let isAsked = pool.asked.first == head, page = isAsked ? pool.asked : pool.free
                    guard page.count >= count, page.first == head else { return [] }
                    let stories = Array(page.prefix(count))
                    return [Candidate(look: look, choice: index, stories: stories, asked: isAsked ? count : 0)]
                }
                var found: [Candidate] = []
                if !pool.asked.isEmpty {
                    let asked = pick(count, of: pool.asked)
                    let page = pick(count, of: pool.free, after: asked)
                    if page.count == count {
                        found.append(Candidate(look: look, choice: index, stories: page, asked: asked.count))
                    }
                }
                if prepared.choices[index].key == PageForm.card {
                    // The way out is open to every story that waits, so the page can still avoid the source just seen.
                    return found + pool.free.map { Candidate(look: look, choice: index, stories: [$0], asked: 0) }
                }
                let page = pick(count, of: pool.free)
                if page.count == count {
                    found.append(Candidate(look: look, choice: index, stories: page, asked: 0))
                }
                return found
            }
        }
    }

    /// The first story waiting, as a card. It asks for nothing, so no queue is ever left without a next page.
    func wayOut(for head: Int) -> Candidate? {
        let look = readings[head].look
        guard let card = looks[look].choices.firstIndex(where: { $0.key == PageForm.card }) else { return nil }
        return Candidate(look: look, choice: card, stories: [head], asked: 0)
    }

    /// The rules, by their place in the look, that a page could still be made for, however far the stories are. Those of
    /// stories whose picture nobody measured count, published or not: such a rule only did not know them in time.
    mutating func rulesWithMaterial(of look: Int) -> Set<Int> {
        if let last = queue.last { read(through: last) }
        let prepared = looks[look]
        var rules = Set(pools(of: look, in: queue[...]).flatMap(\.asked).compactMap { story in
            readings[story].rule.map { prepared.rules[$0].index }
        })
        for (story, reading) in zip(stories, readings) where reading.look == look && story.pictureIsUnread {
            let called = story.plainNames
            // The first rule that holds takes the story, and those before it may still.
            for rule in prepared.rules.prefix((reading.rule ?? prepared.rules.count) + 1)
            where !rules.contains(rule.index) && rule.when.mayHold(for: story, called: called) {
                rules.insert(rule.index)
            }
        }
        return rules
    }

    /// The rules, by their place in the look, that this page is for.
    func rules(asking candidate: Candidate) -> [Int] {
        let prepared = looks[candidate.look]
        return candidate.stories.compactMap { readings[$0].rule }
            .filter { prepared.rules[$0].use.contains(candidate.choice) }.map { prepared.rules[$0].index }
    }

    /// By form. A rule holds a story only while a page can be made of it: one that lacks material leaves its stories to
    /// the other forms.
    private func pools(of look: Int, in window: ArraySlice<Int>) -> [Pool] {
        let prepared = looks[look], own = window.filter { readings[$0].look == look }
        let isMagazine = prepared.isMagazine
        let card = prepared.choices.firstIndex { $0.key == PageForm.card }
        var pools = Array(repeating: Pool(), count: prepared.choices.count)
        for story in own {
            if let rule = readings[story].rule {
                for form in prepared.rules[rule].use where readings[story].fits[form] {
                    pools[form].asked.append(story)
                }
            } else if isMagazine {
                for form in pools.indices where readings[story].fits[form] { pools[form].free.append(story) }
            }
        }
        for (form, choice) in prepared.choices.enumerated()
        where pools[form].asked.count + pools[form].free.count < choice.page.count {
            pools[form].asked = []
        }
        let held = Set(pools.flatMap(\.asked))
        for form in pools.indices {
            if isMagazine {
                pools[form].free = own.filter { readings[$0].fits[form] && !held.contains($0) }
            } else {
                // Under cards a form comes only by a rule.
                pools[form].free = form == card ? own.filter { !held.contains($0) } : []
            }
        }
        return pools
    }

    /// `count` stories in order of arrival, one of each source while there are sources, then a second of each.
    private func pick(_ count: Int, of pool: [Int], after chosen: [Int] = []) -> [Int] {
        var picked = chosen, turn = 1
        while picked.count < count, turn <= count {
            for story in pool where picked.count < count && !picked.contains(story) {
                let source = readings[story].source
                if picked.count(where: { readings[$0].source == source }) < turn { picked.append(story) }
            }
            turn += 1
        }
        return picked
    }
}
