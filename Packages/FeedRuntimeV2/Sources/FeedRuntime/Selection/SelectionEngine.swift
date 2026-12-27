import Foundation
import FeedDomain
import FeedStorage

/// Local Selection: hard eligibility, a bounded pool, editorial ranking and deterministic tie-breaks
/// (plan §8).
///
/// The engine reads supply through the concrete repository and evaluates *only* the values its plan's
/// revision fingerprints: the same supply snapshot, the same projections, the same plan, the same clock
/// and the same versions produce the same draft byte for byte, in this process or another one. Nothing
/// here reads a connector, evidence, a wire format or a raw payload.
///
/// Hard eligibility never relaxes. `blockedStableKeys`, a disabled source, a mandatory content filter,
/// a content restriction and the plan's own `seen` exclusion remove a candidate from the pool; there is
/// no code path that admits one of them back. Relaxation exists only for preferences marked `soft`, and
/// every relaxation is recorded on the choice that used it.

public enum SelectionError: Error, Equatable, Sendable {
    /// The plan's revision cannot be reproduced from the plan and the projections the engine is about
    /// to evaluate. Evaluating anyway would mean deciding with inputs the revision does not name.
    case revisionNotReproducible(expected: String, recomputed: String)
}

public struct SelectionEngine: Sendable {
    private let repository: SelectionSupplyRepository

    public init(repository: SelectionSupplyRepository = SelectionSupplyRepository()) {
        self.repository = repository
    }

    /// Selects the candidate pool for one plan.
    ///
    /// - Parameters:
    ///   - plan: the resolved plan; its `sourceSelection`, budget and history policy drive the read.
    ///   - projections: the plan-relevant catalog and user-state projections the revision was computed
    ///     from. The engine refuses to run when they no longer reproduce the revision.
    ///   - seed: per-edition randomness for the declared exploration weight, carried into the draft.
    ///   - cursor: where to start reading the canonical supply, in its own key order. `nil` reads from
    ///     the beginning.
    ///   - newestFirst: reads the supply from the last admitted record down.
    ///   - admits: the reader's own rule for this plan (`FeedEligibilitySource`). Hard eligibility like the
    ///     others: a candidate it refuses never enters the pool and is never relaxed back in.
    ///   - sourceKeyContains: reads only the posts of the sources whose key contains this.
    ///   - lanes: what each lane of a recipe wants of the pool. The pool is then only of stories that have a
    ///     lane, and as large as they all need.
    ///   - earlier: a draft of this same composition that stopped above `cursor`. Its choices enter the pool, and
    ///     its lanes of few sources, which were read then as far down as they go, are not read again.
    public func draft(
        plan: ResolvedFeedPlan,
        projections: PlanProjections,
        seed: Data,
        from cursor: Int64? = nil,
        newestFirst: Bool = false,
        sourceKeyContains: String? = nil,
        lanes: LaneDemand? = nil,
        addingTo earlier: SelectionDraft? = nil,
        admitting admits: FeedEligibilitySource.Rule? = nil,
        in database: RuntimeDatabase
    ) throws -> SelectionDraft {
        let recomputed = try FeedPlanResolver.recomputedRevision(of: plan, projections: projections)
        guard recomputed == plan.editorialRevision else {
            throw SelectionError.revisionNotReproducible(
                expected: plan.editorialRevision.digest,
                recomputed: recomputed.digest
            )
        }
        let walk = try walk(
            plan: plan,
            projections: projections,
            seed: seed,
            from: cursor,
            newestFirst: newestFirst,
            sourceKeyContains: sourceKeyContains,
            lanes: lanes,
            addingTo: earlier,
            admitting: admits,
            in: database
        )
        return Self.assemble(
            plan: plan,
            seed: seed,
            walk: walk,
            lanes: lanes,
            supplyGeneration: try repository.supplyGeneration(in: database)
        )
    }

    // MARK: - The bounded walk

    struct Kept {
        let candidate: SupplyCandidate
        let score: SelectionScore
        let orderKey: SelectionOrderKey
        /// The soft rules this candidate did not satisfy, sorted and ready for the choice.
        let relaxations: [RelaxationReason]
        var lane: Int?
    }

    enum Verdict {
        case rejected
        case strict(Kept)
        /// Admissible only under relaxation: it failed a preference marked `soft`.
        case soft(Kept)

        var isAdmissible: Bool {
            if case .rejected = self { return false }
            return true
        }
    }

    struct Walk {
        var strict: [Kept] = []
        var soft: [Kept] = []
        var quotaKeys: Set<QuotaKey> = []
        var clusterEdges: [SupplyClusterEdge] = []
        var pages = 0
        var steps = 0
        var examinedRows = 0
        var stepWindowRows: [Int] = []
        var exhausted = false
        var scanBudgetReached = false
        var queryPlan: [String] = []
        /// The last supply row the walk examined, so the next one can continue from it.
        var resumeCursor: Int64?
        /// How many stories each lane has, and of which sources.
        var laneCounts: [Int] = []
        var laneSources: [Set<String>] = []
        /// The narrow lanes with nothing more to read.
        var spentLanes: Set<Int> = []
        /// What is already in, when a story may be read twice.
        var records: Set<OriginRecordID> = []

        var material: Int { strict.count + soft.count }

        func isShort(_ lane: Int, of lanes: LaneDemand) -> Bool { laneCounts[lane] < lanes.wanted[lane] }

        /// A source never follows itself and rests between cards: a lane of one voice runs dry with stories left.
        /// One of many sources needs a voice for each card a page may give it. One of few is read by them, which
        /// brings as many as there are.
        func lacksVoices(_ lane: Int, of lanes: LaneDemand, in budget: SelectionBudget) -> Bool {
            let wanted = lanes.wanted[lane]
            let voices = lanes.narrow[lane].map { min(wanted, $0.count) }
                ?? min(wanted, (wanted * budget.cardLimit + budget.poolLimit - 1) / budget.poolLimit)
            return laneSources[lane].count < voices
        }

        mutating func keep(_ kept: Kept, isStrict: Bool) {
            if let lane = kept.lane {
                records.insert(kept.candidate.originRecordID)
                laneCounts[lane] += 1
                laneSources[lane].insert(kept.candidate.sourceKey.catalogIdentity)
            }
            if isStrict {
                strict.append(kept)
                quotaKeys.insert(kept.candidate.quotaKey)
            } else {
                soft.append(kept)
            }
        }

        /// What an earlier draft of the same composition had.
        mutating func keep(_ earlier: SelectionDraft, lanes: LaneDemand?) {
            let index = Dictionary(uniqueKeysWithValues: (lanes?.keys ?? []).enumerated().map { ($1, $0) })
            for choice in earlier.choices {
                let lane = choice.lane.flatMap { index[$0] }
                guard lanes == nil || lane != nil else { continue }
                // The quota is counted again for the whole pool.
                let relaxations = choice.relaxationReasons.filter { $0.kind != .providerQuota }
                keep(
                    Kept(
                        candidate: choice.candidate, score: choice.score, orderKey: choice.orderKey,
                        relaxations: relaxations, lane: lane
                    ),
                    isStrict: relaxations.isEmpty
                )
            }
            spentLanes = Set(earlier.readReport.spentLanes.compactMap { index[$0] })
            // Which verb joined them makes no difference to a cluster.
            clusterEdges = earlier.clusters.flatMap { cluster in
                cluster.members.dropFirst().map {
                    SupplyClusterEdge(subject: $0, object: cluster.members[0], verb: .repostOf)
                }
            }
        }
    }

    /// What the lanes want together may be more than the plan's limit; none of them pays for the others.
    private static func poolLimit(_ plan: ResolvedFeedPlan, _ lanes: LaneDemand?) -> Int {
        max(plan.budget.poolLimit, lanes?.wanted.reduce(0, +) ?? 0)
    }

    private func walk(
        plan: ResolvedFeedPlan,
        projections: PlanProjections,
        seed: Data,
        from start: Int64? = nil,
        newestFirst: Bool = false,
        sourceKeyContains: String? = nil,
        lanes: LaneDemand? = nil,
        addingTo earlier: SelectionDraft? = nil,
        admitting admits: FeedEligibilitySource.Rule? = nil,
        in database: RuntimeDatabase
    ) throws -> Walk {
        let budget = plan.budget
        let poolLimit = Self.poolLimit(plan, lanes)
        // A feed whose sources take turns needs a voice per card, not one source with a deep archive.
        let diversityTarget = newestFirst ? max(budget.diversityTarget, budget.cardLimit) : budget.diversityTarget
        var walk = Walk()
        walk.laneCounts = Array(repeating: 0, count: lanes?.keys.count ?? 0)
        walk.laneSources = Array(repeating: [], count: lanes?.keys.count ?? 0)
        if let earlier { walk.keep(earlier, lanes: lanes) }
        var windowEnded = false
        var cursor: Int64? = start
        var resume: Int64? = start
        let excludedKeys = Set(
            plan.historyPolicy.applySeen ? projections.userState.exclusionKeys : []
        )

        func read(
            after cursor: Int64?, windowRows: Int, of sources: Set<String>? = nil, rowsPerSource: Int? = nil,
            skipping: Int = 0
        ) throws -> SupplyPage {
            let page = try repository.page(
                SupplyPageRequest(
                    sourceSelection: plan.plan.sourceSelection,
                    subjectSelection: plan.plan.subjectSelection,
                    after: cursor,
                    newestFirst: newestFirst,
                    windowRows: windowRows,
                    sourceKeyContains: sourceKeyContains,
                    sourceKeys: sources,
                    rowsPerSource: rowsPerSource,
                    skipping: skipping
                ),
                in: database
            )
            walk.pages += 1
            walk.examinedRows += page.examinedRows
            walk.clusterEdges.append(contentsOf: page.clusterEdges)
            for candidate in page.candidates {
                let verdict = Self.evaluate(candidate, plan: plan, excludedKeys: excludedKeys, seed: seed)
                guard verdict.isAdmissible, admits?(candidate) ?? true else { continue }
                var lane: Int?
                if let lanes {
                    // Last, for it may have to read the story.
                    guard !walk.records.contains(candidate.originRecordID),
                          let mine = lanes.lane(candidate), lanes.keys.indices.contains(mine)
                    else { continue }
                    lane = mine
                }
                switch verdict {
                case .rejected:
                    continue
                case var .strict(kept):
                    kept.lane = lane
                    walk.keep(kept, isStrict: true)
                case var .soft(kept):
                    kept.lane = lane
                    walk.keep(kept, isStrict: false)
                }
            }
            return page
        }

        while walk.steps < budget.maxScanSteps {
            let windowRows = budget.scanRowsPerStep * (1 << walk.steps)
            let page = try read(after: cursor, windowRows: windowRows)
            walk.steps += 1
            walk.stepWindowRows.append(windowRows)
            if !page.queryPlan.isEmpty { walk.queryPlan = page.queryPlan }
            cursor = page.nextCursor
            // The resume point only ever moves forward: a page that read nothing keeps the last row the
            // walk did examine, so the next composition continues where this one stopped instead of
            // restarting at the top of the supply.
            if let next = page.nextCursor { resume = next }
            // The probe window did not fill: the supply ends inside this window, so there is nothing
            // further to read and the walk stops now.
            windowEnded = page.exhausted
            // With lanes, cutting here could take all that one of them has.
            if lanes == nil, walk.soft.count > poolLimit {
                walk.soft = Array(walk.soft.prefix(poolLimit))
            }

            if windowEnded { break }
            if let lanes {
                // Only the lanes of many sources are worth another window. One of few is read by them below, and
                // more windows would only maybe find it.
                let isWorthWalking = lanes.keys.indices.contains {
                    lanes.narrow[$0] == nil
                        && (walk.isShort($0, of: lanes) || walk.lacksVoices($0, of: lanes, in: budget))
                }
                if !isWorthWalking { break }
            } else if walk.material >= poolLimit && walk.quotaKeys.count >= diversityTarget {
                break
            }
        }
        // The supply is exhausted only when the key range ended *and* the pool is still short: a range
        // that ends with more candidates than the pool limit is a filled pool, not an exhausted feed.
        walk.exhausted = windowEnded && walk.material < poolLimit
        walk.scanBudgetReached = !walk.exhausted && walk.steps >= budget.maxScanSteps
        walk.resumeCursor = resume

        guard let lanes else { return walk }
        // The lanes still short, of stories or of voices, are read by their few sources, from where the walk
        // stopped unless it did not start at the beginning. A round gives one window of the walk at most to be
        // evaluated, shared among them, so fifty lanes give no more rows than one. The cost of choosing those
        // rows does grow with the lanes, by a few index entries for each of their sources.
        //
        // The rounds end: a lane whose newest stories, hundreds of them, were all dealt with stays short in this
        // draft though it has older ones. With fifty lanes that is some two hundred for each. Nothing remembers
        // how far it got, so the next composition stops there too, until newer stories come.
        let top = start == nil ? resume : nil
        // A walk from the beginning to the end has already met every story there is.
        let isAllRead = windowEnded && start == nil
        var reads = isAllRead || earlier != nil ? [] : SourceRead.all(for: lanes)
        for round in 0..<budget.maxScanSteps {
            reads.removeAll { read in
                read.hasEnded || !read.lanes.contains {
                    // One look at every source is all that voices are worth.
                    walk.isShort($0, of: lanes) || (round == 0 && walk.lacksVoices($0, of: lanes, in: budget))
                }
            }
            if reads.isEmpty { break }
            let share = max(1, budget.scanRowsPerStep * (1 << round) / reads.count)
            for index in reads.indices {
                let mine = reads[index]
                // The first look is small, for most lanes need no more. What the reader has seen takes the others.
                let windowRows = round == 0 ? min(share, mine.wanted * Self.firstLook) : share
                // As much of each source as the lane could need if the others had nothing, and always enough to
                // fill the window when they all have.
                let even = (mine.skipping + windowRows + mine.sources.count - 1) / mine.sources.count
                let page = try read(
                    after: top, windowRows: windowRows, of: mine.sources,
                    rowsPerSource: max(mine.wanted, even) << (2 * round), skipping: mine.skipping
                )
                reads[index].skipping += page.examinedRows
                reads[index].hasEnded = page.exhausted
                if page.exhausted { walk.spentLanes.formUnion(mine.lanes) }
            }
        }
        let short = lanes.keys.indices.filter { walk.isShort($0, of: lanes) }
        walk.spentLanes = Set(short.filter { lane in
            lanes.narrow[lane].map { isAllRead || $0.isEmpty || walk.spentLanes.contains(lane) } ?? false
        })
        // Every other lane is full, so what a page misses is what these do not have. A lane of many sources with too
        // few of them may still have others further down.
        let onlySpentAreShort = !short.isEmpty && short.allSatisfy(walk.spentLanes.contains)
            && !lanes.keys.indices.contains { lanes.narrow[$0] == nil && walk.lacksVoices($0, of: lanes, in: budget) }
        walk.exhausted = (walk.exhausted || onlySpentAreShort) && walk.material < poolLimit
        if walk.exhausted { walk.scanBudgetReached = false }
        return walk
    }

    /// How many rows a lane is first read for each story it wants.
    private static let firstLook = 8

    /// The sources of one or more lanes, and how far they were read.
    private struct SourceRead {
        let sources: Set<String>
        var lanes: [Int]
        /// How many stories its lanes want together.
        var wanted: Int
        var skipping = 0
        var hasEnded = false

        static func all(for lanes: LaneDemand) -> [SourceRead] {
            var reads: [SourceRead] = []
            for lane in lanes.keys.indices {
                guard let sources = lanes.narrow[lane], !sources.isEmpty else { continue }
                // Lanes that share out the stories of the same sources are one read.
                if let same = reads.firstIndex(where: { $0.sources == sources }) {
                    reads[same].lanes.append(lane)
                    reads[same].wanted += lanes.wanted[lane]
                } else {
                    reads.append(SourceRead(sources: sources, lanes: [lane], wanted: lanes.wanted[lane]))
                }
            }
            return reads
        }
    }

    // MARK: - Eligibility and scoring

    /// Hard eligibility first, then preferences. A rejected candidate is gone for this draft; there is
    /// no second chance for a hard rule (plan §8).
    static func evaluate(
        _ candidate: SupplyCandidate,
        plan: ResolvedFeedPlan,
        excludedKeys: Set<SupplyStableKey>,
        seed: Data
    ) -> Verdict {
        let body = plan.plan
        if body.blockedStableKeys.contains(candidate.stableKey) { return .rejected }
        if excludedKeys.contains(candidate.stableKey) { return .rejected }
        guard satisfiesRestrictions(candidate, body) else { return .rejected }
        guard satisfiesMandatoryFilters(candidate, body) else { return .rejected }

        var relaxations: [RelaxationReason] = []
        for filter in body.contentFilters where !filter.isMandatory {
            guard matchesAnyKeyword(filter, candidate: candidate) else { continue }
            relaxations.append(RelaxationReason(kind: .softFilter, policyID: filter.filterID))
        }

        var matched: [String] = []
        for preference in body.preferences.preferences {
            if satisfies(preference.facet, candidate: candidate) {
                matched.append(preference.preferenceID)
            } else {
                switch preference.relaxation {
                case .hard:
                    return .rejected
                case .soft:
                    relaxations.append(
                        RelaxationReason(kind: .softPreference, policyID: preference.preferenceID)
                    )
                }
            }
        }

        let bonus = body.preferences.preferences
            .filter { matched.contains($0.preferenceID) }
            .reduce(0) { $0 + $1.weight }
        let exploration = EditorialBias.value(
            seed: seed,
            stableKey: candidate.stableKey.canonical,
            weight: body.exploration.weight
        )
        let score = SelectionScore(
            preferenceBonus: bonus,
            explorationBonus: exploration,
            matchedPreferences: matched,
            isExploration: exploration > 0
        )
        let kept = Kept(
            candidate: candidate,
            score: score,
            orderKey: SelectionOrderKey(
                score: score.normalized,
                sortDate: candidate.sortDate,
                stableKey: candidate.stableKey
            ),
            relaxations: relaxations.sorted()
        )
        return relaxations.isEmpty ? .strict(kept) : .soft(kept)
    }

    static func satisfiesMandatoryFilters(_ candidate: SupplyCandidate, _ plan: FeedPlan) -> Bool {
        for filter in plan.contentFilters where filter.isMandatory {
            if matchesAnyKeyword(filter, candidate: candidate) { return false }
        }
        return true
    }

    static func matchesAnyKeyword(_ filter: ContentFilter, candidate: SupplyCandidate) -> Bool {
        let text = candidate.searchableText
        return filter.keywords.contains { text.contains($0.lowercased()) }
    }

    static func satisfiesRestrictions(_ candidate: SupplyCandidate, _ plan: FeedPlan) -> Bool {
        let text = candidate.searchableText
        for restriction in plan.contentRestrictions.restrictions {
            switch restriction.kind {
            case let .forbiddenKeyword(keyword):
                if text.contains(keyword.lowercased()) { return false }
            case let .requiredMediaRole(role):
                if !candidate.mediaRoles.contains(role) { return false }
            case let .forbiddenMediaRole(role):
                if candidate.mediaRoles.contains(role) { return false }
            case .requiresDeclaredAuthoredDate:
                if candidate.sortDateIsFallback { return false }
            }
        }
        return true
    }

    static func satisfies(_ facet: PreferenceFacet, candidate: SupplyCandidate) -> Bool {
        switch facet {
        case let .mediaRole(role):
            return candidate.mediaRoles.contains(role)
        case let .source(key):
            return candidate.sourceKey == key
        case let .provider(key):
            return candidate.providerKey == key
        case let .keyword(text):
            return candidate.searchableText.contains(text.lowercased())
        }
    }

    // MARK: - Pool assembly

    /// The pool: the quota is a composition rule for the *prefix*, so the first pass admits at most
    /// `providerQuota` cards per provider/cluster key, and the second pass admits the overflow — still
    /// strictly eligible. Only when those cannot fill the pool do soft preferences relax, and every
    /// admitted relaxation is recorded on the choice.
    ///
    /// With lanes each one does all this by itself, up to what it wants, and what is left goes to the best of
    /// the rest: a full pool never drops a lane either.
    static func assemble(
        plan: ResolvedFeedPlan,
        seed: Data,
        walk: Walk,
        lanes: LaneDemand? = nil,
        supplyGeneration: UInt64
    ) -> SelectionDraft {
        let poolLimit = poolLimit(plan, lanes)
        // Every source's best before any source's second, so a full pool never drops a source because the
        // others had more, or newer, things to say.
        struct Voice<Key: Hashable>: Hashable {
            let lane: Int?
            let key: Key
        }
        var rounds: [Voice<EditorialSourceKey>: Int] = [:]
        let ordered = walk.strict
            .sorted { $0.orderKey < $1.orderKey }
            .map { kept -> (round: Int, kept: Kept) in
                let voice = Voice(lane: kept.lane, key: kept.candidate.sourceKey)
                defer { rounds[voice, default: 0] += 1 }
                return (rounds[voice, default: 0], kept)
            }
            .sorted { ($0.round, $0.kept.orderKey) < ($1.round, $1.kept.orderKey) }
            .map(\.kept)
        var quotaUsed: [Voice<QuotaKey>: Int] = [:]
        var laneUsed: [Int: Int] = [:]
        var pool: [SelectionChoice] = []
        // What its lane has no more room for, best first.
        var others: [(kept: Kept, reasons: [RelaxationReason])] = []
        var overflow: [Kept] = []

        func offer(_ kept: Kept, _ reasons: @autoclosure () -> [RelaxationReason]) {
            guard pool.count < poolLimit else { return }
            if let lanes, let lane = kept.lane {
                guard laneUsed[lane, default: 0] < lanes.wanted[lane] else {
                    others.append((kept, reasons()))
                    return
                }
                laneUsed[lane, default: 0] += 1
            }
            pool.append(choice(kept, reasons: reasons(), lanes: lanes))
        }

        for kept in ordered {
            let voice = Voice(lane: kept.lane, key: kept.candidate.quotaKey)
            if quotaUsed[voice, default: 0] < plan.budget.providerQuota {
                quotaUsed[voice, default: 0] += 1
                offer(kept, [])
            } else {
                overflow.append(kept)
            }
            if pool.count == poolLimit { break }
        }
        for kept in overflow where pool.count < poolLimit {
            offer(kept, [
                RelaxationReason(kind: .providerQuota, policyID: kept.candidate.quotaKey.canonical),
            ])
        }
        if pool.count < poolLimit {
            for kept in walk.soft.sorted(by: { $0.orderKey < $1.orderKey }) { offer(kept, kept.relaxations) }
        }
        for (kept, reasons) in others.prefix(poolLimit - pool.count) {
            pool.append(choice(kept, reasons: reasons, lanes: lanes))
        }

        let clusters = clusters(for: pool, edges: walk.clusterEdges)
        var clusterKeys: [SupplyStableKey: SupplyStableKey] = [:]
        for cluster in clusters {
            for member in cluster.members {
                clusterKeys[member] = cluster.key(for: member)
            }
        }
        let orderedPool = pool
            .map { choice in
                SelectionChoice(
                    candidate: choice.candidate,
                    score: choice.score,
                    orderKey: choice.orderKey,
                    clusterKey: clusterKeys[choice.stableKey] ?? choice.stableKey,
                    relaxationReasons: choice.relaxationReasons,
                    lane: choice.lane
                )
            }
            .sorted { $0.orderKey < $1.orderKey }

        return SelectionDraft(
            context: plan.context,
            editorialRevision: plan.editorialRevision,
            algorithmVersion: plan.plan.algorithmVersion,
            selectionSchemaVersion: plan.plan.selectionSchemaVersion,
            supplyGeneration: supplyGeneration,
            seed: seed,
            choices: orderedPool,
            clusters: clusters,
            readReport: SelectionReadReport(
                poolLimit: poolLimit,
                pages: walk.pages,
                steps: walk.steps,
                examinedRows: walk.examinedRows,
                stepWindowRows: walk.stepWindowRows,
                supplyExhausted: walk.exhausted,
                scanBudgetReached: walk.scanBudgetReached,
                queryPlan: walk.queryPlan,
                nextCursor: walk.resumeCursor,
                spentLanes: Set(walk.spentLanes.compactMap { lanes?.keys[$0] })
            ),
            strictChoiceCount: walk.strict.count,
            supplyExhausted: walk.exhausted
        )
    }

    static func choice(_ kept: Kept, reasons: [RelaxationReason], lanes: LaneDemand?) -> SelectionChoice {
        SelectionChoice(
            candidate: kept.candidate,
            score: kept.score,
            orderKey: kept.orderKey,
            clusterKey: kept.candidate.stableKey,
            relaxationReasons: reasons,
            lane: kept.lane.flatMap { lanes?.keys[$0] }
        )
    }

    /// Pool-local clustering over the declared syndication edges (ADR-003 D13). The grouping is a
    /// relation: the records keep their own identity and revisions, and dropping the edges splits it.
    static func clusters(for pool: [SelectionChoice], edges: [SupplyClusterEdge]) -> [SupplyCluster] {
        guard !edges.isEmpty else { return [] }
        let members = Set(pool.map(\.stableKey))
        var parent: [SupplyStableKey: SupplyStableKey] = [:]
        for key in members { parent[key] = key }

        func find(_ key: SupplyStableKey) -> SupplyStableKey {
            var current = key
            while let next = parent[current], next != current {
                current = next
            }
            return current
        }

        for edge in edges where members.contains(edge.subject) && members.contains(edge.object) {
            let left = find(edge.subject)
            let right = find(edge.object)
            guard left != right else { continue }
            // The smaller durable key always wins, so the representative is stable.
            if left < right {
                parent[right] = left
            } else {
                parent[left] = right
            }
        }

        var grouped: [SupplyStableKey: [SupplyStableKey]] = [:]
        for key in members {
            grouped[find(key), default: []].append(key)
        }
        return grouped
            .filter { $0.value.count > 1 }
            .map { SupplyCluster(members: $0.value) }
            .sorted { lhs, rhs in
                (lhs.representative ?? lhs.members[0]) < (rhs.representative ?? rhs.members[0])
            }
    }
}
