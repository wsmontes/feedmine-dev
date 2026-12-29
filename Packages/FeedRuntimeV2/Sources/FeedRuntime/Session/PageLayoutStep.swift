import FeedDomain
import FeedStorage
import Foundation

/// Only the published prefix consumes turns. Looking further must not give one lane another's turns.
struct PageLayoutStep {
    let database: RuntimeDatabase
    let repository: PublicationRepository
    let media: (any FeedCompositionMediaPreparing)?
    let kind: @Sendable (SupplyCandidate) -> String
    let source: @Sendable (EditorialSourceKey) -> (name: String, topic: String?)?

    static func compose(
        _ stories: [StoryFacts], lanes: [Int64: String], after: [PageRecord], screensRead: Double,
        limit: Int, seed: UInt64
    ) -> [LaidPage] {
        func pages(_ choices: [StoryFacts]) -> [LaidPage] {
            PageComposer.compose(choices, after: after, screensRead: screensRead, limit: limit, seed: seed)
        }
        let proposed = pages(stories)
        guard !lanes.isEmpty else { return proposed }
        let turns = stories.prefix(limit).compactMap { lanes[$0.id] }.sorted()
        let chosen = proposed.flatMap(\.stories).compactMap { lanes[$0] }.sorted()
        return turns == chosen ? proposed : pages(Array(stories.prefix(limit)))
    }

    func lay(
        _ sequence: EditorialSequence, in edition: EditionID, start: Int, limit: Int, opening: Bool,
        look: FeedLook, recipe: CompiledRecipe?
    ) async throws -> EditorialSequence {
        let past = try repository.pageHistory(in: edition)
        let store = PictureFactsStore(database: database)
        let choices = sequence.cards.map(\.choice)
        var pictures = (try? store.pictures(for: choices.map(\.originRevisionID))) ?? [:]
        let repeats = (try? store.repeatedPictures(among: choices.map(\.originRecordID))) ?? []
        if !opening, let media {
            let missing = choices.filter { choice in
                let facts = pictures[choice.originRevisionID]
                return (facts == nil || facts?.classificationPending == true)
                    && choice.candidate.mediaRoles.contains(where: PublishedMediaPlacement.isRenderable)
            }
            if !missing.isEmpty {
                let extra = await media.readPictures(for: missing.map(\.originRevisionID),
                                                      until: .now + .milliseconds(300))
                pictures.merge(extra) { _, new in new }
            }
        }
        try Task.checkCancellation()
        let top = recipe?.look?.filled(over: look) ?? look
        var laneLooks: [String: FeedLook] = [:]
        for lane in recipe?.lanes ?? [] { laneLooks[lane.key] = lane.look?.filledAsLane(over: top) ?? top }
        var lanes: [Int64: String] = [:]
        let stories = sequence.cards.map { card -> StoryFacts in
            let choice = card.choice, item = choice.candidate
            let id = Int64(card.ordinal)
            lanes[id] = choice.lane
            let info = source(item.sourceKey)
            let summary = item.headline.map { String(item.filterText.dropFirst($0.count)) } ?? item.filterText
            return StoryFacts(
                id: id, source: info?.name ?? item.sourceKey.catalogIdentity, topic: info?.topic,
                media: kind(item), title: item.headline ?? "", text: summary.trimmingCharacters(in: .whitespacesAndNewlines),
                date: item.sortDateIsFallback ? nil : item.sortDate, picture: pictures[item.originRevisionID],
                pictureIsRepeated: repeats.contains(item.originRecordID), look: choice.lane.flatMap { laneLooks[$0] } ?? top
            )
        }
        let seed = sequence.seed.prefix(8).reduce(UInt64(start)) { ($0 &* 257) &+ UInt64($1) }
        let pages = Self.compose(stories, lanes: lanes, after: past.pages, screensRead: past.screensRead,
                                 limit: limit, seed: seed)
        var cards: [PlannedCard] = []
        for page in pages {
            let first = start + cards.count
            for (slot, index) in page.stories.enumerated() {
                let card = sequence.cards[Int(index)]
                cards.append(PlannedCard(
                    ordinal: cards.count, choice: card.choice, isRepeatOccurrence: card.isRepeatOccurrence,
                    previousOccurrenceEdition: card.previousOccurrenceEdition,
                    layout: PublishedLayout(pageStart: first, slot: slot, form: page.form)
                ))
            }
        }
        return EditorialSequence(
            context: sequence.context, editorialRevision: sequence.editorialRevision, seed: sequence.seed,
            status: cards.count == limit ? .complete : sequence.status, cards: cards, counts: sequence.counts,
            relaxations: cards.flatMap { $0.choice.relaxationReasons }, isOpening: opening
        )
    }
}
