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

/// How a lane was looked for below the window everyone reads.
struct LaneSearch: Sendable {
    let lane: Int
    let reached: Int64
    /// Too few stories for the turns of a page.
    let isShort: Bool
    /// What was found and the reader has not been shown.
    private(set) var left: Set<OriginRecordID>

    init(lane: Int, reached: Int64, found: Set<OriginRecordID>, isShort: Bool) {
        self.lane = lane
        self.reached = reached
        self.isShort = isShort
        left = found
    }

    /// A page was chosen. A lane that is short used all it could, and what it left would hold the search back.
    mutating func chose(_ page: Set<OriginRecordID>) {
        if isShort { left.formIntersection(page) }
    }

    /// Chosen is not shown: the rest of a page may never go out.
    mutating func showed(_ stories: Set<OriginRecordID>) { left.subtract(stories) }

    /// Where the next page looks for it: at the newest story that still waits, or where the search stopped.
    var depth: Int64 { left.map(\.rawValue).max().map { max(reached, $0 + 1) } ?? reached }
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
    /// What of a pool a page can hold: two equivalents are one story to a lane.
    let publishable: ([SelectionChoice]) -> [SelectionChoice]

    struct Result {
        var draft: SelectionDraft
        var lanes: [LaneSearch]
        /// A lane short of choices may have more further down than this went.
        var stoppedEarly: Bool
    }

    /// Below every row of the supply.
    private static let bottom: Int64 = 0

    /// - Parameters:
    ///   - end: where the window everyone reads ended.
    ///   - depths: where the search for each lane goes on from.
    ///   - windows: how many more may be read.
    func look(
        beyond draft: SelectionDraft, from end: Int64, depths: [Int: Int64], windows: Int,
        read: (Int64, LaneDemand, SelectionDraft) throws -> SelectionDraft
    ) rethrows -> Result {
        var draft = draft
        var needs = recipe.needs(in: publishable(draft.choices), cards: cards)
        var reached = needs.keys.reduce(into: [Int: Int64]()) { $0[$1] = min(depths[$1] ?? end, end) }
        let found = StoriesFound()
        var reads: [Int: Int] = [:]
        var windows = windows
        var next = nextLane(needs, reached, reads)
        while let lane = next, let start = reached[lane], windows > 0 {
            windows -= 1
            let lanes = Set(needs.keys.filter { reached[$0] == start })
            draft = try read(start, recipe.demand(of: lanes, noting: found), draft)
            let end = draft.supplyExhausted ? nil : draft.readReport.nextCursor.flatMap { $0 < start ? $0 : nil }
            for lane in lanes {
                reached[lane] = end ?? Self.bottom
                reads[lane, default: 0] += 1
            }
            needs = recipe.needs(in: publishable(draft.choices), cards: cards)
            next = nextLane(needs, reached, reads)
        }
        return Result(
            draft: draft,
            lanes: reached.map { lane, reached in
                LaneSearch(
                    lane: lane, reached: reached, found: found.stories(of: lane),
                    isShort: needs[lane].map { $0.stories > 0 } ?? false
                )
            },
            stoppedEarly: next != nil
        )
    }

    /// Stories come before voices, for the shares hang on them. Then each has its turn before one is looked for twice,
    /// or the first would leave no window for the others. Then the one that lacks most.
    private func nextLane(_ needs: [Int: RecipeAtWork.Need], _ reached: [Int: Int64], _ reads: [Int: Int]) -> Int? {
        needs
            .filter { reached[$0.key, default: Self.bottom] > Self.bottom }
            .map { lane, need in
                (need.stories > 0 ? 0 : 1, reads[lane, default: 0], -need.stories, -need.voices, lane)
            }
            .min { $0 < $1 }?.4
    }
}
