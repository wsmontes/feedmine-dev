import Foundation

/// The plan of the Main Feed: what the reader selected, under the history rule that what was seen does
/// not come back.
public enum MainFeedPlan {
    /// The reader's selection, in the plan's vocabulary.
    public struct Inputs: Hashable, Sendable {
        /// The preset and the bookmark box, which are what the screen switches on.
        public var scopeKey: String
        public var presetIdentity = ""
        public var region = ""
        public var contentType = ""
        public var languages: [String] = []
        public var mood = ""
        public var contentFilters: [ContentFilter] = []
        public var taxonomyURLs: [String] = []
        /// The saved posts of a bookmark box, when one is open: its cards are not a source's supply.
        public var subjectSelection: SubjectSelection?

        public init(scopeKey: String) { self.scopeKey = scopeKey }
    }

    public static func plan(_ inputs: Inputs) throws -> FeedPlan {
        let historyPolicy = try HistoryPolicy(
            scope: .main, applySeen: true, showOverlay: true, autoExclude: true, version: 1
        )
        return FeedPlan(
            context: try ContextKey(surface: .main, scopeKey: inputs.scopeKey, planIdentity: "MainFeedPlan"),
            policies: try [
                PolicyVersion(policyID: .budget, version: SelectionBudget.initial.version),
                PolicyVersion(
                    policyID: .contentRestrictions,
                    version: ContentRestrictionPolicy.none.version
                ),
                PolicyVersion(
                    policyID: .preferences,
                    version: ContentPreferencePolicy.none.version
                ),
                PolicyVersion(policyID: .history, version: historyPolicy.version),
                PolicyVersion(
                    policyID: .repetition,
                    version: RepetitionPolicy.initial.version
                ),
                PolicyVersion(
                    policyID: .editorialClock,
                    version: ClockPolicy.fiveMinutes.version
                ),
            ],
            subjectSelection: inputs.subjectSelection,
            presetIdentity: inputs.presetIdentity,
            region: inputs.region,
            contentType: inputs.contentType,
            languages: inputs.languages,
            mood: inputs.mood,
            contentFilters: inputs.contentFilters,
            taxonomyURLs: inputs.taxonomyURLs,
            historyPolicy: historyPolicy
        )
    }
}
