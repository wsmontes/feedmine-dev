import Foundation

/// How many stories of each lane the pages of one call take together. Which ones, and in what order, is up to the
/// pages.
public struct LaneRoom: Sendable {
    let lanes: [Int64: String]
    let counts: [String: ClosedRange<Int>]

    /// - Parameters:
    ///   - lanes: the lane of each story, by its id.
    ///   - counts: by lane. Some choice of stories must fit all of them at once, or the pages end early.
    public init(lanes: [Int64: String], counts: [String: ClosedRange<Int>]) {
        self.lanes = lanes
        self.counts = counts
    }
}

/// Turns the stories waiting into the pages of a magazine: which form comes next, and with which of them.
///
/// Every possible page gets a score, and the best one is laid. The same stories, past and seed always give the same
/// pages, for a page must not change by being asked for again.
public enum PageComposer {
    /// - Parameters:
    ///   - stories: in order of arrival. What does not come out is offered again in the next call.
    ///   - after: the last pages already published, oldest first. Twenty are enough.
    ///   - screensRead: how many screens those and all before them take.
    ///   - limit: how many stories to use; fewer come out only when there are no more. Best 24 or above: what waits is
    ///     offered again with nothing said of how long it waited, so a story that few forms take may be left behind for
    ///     up to 5 calls with 24, 27 with 12 and 63 with 5.
    ///   - lanes: nil when the stories come from one place.
    ///   - variesForLearning: about roughly one page in ten takes the second best form, so that there is something to compare.
    public static func compose(
        _ stories: [StoryFacts], after: [PageRecord], screensRead: Double, limit: Int, seed: UInt64,
        lanes: LaneRoom? = nil, variesForLearning: Bool = false
    ) -> [LaidPage] {
        guard limit > 0, !stories.isEmpty else { return [] }
        var layout = PageLayout(stories, after: after, screensRead: screensRead, limit: limit, seed: seed, lanes: lanes)
        return layout.pages(variesForLearning: variesForLearning)
    }
}

private struct PageLayout {
    /// A page already laid, as the next ones see it.
    private struct Past {
        let form: PageForm
        let sources: [Int]
        let topics: [Int]
    }

    /// How far back a form counts as used. Without an end, a long feed would wear every form out.
    private static let memory = 20
    /// Stories that may come out before the first one waiting. What waits is not kept from one call to the next, so
    /// this must be reached within one, or a story that only a card takes could be left behind for good.
    private static let patience = 14
    /// The share, of one source or topic, from which it no longer counts as variety.
    private static let sameness = 0.7
    /// Pages that show the cover of the program.
    private static let coverForms: Set<String> = ["card", "series", "voice", "band", "three-covers", "records"]

    private var material: PageMaterial
    private var past: [Past]
    /// How many pages of each form have come out in this call and the pages before it.
    private var usesByForm: [String: Int] = [:]
    private var screen: Double
    private var room: Int
    private let seed: UInt64
    private let isOneSource: Bool
    private let isOneTopic: Bool
    private let isOneCover: Bool
    private var turns: Turns?

    /// What each lane may still take, and what it must.
    private struct Turns {
        /// By position in the stories.
        let lanes: [Int]
        var least: [Int]
        var most: [Int]

        init(_ room: LaneRoom, _ stories: [StoryFacts]) {
            let names = room.counts.keys.sorted()
            let numbers = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
            // One that is of no lane has a place of its own, without a limit.
            lanes = stories.map { story in room.lanes[story.id].flatMap { numbers[$0] } ?? names.count }
            least = names.map { room.counts[$0]?.lowerBound ?? 0 } + [0]
            most = names.map { room.counts[$0]?.upperBound ?? 0 } + [.max]
        }

        /// Whether, after this many of each lane, the others still get what is theirs.
        private func leaves(_ taken: [Int], of room: Int) -> Bool {
            var owed = 0
            for lane in taken.indices {
                if taken[lane] > most[lane] { return false }
                owed += max(0, least[lane] - taken[lane])
            }
            return owed <= room - taken.reduce(0, +)
        }

        func allows(_ stories: [Int], room: Int) -> Bool {
            var taken = Array(repeating: 0, count: most.count)
            for story in stories { taken[lanes[story]] += 1 }
            return leaves(taken, of: room)
        }

        mutating func take(_ stories: [Int]) {
            for story in stories {
                least[lanes[story]] = max(0, least[lanes[story]] - 1)
                if most[lanes[story]] != .max { most[lanes[story]] -= 1 }
            }
        }

        /// The lanes that may give the next story.
        func open(room: Int) -> [Bool] {
            most.indices.map { lane in
                var taken = Array(repeating: 0, count: most.count)
                taken[lane] = 1
                return leaves(taken, of: room)
            }
        }
    }

    init(
        _ stories: [StoryFacts], after: [PageRecord], screensRead: Double, limit: Int, seed: UInt64, lanes: LaneRoom?
    ) {
        var material = PageMaterial(stories, limit: limit)
        past = after.suffix(Self.memory).map { page in
            Past(
                form: page.form, sources: page.sources.map { material.number(of: $0) },
                topics: page.topics.map { material.number(of: $0) }
            )
        }
        usesByForm = after.reduce(into: [:]) { $0[$1.form.key, default: 0] += 1 }
        self.material = material
        // Beyond this a screen more or less makes no difference, and a number that is none would stop the app.
        screen = screensRead.isFinite ? min(max(0, screensRead), 1e9) : 0
        room = limit
        turns = lanes.map { Turns($0, stories) }
        self.seed = seed
        isOneSource = Self.largestShare(of: stories.map(\.source)) > Self.sameness
        isOneTopic = Self.largestShare(of: stories.map(\.topic)) >= Self.sameness
        // Many pictures not measured yet are not one cover.
        let kinds = stories.compactMap(\.pictureKind)
        isOneCover = Self.largestShare(of: kinds) * Double(kinds.count) > Self.sameness * Double(stories.count)
            && !kinds.contains(.own)
    }

    private static func largestShare<Value: Hashable>(of values: [Value]) -> Double {
        let counts = values.reduce(into: [Value: Int]()) { $0[$1, default: 0] += 1 }
        return Double(counts.values.max() ?? 0) / Double(max(1, values.count))
    }

    mutating func pages(variesForLearning: Bool) -> [LaidPage] {
        var laid: [(page: LaidPage, look: Int)] = []
        /// By look: the rules that got their page.
        var met: [Int: Set<Int>] = [:]
        while room > 0 {
            let window: ArraySlice<Int>
            if let turns {
                let open = turns.open(room: room)
                window = material.window { open[turns.lanes[$0]] }
            } else {
                window = material.window()
            }
            guard let next = next(in: window, variesForLearning: variesForLearning)
                ?? window.first.flatMap(material.wayOut) else { break }
            let look = material.looks[next.look], choice = look.choices[next.choice]
            let chosen = choice.page(for: material.stories[next.stories[0]], isMagazine: look.isMagazine)
            let form = next.stories.contains { material.stories[$0].isGrave } ? chosen.sober() : chosen
            if next.asked > 0 {
                met[next.look, default: []].formUnion(material.rules(asking: next))
            }
            laid.append((LaidPage(
                form: form, stories: next.stories.map { material.stories[$0].id },
                isPlainCard: !look.isMagazine && next.asked == 0
            ), next.look))
            past.append(Past(
                form: form, sources: next.stories.map(material.source), topics: next.stories.compactMap(material.topic)
            ))
            past.removeFirst(max(0, past.count - Self.memory))
            usesByForm[form.key, default: 0] += 1
            screen += form.height
            room -= next.stories.count
            material.take(next.stories, from: window)
            turns?.take(next.stories)
        }
        // A rule whose page may come in another call is not one without stories.
        var unmet: [Int: [Int]] = [:]
        return laid.map { entry in
            var page = entry.page
            let look = material.looks[entry.look].look
            if !look.rules.isEmpty {
                page.unmetRules = unmet[entry.look] ?? {
                    let kept = met[entry.look, default: []].union(material.rulesWithMaterial(of: entry.look))
                    return look.rules.indices.filter { !kept.contains($0) }
                }()
                unmet[entry.look] = page.unmetRules
            }
            return page
        }
    }

    // MARK: - The choice

    private func next(in window: ArraySlice<Int>, variesForLearning: Bool) -> PageMaterial.Candidate? {
        var candidates = material.candidates(in: window, room: room)
        if let turns { candidates.removeAll { !turns.allows($0.stories, room: room) } }
        let last = past.last?.form.key
        func repeats(_ candidate: PageMaterial.Candidate) -> Bool { key(of: candidate) == last && candidate.asked == 0 }
        var allowed = candidates.filter { !repeats($0) }
        if allowed.isEmpty { allowed = candidates }
        if let head = window.first, material.overtaken[head] >= Self.patience {
            let withHead = allowed.filter { $0.stories.contains(head) }
            if !withHead.isEmpty { allowed = withHead }
        }
        let places = Dictionary(uniqueKeysWithValues: window.enumerated().map { ($1, $0) })
        let scores = allowed.map { score($0, places) }
        // The first of equals, so that the order of the forms decides and nothing else.
        guard let best = allowed.indices.max(by: { (scores[$0], $1) < (scores[$1], $0) }) else { return nil }
        guard variesForLearning, allowed[best].asked == 0, material.looks[allowed[best].look].isMagazine,
              variesHere else { return allowed[best] }
        let others = allowed.indices.filter { key(of: allowed[$0]) != key(of: allowed[best]) && allowed[$0].asked == 0 }
        return allowed[others.max { (scores[$0], $1) < (scores[$1], $0) } ?? best]
    }

    private func key(of candidate: PageMaterial.Candidate) -> String {
        material.looks[candidate.look].choices[candidate.choice].key
    }

    /// One page in ten, by the seed and the place in the reading. The place moves on with every page: by the page
    /// itself, the form that lost once would be tried again and lose again.
    private var variesHere: Bool {
        var value = seed ^ (UInt64((screen * 20).rounded()) &* 0x9E37_79B9_7F4A_7C15)
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return (value ^ (value >> 31)) % 9 == 0
    }

    // MARK: - The score

    /// The numbers are those of the prototype, found by looking at its pages.
    private func score(_ candidate: PageMaterial.Candidate, _ places: [Int: Int]) -> Double {
        let look = material.looks[candidate.look], choice = look.choices[candidate.choice]
        let form = choice.page(for: material.stories[candidate.stories[0]], isMagazine: look.isMagazine)
        let uses = usesByForm[form.key] ?? 0
        let ago = past.lastIndex { $0.form.key == form.key }.map { past.count - $0 }
        // A card without a good picture is only the way out.
        var score = form.key == PageForm.card && !form.isPictureLed ? 20 : choice.weight
        score -= Double(uses) * 3
        score += Double(candidate.asked) * (300 / Double(form.count) - (ago.map { $0 < 3 } ?? false ? 30 : 0))
        guard look.isMagazine else { return score }

        score += look.bonus[candidate.choice]
        if let ago {
            score -= max(0, 100 - Double(ago) * 100 / (3 + look.variety * 10)) + (ago == 1 ? 90 : 0)
        }
        score += rhythm(form, look, isNew: uses == 0)
        score += company(form, look, candidate.stories)
        if isOneCover, Self.coverForms.contains(form.key) {
            score -= 28 * Double(past.suffix(5).count { Self.coverForms.contains($0.form.key) })
        }
        // Who waited longest, then who arrived first.
        let waited = candidate.stories.map { material.passedOver[$0] }.max() ?? 0
        let place = candidate.stories.compactMap { places[$0] }.min() ?? 0
        return score + min(14, Double(waited) / 6) - Double(place) * 0.12
    }

    /// How well the form serves this point of the reading, and how much the look asks for its kind.
    private func rhythm(_ form: PageForm, _ look: PreparedLook, isNew: Bool) -> Double {
        let wanted = look.strength(at: screen)
        var score = -abs(form.energy - wanted) * (screen < look.settleAfter ? 150 : 75)
        // Each stretch of twelve screens has its favorites, and a form not seen lately comes back at a peak.
        let stretch = UInt64(screen / 12)
        if (UInt64(Self.hash(form.key)) + stretch + seed % 3) % 3 == 0 { score += 9 }
        // A form the reader asked for more of is not left to the luck of the stretch.
        if (look.look.forms[form.key] ?? 0) > 0 { score += 12 }
        if isNew, screen > 8, wanted > 0.8 { score += 14 }
        score += (look.image - 0.6) * 70 * (form.isPictureLed ? 1 : -1)
        score += (look.density - 0.5) * 80 * (form.count >= 3 ? 1 : form.isTall ? -1 : 0)
        // A magazine opens with a page that carries the reader in; a quiet page would be a false start.
        if past.isEmpty, look.isMagazine, form.energy < 0.6, (look.look.forms[form.key] ?? 0) <= 0 { score -= 60 }
        return score
    }

    /// How the page goes with the two before it.
    private func company(_ form: PageForm, _ look: PreparedLook, _ stories: [Int]) -> Double {
        guard let last = past.last else { return 0 }
        let before = past.count > 1 ? past[past.count - 2] : nil
        var score = 0.0
        if form.isTall, last.form.isTall { score -= 85 * (1.3 - look.density) }
        if form.count >= 3, last.form.isTall { score += screen < look.settleAfter ? 8 : 26 }
        if form.count >= 3, last.form.count >= 3 { score -= 34 * (1.4 - look.density * 0.9) }
        if form.count == 1, last.form.count == 1, before?.form.count == 1 { score -= 30 }
        if !form.isPictureLed, !last.form.isPictureLed { score -= 40 }
        if !isOneSource, stories.contains(where: { last.sources.contains(material.source(of: $0)) }) { score -= 40 }
        if !isOneTopic {
            let recent = last.topics + (before?.topics ?? [])
            if stories.contains(where: { material.topic(of: $0).map(recent.contains) ?? false }) { score -= 22 }
        }
        if !isOneSource, let background = form.fixedBackground, background == last.form.fixedBackground { score -= 30 }
        return score
    }

    /// Swift's own changes at every launch.
    private static func hash(_ text: String) -> UInt32 {
        text.utf8.reduce(7) { $0 &* 31 &+ UInt32($1) }
    }
}
