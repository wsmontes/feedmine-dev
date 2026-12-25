import FeedDomain

/// Whose turn it is: sources queue, and kinds of content alternate.
///
/// Under lanes the subjects take turns too, inside the turns of the kinds, and the queue is each lane's own: the
/// sources of one never shown go before those that were, and wait for no other lane's.
///
/// A source that was shown goes to the end of the queue, and one that never was stands at its head.
/// Among the sources never shown, and then among the others, the kind shown longest ago goes first.
/// What comes from the reserve keeps the turn of its kind even when its sources were shown already, and it is
/// spent a turn at a time: it never stands next to its own kind while there are others.
struct SourceRotation: Sendable {
    /// Where each source last appeared in the published log. An absent source was never shown.
    let lastShown: [EditorialSourceKey: Int64]
    let previousKind: String?
    /// The source of the card right above, when this page continues one.
    let previousSource: EditorialSourceKey?
    let kind: @Sendable (SupplyCandidate) -> String
    /// The sources whose choices were taken from the reserve.
    var reserved: Set<EditorialSourceKey> = []
    /// The lane of a source, when subjects take turns.
    var lane: @Sendable (EditorialSourceKey) -> FeedLane? = { _ in nil }

    /// Orders a pool, best ranked first, and keeps what one segment may publish.
    ///
    /// While others may still come, each source gives one card and then waits for its turn at the end of the
    /// queue: a short segment is replenished with new sources, while a full one would be the same few names
    /// over and over. When no new source came, the few that waited longest return. When nobody else will come,
    /// as on one source's own page, the few there are fill it.
    ///
    /// While others may come, a source never follows itself: the page ends there, and the next ones are asked.
    ///
    /// Under lanes it also ends rather than fill with what is about nothing in particular, or go on with one kind of
    /// content. When that leaves next to nothing, the others do fill it, unless whoever asks would rather wait.
    func arrange(
        _ choices: [SelectionChoice], limit: Int, moreSourcesMayCome: Bool, settlesForOthers: Bool = true
    ) -> [SelectionChoice] {
        if moreSourcesMayCome, choices.contains(where: { lane($0.candidate.sourceKey) != nil }) {
            let page = arrange(choices, limit: limit, moreSourcesMayCome: true, inTurn: true)
            if page.count > Self.returning || !settlesForOthers { return page }
        }
        return arrange(choices, limit: limit, moreSourcesMayCome: moreSourcesMayCome, inTurn: false)
    }

    private func arrange(
        _ choices: [SelectionChoice], limit: Int, moreSourcesMayCome: Bool, inTurn: Bool
    ) -> [SelectionChoice] {
        var queues: [EditorialSourceKey: ArraySlice<SelectionChoice>] = [:]
        for choice in choices { queues[choice.candidate.sourceKey, default: []].append(choice) }
        let now = lastShown.values.max() ?? 0
        if moreSourcesMayCome {
            if let previousSource { queues[previousSource] = nil }
            let rested = queues.filter { source, _ in lastShown[source].map { now - $0 >= Self.rest } ?? true }
            if rested.isEmpty {
                let longestWaiting = queues.keys.sorted { lastShown[$0, default: 0] < lastShown[$1, default: 0] }
                    .prefix(Self.returning)
                queues = queues.filter { longestWaiting.contains($0.key) }
            } else {
                queues = rested
            }
        }
        let perSource = moreSourcesMayCome ? 1 : limit
        let reservedKinds = Set(choices.lazy.map(\.candidate).filter { reserved.contains($0.sourceKey) }.map(kind))
        let rationed = moreSourcesMayCome && choices.contains { !reservedKinds.contains(kind($0.candidate)) }

        var shown = lastShown
        var turn = now + 1
        // A turn for each of the others comes before the next one from the reserve.
        let otherKinds = Set(queues.values.lazy.compactMap(\.first).map { kind($0.candidate) }).subtracting(reservedKinds)
        var kindTurns: [String: Int64] = previousKind.map { [$0: turn] } ?? [:]
        var laneTurns = LaneTurns()
        for (source, turn) in lastShown { laneTurns.took(lane(source), at: turn) }
        let lanes = Dictionary(uniqueKeysWithValues: queues.keys.compactMap { source in lane(source).map { (source, $0) } })
        let hasOtherKinds = Set(choices.lazy.map { kind($0.candidate) }).count > 1
        var taken: [EditorialSourceKey: Int] = [:]
        var result: [SelectionChoice] = []
        while result.count < limit {
            var best: (choice: SelectionChoice, round: Int, kind: String, waits: (Int, Int64, Int, Double, Int64))?
            for (source, queue) in queues {
                guard let choice = queue.first else { continue }
                let round = taken[source, default: 0]
                guard round < perSource, !inTurn || laneTurns.isDue(lanes[source], at: turn) else { continue }
                let kind = kind(choice.candidate)
                let isReserved = reserved.contains(source)
                let hasTurn = isReserved
                    && (kindTurns[kind].map { turn - $0 >= Int64(max(1, otherKinds.count)) } ?? true)
                if isReserved, !hasTurn, rationed, !result.isEmpty { continue }
                let isNext = hasTurn || (!isReserved && (shown[source] == nil || lanes[source] != nil))
                let (repeats, due) = laneTurns.wait(for: lanes[source], at: turn)
                let waits = (isNext ? 0 : 1, kindTurns[kind] ?? -1, repeats, due, shown[source] ?? -1)
                if let best {
                    if round != best.round { if round > best.round { continue } }
                    else if waits != best.waits { if waits > best.waits { continue } }
                    else if best.choice.orderKey < choice.orderKey { continue }
                }
                best = (choice, round, kind, waits)
            }
            guard let best else { break }
            if inTurn, hasOtherKinds, kindTurns[best.kind] == turn { break }
            let source = best.choice.candidate.sourceKey
            turn += 1
            queues[source]?.removeFirst()
            taken[source, default: 0] += 1
            shown[source] = turn
            kindTurns[best.kind] = turn
            laneTurns.took(lanes[source], at: turn)
            result.append(best.choice)
        }
        return result
    }

    /// How many cards pass before a source speaks again while there are others to bring.
    static let rest: Int64 = 100
    /// How many come back early when no new source came: the feed goes on, and the next ones are asked.
    static let returning = 4

    /// What the canonical record itself says it is. The app knows more, and may say it instead.
    static let declaredKind: @Sendable (SupplyCandidate) -> String = { candidate in
        candidate.mediaRoles.contains(.audio) ? "audio" : candidate.mediaRoles.contains(.video) ? "video" : "text"
    }
}
