import Foundation
import FeedDomain

/// The editorial order, its limit, the provider/cluster quota and the bounded-repetition rule
/// (plan §8, ADR-007 D13).
///
/// The sequencer never re-orders: it walks the draft's `choices` exactly as the engine ranked them
/// (normalized score, then timestamp, then stable key) and decides only *admission*. Media preparation
/// and publication preserve this order.
///
/// Repetition is bounded by a defined window and counter, and requires a *distinct* published
/// occurrence. It is forbidden outright when the plan asked for unseen content. When supply is short the
/// sequencer publishes a smaller segment and reports the shortfall: it never loops cards to fill the
/// requested count, because an honest exhaustion is better than a loop of duplicates (plan §8).
public struct EditorialSequencer: Sendable {
    public init() {}

    /// Composes the segment plan for one draft and one published history.
    ///
    /// - Parameters:
    ///   - draft: the pool, already ranked by `SelectionOrderKey`.
    ///   - history: the published occurrences the plan may look back at, oldest first. The repetition
    ///     window is the last `repetitionPolicy.window` entries of that array.
    ///   - isArranged: the draft is in the order of a recipe, which already spaces its sources out. The provider
    ///     quota would send the turns of a lane of few sources to the end of the page.
    public func sequence(
        draft: SelectionDraft,
        plan: ResolvedFeedPlan,
        history: PublishedHistory = .empty,
        isArranged: Bool = false,
        reach: Int? = nil
    ) -> EditorialSequence {
        let budget = plan.budget
        let limit = max(budget.cardLimit, reach ?? 0)
        let repetition = plan.repetitionPolicy
        let asksForUnseen = plan.freshnessDemand == .unseen
        let window = Array(history.occurrences.suffix(repetition.window))
        let shown = ShownBefore(window)
        var windowEdition: [SupplyStableKey: EditionID] = [:]
        for occurrence in window where windowEdition[occurrence.stableKey] == nil {
            windowEdition[occurrence.stableKey] = occurrence.editionID
        }

        // A cluster publishes one card unless repetition explicitly allows a distinct occurrence.
        let clusterOccurrenceAllowance = Self.clusterAllowance(plan)

        var cards: [PlannedCard] = []
        var deferredByQuota: [SelectionChoice] = []
        var quotaUsed: [QuotaKey: Int] = [:]
        var clusterUsed: [SupplyStableKey: Int] = [:]
        var repetitionsSuppressed = 0
        var unseenSuppressed = 0
        var clustersCollapsed = 0

        for choice in draft.choices {
            if cards.count == limit { break }

            let occurrences = shown.count(of: choice)
            if shown.suppresses(choice, under: plan) {
                if asksForUnseen { unseenSuppressed += 1 } else { repetitionsSuppressed += 1 }
                continue
            }
            if clusterUsed[choice.clusterKey, default: 0] >= clusterOccurrenceAllowance {
                clustersCollapsed += 1
                continue
            }
            if !isArranged, quotaUsed[choice.candidate.quotaKey, default: 0] >= budget.providerQuota {
                deferredByQuota.append(choice)
                continue
            }

            quotaUsed[choice.candidate.quotaKey, default: 0] += 1
            clusterUsed[choice.clusterKey, default: 0] += 1
            cards.append(
                card(
                    ordinal: cards.count,
                    choice: choice,
                    occurrences: occurrences,
                    previousEdition: windowEdition[choice.stableKey]
                )
            )
        }

        var quotaAdmitted = 0
        if cards.count < limit {
            for choice in deferredByQuota {
                if cards.count == limit { break }
                // A quota is not a licence to publish two equivalents: the cluster rule that deferred
                // nothing above applies here too, and admitting a deferred choice consumes its cluster's
                // allowance like any other admission (ADR-007 D13).
                if clusterUsed[choice.clusterKey, default: 0] >= clusterOccurrenceAllowance {
                    clustersCollapsed += 1
                    continue
                }
                quotaUsed[choice.candidate.quotaKey, default: 0] += 1
                clusterUsed[choice.clusterKey, default: 0] += 1
                cards.append(
                    card(
                        ordinal: cards.count,
                        choice: choice,
                        occurrences: shown.count(of: choice),
                        previousEdition: windowEdition[choice.stableKey]
                    )
                )
                quotaAdmitted += 1
            }
        }

        let counts = EditorialSequenceCounts(
            clustersCollapsed: clustersCollapsed,
            repetitionsSuppressed: repetitionsSuppressed,
            unseenSuppressed: unseenSuppressed,
            quotaDeferred: deferredByQuota.count,
            quotaAdmitted: quotaAdmitted
        )
        return EditorialSequence(
            context: draft.context,
            editorialRevision: draft.editorialRevision,
            seed: draft.seed,
            status: Self.status(
                published: cards.count,
                requested: limit,
                draft: draft,
                repetitionsSuppressed: repetitionsSuppressed,
                unseenSuppressed: unseenSuppressed,
                clustersCollapsed: clustersCollapsed
            ),
            cards: cards,
            counts: counts,
            relaxations: cards.flatMap { $0.choice.relaxationReasons }
        )
    }

    /// The choices no rule of repetition would drop, in the same order. Whoever arranges them asks first, so that
    /// `sequence` leaves no hole in the arrangement.
    func publishable(
        _ choices: [SelectionChoice], plan: ResolvedFeedPlan, history: PublishedHistory
    ) -> [SelectionChoice] {
        let shown = ShownBefore(history.occurrences.suffix(plan.repetitionPolicy.window))
        let allowance = Self.clusterAllowance(plan)
        var clusterUsed: [SupplyStableKey: Int] = [:]
        return choices.filter { choice in
            guard !shown.suppresses(choice, under: plan), clusterUsed[choice.clusterKey, default: 0] < allowance
            else { return false }
            clusterUsed[choice.clusterKey, default: 0] += 1
            return true
        }
    }

    private static func clusterAllowance(_ plan: ResolvedFeedPlan) -> Int {
        let repetition = plan.repetitionPolicy
        return plan.freshnessDemand != .unseen && repetition.allowsDistinctOccurrence ? repetition.limit : 1
    }

    /// The occurrences the repetition window holds.
    private struct ShownBefore {
        private var counts: [SupplyStableKey: Int] = [:]
        private var revisions: [SupplyStableKey: Set<OriginRevisionID>] = [:]

        init(_ window: some Sequence<PublishedOccurrence>) {
            for occurrence in window {
                counts[occurrence.stableKey, default: 0] += 1
                revisions[occurrence.stableKey, default: []].insert(occurrence.originRevisionID)
            }
        }

        func count(of choice: SelectionChoice) -> Int { counts[choice.stableKey, default: 0] }

        func suppresses(_ choice: SelectionChoice, under plan: ResolvedFeedPlan) -> Bool {
            let repetition = plan.repetitionPolicy
            let occurrences = count(of: choice)
            guard occurrences > 0 else { return false }
            if plan.freshnessDemand == .unseen || !repetition.allowsDistinctOccurrence
                || occurrences >= repetition.limit { return true }
            // A distinct occurrence is a *new revision* of content the window already holds, not the same revision
            // published again: publishing this candidate would put the same card in the feed twice. This is what
            // makes a replenishment publish the next cards of the pool instead of the page the reader has just read
            // (contract I-1, ADR-007 D13).
            return revisions[choice.stableKey]?.contains(choice.originRevisionID) == true
        }
    }

    private func card(
        ordinal: Int,
        choice: SelectionChoice,
        occurrences: Int,
        previousEdition: EditionID?
    ) -> PlannedCard {
        PlannedCard(
            ordinal: ordinal,
            choice: choice,
            isRepeatOccurrence: occurrences > 0,
            previousOccurrenceEdition: occurrences > 0 ? previousEdition : nil
        )
    }

    /// ADR-007 D13: a short segment is a state, reported with the reason it fell short.
    static func status(
        published: Int,
        requested: Int,
        draft: SelectionDraft,
        repetitionsSuppressed: Int,
        unseenSuppressed: Int,
        clustersCollapsed: Int
    ) -> SegmentStatus {
        guard published > 0 else { return .exhausted }
        guard published < requested else { return .complete }
        if draft.supplyExhausted {
            return .partial(.supplyExhausted(published: published, requested: requested))
        }
        if draft.readReport.scanBudgetReached {
            return .partial(.scanBudgetReached(published: published, requested: requested))
        }
        if repetitionsSuppressed + unseenSuppressed + clustersCollapsed > 0 {
            return .partial(.repetitionSuppressed(published: published, requested: requested))
        }
        return .partial(.eligibilityFiltered(published: published, requested: requested))
    }
}
