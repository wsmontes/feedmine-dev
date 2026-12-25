/// A subject's place in the feed: how often its turn comes, and what it is about.
public struct FeedLane: Hashable, Sendable {
    public let name: String
    /// Two cards on the same one do not follow each other while there is another. `nil` is about nothing in particular.
    public let subject: String?
    /// One card in this many is its share.
    public let every: Int64

    public init(_ name: String, subject: String?, every: Int64) {
        self.name = name
        self.subject = subject
        self.every = max(1, every)
    }

    public init(_ name: String, every: Int64) { self.init(name, subject: name, every: every) }
}

/// Which lane is due: the one that waited longest for its share, so the shares hold whichever lanes have something.
public struct LaneTurns: Sendable {
    private var last: [String: Int64] = [:]
    private var subject: String?
    private var latest: Int64 = 0

    public init() {}

    /// The smallest goes first. A subject that never had a turn is owed one from the start; what is about nothing in
    /// particular waits for its share.
    public func wait(for lane: FeedLane?, at turn: Int64) -> (Int, Double) {
        guard let lane else { return (0, 0) }
        let since = last[lane.name] ?? (lane.subject == nil ? 0 : -lane.every)
        return (lane.subject != nil && lane.subject == subject ? 1 : 0, -Double(turn - since) / Double(lane.every))
    }

    /// Whether its turn came. A subject may always speak; what is about nothing in particular keeps to its share.
    func isDue(_ lane: FeedLane?, at turn: Int64) -> Bool {
        guard let lane, lane.subject == nil else { return true }
        return turn - last[lane.name, default: 0] >= lane.every
    }

    public mutating func took(_ lane: FeedLane?, at turn: Int64) {
        if turn >= latest {
            latest = turn
            subject = lane?.subject
        }
        guard let lane else { return }
        last[lane.name] = max(last[lane.name, default: 0], turn)
    }
}
