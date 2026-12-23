import Foundation

/// Stateless utility that builds a preset multiplier dictionary for the fetch pipeline.
///
/// FeedStore calls `buildMultipliers` when the active preset changes (infrequent).
/// The resulting `[String: Double]` dictionary is then passed to SourceScheduler,
/// Reservoir, coverage mining, progressive fetch, and cold start — all O(1) lookups.
enum PresetScorer {
    static let highQualityGrade = 85

    /// The sources a scoring preset stands for: the best of the catalogue by its own multiplier.
    ///
    /// The bar is set over every candidate, so a small language does not lower it; when few of the scoped
    /// sources reach it, the best of them make the feed instead.
    static func preferred(
        _ scoped: [FeedSource],
        of candidates: [FeedSource],
        by preset: PresetSelector,
        profile: CuratedProfileDefinition?
    ) -> [FeedSource] {
        var scoped = scoped
        if let profile {
            scoped.removeAll { CuratedPreferenceEngine.leavesOut($0, profile: profile) }
            // Nothing to put first: the feed is everything but what the reader wants less of.
            guard profile.weights.contains(where: { $0.value > 0 }) else {
                return scoped.filter { CuratedPreferenceEngine.preference(for: $0, profile: profile) >= 0 }
            }
        }
        // High Quality is a grade, not a share of the catalogue: every source that has it is in, however many
        // or few, and no other. Only where none has it does the feed fall back to the best there is.
        if preset == .editorial(.highQuality) {
            let graded = scoped.filter { ($0.qualityScore ?? 0) >= highQualityGrade }
            if !graded.isEmpty { return graded }
        }
        let atLeast = 200
        guard scoped.count > atLeast else { return scoped }
        let scores = buildMultipliers(preset: preset, sources: candidates, curatedProfile: profile)
        let share = preset == .editorial(.globalMix) ? 0.5 : 0.05
        let ranked = candidates.map { scores[$0.url] ?? 1 }.sorted(by: >)
        guard !ranked.isEmpty else { return scoped }
        let bar = ranked[min(ranked.count - 1, Int(Double(ranked.count) * share))]
        let missing = buildMultipliers(
            preset: preset, sources: scoped.filter { scores[$0.url] == nil }, curatedProfile: profile
        )
        func score(_ source: FeedSource) -> Double { scores[source.url] ?? missing[source.url] ?? 1 }
        let best = scoped.filter { score($0) > bar }
        guard best.count < atLeast else { return best }
        let next = scoped.filter { score($0) <= bar }.sorted { score($0) > score($1) }
        return best + next.prefix(atLeast - best.count)
    }

    /// Build a dictionary mapping source URL → scoring multiplier for the given preset.
    ///
    /// - Parameters:
    ///   - preset: The active preset selector
    ///   - sources: The full list of enabled sources from SourceRegistry
    ///   - collectionMemberURLs: Normalized URLs of sources in the active collection (only used for `.collection` presets)
    /// - Returns: Dictionary of source URL → multiplier. Missing keys default to 1.0.
    static func buildMultipliers(
        preset: PresetSelector,
        sources: [FeedSource],
        collectionMemberURLs: Set<String> = [],
        curatedProfile: CuratedProfileDefinition? = nil
    ) -> [String: Double] {
        switch preset {
        case .everything, .lastClicked, .smartFeed:
            // Empty dict — all lookups fall through to 1.0 default.
            // This makes "Everything" zero-cost in hot paths.
            return [:]

        case .editorial(let feedPreset):
            return buildEditorialMultipliers(preset: feedPreset, sources: sources)

        case .collection(_, _):
            return buildCollectionMultipliers(memberURLs: collectionMemberURLs)

        case .curatedFeed:
            guard let curatedProfile else { return [:] }
            return CuratedPreferenceEngine.sourceMultipliers(
                sources: sources,
                profile: curatedProfile
            )
        }
    }

    // MARK: - Private

    private static func buildEditorialMultipliers(
        preset: FeedPreset,
        sources: [FeedSource]
    ) -> [String: Double] {
        let scoring = editorialScoring(for: preset)
        var dict: [String: Double] = [:]
        dict.reserveCapacity(sources.count)

        for source in sources {
            let mult = scoring.multiplier(for: source)
            if mult != 1.0 {
                dict[source.url] = mult
            }
            // Sources at exactly 1.0 are omitted — the caller's nil-coalescing
            // default (?? 1.0) handles them without taking dictionary space.
        }

        return dict
    }

    private static func buildCollectionMultipliers(
        memberURLs: Set<String>
    ) -> [String: Double] {
        guard !memberURLs.isEmpty else { return [:] }
        var dict: [String: Double] = [:]
        dict.reserveCapacity(memberURLs.count)
        for url in memberURLs {
            dict[url] = 2.0
        }
        return dict
    }

    /// Maps each FeedPreset to its EditorialScoring definition.
    /// Inline to keep the single source of truth in FeedPreset.swift's static lets.
    private static func editorialScoring(for preset: FeedPreset) -> EditorialScoring {
        switch preset {
        case .everything:     return .everything
        case .highQuality:    return .highQuality
        case .techAndScience: return .techAndScience
        case .currentEvents:  return .currentEvents
        case .evergreen:      return .evergreen
        case .globalMix:      return .globalMix
        }
    }
}
