import Foundation

/// What the running feed says about itself: does it deliver what it promises, answered by the app.
///
/// Every hook states a fact the app already knows; `checks` turns them into one verdict per question. The
/// report carries counts and ordinals only, never a title or an address. Debug builds write it to
/// `Library/Caches/feed-health.json`; `scripts/feed-health.sh` prints it.
@MainActor
final class FeedHealth {
    static let shared = FeedHealth(file: defaultFile)

    struct Card {
        let id: String
        let ordinal: Int
        /// What makes two cards the same content for a reader.
        let content: String
        let source: String
        /// The publication holds local bytes for this card's picture.
        let hasPublishedImage: Bool
        let drawsImage: Bool
        let reservesFrame: Bool
    }

    /// The same post under another identity is a repeat to the reader. The date is part of it because some
    /// shows give every episode the same title.
    static func content(source: String, title: String, published: Date) -> String {
        source + "\n" + title + "\n" + String(published.timeIntervalSince1970)
    }

    enum Opening: String { case page, audio }

    struct Check: Codable, Equatable {
        enum Verdict: String, Codable { case ok, failed, noData }
        let name: String
        let verdict: Verdict
        let detail: String
    }

    // Judgement calls, not contracts: past them a reader notices.
    static let longestAcceptableWait: TimeInterval = 1
    static let longestAcceptableSourceRun = 1
    /// A source back within this many cards is one the reader still remembers.
    static let shortestSourceReturn = 30
    static let shortestCardHeight: Double = 150
    /// A larger step between two frames is the scroll view correcting itself, not the reader's finger.
    static let longestFrameStep: Double = 300

    private struct Gesture { var from: Int, to: Int, points: Double, last: Date }

    private let file: URL?
    /// Nobody reads the report of a published build, and keeping it costs at every frame of a scroll.
    var isListening: Bool { file != nil }
    private let clock: () -> Date
    private var cards: [Int: Card] = [:]
    private var ordinals: [String: Int] = [:]
    private var seen: Set<Int> = []
    /// Cards that drew their photo at some point: a passed one releases it, and was still seen with it.
    private var photographed: Set<Int> = []
    private var seenWithoutReadyImage: Set<Int> = []
    private var lateImages: Set<Int> = []
    private var gesture: Gesture?
    private var gestures = 0
    private var jumps = 0
    private var largestJump = 0
    private var points = 0.0
    private var lastOffset: Double?
    private var tailSince: Date?
    private var waits: [TimeInterval] = []
    private var openings: [String: Int] = [:]
    private var openingFailures = 0
    private var compositions = (published: 0, empty: 0)
    private var background: (runs: Int, committed: Int, failed: Int) = (0, 0, 0)
    private var writeTask: Task<Void, Never>?
    private var waitTask: Task<Void, Never>?

    init(file: URL? = nil, clock: @escaping () -> Date = Date.init) {
        self.file = file
        self.clock = clock
    }

    private static var defaultFile: URL? {
        #if DEBUG
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("feed-health.json")
        #else
        nil
        #endif
    }

    // MARK: - Facts

    /// The page as it stands. Cards the window released stay counted: the reader went through them.
    func pageChanged(_ page: [Card], isNewEdition: Bool) {
        if isNewEdition {
            cards = [:]; ordinals = [:]; seen = []; photographed = []
            seenWithoutReadyImage = []; lateImages = []
            gesture = nil; tailSince = nil
        }
        let tail = cards.keys.max() ?? -1
        for card in page {
            cards[card.ordinal] = card
            ordinals[card.id] = card.ordinal
            if card.drawsImage { photographed.insert(card.ordinal) }
            if card.drawsImage, seenWithoutReadyImage.contains(card.ordinal) { lateImages.insert(card.ordinal) }
        }
        if let since = tailSince, (cards.keys.max() ?? -1) > tail {
            waits.append(clock().timeIntervalSince(since))
            tailSince = nil
        }
        changed()
    }

    func cardBecameVisible(_ id: String) {
        guard let ordinal = ordinals[id], let card = cards[ordinal] else { return }
        seen.insert(ordinal)
        if card.hasPublishedImage, !card.drawsImage { seenWithoutReadyImage.insert(ordinal) }
        changed()
    }

    func scrolled(to offset: Double) {
        if let lastOffset, abs(offset - lastOffset) <= Self.longestFrameStep { points += abs(offset - lastOffset) }
        lastOffset = offset
    }

    func viewportChanged(_ ids: [String]) {
        let now = clock()
        let visible = ids.compactMap { ordinals[$0] }
        guard let first = visible.min(), let last = visible.max() else { return }
        if var current = gesture, now.timeIntervalSince(current.last) < 0.5 {
            current.to = first
            current.points = points
            current.last = now
            gesture = current
        } else {
            closeGesture()
            gesture = Gesture(from: first, to: first, points: points, last: now)
            points = 0
        }
        if last == cards.keys.max() { tailSince = tailSince ?? now } else { tailSince = nil }
        changed()
        if tailSince == now { reportAgainWhileWaiting() }
    }

    func opened(_ kind: Opening, succeeded: Bool) {
        if succeeded { openings[kind.rawValue, default: 0] += 1 } else { openingFailures += 1 }
        changed()
    }

    func composed(cards count: Int) {
        if count > 0 { compositions.published += 1 } else { compositions.empty += 1 }
        changed()
    }

    func backgroundFinished(committed: Int, failed: Int) {
        background.runs += 1
        background.committed += committed
        background.failed += failed
        changed()
    }

    private func closeGesture() {
        guard let done = gesture else { return }
        gesture = nil
        gestures += 1
        if let jump = Self.jump(in: done) {
            jumps += 1
            largestJump = max(largestJump, jump)
        }
    }

    /// A gesture that moved more cards than its distance can hold went through content nobody scrolled.
    private static func jump(in gesture: Gesture) -> Int? {
        let moved = abs(gesture.to - gesture.from)
        return Double(moved) > gesture.points / shortestCardHeight + 2 ? moved : nil
    }

    // MARK: - Verdicts

    var checks: [Check] {
        // The gesture still going on is judged as it stands and left open: closing it would cut it in parts.
        let ongoing = gesture.flatMap(Self.jump)
        let gestures = gestures + (gesture == nil ? 0 : 1)
        let jumps = jumps + (ongoing == nil ? 0 : 1)
        let largestJump = max(largestJump, ongoing ?? 0)
        let shown = seen.compactMap { cards[$0] }
        let empty = shown.filter { $0.reservesFrame && !photographed.contains($0.ordinal) }.count
        let ordered = cards.sorted { $0.key < $1.key }.map(\.value)
        let repeated = ordered.count - Set(ordered.map(\.content)).count
        var run = 0, longestRun = 0, previous: String?
        var early = 0, lastSpoke: [String: Int] = [:]
        for (index, card) in ordered.enumerated() {
            if let last = lastSpoke[card.source], index - last < Self.shortestSourceReturn { early += 1 }
            lastSpoke[card.source] = index
            run = card.source == previous ? run + 1 : 1
            previous = card.source
            longestRun = max(longestRun, run)
        }
        let openWait = tailSince.map { clock().timeIntervalSince($0) } ?? 0
        let longestWait = max(waits.max() ?? 0, openWait)
        let opened = openings.values.reduce(0, +)

        func check(_ name: String, _ hasData: Bool, _ passes: Bool, _ detail: String) -> Check {
            Check(name: name, verdict: hasData ? (passes ? .ok : .failed) : .noData, detail: detail)
        }
        return [
            check("photos", !shown.isEmpty, empty * 2 <= shown.count,
                  "\(seen.intersection(photographed).count) of \(shown.count) cards seen had a photo, \(empty) showed an empty frame"),
            check("photosReadyBeforeShown", shown.contains(where: \.hasPublishedImage),
                  seenWithoutReadyImage.isEmpty && lateImages.isEmpty,
                  "\(seenWithoutReadyImage.count) cards appeared without their ready photo, \(lateImages.count) got it on screen"),
            check("scrollWithoutJumps", gestures > 0, jumps == 0,
                  "\(jumps) of \(gestures) gestures skipped content, largest \(largestJump) cards"),
            check("endlessScroll", !cards.isEmpty, longestWait <= Self.longestAcceptableWait,
                  "\(cards.count) cards, \(waits.count + (tailSince == nil ? 0 : 1)) stops at the end, longest \(Self.seconds(longestWait))"),
            check("noRepeats", !cards.isEmpty, repeated == 0, "\(repeated) of \(cards.count) cards repeat an earlier one"),
            check("sourcesMixed", !cards.isEmpty, longestRun <= Self.longestAcceptableSourceRun,
                  "\(Set(ordered.map(\.source)).count) sources, up to \(longestRun) in a row from one"),
            check("sourcesWaitTheirTurn", ordered.count >= Self.shortestSourceReturn, early * 10 <= ordered.count,
                  "\(early) of \(ordered.count) cards came from a source seen less than \(Self.shortestSourceReturn) cards before"),
            check("cardsOpen", opened + openingFailures > 0, openingFailures == 0,
                  "\(openings["page", default: 0]) pages and \(openings["audio", default: 0]) audios opened, \(openingFailures) failed"),
            check("supply", compositions.published + compositions.empty > 0, compositions.published > 0,
                  "\(compositions.published) batches published, \(compositions.empty) empty"),
            check("oneEngine", LegacyAcquisitionGate.isClosed, LegacyAcquisitionGate.refusedRequestCount == 0,
                  "\(LegacyAcquisitionGate.refusedRequestCount) requests from the old engine were refused"),
            check("backgroundRefresh", background.runs > 0, background.committed > 0,
                  "\(background.runs) runs, \(background.committed) sources refreshed, \(background.failed) failed"),
        ]
    }

    private static func seconds(_ value: TimeInterval) -> String { String(format: "%.1fs", value) }

    /// Waiting causes no event, so the report would keep saying what it said when the wait began.
    private func reportAgainWhileWaiting() {
        guard file != nil else { return }
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            for delay in [Self.longestAcceptableWait + 0.5, 10, 30] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, tailSince != nil else { return }
                changed()
            }
        }
    }

    private func changed() {
        guard let file, writeTask == nil else { return }
        writeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            writeTask = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(checks).write(to: file, options: .atomic)
        }
    }
}
