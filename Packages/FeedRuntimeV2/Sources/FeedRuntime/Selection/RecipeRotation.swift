import FeedDomain
import Foundation

/// The order of a feed made by a recipe: the lanes take turns by their share, and inside each one the sources that
/// rested go by what the reader prefers, by chance and by how new their stories are.
struct RecipeRotation: Sendable {
    let recipe: CompiledRecipe
    /// The same seed gives the same page.
    let seed: Data
    /// Where each source last appeared in the published log. An absent source was never shown.
    let lastShown: [EditorialSourceKey: Int64]
    /// The source of the card right above, when this page continues one.
    let previousSource: EditorialSourceKey?
    /// The lanes of the last cards, oldest first.
    let published: [Int]
    let kind: @Sendable (SupplyCandidate) -> String

    /// How many cards of one kind may follow each other while there is another.
    static let sameKind = 3

    /// What one lane has of one source.
    private struct Shelf {
        let source: Int
        let preference: Double
        /// Who goes first among those preferred as much.
        let luck: Double
        /// What the preferences and chance give the source here.
        var appeal = 0.0
        /// Newest first, a queue for each kind, with what its first story scores.
        var queues: [(kind: String, choices: ArraySlice<SelectionChoice>, score: Double)] = []

        /// The queue to take from, the newest story first. A lane has few kinds, and most sources only one.
        func best(besides kind: String?) -> (queue: Int, score: Double)? {
            var best: (queue: Int, score: Double)?
            for (index, queue) in queues.enumerated() where queue.kind != kind && !queue.choices.isEmpty {
                if let best, best.score >= queue.score { continue }
                best = (index, queue.score)
            }
            return best
        }
    }

    /// Picks up to `limit` of the choices, in the order they are read. A choice of no lane is left out.
    ///
    /// A source never follows itself, unless it is the only one there is. When the others run out in the middle of
    /// a page the page ends there, and the next ones are asked.
    ///
    /// - Parameter previousKinds: the kinds of the last published cards, oldest first, so that a run of one kind is
    ///   seen across the pages.
    func arrange(
        _ choices: [SelectionChoice], lane: (SelectionChoice) -> Int?, limit: Int, at now: Date,
        previousKinds: [String] = []
    ) -> [SelectionChoice] {
        var sources: [EditorialSourceKey: Int] = [:]
        var shown: [Int64?] = []
        var shelves = shelves(choices, lane: lane, sources: &sources, shown: &shown, at: now)
        let isOnlySource = sources.count == 1

        var turns = RecipeTurns(shares: recipe.lanes.map(\.share), published: published)
        var last = lastShown.values.max() ?? 0
        var previous = previousSource.flatMap { sources[$0] }
        var kinds = previousKinds
        var result: [SelectionChoice] = []
        while result.count < limit {
            let barred = isOnlySource ? nil : previous
            let stocked = Set(shelves.indices.filter { !shelves[$0].isEmpty })
            let free = stocked.filter { lane in shelves[lane].contains { $0.source != barred } }
            guard let lane = turns.next(stocked: stocked, free: free) else { break }

            let rested = rested(shelves[lane], besides: barred, shown: shown, last: last)
            let recent = kinds.suffix(Self.sameKind)
            let tired = recipe.lanes[lane].alternatesKinds && recent.count == Self.sameKind && Set(recent).count == 1
                ? recent.first : nil
            guard let pick = tired.flatMap({ best(of: rested, in: shelves[lane], besides: $0) })
                ?? best(of: rested, in: shelves[lane], besides: nil)
            else { break }

            let source = shelves[lane][pick.shelf].source
            let choice = shelves[lane][pick.shelf].queues[pick.queue].choices.removeFirst()
            kinds.append(shelves[lane][pick.shelf].queues[pick.queue].kind)
            result.append(choice)
            if let next = shelves[lane][pick.shelf].queues[pick.queue].choices.first {
                shelves[lane][pick.shelf].queues[pick.queue].score =
                    shelves[lane][pick.shelf].appeal - Self.staleness(of: next, at: now)
            } else if shelves[lane][pick.shelf].best(besides: nil) == nil {
                shelves[lane].remove(at: pick.shelf)
            }
            last += 1
            shown[source] = last
            previous = source
        }
        return result
    }

    private func shelves(
        _ choices: [SelectionChoice], lane: (SelectionChoice) -> Int?, sources: inout [EditorialSourceKey: Int],
        shown: inout [Int64?], at now: Date
    ) -> [[Shelf]] {
        struct Place: Hashable {
            let lane: Int
            let source: Int
        }
        var shelves = [[Shelf]](repeating: [], count: recipe.lanes.count)
        var places: [Place: Int] = [:]
        let newestFirst = choices.sorted {
            $0.candidate.sortDate == $1.candidate.sortDate
                ? $0.orderKey < $1.orderKey : $0.candidate.sortDate > $1.candidate.sortDate
        }
        for choice in newestFirst {
            guard let lane = lane(choice), shelves.indices.contains(lane) else { continue }
            let key = choice.candidate.sourceKey
            let source = sources[key] ?? sources.count
            if source == shown.count {
                sources[key] = source
                shown.append(lastShown[key])
            }
            let place = Place(lane: lane, source: source)
            let shelf = places[place] ?? shelves[lane].count
            if shelf == shelves[lane].count {
                places[place] = shelf
                shelves[lane].append(Shelf(
                    source: source, preference: recipe.preference(of: key.catalogIdentity, in: lane),
                    luck: Self.chance(of: key.catalogIdentity, seed: seed)
                ))
            }
            let kind = kind(choice.candidate)
            if let queue = shelves[lane][shelf].queues.firstIndex(where: { $0.kind == kind }) {
                shelves[lane][shelf].queues[queue].choices.append(choice)
            } else {
                shelves[lane][shelf].queues.append((kind, [choice], -Self.staleness(of: choice, at: now)))
            }
        }
        for lane in shelves.indices {
            let push = push(on: shelves[lane].map(\.preference), in: recipe.lanes[lane])
            for (preference, equals) in Dictionary(grouping: shelves[lane].indices, by: { shelves[lane][$0].preference }) {
                let luckiestFirst = equals.sorted { shelves[lane][$0].luck > shelves[lane][$1].luck }
                let start = exp(-exp(-Self.chance(of: "\(preference)", seed: seed)))
                for (place, shelf) in luckiestFirst.enumerated() {
                    let appeal = push * preference + CompiledRecipe.luck(place, of: equals.count, start: start)
                    shelves[lane][shelf].appeal = appeal
                    for queue in shelves[lane][shelf].queues.indices {
                        shelves[lane][shelf].queues[queue].score += appeal
                    }
                }
            }
        }
        return shelves
    }

    /// How much a preference weighs on this page. The preferred sources are asked more often, so the pool leans
    /// already: the page adds what is missing to the leaning of the whole lane. Adding all of it again would leave
    /// only the most preferred.
    private func push(on preferences: [Double], in lane: CompiledRecipe.Lane) -> Double {
        func leaning(_ push: Double) -> Double { CompiledRecipe.leaning(of: preferences, strength: push) }
        if leaning(lane.strength) <= lane.leaning { return lane.strength }
        if leaning(0) >= lane.leaning { return 0 }
        var enough = 0.0...lane.strength
        for _ in 0..<20 {
            let middle = (enough.lowerBound + enough.upperBound) / 2
            enough = leaning(middle) < lane.leaning ? middle...enough.upperBound : enough.lowerBound...middle
        }
        return enough.upperBound
    }

    /// The sources of a lane that did not speak for long; when all did, the half that waited longest.
    private func rested(_ shelves: [Shelf], besides barred: Int?, shown: [Int64?], last: Int64) -> [Int] {
        let others = shelves.indices.filter { shelves[$0].source != barred }
        let rested = others.filter { shelf in
            shown[shelves[shelf].source].map { last - $0 >= SourceRotation.rest } ?? true
        }
        guard rested.isEmpty else { return rested }
        let waiting = others.sorted { shown[shelves[$0].source] ?? 0 < shown[shelves[$1].source] ?? 0 }
        return Array(waiting.prefix(max(1, waiting.count / 2)))
    }

    private func best(of rested: [Int], in shelves: [Shelf], besides kind: String?) -> (shelf: Int, queue: Int)? {
        var best: (shelf: Int, queue: Int, score: Double)?
        for shelf in rested {
            guard let mine = shelves[shelf].best(besides: kind) else { continue }
            if let best, best.score >= mine.score { continue }
            best = (shelf, mine.queue, mine.score)
        }
        return best.map { ($0.shelf, $0.queue) }
    }

    /// What a story loses with age: half a point each time its days double.
    private static func staleness(of choice: SelectionChoice, at now: Date) -> Double {
        0.5 * log2(1 + max(0, now.timeIntervalSince(choice.candidate.sortDate)) / 86_400)
    }

    /// The luck of a source under a seed, drawn from a Gumbel distribution: picking the highest sum of a weight and
    /// this is picking at random with odds of e to the weight. Swift's own hash changes at each launch.
    static func chance(of source: String, seed: Data) -> Double {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        for byte in source.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        // FNV alone leaves names that differ in their last letter close to each other.
        hash = (hash ^ (hash >> 33)) &* 0xff51_afd7_ed55_8ccd
        hash = (hash ^ (hash >> 33)) &* 0xc4ce_b9fe_1a85_ec53
        hash ^= hash >> 33
        // Never 0 nor 1, whose logarithms have no end.
        return -log(-log((Double(hash >> 12) + 0.5) / 0x1p52))
    }
}
