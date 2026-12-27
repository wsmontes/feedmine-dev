import Foundation
import FeedDomain

/// A recipe at work: what it asks of the pool, and whose turn each story takes.
struct RecipeAtWork: Sendable {
    let recipe: CompiledRecipe
    let demand: LaneDemand
    private let index: [String: Int]

    init(_ recipe: CompiledRecipe, poolLimit: Int, lane: @escaping @Sendable (SupplyCandidate) -> Int?) {
        self.recipe = recipe
        demand = LaneDemand(recipe, poolLimit: poolLimit, lane: lane)
        index = Dictionary(uniqueKeysWithValues: demand.keys.enumerated().map { ($1, $0) })
    }

    func lane(of choice: SelectionChoice) -> Int? { choice.lane.flatMap { index[$0] } }

    /// The lanes of published cards. One the reader took out or renamed since then is nobody's.
    func lanes(named names: [String]) -> [Int] { names.compactMap { index[$0] } }

    /// What a lane lacks for its turns of a page, as parts of them.
    struct Need {
        let stories: Double
        /// A source rests between its cards, however many stories it has.
        let voices: Double
    }

    /// The lanes in need that only a walk down the supply finds.
    func needs(in choices: [SelectionChoice], cards: Int) -> [Int: Need] {
        var stories: [Int: Int] = [:]
        var voices: [Int: Set<EditorialSourceKey>] = [:]
        for choice in choices {
            guard let lane = lane(of: choice) else { continue }
            stories[lane, default: 0] += 1
            voices[lane, default: []].insert(choice.candidate.sourceKey)
        }
        return demand.keys.indices.reduce(into: [:]) { needs, lane in
            let turns = recipe.lanes[lane].share * Double(cards)
            guard demand.narrow[lane] == nil, Double(voices[lane]?.count ?? 0) < turns else { return }
            needs[lane] = Need(
                stories: max(0, 1 - Double(stories[lane, default: 0]) / turns),
                voices: 1 - Double(voices[lane]?.count ?? 0) / turns
            )
        }
    }

    /// The same, taking new stories of these lanes and no others, and noting them.
    func demand(of lanes: Set<Int>, noting found: StoriesFound) -> LaneDemand {
        LaneDemand(
            lane: { [lane = demand.lane] candidate in
                guard let mine = lane(candidate), lanes.contains(mine) else { return nil }
                found.add(candidate.originRecordID, to: mine)
                return mine
            },
            keys: demand.keys, wanted: demand.wanted, narrow: demand.narrow
        )
    }
}

/// What the search for each lane met. The pool does not tell: when it is full, some of what was found, or of what was
/// there before, is left out of it.
final class StoriesFound: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Int: Set<OriginRecordID>] = [:]

    func add(_ story: OriginRecordID, to lane: Int) { lock.withLock { _ = found[lane, default: []].insert(story) } }
    func stories(of lane: Int) -> Set<OriginRecordID> { lock.withLock { found[lane] ?? [] } }
}

/// How a lane was looked for below the window everyone reads, and what of the supply is still to be read for it.
struct LaneSearch: Sendable {
    /// Rows still to be read for the lane, from the newest down.
    struct Stretch: Sendable {
        /// Rows below this one were not read yet.
        fileprivate(set) var reached: Int64
        /// What is under this row was read before.
        fileprivate(set) var bottom: Int64
        /// What was found here and the reader has not been shown.
        fileprivate(set) var left: Set<OriginRecordID> = []

        /// Where the next page looks: at the newest story that still waits, or where the search stopped.
        var depth: Int64 { left.map(\.rawValue).max().map { max(reached, $0 + 1) } ?? reached }
        fileprivate var isOpen: Bool { reached > bottom }
    }

    let lane: Int
    /// The newest first.
    private(set) var stretches: [Stretch]
    /// Where the search began: what arrived since then is above it.
    private var top: Int64
    /// Too few stories for the turns of a page.
    var isShort = true
    /// The newest and the oldest stretch take turns, from page to page too: arrivals that never stop would keep the
    /// search from the bottom, and a long way down would keep it from what arrived.
    private var isOldestNext = false

    /// More than these are read as fewer, longer ones.
    private static let most = 8

    /// A search of all that is under the row `start`.
    init(lane: Int, from start: Int64) {
        self.lane = lane
        top = start
        stretches = [Stretch(reached: start, bottom: 0)]
    }

    /// The same search under a page whose window ends at `end`. Between that and where it began is what arrived since,
    /// or what the window had and has no more.
    func resumed(under end: Int64) -> LaneSearch {
        var search = self
        search.stretches = stretches.compactMap {
            let rest = Stretch(reached: min($0.depth, end), bottom: min($0.bottom, $0.reached))
            return rest.isOpen ? rest : nil
        }
        if end > top {
            // A few rows at a time are one stretch, not many.
            if let first = search.stretches.first, first.reached == top, first.bottom > 0 {
                search.stretches[0].reached = end
            } else {
                search.stretches.insert(Stretch(reached: end, bottom: top), at: 0)
            }
        }
        search.top = end
        while search.stretches.count > Self.most {
            // The last one goes to the bottom of the supply, and would take the search back to where it began.
            let older = search.stretches.remove(at: search.stretches.count - 2)
            search.stretches[search.stretches.count - 2].bottom = older.bottom
        }
        return search
    }

    /// Where the next window for this lane starts. `nil` when all was read. Fewer rows than a step are not worth a
    /// window while the search has a long way down: they wait for more, or for the end of it.
    func next(step rows: Int64) -> Int64? {
        let open = stretches.filter(\.isOpen)
        let worthy = open.filter { $0.bottom == 0 || $0.reached - $0.bottom >= rows }
        let ready = worthy.isEmpty ? open : worthy
        return (isOldestNext ? ready.last : ready.first)?.reached
    }

    /// A window from `start` was read, down to `end`.
    mutating func read(from start: Int64, to end: Int64, found: Set<OriginRecordID>) {
        guard let index = stretches.firstIndex(where: { $0.isOpen && $0.reached == start }) else { return }
        isOldestNext = index != stretches.lastIndex(where: \.isOpen)
        stretches[index].reached = end
        stretches[index].left.formUnion(found)
    }

    /// A page was chosen. A lane that is short used all it could, and what it left would hold the search back.
    mutating func chose(_ page: Set<OriginRecordID>) {
        guard isShort else { return }
        for index in stretches.indices { stretches[index].left.formIntersection(page) }
    }

    /// Chosen is not shown: the rest of a page may never go out.
    mutating func showed(_ stories: Set<OriginRecordID>) {
        for index in stretches.indices { stretches[index].left.subtract(stories) }
    }
}

/// Looks further down the supply for the lanes the window everyone reads leaves short.
///
/// One lane can keep the pool from being empty for as long as another has next to nothing in that window, so a lane
/// that could not take its turns of a page is looked for by itself. The search goes on from page to page, so an empty
/// lane costs one reading of the supply and not one a page.
struct RecipeSearch {
    let recipe: RecipeAtWork
    /// How many cards a page has.
    let cards: Int
    /// The rows of the first step of a reading.
    let step: Int64
    /// What of a pool a page can hold: two equivalents are one story to a lane.
    let publishable: ([SelectionChoice]) -> [SelectionChoice]

    struct Result {
        var draft: SelectionDraft
        var lanes: [LaneSearch]
        /// A lane short of choices may have more further down than this went.
        var stoppedEarly: Bool
    }

    /// - Parameters:
    ///   - end: where the window everyone reads ended.
    ///   - searches: how each lane was looked for by the pages before.
    ///   - windows: how many more may be read.
    func look(
        beyond draft: SelectionDraft, from end: Int64, after searches: [Int: LaneSearch], windows: Int,
        read: (Int64, LaneDemand, SelectionDraft) throws -> SelectionDraft
    ) rethrows -> Result {
        var draft = draft
        var needs = recipe.needs(in: publishable(draft.choices), cards: cards)
        var lanes = needs.keys.reduce(into: [Int: LaneSearch]()) {
            $0[$1] = searches[$1]?.resumed(under: end) ?? LaneSearch(lane: $1, from: end)
        }
        var reads: [Int: Int] = [:]
        var windows = windows
        var next = nextLane(needs, lanes, reads)
        while let lane = next, let start = lanes[lane]?.next(step: step), windows > 0 {
            windows -= 1
            let together = Set(needs.keys.filter { lanes[$0]?.next(step: step) == start })
            let found = StoriesFound()
            draft = try read(start, recipe.demand(of: together, noting: found), draft)
            let end = draft.supplyExhausted ? nil : draft.readReport.nextCursor.flatMap { $0 < start ? $0 : nil }
            for lane in together {
                lanes[lane]?.read(from: start, to: end ?? 0, found: found.stories(of: lane))
                reads[lane, default: 0] += 1
            }
            needs = recipe.needs(in: publishable(draft.choices), cards: cards)
            next = nextLane(needs, lanes, reads)
        }
        for lane in lanes.keys { lanes[lane]?.isShort = needs[lane].map { $0.stories > 0 } ?? false }
        return Result(draft: draft, lanes: Array(lanes.values), stoppedEarly: next != nil)
    }

    /// Stories come before voices, for the shares hang on them. Then each has its turn before one is looked for twice,
    /// or the first would leave no window for the others. Then the one that lacks most.
    private func nextLane(_ needs: [Int: RecipeAtWork.Need], _ lanes: [Int: LaneSearch], _ reads: [Int: Int]) -> Int? {
        needs
            .filter { lanes[$0.key]?.next(step: step) != nil }
            .map { lane, need in
                (need.stories > 0 ? 0 : 1, reads[lane, default: 0], -need.stories, -need.voices, lane)
            }
            .min { $0 < $1 }?.4
    }
}
