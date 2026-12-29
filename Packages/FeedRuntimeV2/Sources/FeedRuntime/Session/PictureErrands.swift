import FeedDomain
import Foundation

/// The pictures of the pages about to be made: the nearest first, a few at a time. Whoever asks goes on when the time
/// is over, and what was already on its way arrives for the next page.
public actor PictureErrands {
    private struct Wait {
        var left: Set<OriginRevisionID>
        var found: [OriginRevisionID: PictureFacts] = [:]
        let end: AsyncStream<Never>.Continuation
    }

    private let together: Int
    private var queue: [OriginRevisionID] = []
    private var running: Set<OriginRevisionID> = []
    private var waits: [Int: Wait] = [:]
    private var lastWait = 0

    public init(together: Int) { self.together = together }

    /// - Parameter work: gets one picture and measures it, or gives nil. It is never cut short.
    public func read(
        _ ids: [OriginRevisionID], until deadline: ContinuousClock.Instant,
        _ work: @escaping @Sendable (OriginRevisionID) async -> PictureFacts?
    ) async -> [OriginRevisionID: PictureFacts] {
        guard !ids.isEmpty else { return [:] }
        lastWait += 1
        let own = lastWait
        let (arrival, end) = AsyncStream.makeStream(of: Never.self)
        waits[own] = Wait(left: Set(ids), end: end)
        start(ids, work)
        let clock = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            end.finish()
        }
        for await _ in arrival {}
        clock.cancel()
        return waits.removeValue(forKey: own)?.found ?? [:]
    }

    /// The same for pictures nobody waits for yet.
    public func start(
        _ ids: [OriginRevisionID], _ work: @escaping @Sendable (OriginRevisionID) async -> PictureFacts?
    ) {
        // Those of a page already made are not worth a download of their own any more.
        queue = ids.filter { !running.contains($0) }
        startNext(work)
    }

    /// Somebody else gets these, or nobody has to get any more. What is on its way arrives.
    public func leave(_ ids: some Collection<OriginRevisionID>) {
        let left = Set(ids)
        queue.removeAll(where: left.contains)
    }

    public func leaveAll() { queue = [] }

    private func startNext(_ work: @escaping @Sendable (OriginRevisionID) async -> PictureFacts?) {
        while running.count < together, !queue.isEmpty {
            let id = queue.removeFirst()
            running.insert(id)
            Task { finished(id, with: await work(id), work) }
        }
    }

    private func finished(
        _ id: OriginRevisionID, with facts: PictureFacts?,
        _ work: @escaping @Sendable (OriginRevisionID) async -> PictureFacts?
    ) {
        running.remove(id)
        for key in waits.keys where waits[key]?.left.remove(id) != nil {
            waits[key]?.found[id] = facts
            if waits[key]?.left.isEmpty == true { waits[key]?.end.finish() }
        }
        startNext(work)
    }
}
