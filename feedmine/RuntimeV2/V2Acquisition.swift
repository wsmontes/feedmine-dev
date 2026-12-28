import Foundation
import FeedConnectorSyndication
import FeedDomain
import FeedRuntime
import FeedStorage

/// One source the acquisition owner can fetch, as the app's catalogue states it.
///
/// It carries no runtime identity: the owner resolves the durable `SourceID`, the binding and the
/// target itself, because allocation belongs to `FeedStorage` and the catalogue knows only its own
/// key (ADR-003 D2, D3). What it carries besides that key is the catalogue's own compact id, because
/// the bridge row the composition writes (`legacy_source_map`) is keyed by it, and the value must
/// come from the catalogue rather than be derived from the runtime.
struct V2AcquisitionSourceDescriptor: Hashable, Sendable {
    /// The catalogue's durable key (`FeedSource.id`, the normalized fetch URL).
    let catalogKey: String
    /// The catalogue's compact id for that key — the app-level `SourceID`, the catalog compiler's
    /// digest of the key, not a runtime one (ADR-003 D2). It is what `legacy_source_map` records so a
    /// later lookup by catalogue id translates to the runtime source.
    let compactID: CatalogSourceID
    /// The endpoint as the catalogue states it. A target's endpoint is operational configuration, not
    /// editorial identity (ADR-005 D5).
    let endpoint: URL
    let title: String
    var kind: MediaKind = .text
    /// The reader added this source; it did not come with the app.
    var isPersonal = false
    /// Its place in a feed whose subjects take turns.
    var lane: FeedLane?
    /// Its place in a feed made by a recipe.
    var place: RecipePlace?

    /// Picked by hand, so worth asking again before the ones that were not.
    var isPicked: Bool { lane?.subject != nil }

    var host: String? { endpoint.host()?.lowercased() }
}

/// What a source is to the recipe that asks for it.
struct RecipePlace: Hashable, Sendable {
    /// In the order they are asked: the ones that are all about what the lane wants, the reader's own, the others.
    enum Standing: Int, Sendable { case dedicated, own, other }

    let lane: Int
    let share: Double
    let standing: Standing
    /// What the reader prefers, by how much that weighs against chance in the lane.
    let pull: Double
    let alternatesKinds: Bool
}

/// What composing the owner did, so a launch can report it rather than assert it.
struct V2AcquisitionReport: Equatable, Sendable {
    /// How many targets this launch holds now. A launch registers the catalogue in bounded slices, so
    /// this grows as the supply walk advances past the sources it has already finished.
    var watched: Int = 0
    var registered: Int = 0
    var reused: Int = 0
    var refused: [String] = []

    var diagnostic: String {
        "watched=\(watched) registered=\(registered) reused=\(reused) refused=\(refused.count)"
    }
}

/// What the owner has done since launch. Counts only, never content (plan §16).
struct V2AcquisitionCounters: Equatable, Sendable {
    var episodes: Int = 0
    var pulls: Int = 0
    var admittedBatches: Int = 0
    var admittedObservations: Int = 0
    var duplicateBatches: Int = 0
    var refusedBatches: Int = 0
    var lastStop: String = "none"
}

/// The connectors one acquisition owner has composed.
///
/// `AcquisitionSourceResolver` is a synchronous closure taken once at composition, so it has to read a
/// registry that is filled afterwards: this box is the smallest thing that does that without a second
/// actor (a closure cannot `await`) and without process-wide state (two launches must not share one).
private final class ConnectorRegistry: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var sources: [AcquisitionTargetID: any AcquisitionSource] = [:]

    func store(_ source: any AcquisitionSource, for targetID: AcquisitionTargetID) {
        lock.lock()
        defer { lock.unlock() }
        sources[targetID] = source
    }

    func source(for targetID: AcquisitionTargetID) -> (any AcquisitionSource)? {
        lock.lock()
        defer { lock.unlock() }
        return sources[targetID]
    }
}

/// Answers once with a document that is already here. Asked again, it has nothing more to say.
private actor AnsweredTransport: HTTPTransport {
    private var answer: FeedAnswer?

    init(_ answer: FeedAnswer) { self.answer = answer }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let answer, let url = request.url else { throw URLError(.resourceUnavailable) }
        self.answer = nil
        var headers: [String: String] = [:]
        headers["ETag"] = answer.etag
        headers["Last-Modified"] = answer.lastModified
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
            throw URLError(.badServerResponse)
        }
        return (answer.body, response)
    }
}

/// The process's acquisition owner for a launch whose mode owns acquisition (plan §13, §14).
///
/// It is thin on purpose. `AcquisitionCoordinator` owns the coordination — leases, one refill in
/// flight per target, budgets, the frontier — `AdmissionEngine` decides validity, and
/// `SyndicationConnector` owns the wire. What this type adds is the composition the runtime cannot do
/// for itself:
///
/// * it resolves each catalogue source to its durable `SourceID` (`SourceRegistry`), registers the
///   acquisition target that Admission validates stamps against (`AcquisitionTargetStore`), and
///   composes that target's connector with the enrollment that makes its content a member of the
///   source — without which the content is admitted and *invisible*, because Selection's eligibility
///   predicate requires a membership;
/// * it turns one composition into one bounded episode: a purpose (bootstrap or active runway), a
///   demand, a deadline from the purpose's own budget, and a fresh accounting window;
/// * it exposes what the episode did, so "the runtime acquired" is a number and not a claim.
///
/// It is an actor because the counters and the registered catalogue are shared mutable state; the
/// connector and the coordinator are `Sendable` values it holds.
actor V2Acquisition: FeedCompositionAcquiring {
    /// How many of the catalogue's sources one episode may consult, and therefore how wide the window of
    /// the catalogue the coordinator is shown is.
    ///
    /// It comes from the purpose budgets themselves (`PurposeBudget.targets`), which is what actually
    /// bounds an episode's work: showing the coordinator more than an episode can fetch registers and
    /// prepares sources that episode will never ask, and showing it fewer makes the walk miss sources.
    /// The name says what it bounds — how much of the catalogue is *in flight* — and deliberately not how
    /// much of the catalogue the product can ever explore: `acquire` moves the window as demand persists,
    /// so the universe the feed walks is the whole enabled catalogue (contract P0.2, I-3: this used to be
    /// a fixed launch prefix, which made a concurrency bound an accidental universe bound).
    let windowWidth: Int

    private let database: RuntimeDatabase
    private let coordinator: AcquisitionCoordinator
    private let targetStore = AcquisitionTargetStore()
    private let sources = RuntimeSourceRegistry()
    private let mappings = LegacyMappingStore()
    private let clock: any EditorialClock
    private let budgets: AcquisitionBudgetTable
    private let transport: any HTTPTransport
    private let limits: SyndicationHTTPLimits
    /// The composed connectors, held so a later demand reuses the same instance (and the same host
    /// gate) instead of rebuilding one per episode.
    private let connectors = ConnectorRegistry()

    /// The launch's whole catalogue, the window of it the coordinator is shown, and where that window
    /// starts. The window is what bounds the targets in flight; the cursor is what makes the walk reach
    /// the rest of the catalogue instead of pinning the feed to the same prefix forever.
    private var descriptors: [V2AcquisitionSourceDescriptor] = []
    /// The order of the sources never asked before. The app's is `newcomers`; the catalogue's own is the
    /// default, so a test can say which source comes first.
    private let ordersNewcomers: @Sendable ([V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor]
    private var catalogueCursor = 0
    /// Which `watch` the cursor belongs to. An episode suspended across a new one must not move its walk.
    private var watchGeneration = 0
    /// How many sources the walk has passed since one last gave something. A full lap is the end.
    private var quietSources = 0
    private var catalogue: [AcquisitionTarget] = []
    /// The targets this launch has already composed, by catalogue key, so re-entering a window costs no
    /// durable writes and — more importantly — no rebuilt connector: a host's backoff state lives in its
    /// connector, and rebuilding one per window shift would forget it. It is pruned to the windows the
    /// walk is actually near, so a long session that crosses the whole catalogue does not accumulate one
    /// connector per source it has ever reached.
    private var composed: [String: (target: AcquisitionTarget, source: any AcquisitionSource)] = [:]
    /// Who was refused, and which sites are down. It outlives a `watch`: other filters do not bring a site back.
    private var refused = RefusedSources()
    private var report = V2AcquisitionReport()
    private var counters = V2AcquisitionCounters()

    init(
        database: RuntimeDatabase,
        transport: any HTTPTransport,
        clock: any EditorialClock,
        budgets: AcquisitionBudgetTable = .baseline,
        limits: SyndicationHTTPLimits = SyndicationHTTPLimits(),
        ordersNewcomers: @escaping @Sendable (
            [V2AcquisitionSourceDescriptor]
        ) -> [V2AcquisitionSourceDescriptor] = { $0 }
    ) {
        self.ordersNewcomers = ordersNewcomers
        self.database = database
        self.clock = clock
        self.budgets = budgets
        self.transport = transport
        self.limits = limits
        self.windowWidth = max(
            1,
            max(budgets[.bootstrap].targets, budgets[.activeRunway].targets)
        )
        let connectors = self.connectors
        // The resolver is a compile-time mapping taken where the runtime is composed: the acquisition
        // layer never looks a connector up by matching a protocol string (ADR-005 D2).
        let width = windowWidth
        self.coordinator = AcquisitionCoordinator(
            resolver: AcquisitionSourceResolver { target in connectors.source(for: target.id) },
            budgets: budgets,
            targetStore: targetStore,
            clock: clock,
            // One number decides how many sources a turn asks: the budget. A bound of its own here asked four
            // of the eight, by registration order, and the walk went back over the ones already asked.
            bound: FrontierBound(head: width, active: width)
        )
    }

    private var onArrival: (@Sendable (FeedArrival) -> Void)?

    /// Says each answer as it comes. Set before `watch`, which composes the sources that will answer.
    func reportArrivals(to handler: @escaping @Sendable (FeedArrival) -> Void) { onArrival = handler }

    private var onSitesDown: (@Sendable (Set<String>) -> Void)?

    /// Says which sites are down each time that changes.
    func reportSitesDown(to handler: @escaping @Sendable (Set<String>) -> Void) { onSitesDown = handler }

    // MARK: - Composition

    /// Takes the sources this launch will acquire from and registers the window that starts at the head
    /// of them.
    ///
    /// Every step here is durable and idempotent, so a relaunch reuses what the last one registered
    /// instead of creating a second source, target or binding for the same catalogue key. The window
    /// moves as demand persists (`advanceCatalogue`), so the sources this launch *can* reach are the
    /// whole enabled catalogue and not the first slice of it (contract P0.2, I-3).
    func watch(_ descriptors: [V2AcquisitionSourceDescriptor]) -> V2AcquisitionReport {
        self.descriptors = queue(descriptors)
        watchGeneration += 1
        catalogueCursor = 0
        quietSources = 0
        composed = [:]
        report = V2AcquisitionReport()
        registerWindow()
        return report
    }

    /// What an episode may consult: as many sources as it can pay for, from the window's head. Offered more,
    /// the coordinator picks by its own order, and the walk would step over the ones it left out.
    private func head(of budget: PurposeBudget) -> [AcquisitionTarget] {
        Array(catalogue.prefix(max(1, budget.targets)))
    }

    /// Every source may have something again: the reader came back, or the network did.
    func startNewLap() {
        quietSources = 0
        refused.probeNow()
    }

    /// The line the sources wait in: the ones never asked, then the others from the longest ago. Without
    /// it every launch, and every filter, starts again at the same first few names.
    private func queue(_ descriptors: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
        let asked: [String: Int64]
        do {
            asked = try mappings.lastAcquired(targetPrefix: Self.targetPrefix, in: database)
        } catch {
            Log.feed.error("runtime-v2 source-queue-unreadable error=\(String(describing: error))")
            asked = [:]
        }
        return Self.line(
            descriptors, asked: asked, now: Int64(clock.now.timeIntervalSince1970 * 1000), ordersNewcomers: ordersNewcomers
        )
    }

    /// The reader's own sources go first, and again an hour after they were asked: behind a catalogue of
    /// thousands, the end of the line is never. The picked ones wait with the new, for the same reason, once six
    /// hours have passed.
    static func line(
        _ descriptors: [V2AcquisitionSourceDescriptor],
        asked: [String: Int64],
        now: Int64,
        ordersNewcomers: ([V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor]
    ) -> [V2AcquisitionSourceDescriptor] {
        let hourAgo = now - 3_600_000
        if descriptors.contains(where: { $0.place != nil }) {
            return byRecipe(descriptors, asked: asked, now: now, ordersNewcomers: ordersNewcomers)
        }
        let isDue: (V2AcquisitionSourceDescriptor) -> Bool = {
            $0.isPersonal && (asked[$0.catalogKey] ?? .min) < hourAgo
        }
        let personal = descriptors.filter(isDue)
        let others = personal.isEmpty ? descriptors : descriptors.filter { !isDue($0) }
        return waiting(personal, asked: asked, now: now, ordersNewcomers: ordersNewcomers)
            + waiting(others, asked: asked, now: now, ordersNewcomers: ordersNewcomers)
    }

    private static func waiting(
        _ descriptors: [V2AcquisitionSourceDescriptor],
        asked: [String: Int64],
        now: Int64,
        ordersNewcomers: ([V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor]
    ) -> [V2AcquisitionSourceDescriptor] {
        let sixHoursAgo = now - 6 * 3_600_000
        let isNext: (V2AcquisitionSourceDescriptor) -> Bool = {
            guard let last = asked[$0.catalogKey] else { return true }
            return $0.isPicked && last < sixHoursAgo
        }
        let newcomers = descriptors.filter(isNext)
        let returning = descriptors.lazy.filter { !isNext($0) }
            .compactMap { descriptor in asked[descriptor.catalogKey].map { (date: $0, descriptor: descriptor) } }
            .sorted { $0.date < $1.date }
            .map(\.descriptor)
        return ordersNewcomers(newcomers) + returning
    }

    /// Shuffled, with the kinds of content taking turns, so any few consecutive sources are a mix. In a feed whose
    /// subjects take turns, they do here too: what is asked first is what there is to open with.
    static func newcomers(_ descriptors: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
        if descriptors.contains(where: { $0.lane != nil }) { return byLane(descriptors) }
        if descriptors.contains(where: { $0.place != nil }) {
            return Dictionary(grouping: descriptors) { $0.place?.lane }.values.flatMap(byPreference)
        }
        return kindsInTurn(descriptors)
    }

    /// The lanes take turns by their shares, as they do on the page, and each has a line of its own: a lane of five
    /// sources would wait for the thousands of another before it is asked again.
    private static func byRecipe(
        _ descriptors: [V2AcquisitionSourceDescriptor],
        asked: [String: Int64],
        now: Int64,
        ordersNewcomers: ([V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor]
    ) -> [V2AcquisitionSourceDescriptor] {
        let hourAgo = now - 3_600_000, sixHoursAgo = now - 6 * 3_600_000
        var shares: [Double] = []
        var first: [[V2AcquisitionSourceDescriptor]] = [], again = first
        var justAsked: [V2AcquisitionSourceDescriptor] = []
        for descriptor in ordersNewcomers(descriptors) {
            guard let place = descriptor.place else { continue }
            while shares.count <= place.lane {
                shares.append(0)
                first.append([])
                again.append([])
            }
            shares[place.lane] = place.share
            let last = asked[descriptor.catalogKey] ?? .min
            let wait = place.standing == .dedicated ? sixHoursAgo : hourAgo
            if last < wait {
                first[place.lane].append(descriptor)
            } else if last < hourAgo {
                again[place.lane].append(descriptor)
            } else {
                justAsked.append(descriptor)
            }
        }
        func oldestFirst(_ line: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
            line.sorted { asked[$0.catalogKey] ?? .min < asked[$1.catalogKey] ?? .min }
        }
        let lines = zip(first, again).map { neverAskedFirst($0, asked: asked) + oldestFirst($1) }
        var next = [Int](repeating: 0, count: lines.count)
        var stocked = Set(lines.indices.filter { !lines[$0].isEmpty })
        var turns = RecipeTurns(shares: shares, published: [])
        var line: [V2AcquisitionSourceDescriptor] = []
        line.reserveCapacity(descriptors.count)
        while stocked.count > 1, let lane = turns.next(stocked: stocked, free: stocked) {
            line.append(lines[lane][next[lane]])
            next[lane] += 1
            if next[lane] == lines[lane].count { stocked.remove(lane) }
        }
        for lane in stocked { line += lines[lane][next[lane]...] }
        return line + oldestFirst(justAsked)
    }

    /// Sources of the same rank stand in for each other.
    private struct Rank: Hashable {
        let standing: Int, pull: Double

        init(_ descriptor: V2AcquisitionSourceDescriptor) {
            standing = descriptor.place?.standing.rawValue ?? 0
            pull = descriptor.place?.pull ?? 0
        }
    }

    /// The order inside a lane: by standing, then drawn, with better odds for what the reader prefers. Strictly by
    /// preference, nothing else would be asked before thousands of the preferred ran out. Among equals the kinds take turns.
    private static func byPreference(_ descriptors: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
        var drawn: [(rank: Rank, appeal: Double, descriptor: V2AcquisitionSourceDescriptor)] = []
        drawn.reserveCapacity(descriptors.count)
        for (rank, equals) in Dictionary(grouping: descriptors, by: Rank.init) {
            let line = equals.first?.place?.alternatesKinds == false ? equals.shuffled() : kindsInTurn(equals)
            let start = Double.random(in: 0..<1)
            for (index, descriptor) in line.enumerated() {
                drawn.append((rank, rank.pull + CompiledRecipe.luck(index, of: line.count, start: start), descriptor))
            }
        }
        drawn.sort { first, second in
            first.rank.standing == second.rank.standing
                ? first.appeal > second.appeal : first.rank.standing < second.rank.standing
        }
        return drawn.map(\.descriptor)
    }

    /// Keeps whose turn it is by preference, and among equals puts the ones never asked first and then from the longest
    /// ago. The preferred may be few: they come round again before every other source was asked.
    private static func neverAskedFirst(
        _ line: [V2AcquisitionSourceDescriptor], asked: [String: Int64]
    ) -> [V2AcquisitionSourceDescriptor] {
        let equals = Dictionary(grouping: line, by: Rank.init).mapValues { equals in
            equals.filter { asked[$0.catalogKey] == nil }
                + equals.filter { asked[$0.catalogKey] != nil }.sorted { asked[$0.catalogKey]! < asked[$1.catalogKey]! }
        }
        var next: [Rank: Int] = [:]
        return line.compactMap { descriptor in
            let rank = Rank(descriptor), index = next[rank, default: 0]
            next[rank] = index + 1
            return equals[rank]?[index]
        }
    }

    private static func kindsInTurn(_ descriptors: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
        let kinds = Dictionary(grouping: descriptors.shuffled(), by: \.kind).values.shuffled()
        return (0..<(kinds.map(\.count).max() ?? 0)).flatMap { turn in
            kinds.compactMap { turn < $0.count ? $0[turn] : nil }
        }
    }

    private static func byLane(_ descriptors: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
        // Forums are few, and in the feed they are something to read.
        var kinds = Dictionary(grouping: descriptors.shuffled()) { $0.kind == .forum ? .text : $0.kind }
            .values.shuffled().map { ofKind in
            Dictionary(grouping: ofKind, by: \.lane).map { (lane: $0.key, sources: $0.value) }
        }
        var turns = LaneTurns()
        var line: [V2AcquisitionSourceDescriptor] = []
        line.reserveCapacity(descriptors.count)
        while line.count < descriptors.count {
            for kind in kinds.indices {
                let turn = Int64(line.count + 1)
                let next = kinds[kind].indices.min {
                    turns.wait(for: kinds[kind][$0].lane, at: turn) < turns.wait(for: kinds[kind][$1].lane, at: turn)
                }
                guard let next, let source = kinds[kind][next].sources.popLast() else { continue }
                line.append(source)
                turns.took(source.lane, at: turn)
                if kinds[kind][next].sources.isEmpty { kinds[kind].remove(at: next) }
            }
        }
        return line
    }

    private static let targetPrefix = "syndication:source:"

    /// The descriptors the window holds: the bounded run of the catalogue that starts at the cursor.
    ///
    /// It does not wrap. A wrapped window would put the head of the catalogue back beside the tail, and
    /// the frontier prefers the lowest target id — which is the earliest-registered source — so a walk
    /// that reached the end would start asking the beginning again instead of the sources it had not
    /// reached. Reaching the end restarts the walk at the beginning, which is the cycle, not a window.
    ///
    /// The sources of a site that is down are stepped over and stay next in line, but for the two that ask
    /// whether it is back.
    private func windowDescriptors() -> [V2AcquisitionSourceDescriptor] {
        guard !descriptors.isEmpty else { return [] }
        let now = clock.now
        queueWhoIsDue(at: now)
        for start in Set([min(catalogueCursor, descriptors.count - 1), 0]).sorted(by: >) {
            var window: [V2AcquisitionSourceDescriptor] = []
            var held: [V2AcquisitionSourceDescriptor] = []
            var probes: [String: Int] = [:]
            var end = start
            while end < descriptors.count, window.count < windowWidth {
                let descriptor = descriptors[end]
                if let host = descriptor.host, refused.isDown(host) {
                    let mayProbe = refused.mayProbe(host, at: now) && probes[host, default: 0] < RefusedSources.probesAtATime
                    probes[host, default: 0] += 1
                    if mayProbe { window.append(descriptor) } else { held.append(descriptor) }
                } else {
                    window.append(descriptor)
                }
                end += 1
            }
            guard !window.isEmpty else { continue }
            if !held.isEmpty { descriptors.replaceSubrange(start..<end, with: window + held) }
            catalogueCursor = start
            return window
        }
        return []
    }

    /// Puts next in line the refused sources whose wait is over, a few at a time so the page stays a mix, and
    /// two sources of each site that is down and due to be asked whether it is back.
    private func queueWhoIsDue(at now: Date) {
        for key in refused.takeDue(at: now, atMost: 2) {
            if let index = descriptors.firstIndex(where: { $0.catalogKey == key }) { putNext(index) }
        }
        for host in refused.sitesToProbe(at: now) {
            let next = min(catalogueCursor, descriptors.count)
            let ofSite = Array(descriptors[next...].indices.lazy.filter { self.descriptors[$0].host == host }
                .prefix(RefusedSources.probesAtATime))
            let probes = ofSite.isEmpty
                ? Array(descriptors.indices.lazy.filter { self.descriptors[$0].host == host }.prefix(RefusedSources.probesAtATime))
                : ofSite
            // By name: putting one next moves the others.
            for key in probes.map({ descriptors[$0].catalogKey }).reversed() {
                if let index = descriptors.firstIndex(where: { $0.catalogKey == key }) { putNext(index) }
            }
        }
    }

    private func putNext(_ index: Int) {
        let descriptor = descriptors.remove(at: index)
        if index < catalogueCursor { catalogueCursor -= 1 }
        descriptors.insert(descriptor, at: catalogueCursor)
    }

    private func heard(_ reply: SiteReply, from descriptor: V2AcquisitionSourceDescriptor) {
        guard let host = descriptor.host else { return }
        let wasDown = refused.isDown(host)
        let isBack = refused.heard(reply, from: descriptor.catalogKey, host: host, at: clock.now)
        if isBack {
            // The ones that waited stand together behind the window being asked: they take turns with the rest again.
            let next = min(catalogueCursor + catalogue.count, descriptors.count)
            descriptors.replaceSubrange(next..., with: Self.takingTurns(Array(descriptors[next...])))
        }
        if isBack || wasDown != refused.isDown(host) {
            Log.feed.info("runtime-v2 site \(isBack ? "back" : "down")")
            onSitesDown?(refused.sitesDown)
        }
    }

    /// One of each kind of content at a time, each kind in the order it was.
    private static func takingTurns(_ descriptors: [V2AcquisitionSourceDescriptor]) -> [V2AcquisitionSourceDescriptor] {
        var order: [MediaKind] = []
        var kinds: [MediaKind: [V2AcquisitionSourceDescriptor]] = [:]
        for descriptor in descriptors {
            if kinds[descriptor.kind] == nil { order.append(descriptor.kind) }
            kinds[descriptor.kind, default: []].append(descriptor)
        }
        return (0..<(kinds.values.map(\.count).max() ?? 0)).flatMap { turn in
            order.compactMap { kind in kinds[kind].flatMap { turn < $0.count ? $0[turn] : nil } }
        }
    }

    /// Makes the window at the cursor the catalogue the coordinator sees, composing the sources that
    /// entered it and reusing the ones already composed for this launch.
    private func registerWindow() {
        var targets: [AcquisitionTarget] = []
        for descriptor in windowDescriptors() {
            if let existing = composed[descriptor.catalogKey] {
                targets.append(existing.target)
                report.reused += 1
                continue
            }
            do {
                let composedSource = try compose(descriptor)
                composed[descriptor.catalogKey] = composedSource
                connectors.store(composedSource.source, for: composedSource.target.id)
                targets.append(composedSource.target)
            } catch {
                // A source whose identity cannot be stated is reported and skipped rather than refusing
                // the launch: one malformed catalogue entry must not take the feed down with it.
                report.refused.append("\(descriptor.catalogKey): \(error)")
            }
        }
        catalogue = targets
        report.watched = targets.count
        // Keep the composed connectors bounded: the window and the one before it are all the walk can
        // reach again without re-reading the catalogue, and an unbounded cache would hold one connector
        // per source this launch has ever reached.
        if composed.count > windowWidth * 4 {
            let live = Set(targets.map(\.id))
            composed = composed.filter { _, entry in live.contains(entry.target.id) }
        }
    }

    /// Moves the window forward by `step` sources. The walk is round-robin over the launch's catalogue:
    /// every source is reachable, and none is a permanent head (contract P0.2).
    private func advanceCatalogue(by step: Int) {
        guard !descriptors.isEmpty else { return }
        let bounded = max(1, min(step, descriptors.count))
        catalogueCursor = (catalogueCursor + bounded) % descriptors.count
        quietSources += bounded
        registerWindow()
    }

    private func compose(
        _ descriptor: V2AcquisitionSourceDescriptor,
        over answered: (any HTTPTransport)? = nil
    ) throws -> (target: AcquisitionTarget, source: any AcquisitionSource) {
        let identity = LegacySourceMapper.catalogIdentity(
            key: descriptor.catalogKey,
            normalizedURL: descriptor.catalogKey,
            compactID: descriptor.compactID
        )
        let editorialKey = try LegacySourceMapper.editorialKey(for: identity)
        let sourceID = try sources.sourceID(
            for: editorialKey,
            displayTitle: descriptor.title,
            kind: LegacySourceMapper.syndicationNamespace.rawValue,
            in: database
        )
        // The bridge row is what makes the mapping durable for every other reader (ADR-003 D18): a
        // rebuild or a diagnosis resolves the same catalogue key to the same runtime source.
        // `catalog_source_id` is the catalogue's own compact id — the column D2's only translation
        // (`LegacySourceMap.runtimeSource(forCatalogSource:)`) looks the runtime source up by — so a
        // placeholder id would make the row useless, and the schema's `> 0` check refuses one anyway.
        let mapping = try LegacySourceMapper.mapping(
            for: identity,
            runtimeSourceID: sourceID,
            mappedAt: clock.now
        )
        do {
            try mappings.recordSourceMapping(mapping, in: database)
        } catch {
            // A durability write that failed is never swallowed: with the row missing, a later lookup by
            // catalogue id answers `missingSourceMapping` for a source this launch is acquiring from.
            // The refusal names the ids the row was to be keyed by — never a URL (§16) — and refuses the
            // source, the way every other failed composition step here does, instead of acquiring content
            // behind a bridge that does not exist.
            Log.feed.error(
                "runtime-v2 source-bridge-write-failed catalogSourceID=\(mapping.catalogSourceID.rawValue) canonicalizationVersion=\(mapping.editorialKey.canonicalizationVersion) runtimeSourceID=\(sourceID.rawValue) error=\(String(describing: error))"
            )
            throw error
        }
        let binding = try LegacySourceMapper.binding(
            for: identity,
            runtimeSourceID: sourceID,
            endpoint: descriptor.endpoint.absoluteString
        )
        let enrollment = try SyndicationSourceEnrollment(
            sourceID: sourceID,
            binding: binding.key,
            bindingGeneration: binding.generation
        )

        let targetID = AcquisitionTargetID("\(Self.targetPrefix)\(sourceID.rawValue)")
        let snapshot: AcquisitionTargetSnapshot
        if let existing = try targetStore.snapshot(for: targetID, in: database) {
            snapshot = existing
            report.reused += 1
        } else {
            snapshot = try targetStore.register(
                targetID,
                connectorKind: SyndicationNamespace.connector.rawValue,
                connectorVersion: SyndicationNamespace.connector.rawValue,
                bindingRevision: binding.generation,
                configurationBlob: Data(binding.configurationJSON.utf8),
                in: database
            )
            report.registered += 1
        }

        let syndicationTarget = SyndicationTarget(
            targetID: targetID,
            endpoint: descriptor.endpoint,
            generation: snapshot.generation,
            scope: LegacySourceMapper.objectScope(for: identity)
        )
        let ingredient = SyndicationAcquisitionIngredient(
            target: syndicationTarget,
            transport: answered ?? transport,
            enrollment: enrollment,
            limits: limits,
            backoff: SyndicationBackoffPolicy(),
            clock: clock
        )
        let source = SyndicationAcquisitionSource(
            ingredient: ingredient,
            hostGate: SyndicationHostGateStore(),
            // A channel's list has its latest fifteen videos and costs one request. All of them are kept, for
            // when the site does not answer.
            keepsAtLeast: descriptor.kind == .video ? 15 : 1,
            onReply: { [weak self] reply in
                guard answered == nil else { return }
                await self?.heard(reply, from: descriptor)
            },
            onArrival: { [onArrival, watchGeneration] fingerprint, items in
                guard answered == nil else { return }
                onArrival?(FeedArrival(
                    watch: watchGeneration, source: descriptor.title, fingerprint: fingerprint, items: items
                ))
            }
        )
        return (
            AcquisitionTarget(
                id: targetID,
                connectorKind: SyndicationNamespace.connector.rawValue,
                generation: snapshot.generation,
                bindingRevision: snapshot.bindingRevision
            ),
            source
        )
    }

    // MARK: - What the reader's own surfaces fetched

    /// Stores a document a search or a source page has already downloaded, by the same admission the feed's own
    /// go through and without a second request. Returns how many stories it brought.
    @discardableResult
    func keep(_ answer: FeedAnswer) async -> Int {
        guard let descriptor = V2AcquisitionSourceDescriptor.descriptors(for: [answer.source]).first else { return 0 }
        // The report says what the feed watches, and this is not part of it.
        let watched = report
        let source: (target: AcquisitionTarget, source: any AcquisitionSource)
        do {
            source = try compose(descriptor, over: AnsweredTransport(answer))
        } catch {
            report = watched
            Log.feed.error("runtime-v2 answer-not-kept error=\(String(describing: error))")
            return 0
        }
        report = watched
        let everything = PurposeBudget(
            targets: 1, requests: 8, bytes: 64 * 1024 * 1024, hosts: 1, connections: 1, timeLimit: 30, cancellationOrder: 5
        )
        let budgets = AcquisitionBudgetTable([.userInitiated: everything])
        let served = source.source
        let summary = await AcquisitionCoordinator(
            resolver: AcquisitionSourceResolver { _ in served },
            budgets: budgets,
            planner: AcquisitionPlanner(budgets: budgets, itemCeiling: Self.answerItems, byteCeiling: everything.bytes),
            targetStore: targetStore,
            clock: clock
        ).run(
            AcquisitionDemand(
                purpose: .userInitiated,
                holderID: "answered",
                deficit: SupplyDeficit(items: Self.answerItems),
                deadline: clock.now.addingTimeInterval(everything.timeLimit)
            ),
            catalogue: [source.target],
            in: database
        )
        return summary.admittedObservations
    }

    /// The most recent ones. The feed's database never deletes a story and keeps its whole text, and a search asks
    /// 200 sources: fifty of each were 100 MB.
    private static let answerItems = 20

    // MARK: - Acquisition

    /// One bounded episode for one composition (ADR-005 D6, D8, D9).
    ///
    /// A cold composition bootstraps; a refresh or a replenishment serves the runway in front of the
    /// viewport. The purpose is what carries the budget: a bootstrap may spend four targets and
    /// twenty-five seconds, a runway two and fifteen, and neither may exceed its own table row.
    func acquire(
        for plan: ResolvedFeedPlan,
        reason: FeedSessionCompositionReason,
        at: Date
    ) async -> AcquisitionRunSummary? {
        FeedMetrics.stopwatch("network begin \(reason.rawValue)")
        defer { FeedMetrics.stopwatch("network end \(reason.rawValue)") }
        if refused.concernsAnyone { registerWindow() }
        let purpose = Self.purpose(for: reason)
        guard !catalogue.isEmpty else {
            guard !descriptors.isEmpty, report.refused.isEmpty else { return nil }
            // Every source left is of a site that is down: they are still to be asked.
            var waiting = AcquisitionRunSummary(purpose: purpose, stop: .planCompleted)
            waiting.catalogueRemains = true
            return waiting
        }
        let budget = budgets[purpose]
        // One window per episode: usage is counted per purpose per window, and a composition is the
        // window (ADR-005 D9). It is reset once here, so the slices registered below share the same
        // budget: extending the catalogue adds candidates, never budget.
        await coordinator.resetUsage(for: purpose)
        let demand = AcquisitionDemand(
            purpose: purpose,
            holderID: plan.context.canonicalSerialization,
            deficit: SupplyDeficit(items: plan.budget.cardLimit),
            deadline: at.addingTimeInterval(budget.timeLimit.isFinite ? budget.timeLimit : 20)
        )
        let generation = watchGeneration
        var summary = await coordinator.run(demand, catalogue: head(of: budget), in: database)
        var episode = summary
        // The window moves by what this episode actually consulted, so successive demands walk through
        // the catalogue instead of re-asking the same head forever (contract P0.2, I-3). An episode that
        // admitted nothing is worth one more window inside the same budget — the sources it consulted had
        // nothing new, and the ones behind it have not been asked. Bounded, so a composition that walks
        // into a stretch of quiet sources answers with what it has instead of sweeping the catalogue.
        var passes = 0
        var extensions = 0
        while generation == watchGeneration {
            if summary.stop == .exhausted {
                // The whole window has no eligible work left: skip it rather than stepping through it.
                advanceCatalogue(by: head(of: budget).count)
                extensions += 1
            } else {
                // Exactly the targets this episode consulted: the window's head is those targets, so the
                // next window starts where this one stopped and no source is skipped.
                advanceCatalogue(by: max(1, summary.targets))
            }
            if summary.admittedObservations > 0 { quietSources = 0 }
            // One dead site must not cost the page the sources behind it.
            guard episode.admittedBatches == 0 || episode.targets < budget.targets,
                  passes < Self.maximumCataloguePassesPerEpisode,
                  extensions < Self.maximumCatalogueExtensionsPerEpisode,
                  !catalogue.isEmpty,
                  Self.hasBudgetLeft(summary.stop)
            else { break }
            passes += 1
            summary = await coordinator.run(demand, catalogue: head(of: budget), in: database)
            episode = episode.followed(by: summary)
        }
        summary = episode
        counters.episodes += 1
        let episodeNumber = counters.episodes
        let targetCount = catalogue.count
        let catalogueSize = descriptors.count
        let cursor = catalogueCursor
        // Two numbers, because they answer different questions and used to share one label: `catalogue` is
        // how many targets the current window holds (a slice of the launch's catalogue), `budgetTargets`
        // is how many this *episode* may fetch (`PurposeBudget.targets` for the resolved purpose). The old
        // line said `targets=` for the first, which reads as the second — the distinction the window's own
        // doc draws. `cursor` is where the window starts, which is how far the supply walk has reached.
        Log.feed.info(
            "runtime-v2 episode=\(episodeNumber) purpose=\(purpose.rawValue) reason=\(reason.rawValue) catalogue=\(targetCount) of=\(catalogueSize) cursor=\(cursor) windowAdvances=\(passes) extensions=\(extensions) budgetTargets=\(budget.targets) pulls=\(summary.pulls) admitted=\(summary.admittedBatches) observations=\(summary.admittedObservations) stop=\(Self.describe(summary.stop))"
        )
        count(summary)
        // A walk replaced while this ran has everything still to ask.
        summary.catalogueRemains = quietSources < descriptors.count
        return summary
    }

    private func count(_ summary: AcquisitionRunSummary) {
        counters.pulls += summary.pulls
        counters.admittedBatches += summary.admittedBatches
        counters.admittedObservations += summary.admittedObservations
        counters.duplicateBatches += summary.duplicateBatches
        counters.refusedBatches += summary.refusedBatches
        counters.lastStop = Self.describe(summary.stop)
    }

    func currentCounters() -> V2AcquisitionCounters { counters }

    /// One bounded background demand, served by this launch's acquisition owner.
    ///
    /// "Background execution produces bounded demand against the same effective acquisition owner and
    /// canonical admission path used by foreground execution. Only the budget/purpose changes" (contract
    /// I-9). So this adds no engine, no fetcher and no tree: it charges one `backgroundMaintenance`
    /// episode to the same coordinator, walks the same catalogue window, and what it fetches is admitted
    /// by the same engine the foreground feed reads from.
    ///
    /// The purpose's table row bounds targets, requests and bytes; the caller's deadline — the remaining
    /// BGTask window — bounds the time, because `backgroundMaintenance` deliberately has no time limit of
    /// its own (ADR-005 D9).
    func runBackgroundMaintenance(
        items: Int,
        deadline: Date,
        at: Date
    ) async -> AcquisitionRunSummary? {
        if refused.concernsAnyone { registerWindow() }
        guard !catalogue.isEmpty else { return nil }
        let purpose = AcquisitionPurpose.backgroundMaintenance
        let budget = budgets[purpose]
        await coordinator.resetUsage(for: purpose)
        let demand = AcquisitionDemand(
            purpose: purpose,
            holderID: "background-maintenance",
            deficit: SupplyDeficit(items: max(1, items)),
            deadline: min(deadline, at.addingTimeInterval(budget.timeLimit.isFinite ? budget.timeLimit : .infinity))
        )
        let generation = watchGeneration
        var summary = await coordinator.run(demand, catalogue: head(of: budget), in: database)
        var episode = summary
        var passes = 0
        var extensions = 0
        while generation == watchGeneration {
            if summary.stop == .exhausted {
                advanceCatalogue(by: head(of: budget).count)
                extensions += 1
            } else {
                advanceCatalogue(by: max(1, summary.targets))
            }
            guard summary.admittedBatches == 0,
                  passes < Self.maximumCataloguePassesPerEpisode,
                  extensions < Self.maximumCatalogueExtensionsPerEpisode,
                  !catalogue.isEmpty,
                  Self.hasBudgetLeft(summary.stop),
                  Date() < deadline
            else { break }
            passes += 1
            summary = await coordinator.run(demand, catalogue: head(of: budget), in: database)
            episode = episode.followed(by: summary)
        }
        summary = episode
        counters.episodes += 1
        let episodeNumber = counters.episodes
        let backgroundCatalogue = catalogue.count
        let backgroundCatalogueSize = descriptors.count
        let backgroundCursor = catalogueCursor
        Log.feed.info(
            "runtime-v2 episode=\(episodeNumber) purpose=\(purpose.rawValue) reason=background catalogue=\(backgroundCatalogue) of=\(backgroundCatalogueSize) cursor=\(backgroundCursor) windowAdvances=\(passes) extensions=\(extensions) budgetTargets=\(budget.targets) pulls=\(summary.pulls) admitted=\(summary.admittedBatches) observations=\(summary.admittedObservations) stop=\(Self.describe(summary.stop))"
        )
        count(summary)
        return summary
    }

    /// The watch statement as it stands now, including every slice registered after the launch one.
    func currentReport() -> V2AcquisitionReport { report }

    /// How many windows one episode may open while looking for supply. A bound, not a product assumption
    /// (§8.6): the next demand continues from where this one stopped, so a single episode never has to
    /// sweep the catalogue.
    static let maximumCataloguePassesPerEpisode = 4

    /// How many *whole* windows one episode may skip. A window whose every target has no eligible work
    /// left is skipped outright, and the bound is what keeps a catalogue of thirteen thousand silent
    /// sources from being swept inside one composition.
    static let maximumCatalogueExtensionsPerEpisode = 2

    /// Whether the stop left the purpose able to pay for another window. A budget stop, a deadline or a
    /// cancellation is the episode's answer, not a reason to try the next window with the same budget.
    static func hasBudgetLeft(_ stop: AcquisitionStopReason) -> Bool {
        switch stop {
        case .cancelled, .deadlineReached, .budgetStop:
            return false
        case .planCompleted, .satisfied, .exhausted, .degraded, .refused, .transportFailure:
            return true
        }
    }

    /// The frontier's own answer to "is there more work", for diagnostics.
    func frontierState() async -> String { String(describing: await coordinator.frontierState) }

    static func purpose(for reason: FeedSessionCompositionReason) -> AcquisitionPurpose {
        switch reason {
        case .cold, .contextSwitch: return .bootstrap
        case .refresh, .replenishment: return .activeRunway
        }
    }

    /// The stop reason as text. Names and numbers only: a stop reason never carries a URL (plan §16).
    static func describe(_ stop: AcquisitionStopReason) -> String {
        switch stop {
        case .planCompleted: return "planCompleted"
        case .satisfied: return "satisfied"
        case .exhausted: return "exhausted"
        case .degraded(let reason): return "degraded(\(reason))"
        case .budgetStop(let purpose): return "budgetStop(\(purpose.rawValue))"
        case .deadlineReached: return "deadlineReached"
        case .refused(let result): return "refused(\(result))"
        case .transportFailure: return "transportFailure"
        case .cancelled: return "cancelled"
        }
    }
}

private extension AcquisitionRunSummary {
    /// Both runs of one episode as one: what they did adds up, and the last one says why it stopped.
    func followed(by next: AcquisitionRunSummary) -> AcquisitionRunSummary {
        AcquisitionRunSummary(
            purpose: purpose,
            stop: next.stop,
            targets: targets + next.targets,
            pulls: pulls + next.pulls,
            admittedBatches: admittedBatches + next.admittedBatches,
            admittedObservations: admittedObservations + next.admittedObservations,
            duplicateBatches: duplicateBatches + next.duplicateBatches,
            refusedBatches: refusedBatches + next.refusedBatches,
            bytes: bytes + next.bytes
        )
    }
}

extension V2AcquisitionSourceDescriptor {
    /// The catalogue's enabled sources as acquisition work.
    ///
    /// The catalogue key is `FeedSource.id` — the normalized fetch URL the whole app already agrees
    /// on — and the endpoint is the source's own URL. A source whose URL cannot be parsed states no
    /// work and is dropped here rather than registered as a target that could never be fetched.
    ///
    /// The compact id comes from the catalogue's own derivation, `CatalogIdentity.sourceID(for:)` —
    /// the function whose result `SQLiteCatalogStore` inserts as `catalog_source.id` — applied to the
    /// same key the descriptor carries. Nothing here derives a runtime id: the runtime allocates its
    /// own, and `legacy_source_map` is the only place the two meet (ADR-003 D2).
    static func descriptors(
        for sources: [FeedSource], inLanes: Bool = false, of recipe: CompiledRecipe? = nil
    ) -> [V2AcquisitionSourceDescriptor] {
        let descriptors = known.lookUp(sources)
        if let recipe { return placed(descriptors, by: recipe) }
        guard inLanes else { return descriptors }
        let lanes = Dictionary(sources.map { ($0.id, Showcase.lane(of: $0)) }, uniquingKeysWith: { first, _ in first })
        return descriptors.map {
            var descriptor = $0
            descriptor.lane = lanes[$0.catalogKey]
            return descriptor
        }
    }

    private static func placed(
        _ descriptors: [V2AcquisitionSourceDescriptor], by recipe: CompiledRecipe
    ) -> [V2AcquisitionSourceDescriptor] {
        let lanes = recipe.lanes
        return descriptors.enumerated().compactMap { index, descriptor in
            let key = descriptor.catalogKey
            // Several lanes may read the stories of one source. It is asked for the one it surely serves, and those
            // that serve none for sure are dealt out.
            let dedicated = lanes.firstIndex { $0.dedicated.contains(key) }
            var place = dedicated ?? lanes.firstIndex { $0.whole.contains(key) }
            if place == nil {
                let readers = lanes.indices.filter { lanes[$0].byStory.contains(key) }
                if !readers.isEmpty { place = readers[index % readers.count] }
            }
            guard let lane = place else { return nil }
            var descriptor = descriptor
            descriptor.place = RecipePlace(
                lane: lane, share: lanes[lane].share,
                standing: dedicated != nil ? .dedicated : descriptor.isPersonal ? .own : .other,
                pull: lanes[lane].strength * recipe.preference(of: key, in: lane), alternatesKinds: lanes[lane].alternatesKinds
            )
            return descriptor
        }
    }

    private static let known = KnownDescriptors()

    fileprivate init?(_ source: FeedSource) {
        guard let endpoint = URL(string: source.url) else { return nil }
        self.init(
            catalogKey: source.id,
            compactID: CatalogSourceID(CatalogIdentity.sourceID(for: SourceKey(source.id)).rawValue),
            endpoint: endpoint,
            title: source.title,
            kind: source.isYouTube ? .video : source.mediaKind,
            isPersonal: source.isReadersOwn
        )
    }
}

/// The descriptors made so far. A digest and an address are read for each, and every filter asks for thousands again.
private final class KnownDescriptors: @unchecked Sendable {
    private struct Entry {
        let source: FeedSource
        let descriptor: V2AcquisitionSourceDescriptor
    }

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var entries: [String: Entry] = [:]

    func lookUp(_ sources: [FeedSource]) -> [V2AcquisitionSourceDescriptor] {
        lock.withLock {
            sources.compactMap { source in
                if let entry = entries[source.id], entry.source.url == source.url, entry.source.title == source.title,
                   entry.source.mediaKind == source.mediaKind, entry.source.region == source.region {
                    return entry.descriptor
                }
                guard let descriptor = V2AcquisitionSourceDescriptor(source) else { return nil }
                entries[source.id] = Entry(source: source, descriptor: descriptor)
                return descriptor
            }
        }
    }
}
