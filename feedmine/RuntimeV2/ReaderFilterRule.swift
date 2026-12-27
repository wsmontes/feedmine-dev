import FeedDomain
import FeedRuntime
import Foundation

/// What a preset narrows the feed to.
enum PresetSources: Sendable {
    /// A collection: exactly these, wherever they come from.
    case members([FeedSource])
    /// A scoring preset: the sources it puts first.
    case preferred(by: PresetSelector)
    /// A feed of the reader's: the sources its lanes ask for.
    case recipe(FeedRecipe)
}

/// The reader's filters, decided once for Runtime V2.
///
/// The plan carries them as text, which moves its editorial revision but constrains nothing by itself.
/// This type reads them back and answers the two questions the runtime has: which sources are worth
/// fetching (`scope`) and which admitted items may be published (`admits`). The predicates are the legacy
/// feed's own, so a filter means the same thing whichever runtime draws the page.
struct ReaderFilterRule: Hashable, Sendable {
    /// A language or region filter was asked about before the catalogue that decides it was loaded.
    struct CatalogueNotLoaded: Error {}

    private let region: String?
    private let contentType: FeedLoader.ContentType
    private let languages: Set<String>
    private let taxonomyURLs: Set<String>
    /// The preset whose sources are the whole feed. The runtime is handed only those, so an item from any other
    /// source is one it does not know.
    let preset: String?
    /// The feed opens with the picked sources (`Showcase`).
    let isShowcase: Bool
    /// The feed is made by a recipe, which says where its stories come from.
    let isRecipe: Bool

    init(plan: FeedPlan) {
        // A bookmark box shows what the reader filed in it, whatever filter the feed behind it is under.
        let isFeed = plan.subjectSelection == nil
        region = isFeed && !plan.region.isEmpty ? plan.region : nil
        contentType = isFeed ? FeedLoader.ContentType(rawValue: plan.contentType) ?? .all : .all
        languages = isFeed ? Set(plan.languages) : []
        taxonomyURLs = isFeed ? Set(plan.taxonomyURLs) : []
        let everything = ["", PresetSelector.everything.cacheKey]
        preset = isFeed && !everything.contains(plan.presetIdentity) ? plan.presetIdentity : nil
        isShowcase = isFeed && Showcase.opens(presetIdentity: plan.presetIdentity)
        isRecipe = isFeed && PresetSelector.isRecipe(plan.presetIdentity)
    }

    /// Whether anything is filtered at all.
    var isActive: Bool {
        needsCatalogue || contentType != .all || !taxonomyURLs.isEmpty
    }

    var isPreset: Bool { preset != nil }

    /// A chosen topic or content type is looked for past category and region switches, and so is what a recipe names.
    var readsWholeCatalogue: Bool { contentType != .all || !taxonomyURLs.isEmpty || isRecipe }

    /// Whether an item can only be decided with its source's catalogue entry.
    var needsCatalogue: Bool {
        region != nil || !languages.isEmpty || preset != nil || contentType == .forum
    }

    /// Mirrors `FeedStore.applyFilters`. Language detection is the expensive test, so it runs last.
    func admits(_ candidate: SupplyCandidate, source: FeedSource?) -> Bool {
        let key = candidate.sourceKey.catalogIdentity
        if preset != nil, source == nil { return false }
        if isShowcase, Showcase.isFiller(candidate.headline ?? candidate.filterText) { return false }
        if !taxonomyURLs.isEmpty, !taxonomyURLs.contains(key) { return false }
        if let region {
            guard let source, source.region == region || source.region.hasPrefix(region + "/") else { return false }
        }

        // The kind is the one the catalogue gives the source, as in `scope`: judged by address alone, a forum
        // outside Reddit or a video outside YouTube was fetched and then refused.
        let isVideo = source?.mediaKind == .video || source?.isYouTube ?? key.contains("youtube.com/feeds/")
        let isAudio = candidate.mediaRoles.contains(.audio)
        let isForum = source?.mediaKind == .forum || key.contains("reddit.com/r/")
        switch contentType {
        case .all: break
        case .text: guard !isVideo, !isAudio, !isForum else { return false }
        case .video: guard isVideo else { return false }
        case .audio: guard isAudio else { return false }
        case .forum: guard isForum else { return false }
        }

        guard !languages.isEmpty else { return true }
        let headline = candidate.headline ?? ""
        return FeedStore.languageFilterMatchesNormalized(
            itemLanguage: FeedStore.resolvedLanguage(
                title: headline,
                excerpt: String(candidate.filterText.dropFirst(headline.count)),
                explicitLanguage: source?.language
            ),
            selectedLanguages: languages,
            deviceLanguage: nil
        )
    }

    /// The sources worth fetching for a plan, in catalogue order.
    ///
    /// Same universe as the legacy coverage pass: choosing a topic or a content type queries the whole
    /// catalogue past category and region switches, but never past a source the reader turned off by hand.
    /// Runs off the main actor, because it reads every source.
    ///
    /// - Parameter compiled: the recipe of `preset`, when somebody has it already.
    @MainActor
    static func scope(
        for plan: FeedPlan, registry: SourceRegistry, preset: PresetSources? = nil, compiled: CompiledRecipe? = nil
    ) async -> [FeedSource] {
        let rule = ReaderFilterRule(plan: plan)
        guard rule.preset != nil, let preset else { return await scope(of: rule, registry: registry) }
        switch preset {
        case .members(let members):
            return members.filter { source in
                (rule.taxonomyURLs.isEmpty || rule.taxonomyURLs.contains(source.id)) && rule.fetches(source)
            }
        case .recipe(let recipe):
            let scoped = await scope(of: rule, registry: registry)
            let catalogue = registry.sources
            return await Task.detached(priority: .userInitiated) {
                let lanes: [CompiledRecipe.Lane]
                if let compiled {
                    lanes = compiled.lanes
                } else {
                    lanes = await RecipeCatalogue.compile(recipe, sources: catalogue).lanes
                }
                return scoped.filter { source in
                    lanes.contains { $0.whole.contains(source.id) || $0.byStory.contains(source.id) }
                }
            }.value
        case .preferred(let selector):
            let scoped = await scope(of: rule, registry: registry)
            await registry.settleActiveCounts()
            let candidates = registry.enabledSources
            return await Task.detached(priority: .userInitiated) {
                PresetScorer.preferred(scoped, of: candidates, by: selector, profile: nil)
            }.value
        }
    }

    private func fetches(_ source: FeedSource) -> Bool {
        FeedStore.coverageSourceMatches(
            source, typeRawValue: contentType.rawValue, languages: languages, region: region
        )
    }

    @MainActor
    private static func scope(of rule: ReaderFilterRule, registry: SourceRegistry) async -> [FeedSource] {
        await registry.settleActiveCounts()
        guard rule.isActive else { return registry.enabledSources }
        let catalogue = registry.sources
        let sources: [FeedSource]
        let keys: [String]?
        if rule.readsWholeCatalogue {
            let inputs = registry.eligibilityInputs()
            sources = inputs.sources
            keys = inputs.normalizedURLs
        } else {
            sources = registry.enabledSources
            keys = nil
        }
        let optedOut = registry.lookupSnapshot().explicitlyDisabledURLs
        return await Task.detached(priority: .userInitiated) {
            let scoped: [FeedSource] = sources.enumerated().compactMap { index, source in
                if let keys {
                    guard !optedOut.contains(keys[index]),
                          rule.taxonomyURLs.isEmpty || rule.taxonomyURLs.contains(keys[index])
                    else { return nil }
                }
                return rule.fetches(source) ? source : nil
            }
            return rule.languages.isEmpty ? scoped : likely(scoped, toSpeak: rule.languages, catalogue: catalogue)
        }.value
    }

    /// The sources that say they speak one of the languages, and those that say nothing but likely do: a source
    /// of a country speaks its country's languages, and one of no country, English. The reader's own always stay.
    /// When these are few, every source that says nothing is worth trying.
    nonisolated private static func likely(
        _ scoped: [FeedSource], toSpeak languages: Set<String>, catalogue: [FeedSource]
    ) -> [FeedSource] {
        let spoken = CountryLanguages(catalogue)
        let likely = scoped.filter { source in
            source.language != nil || source.region == "imported" || !spoken.likely(of: source).isDisjoint(with: languages)
        }
        return likely.count < 200 ? scoped : likely
    }
}
