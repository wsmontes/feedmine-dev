import Foundation

// MARK: - Feed Preset Selector

/// Editorial presets that define scoring profiles for feed sources.
/// Each preset is an additive scoring multiplier — it boosts preferred sources
/// without excluding any. Floor is always 1.0 to guarantee permissive behavior.
enum FeedPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    /// No scoring multiplier — all sources treated equally. Backward-compatible
    /// with the old "Selected Feeds" toggle ON behavior.
    case everything = "Everything"

    /// Prioritizes sources with high `qualityScore` plus evergreen content.
    case highQuality = "High Quality"

    /// Boosts sources tagged with technology, science, and engineering topics.
    case techAndScience = "Tech & Science"

    /// Favors current-sensitive, prolific sources — breaking news and live coverage.
    case currentEvents = "Current Events"

    /// Prefers evergreen and periodic content that stays relevant longer.
    case evergreen = "Evergreen"

    /// Mild quality weighting with broad diversity across all topics.
    case globalMix = "Global Mix"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .everything:     return "circle.grid.3x3.fill"
        case .highQuality:    return "star.fill"
        case .techAndScience: return "gearshape.2.fill"
        case .currentEvents:  return "newspaper.fill"
        case .evergreen:      return "leaf.fill"
        case .globalMix:      return "globe.americas.fill"
        }
    }
}

// MARK: - Persisted Selector

/// The active preset choice, persisted to UserDefaults.
/// Supports editorial presets, user-created collections, and the "everything" default.
enum PresetSelector: Codable, Sendable, Hashable {
    case everything
    case lastClicked
    case editorial(FeedPreset)
    case collection(collectionID: Int64, collectionName: String)
    case smartFeed(smartFeedID: Int64, smartFeedName: String)
    case curatedFeed(curatedFeedID: Int64, curatedFeedName: String)

    /// What the feed opens with, and goes back to when the filters are cleared.
    static let opening = PresetSelector.editorial(.highQuality)

    /// Whether the reader narrowed anything by choosing it. Turning the opening one off is not that either.
    var isFilter: Bool { self != .opening && self != .everything }

    var displayName: String {
        switch self {
        case .everything:               return "Everything"
        case .lastClicked:              return "Last clicked"
        case .editorial(let preset):    return preset.rawValue
        case .collection(_, let name):  return name
        case .smartFeed(_, let name):   return name
        case .curatedFeed(_, let name): return name
        }
    }

    /// `displayName` as the reader sees it: the app's own names translated, the reader's left alone.
    var shownName: String {
        switch self {
        case .everything, .lastClicked, .editorial:   return displayName.shown
        case .collection, .smartFeed, .curatedFeed:   return displayName
        }
    }

    /// Stable identity for cache keying. Deliberately not `displayName`: names are
    /// user- and locale-dependent, so a renamed collection would silently orphan
    /// its cached page. Ranking information is excluded too — the cached page holds
    /// items, and which preset is active is enough to know whose items they are.
    var cacheKey: String {
        switch self {
        case .everything:                        return "everything"
        case .lastClicked:                       return "lastClicked"
        case .editorial(let preset):             return "editorial:\(preset.rawValue)"
        case .collection(let id, _):             return "collection:\(id)"
        case .smartFeed(let id, _):              return "smartFeed:\(id)"
        case .curatedFeed(let id, _):            return "curatedFeed:\(id)"
        }
    }

    var icon: String {
        switch self {
        case .everything:          return "circle.grid.3x3.fill"
        case .lastClicked:         return "clock.arrow.circlepath"
        case .editorial(let p):    return p.icon
        case .collection:          return "folder.fill"
        case .smartFeed:           return "sparkles.rectangle.stack.fill"
        case .curatedFeed:         return "slider.horizontal.3"
        }
    }

    var isCollection: Bool {
        if case .collection = self { return true }
        return false
    }

    var collectionID: Int64? {
        if case .collection(let id, _) = self { return id }
        return nil
    }

    var isLastClicked: Bool {
        self == .lastClicked
    }

    var isSmartFeed: Bool {
        if case .smartFeed = self { return true }
        return false
    }

    var smartFeedID: Int64? {
        if case .smartFeed(let id, _) = self { return id }
        return nil
    }

    var isCuratedFeed: Bool {
        if case .curatedFeed = self { return true }
        return false
    }

    var curatedFeedID: Int64? {
        if case .curatedFeed(let id, _) = self { return id }
        return nil
    }
}

// MARK: - Smart Feeds

/// A saved search plus the complete filter context in which it was created.
/// The definition is immutable: new matching content is appended to its
/// long-lived cache without changing the user's current global filters.
/// A choice of filters the reader made, and how much they use it. The store lets go last of what it shows.
struct UsedFilter: Codable, Sendable, Equatable {
    var region: String?
    var nodeIDs: Set<String> = []
    var contentType = FeedLoader.ContentType.all.rawValue
    var languages: Set<String> = []
    var days = 1
    var lastUsed = Date.distantPast

    /// Days of use, worth half as much for each month without any.
    func weight(at now: Date) -> Double {
        Double(min(days, 30)) * pow(0.5, max(0, now.timeIntervalSince(lastUsed)) / (30 * 86_400))
    }

    private func asksTheSame(as other: UsedFilter) -> Bool {
        region == other.region && nodeIDs == other.nodeIDs && contentType == other.contentType
            && languages == other.languages
    }

    private var narrowsNothing: Bool { asksTheSame(as: UsedFilter()) }

    /// The twenty most used, with this one used now. However often in a day, it is one day of use.
    static func noting(_ filter: UsedFilter, in known: [UsedFilter], at now: Date) -> [UsedFilter] {
        guard !filter.narrowsNothing else { return known }
        var used = filter
        used.days = 1
        if let before = known.first(where: { $0.asksTheSame(as: filter) }) {
            used.days = before.days + (Calendar.current.isDate(before.lastUsed, inSameDayAs: now) ? 0 : 1)
        }
        used.lastUsed = now
        let others = known.filter { !$0.asksTheSame(as: filter) }.sorted { $0.weight(at: now) > $1.weight(at: now) }
        return [used] + others.prefix(19)
    }
}

struct SmartFeedDefinition: Codable, Sendable, Hashable {
    let query: String
    let requiredSearchTerms: [String]
    let excludedSearchTerms: [String]
    let includeSources: Bool
    let includeContents: Bool
    let region: String?
    let taxonomyNodeIDs: [String]
    let languages: [String]
    let contentType: String
    let sourceCollectionID: Int64?
    let excludedKeywords: [String]

    init(
        query: String,
        requiredSearchTerms: [String]? = nil,
        excludedSearchTerms: [String]? = nil,
        includeSources: Bool,
        includeContents: Bool,
        region: String? = nil,
        taxonomyNodeIDs: [String] = [],
        languages: [String] = [],
        contentType: String = "All",
        sourceCollectionID: Int64? = nil,
        excludedKeywords: [String] = []
    ) {
        let legacyExpression = SearchExpression(legacyQuery: query)
        let expression = SearchExpression(
            requiredTerms: requiredSearchTerms ?? legacyExpression.requiredTerms,
            excludedTerms: excludedSearchTerms ?? legacyExpression.excludedTerms
        )
        self.query = expression.displayQuery
        self.requiredSearchTerms = expression.requiredTerms
        self.excludedSearchTerms = expression.excludedTerms
        self.includeSources = includeSources
        self.includeContents = includeContents
        self.region = region
        self.taxonomyNodeIDs = taxonomyNodeIDs.sorted()
        self.languages = languages.sorted()
        self.contentType = contentType
        self.sourceCollectionID = sourceCollectionID
        self.excludedKeywords = excludedKeywords.sorted()
    }

    nonisolated func hasSameRules(as other: Self) -> Bool {
        func keys(_ terms: [String]) -> Set<String> { Set(terms.map(SearchExpression.normalized)) }
        // Term order also controls the joined-name match (e.g. NerdCast).
        return requiredSearchTerms.map(SearchExpression.normalized) == other.requiredSearchTerms.map(SearchExpression.normalized)
            && keys(excludedSearchTerms) == keys(other.excludedSearchTerms)
            && includeSources == other.includeSources && includeContents == other.includeContents
            && region == other.region && taxonomyNodeIDs == other.taxonomyNodeIDs
            && languages == other.languages && contentType == other.contentType
            && sourceCollectionID == other.sourceCollectionID
            && keys(excludedKeywords) == keys(other.excludedKeywords)
    }

    var searchExpression: SearchExpression {
        SearchExpression(
            requiredTerms: requiredSearchTerms,
            excludedTerms: excludedSearchTerms
        )
    }

    private enum CodingKeys: String, CodingKey {
        case query
        case requiredSearchTerms
        case excludedSearchTerms
        case includeSources
        case includeContents
        case region
        case taxonomyNodeIDs
        case languages
        case contentType
        case sourceCollectionID
        case excludedKeywords
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyQuery = try container.decode(String.self, forKey: .query)
        let legacyExpression = SearchExpression(legacyQuery: legacyQuery)
        let requiredTerms = try container.decodeIfPresent(
            [String].self,
            forKey: .requiredSearchTerms
        ) ?? legacyExpression.requiredTerms
        let excludedTerms = try container.decodeIfPresent(
            [String].self,
            forKey: .excludedSearchTerms
        ) ?? legacyExpression.excludedTerms
        let expression = SearchExpression(
            requiredTerms: requiredTerms,
            excludedTerms: excludedTerms
        )

        query = expression.displayQuery
        requiredSearchTerms = expression.requiredTerms
        excludedSearchTerms = expression.excludedTerms
        includeSources = try container.decode(Bool.self, forKey: .includeSources)
        includeContents = try container.decode(Bool.self, forKey: .includeContents)
        region = try container.decodeIfPresent(String.self, forKey: .region)
        taxonomyNodeIDs = try container.decodeIfPresent(
            [String].self,
            forKey: .taxonomyNodeIDs
        ) ?? []
        languages = try container.decodeIfPresent([String].self, forKey: .languages) ?? []
        contentType = try container.decodeIfPresent(
            String.self,
            forKey: .contentType
        ) ?? "All"
        sourceCollectionID = try container.decodeIfPresent(
            Int64.self,
            forKey: .sourceCollectionID
        )
        excludedKeywords = try container.decodeIfPresent(
            [String].self,
            forKey: .excludedKeywords
        ) ?? []
    }
}

/// One narrowing step of a Smart Feed's current filter combination, measured
/// against the sources the saved term matches.
struct SmartFeedFilterStep: Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let remaining: Int
}

/// What the source funnel looks like before and while a Smart Feed searches.
/// The loading page and the empty page both read it, so the reader sees which
/// filter leaves nothing instead of waiting an unbounded time to find out.
struct SmartFeedFilterReport: Equatable, Sendable {
    let term: String
    let termSources: Int
    let steps: [SmartFeedFilterStep]
    let remainingSources: Int
    let contentSources: Int?
    var followsSources = true
    var planned = 0
    var requested = 0
    var answered = 0
    var failed = 0
    var accepted = 0
    var shared = 0
    var unknownLanguage = 0

    var blockingStep: SmartFeedFilterStep? {
        guard hasNothingToSearch, termSources > 0 else { return nil }
        return steps.first(where: { $0.remaining == 0 })
    }

    var progress: String {
        var parts = [String(localized: "Asked \(requested) of \(planned)"),
                     String(localized: "Replies \(answered)"),
                     String(localized: "Failed \(failed)"),
                     String(localized: "New articles \(accepted)")]
        if shared > 0 { parts.append(String(localized: "Already in progress \(shared)")) }
        if unknownLanguage > 0 { parts.append(String(localized: "Language unknown \(unknownLanguage)")) }
        return parts.joined(separator: " · ")
    }

    var hasNothingToSearch: Bool {
        remainingSources == 0 && (contentSources ?? 0) == 0
    }

    var chain: String {
        var parts: [String] = []
        if followsSources {
            parts.append("\(term): \(termSources)")
            for step in steps { parts.append("\(step.label): \(step.remaining)") }
        }
        if let contentSources {
            parts.append(String(localized: "Eligible for article search \(contentSources)"))
        }
        if planned > 0 { parts.append(progress) }
        return parts.joined(separator: " → ")
    }
}

struct SmartFeed: Identifiable, Sendable, Hashable {
    let id: Int64
    let name: String
    let definition: SmartFeedDefinition
    let createdAt: Date
    let cachedItemCount: Int
}

enum FeedActivityState: Sendable {
    case active
    case inactive
    case background
}

enum SmartFeedRefreshMode: Sendable {
    case foreground
    case background
}

struct SmartFeedRefreshState: Sendable, Equatable {
    let id: Int64
    let lastAttemptAt: Date?
    let lastSuccessAt: Date?
    let consecutiveFailures: Int
}

struct SmartFeedRefreshBudget: Sendable, Equatable {
    let sourceLimit: Int
    let maxConcurrent: Int
}

/// Resource policy for persistent Smart Feed subscriptions.
///
/// Foreground work is deliberately opportunistic. The currently open Smart
/// Feed gets a shorter interval and a larger source budget; saved feeds rotate
/// through smaller batches. Background execution is shorter and entirely
/// subject to the iOS scheduler.
enum SmartFeedRefreshPolicy {
    static let activeForegroundInterval: TimeInterval = 5 * 60
    static let savedForegroundInterval: TimeInterval = 15 * 60
    static let activeBackgroundInterval: TimeInterval = 15 * 60
    static let savedBackgroundInterval: TimeInterval = 45 * 60

    static func foregroundWakeInterval(activeSmartFeedID: Int64?) -> TimeInterval {
        activeSmartFeedID == nil ? 180 : 90
    }

    static func orderedDueStates(
        _ states: [SmartFeedRefreshState],
        activeSmartFeedID: Int64?,
        mode: SmartFeedRefreshMode,
        now: Date = .now
    ) -> [SmartFeedRefreshState] {
        states
            .filter {
                isDue(
                    $0,
                    isActivePreset: $0.id == activeSmartFeedID,
                    mode: mode,
                    now: now
                )
            }
            .sorted { lhs, rhs in
                let lhsActive = lhs.id == activeSmartFeedID
                let rhsActive = rhs.id == activeSmartFeedID
                if lhsActive != rhsActive { return lhsActive }
                let lhsDate = lhs.lastAttemptAt ?? .distantPast
                let rhsDate = rhs.lastAttemptAt ?? .distantPast
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return lhs.id < rhs.id
            }
    }

    static func budget(
        isActivePreset: Bool,
        mode: SmartFeedRefreshMode,
        lowPower: Bool
    ) -> SmartFeedRefreshBudget {
        switch (mode, isActivePreset, lowPower) {
        case (.foreground, true, false):
            return SmartFeedRefreshBudget(sourceLimit: 48, maxConcurrent: 6)
        case (.foreground, true, true):
            return SmartFeedRefreshBudget(sourceLimit: 24, maxConcurrent: 3)
        case (.foreground, false, false):
            return SmartFeedRefreshBudget(sourceLimit: 16, maxConcurrent: 2)
        case (.foreground, false, true):
            return SmartFeedRefreshBudget(sourceLimit: 8, maxConcurrent: 1)
        case (.background, true, false):
            return SmartFeedRefreshBudget(sourceLimit: 16, maxConcurrent: 2)
        case (.background, true, true):
            return SmartFeedRefreshBudget(sourceLimit: 8, maxConcurrent: 1)
        case (.background, false, false):
            return SmartFeedRefreshBudget(sourceLimit: 8, maxConcurrent: 2)
        case (.background, false, true):
            return SmartFeedRefreshBudget(sourceLimit: 4, maxConcurrent: 1)
        }
    }

    private static func isDue(
        _ state: SmartFeedRefreshState,
        isActivePreset: Bool,
        mode: SmartFeedRefreshMode,
        now: Date
    ) -> Bool {
        guard let lastAttempt = state.lastAttemptAt else { return true }
        let baseInterval: TimeInterval
        switch (mode, isActivePreset) {
        case (.foreground, true):
            baseInterval = activeForegroundInterval
        case (.foreground, false):
            baseInterval = savedForegroundInterval
        case (.background, true):
            baseInterval = activeBackgroundInterval
        case (.background, false):
            baseInterval = savedBackgroundInterval
        }
        let backoffMultiplier = pow(
            2.0,
            Double(min(max(0, state.consecutiveFailures), 3))
        )
        return now.timeIntervalSince(lastAttempt) >= baseInterval * backoffMultiplier
    }
}

// MARK: - Editorial Scoring Profile

/// Encodes the scoring policy for an editorial preset. All fields are optional
/// and default to no-op values, making it easy to define presets that only
/// tweak specific dimensions.
struct EditorialScoring: Sendable {
    /// Weight applied to the source's `qualityScore` (0–100 scale).
    /// The contribution is `qualityWeight * (qualityScore / 100.0)`
    /// added to the base multiplier.
    var qualityWeight: Double = 0.0

    /// Per-tag bonus multipliers. Applied multiplicatively for each matching tag.
    var tagBoosts: [String: Double] = [:]

    /// Per-nature multipliers. Nature values found in OPML data:
    /// `current-sensitive`, `evergreen`, `periodic`, `personal`
    var natureBoosts: [String: Double] = [:]

    /// Per-activity multipliers. Activity values found in OPML data:
    /// `active`, `prolific`, `dormant`, `quiet`
    var activityBoosts: [String: Double] = [:]

    /// Per-category (OPML subcategory) multipliers.
    var categoryBoosts: [String: Double] = [:]

    /// The minimum multiplier any source can receive.
    /// Always 1.0 — guarantees permissive, never-exclude behavior.
    var floorMultiplier: Double = 1.0

    /// Base multiplier for sources that don't match any boost criteria.
    var defaultMultiplier: Double = 1.0

    // MARK: - Scoring

    /// Compute the final multiplier for a given source. Returns a value ≥ floorMultiplier.
    func multiplier(for source: FeedSource) -> Double {
        var mult = defaultMultiplier

        // Quality score — additive contribution based on editorial rating
        if qualityWeight > 0, let qs = source.qualityScore {
            mult += qualityWeight * (Double(qs) / 100.0)
        }

        // Tag boosts — multiplicative, each matching tag stacks
        for tag in source.tags {
            if let boost = tagBoosts[tag] {
                mult *= boost
            }
        }

        // Nature boost — multiplicative, single match
        if let nature = source.nature, let boost = natureBoosts[nature] {
            mult *= boost
        }

        // Activity boost — multiplicative, single match
        if let activity = source.activity, let boost = activityBoosts[activity] {
            mult *= boost
        }

        // Category boost — multiplicative, single match
        if let boost = categoryBoosts[source.category] {
            mult *= boost
        }

        return max(mult, floorMultiplier)
    }
}

// MARK: - Predefined Scoring Profiles

extension EditorialScoring {
    /// Default: every source gets 1.0x. Identical to the old toggle ON behavior.
    static let everything = EditorialScoring(floorMultiplier: 1.0)

    /// Prioritizes curator-rated quality. High qualityScore sources get up to
    /// ~2.8x boost (qualityWeight 2.0 × 94/100 = +1.88 on top of 1.0 base).
    /// Evergreen gets a mild preference over current-sensitive churn.
    static let highQuality = EditorialScoring(
        qualityWeight: 2.0,
        natureBoosts: ["evergreen": 1.3, "periodic": 1.1],
        activityBoosts: ["prolific": 1.1, "active": 1.05],
        floorMultiplier: 1.0
    )

    /// Boosts sources whose tags or categories align with tech and science.
    /// Tags are matched against the free-form `category` attribute from OPML,
    /// which uses lowercase, space-separated multi-word tokens.
    static let techAndScience = EditorialScoring(
        qualityWeight: 1.5,
        tagBoosts: [
            "science": 1.8, "technology": 1.8, "physics": 2.0,
            "space": 2.0, "astronomy": 2.0, "biotech": 2.0,
            "robotics": 2.0, "computing": 1.8, "engineering": 1.5,
            "research": 1.3, "data science": 2.0, "machine learning": 2.0,
            "artificial intelligence": 2.0, "neuroscience": 2.0,
            "quantum": 2.0, "climate": 1.8, "energy": 1.5,
            "mathematics": 1.8, "chemistry": 1.8, "biology": 1.5,
        ],
        categoryBoosts: [
            "Science": 2.0,
            "Technology": 1.8,
            "Earth & Life Sciences": 1.8,
            "Physics & Mathematics": 2.0,
            "Engineering & Innovation": 1.8,
            "Space & Astronomy": 2.0,
            "Computing & AI": 2.0,
            "Energy & Environment": 1.5,
            "Health & Medicine": 1.3,
        ],
        floorMultiplier: 1.0
    )

    /// Favors current-sensitive sources that publish frequently — breaking news,
    /// live coverage, daily updates. Evergreen and dormant sources get no penalty
    /// (floor is still 1.0) but don't receive the boost.
    static let currentEvents = EditorialScoring(
        qualityWeight: 0.8,
        natureBoosts: ["current-sensitive": 2.0],
        activityBoosts: ["prolific": 1.5, "active": 1.3],
        floorMultiplier: 1.0
    )

    /// Prefers evergreen and periodic content that ages well. Current-sensitive
    /// sources still appear but without the boost. Dormant sources get a slight
    /// bump because their infrequent publishing often means higher editorial
    /// investment per piece.
    static let evergreen = EditorialScoring(
        qualityWeight: 1.5,
        natureBoosts: ["evergreen": 2.5, "periodic": 1.5],
        activityBoosts: ["dormant": 1.2, "quiet": 1.1],
        floorMultiplier: 1.0
    )

    /// Broad diversity with a mild quality signal. Designed as a "better than
    /// nothing" default that surfaces higher-quality content without narrowing
    /// the topic scope. Good first-run preset until the user explores curation.
    static let globalMix = EditorialScoring(
        qualityWeight: 1.0,
        natureBoosts: ["evergreen": 1.2, "periodic": 1.1],
        floorMultiplier: 1.0
    )
}
