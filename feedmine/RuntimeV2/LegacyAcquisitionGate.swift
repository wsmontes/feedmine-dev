import Foundation

/// Whether the old store may issue feed requests in this process.
///
/// The runtime fetches for the feed, so the store must not fetch for it too. The check sits in the store's only
/// transport (`RSSFetcher.fetch`), so no producer can miss it. A source, a collection or a search the reader
/// opened is served by the store itself: those fetches run under `readerAsked`, and one that forgets to say so
/// is refused instead of fetching twice.
enum LegacyAcquisitionGate {
    /// Set around the fetch of a surface the reader opened and the runtime does not serve.
    @TaskLocal static var readerAsked = false

    private static let lock = NSLock()
    /// Guarded by `lock`: written once at launch, read on the fetch path.
    nonisolated(unsafe) private static var closed = false
    /// Guarded by `lock`: the refusals since launch, which is how a reader proves the producers were
    /// closed rather than merely idle.
    nonisolated(unsafe) private static var refusals = 0

    /// `true` when the process's mode owns acquisition through the runtime, so no legacy producer may
    /// issue a feed request.
    static var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// How many feed requests the legacy path declined to issue. Counted at the refusal, so a source
    /// that never reached its fetch (because the gate closed before it was scheduled) is not counted.
    static var refusedRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return refusals
    }

    /// Closes the legacy producers. Idempotent: a second launch in one process keeps the count.
    static func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    /// Reopens them. Tests use it to leave the process as they found it; a launch never reopens a
    /// closed gate, because the mode is decided once (plan §13).
    static func open() {
        lock.lock()
        closed = false
        lock.unlock()
    }

    /// Answers whether a feed request may proceed, counting the refusal when it may not.
    static func allowsFeedRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard closed, !readerAsked else { return true }
        refusals += 1
        return false
    }
}
