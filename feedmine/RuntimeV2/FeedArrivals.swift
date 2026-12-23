import Foundation

/// One answer from a source, as it reached the phone.
struct FeedArrival: Sendable, Equatable {
    /// Which `V2Acquisition.watch` it belongs to: a filter starts the count over.
    let watch: Int
    let source: String
    /// The content's own fingerprint. A source that sends the same page twice brought it once.
    let fingerprint: String
    let items: Int
}

/// What has arrived while the reader waits: the waiting screen's numbers, all of them measured.
struct FeedArrivals: Equatable {
    struct Source: Equatable, Identifiable {
        let id: Int
        let title: String
        let items: Int
    }

    /// How many sources the screen has room to name.
    static let shown = 4

    private(set) var items = 0
    /// The last sources that brought something, newest first.
    private(set) var latest: [Source] = []
    private var watch = 0
    private var seen: Set<String> = []

    mutating func add(_ arrival: FeedArrival) {
        guard arrival.watch >= watch else { return }
        if arrival.watch > watch {
            self = FeedArrivals()
            watch = arrival.watch
        }
        guard arrival.items > 0, seen.insert(arrival.source + "\n" + arrival.fingerprint).inserted else { return }
        items += arrival.items
        latest.insert(Source(id: seen.count, title: arrival.source, items: arrival.items), at: 0)
        latest = Array(latest.prefix(Self.shown))
    }
}
