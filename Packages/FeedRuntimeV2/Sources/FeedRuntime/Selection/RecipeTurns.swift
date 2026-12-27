/// Which lane of a recipe speaks next. Every lane earns its share at each card and pays one card when it speaks, so
/// the shares hold over any stretch of the feed, and what was published is all it takes to go on after a relaunch.
public struct RecipeTurns: Sendable {
    /// How many published cards tell the credit of each lane. A lane with less than one card in this many of them
    /// would hardly ever have the credit to speak.
    public static let memory = 1_000

    private let shares: [Double]
    private var credit: [Double]

    /// - Parameter published: the lanes of the last cards, oldest first.
    public init(shares: [Double], published: [Int]) {
        self.shares = shares
        credit = [Double](repeating: 0, count: shares.count)
        let total = shares.reduce(0, +)
        guard total > 0 else { return }
        let gains = shares.map { $0 / total }
        for lane in published.suffix(Self.memory) {
            for other in gains.indices { credit[other] = min(1, credit[other] + gains[other]) }
            // A lane that took the turns of an empty one owes a card at most, or it would be silent for as long as it
            // took them when the other comes back.
            if credit.indices.contains(lane) { credit[lane] = max(-1, credit[lane] - 1) }
        }
    }

    /// - Parameters:
    ///   - stocked: the lanes that have something to show. The others give their turns to these, in proportion.
    ///   - free: those of them that may speak now. One that has to wait a card earns meanwhile, or it would never
    ///     reach its share.
    /// - Returns: nil when none may speak, and then nobody earned anything.
    public mutating func next(stocked: Set<Int>, free: Set<Int>) -> Int? {
        let free = shares.indices.filter { free.contains($0) && stocked.contains($0) }
        guard var winner = free.first else { return nil }
        earn(stocked)
        for lane in free where credit[lane] > credit[winner] { winner = lane }
        credit[winner] -= 1
        return winner
    }

    /// No lane saves up more than one card: one that was empty for long does not pour out when it comes back.
    private mutating func earn(_ lanes: Set<Int>) {
        // In order, so that the sum of fractions is always the same number.
        let total = shares.indices.reduce(0) { lanes.contains($1) ? $0 + shares[$1] : $0 }
        guard total > 0 else { return }
        for lane in shares.indices where lanes.contains(lane) {
            credit[lane] = min(1, credit[lane] + shares[lane] / total)
        }
    }
}
