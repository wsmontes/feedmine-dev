import FeedRuntime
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
        // High Quality is a grade, not a share of the catalogue: every source that has it is in, however many.
        // The feed opens in it, and most topics have less than ten: there the next best go in, up to a feed.
        if preset == .editorial(.highQuality) {
            // The grade measures how well a feed is kept, and gave Aeon 82: a source picked by hand has it.
            // The reader's own has no grade, and they asked for it by name.
            let graded = scoped.filter {
                ($0.qualityScore ?? 0) >= highQualityGrade || Showcase.isPicked($0) || $0.isReadersOwn
            }
            let enough = 60
            guard graded.count < enough else { return graded }
            let isIn = Set(graded.map(\.url))
            let next = scoped.filter { !isIn.contains($0.url) }.sorted { ($0.qualityScore ?? 0) > ($1.qualityScore ?? 0) }
            return graded + next.prefix(enough - graded.count)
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

/// What a reader who said nothing about themselves sees first: sources picked by hand (`editorial/showcase`),
/// their subjects taking turns, a little-known one now and then, and the other good ones a few at a time.
///
/// The catalogue carries the pick as a tag, `showcase:<theme>` or `gem:<theme>`, so it moves with the catalogue.
enum Showcase {
    static let picked = "showcase:"
    static let gem = "gem:"

    static func isMark(_ tag: String) -> Bool { tag.hasPrefix(picked) || tag.hasPrefix(gem) }

    static func isPicked(_ source: FeedSource) -> Bool { source.tags.contains(where: isMark) }

    /// Whether these filters open with it. Any other preset is a choice of its own, and so is Everything.
    static func opens(presetIdentity: String) -> Bool {
        presetIdentity == PresetSelector.editorial(.highQuality).cacheKey
    }

    static func lane(of source: FeedSource) -> FeedLane {
        if source.isReadersOwn { return ownLane }
        // The mark is written last.
        for tag in source.tags.reversed() {
            if tag.hasPrefix(gem) { return FeedLane("gem", subject: String(tag.dropFirst(gem.count)), every: 6) }
            if tag.hasPrefix(picked) {
                let theme = String(tag.dropFirst(picked.count))
                return FeedLane(theme, every: shares[theme] ?? 34)
            }
        }
        // The channels nobody picked are mostly shouting: their grade says they post often and with a picture.
        let isNarrow = source.mediaKind == .video || source.tags.contains { narrow.contains($0.lowercased()) }
        return isNarrow ? narrowLane : otherLane
    }

    private static let ownLane = FeedLane("own", subject: nil, every: 4)
    private static let otherLane = FeedLane("other", subject: nil, every: 8)
    private static let narrowLane = FeedLane("narrow", subject: nil, every: 60)

    /// One card in this many.
    private static let shares: [String: Int64] = [
        "news": 11, "stories": 17, "science": 17, "history": 17, "ideas": 17, "books": 23, "arts": 23,
        "money": 49, "sport": 49, "games": 86,
    ]

    /// What many look for and few want unasked. All of it is there for whoever filters or searches.
    private static let narrow: Set<String> = [
        "christianity", "christian", "sermons", "church", "bible", "faith", "bible study", "bible teaching", "catholic",
        "theology", "worship", "gospel", "prayer", "ministry", "discipleship", "baptist", "prophecy", "devotional",
        "devotionals", "spirituality", "spiritual growth", "islam", "torah", "teachings", "spiritism", "astrology", "tarot",
        "manifestation", "healing", "entrepreneurship", "leadership", "personal growth", "personal development",
        "self-improvement", "self-help", "mindset", "motivation", "success", "productivity", "coaching", "career",
        "career advice", "professional development", "marketing", "sales", "management", "real estate", "investing",
        "investment", "investments", "stock market", "market analysis", "markets", "personal finance", "wealth", "cryptocurrency",
        "bitcoin", "conspiracy theories", "conspiracy", "paranormal", "ufos", "supernatural", "true crime", "murder",
        "murder cases", "serial killers", "cold cases", "criminal cases", "unsolved mysteries", "celebrity news",
        "celebrity gossip", "celebrities", "celebrity", "gossip", "reality tv", "soap operas", "local news", "regional news",
        "weather", "government", "university news", "press releases", "transfers", "transfer news", "premier league",
        "bundesliga", "football podcast", "match analysis", "nfl", "nba", "nhl", "mlb", "afl", "australian rules football",
        "fantasy football", "wrestling", "betting", "gambling", "relationships", "dating", "parenting", "motherhood",
        "children s stories", "kids", "nursery rhymes", "language learning", "english learning", "vocabulary",
        "listening practice", "immigration", "expat life", "medical education", "human resources", "insurance", "law",
        "conservative", "daily briefing", "breaking news", "dj mixes", "sleep", "japanese radio", "talk radio", "radio program",
    ]

    /// A notice about a post, not one: a trailer, a rerun, a promotion, the draw of the lottery.
    static func isFiller(_ headline: String) -> Bool {
        let title = headline.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty
            || filler.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
    }

    private static let filler = try! NSRegularExpression(
        pattern: [
            #"^(?:trailer|teaser|introducing|encore|rerun|re-run|reprise|test|teste)\s*(?:[:|–—-]|$)"#,
            #"[(\[|:–—-]\s*(?:official |oficial )?(?:trailer|teaser)\s*(?:[)\]|:]|$)"#,
            #"\b(?:season|temporada)(?: \d+)? (?:trailer|teaser)\b"#,
            #"[(\[](?:reheat|rerun|re-run|re-?release|rebroadcast|encore|repost|reprise)[)\]]"#,
            #"^(?:coming soon|em breve)\W*$"#,
            #"\bgiveaway\b|\bpromo code\b|\bcupom de desconto\b|\b\d+% off\b"#,
            #"\bhor[óo]scopos?\b|\bhoroscopes?\b|\bnumerolog(?:ia|y)\b|\bmega-sena\b|\blotofácil\b|\blottery results\b"#,
        ].joined(separator: "|"),
        options: .caseInsensitive
    )
}

extension FeedSource {
    /// Added by the reader, and in no catalogue.
    var isReadersOwn: Bool { region == "imported" }

    /// What the source is about, without our own mark.
    var subjects: [String] { tags.filter { !Showcase.isMark($0) } }
}
