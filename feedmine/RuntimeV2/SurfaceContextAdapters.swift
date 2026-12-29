import Foundation
import FeedDomain
import FeedRuntime

/// Where a card is drawn.
enum FeedSurface: String {
    case main, source, sourceCollection
}

/// The Main Feed's selection as a resolved plan, and the identity it is drawn under.
struct FeedSurfaceContext {
    let plan: ResolvedFeedPlan
    let editionID: EditionID

    /// What the screen switches on, and what a snapshot carries.
    var contextKeyText: String { plan.context.canonicalSerialization }
}

/// States the reader's selection in the runtime's vocabulary. It acquires nothing and owns nothing.
@MainActor
final class SurfaceContextAdapters {
    private var editionByContextKey: [String: EditionID] = [:]
    private var editionCounter: Int64
    private let clock: any EditorialClock

    init(
        editionSeed: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        clock: any EditorialClock = SystemEditorialClock()
    ) {
        self.editionCounter = editionSeed
        self.clock = clock
    }

    func mainFeed(loader: FeedLoader) -> FeedSurfaceContext {
        do {
            let plan = try FeedPlanResolver(clock: clock).resolve(
                MainFeedPlan.plan(mainFeedInputs(loader: loader)), projections: .empty
            )
            return FeedSurfaceContext(plan: plan, editionID: edition(for: plan.context.canonicalSerialization))
        } catch {
            preconditionFailure("the Main Feed's plan is stateable by construction: \(error)")
        }
    }

    /// The same feed under another kind of content.
    func mainFeedPlan(loader: FeedLoader, showing kind: FeedLoader.ContentType) -> ResolvedFeedPlan? {
        var inputs = mainFeedInputs(loader: loader)
        inputs.contentType = kind.rawValue
        return try? FeedPlanResolver(clock: clock).resolve(MainFeedPlan.plan(inputs), projections: .empty)
    }

    func scopeKey(loader: FeedLoader) -> String {
        "preset=\(loader.activePreset.cacheKey)|box=\(loader.selectedBookmarkListID.map(String.init) ?? "-")"
    }

    /// The key of the selection the screen is on, without resolving the plan: it is asked for at every change of
    /// the old engine's page.
    func contextKeyText(loader: FeedLoader) -> String {
        do {
            return try MainFeedPlan.context(scopeKey: scopeKey(loader: loader)).canonicalSerialization
        } catch {
            preconditionFailure("the Main Feed's context is stateable by construction: \(error)")
        }
    }

    func mainFeedInputs(loader: FeedLoader) -> MainFeedPlan.Inputs {
        let box = loader.selectedBookmarkListID
        var inputs = MainFeedPlan.Inputs(scopeKey: scopeKey(loader: loader))
        inputs.presetIdentity = loader.presetIdentity
        let appLook = LookSettings.shared.appLook
        inputs.look = loader.activeRecipe?.look?.filled(over: appLook) ?? appLook
        inputs.region = loader.selectedRegion ?? ""
        inputs.contentType = loader.selectedContentType.rawValue
        inputs.languages = loader.selectedLanguages.sorted()
        // The moods are gone, but the identity of the pages already saved still states "no mood" this way.
        inputs.mood = "All"
        inputs.contentFilters = Self.declaredContentFilters
        if !loader.selectedNodeIDs.isEmpty {
            inputs.taxonomyURLs = TaxonomyStore.shared.feedURLs(inSubtreesOf: loader.selectedNodeIDs).sorted()
        }
        inputs.subjectSelection = box.map {
            .savedSubjects(kind: .bookmark, listKey: UserStateBridge.listKey(for: $0))
        }
        return inputs
    }

    /// The identity a surface's cards are acted on under.
    func materializationEdition(surface: FeedSurface, scopeKey: String) -> EditionID {
        edition(for: "\(surface.rawValue)|\(scopeKey)")
    }

    /// The content filters the reader has enabled, in the plan's vocabulary.
    ///
    /// `ContentFilterStore` stays the owner of this durable state (recon §4): the adapter reads it and
    /// states it, and a filter the reader switched off, alone or with the main switch, is not part of the plan. An enabled filter is
    /// hard eligibility — the store's model hides matches rather than scoring them down — so it maps
    /// to a mandatory filter, never to a soft preference.
    static var declaredContentFilters: [FeedDomain.ContentFilter] {
        guard ContentFilterStore.shared.isEnabled else { return [] }
        return ContentFilterStore.shared.filters.compactMap { filter in
            guard filter.isEnabled, !filter.keywords.isEmpty else { return nil }
            return try? FeedDomain.ContentFilter(
                filterID: filter.templateKey ?? filter.name,
                keywords: filter.keywords,
                isMandatory: true
            )
        }
    }

    /// The ephemeral edition for one context key. Monotonic inside this launch and stable for the same
    /// context, which is what an anchor needs while a runtime database is not composed.
    private func edition(for contextKey: String) -> EditionID {
        if let existing = editionByContextKey[contextKey] { return existing }
        editionCounter += 1
        let raw = editionCounter == 0 ? 1 : editionCounter
        guard let edition = try? EditionID(raw) else {
            preconditionFailure("edition \(raw) is inside the allocatable range and cannot be refused")
        }
        editionByContextKey[contextKey] = edition
        return edition
    }
}
