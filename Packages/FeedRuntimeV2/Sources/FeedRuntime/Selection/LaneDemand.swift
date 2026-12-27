import FeedDomain

/// What the lanes of a recipe ask of the pool, so that none of them is left without stories to take its turn.
public struct LaneDemand: Sendable {
    /// The most sources a lane may have to be read by them. Beyond that the walk finds it anyway.
    public static let narrowLimit = 400
    /// A lane of a tiny share still needs a choice.
    static let leastWanted = 4

    /// The lane that takes a story, as an index of `keys`. A story of none does not enter the pool.
    public let lane: @Sendable (SupplyCandidate) -> Int?
    /// `CompiledRecipe.Lane.key`.
    public let keys: [String]
    /// How many stories each lane wants in the pool. Together they may be more than the plan's pool limit.
    public let wanted: [Int]
    /// The lanes of few sources, and which (`EditorialSourceKey.catalogIdentity`).
    public let narrow: [Int: Set<String>]

    public init(
        lane: @escaping @Sendable (SupplyCandidate) -> Int?, keys: [String], wanted: [Int], narrow: [Int: Set<String>]
    ) {
        precondition(keys.count == wanted.count, "every lane says how much it wants")
        self.lane = lane
        self.keys = keys
        self.wanted = wanted
        self.narrow = narrow
    }

    public init(
        _ recipe: CompiledRecipe, poolLimit: Int = SelectionBudget.initial.poolLimit,
        lane: @escaping @Sendable (SupplyCandidate) -> Int?
    ) {
        var narrow: [Int: Set<String>] = [:]
        for (index, lane) in recipe.lanes.enumerated()
        where lane.whole.count + lane.byStory.count <= Self.narrowLimit {
            narrow[index] = lane.whole.union(lane.byStory)
        }
        self.init(
            lane: lane,
            keys: recipe.lanes.map(\.key),
            wanted: recipe.lanes.map { max(Self.leastWanted, Int(($0.share * Double(poolLimit)).rounded(.up))) },
            narrow: narrow
        )
    }
}
