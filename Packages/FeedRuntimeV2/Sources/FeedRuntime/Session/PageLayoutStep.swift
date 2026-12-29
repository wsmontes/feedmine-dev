import FeedDomain
import FeedStorage
import Foundation

/// The time a page counts its waits by. The real one, but for a test that must come out the same on any machine.
struct PageTime: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    /// Ends then, or when it is cancelled.
    var sleep: @Sendable (ContinuousClock.Instant) async -> Void = {
        try? await Task.sleep(until: $0, clock: .continuous)
    }
}

/// Turns the stories chosen into pages. What does not come out stays where it was, for the next ones.
struct PageLayoutStep {
    let database: RuntimeDatabase
    let repository: PublicationRepository
    let media: (any FeedCompositionMediaPreparing)?
    let kind: @Sendable (SupplyCandidate) -> String
    let source: @Sendable (EditorialSourceKey) -> (name: String, topic: String?, language: String?)?
    var language: (@Sendable (SupplyCandidate) -> String?)?
    var time = PageTime()

    /// All that a page waits for pictures, whatever is in the way of them.
    static let patience: Duration = .milliseconds(300)
    /// The same right after an opening, when the reader has five stories to look at and hardly any picture is known.
    static let patienceAfterOpening: Duration = .seconds(1)
    /// All that the opening waits, with its pictures already here, for them to be measured.
    static let patienceOfOpening: Duration = .milliseconds(150)
    /// How many cards a lane may be ahead of its turns, or behind them, when a batch ends. It counts twice in the last
    /// hundred cards, where they begin and where they end, and the turns themselves are a card or two off the share.
    static let slack = 1

    /// How far ahead of its turns each lane is.
    typealias Lead = [String: Int]

    struct Laid {
        let sequence: EditorialSequence
        /// Nil when the lanes were not asked.
        let lead: Lead?
    }

    /// The lanes take the turns the arrangement gave them, a few more or less. Which of their stories take them is up
    /// to the pages, so that one may use what waits far down.
    static func compose(
        _ stories: [StoryFacts], lanes: [Int64: String], after: [PageRecord], screensRead: Double,
        limit: Int, seed: UInt64, lead: Lead = [:]
    ) -> (pages: [LaidPage], lead: Lead?) {
        func pages(_ room: LaneRoom?) -> [LaidPage] {
            PageComposer.compose(stories, after: after, screensRead: screensRead, limit: limit, seed: seed, lanes: room)
        }
        func count(_ stories: some Sequence<Int64>) -> [String: Int] {
            stories.reduce(into: [:]) { count, story in lanes[story].map { count[$0, default: 0] += 1 } }
        }
        guard !lanes.isEmpty else { return (pages(nil), nil) }
        let turns = count(stories.prefix(limit).map(\.id))
        let ranges = Set(lanes.values).reduce(into: [String: ClosedRange<Int>]()) { ranges, lane in
            let own = turns[lane, default: 0], ahead = min(slack, max(-slack, lead[lane, default: 0]))
            ranges[lane] = max(0, own - slack - ahead)...(own + slack - ahead)
        }
        let laid = pages(LaneRoom(lanes: lanes, counts: ranges))
        let taken = count(laid.flatMap(\.stories))
        var after = lead
        for lane in ranges.keys { after[lane, default: 0] += taken[lane, default: 0] - turns[lane, default: 0] }
        return (laid, after)
    }

    /// How far ahead of its share each lane is in the last cards, for a feed that was closed meanwhile. A lane that
    /// had nothing to show in all of them is owed nothing.
    static func lead(of recipe: CompiledRecipe, published: [Int]) -> Lead {
        let recent = published.suffix(100)
        let present = recipe.lanes.indices.filter(recent.contains)
        let total = present.reduce(0) { $0 + recipe.lanes[$1].share }
        guard total > 0 else { return [:] }
        return present.reduce(into: [:]) { lead, lane in
            let own = Double(recent.count { $0 == lane }) - Double(recent.count) * recipe.lanes[lane].share / total
            lead[recipe.lanes[lane].key] = Int(min(Double(slack), max(-Double(slack), own)))
        }
    }

    /// The pages before, under the same names the stories go by.
    func records(of history: PublicationRepository.PageHistory) -> [PageRecord] {
        history.pages.map { page in
            let known = page.sources.map { ($0, source($0)) }
            return PageRecord(
                form: page.form, sources: known.map { $1?.name ?? $0.catalogIdentity }, topics: known.compactMap { $1?.topic }
            )
        }
    }

    /// - Parameters:
    ///   - waiting: the stories in order of arrival, as far ahead as a page may look.
    ///   - batch: the same sequencing at the size of a batch, which is what the segment says of itself.
    ///   - opening: the first page is made of its first stories alone, those whose pictures were got ready.
    ///   - patience: how long it may wait for the pictures of the others.
    func lay(
        _ waiting: EditorialSequence, batch: EditorialSequence, in edition: EditionID, start: Int, limit: Int,
        opening: Bool, patience: Duration = Self.patience, look: FeedLook, recipe: CompiledRecipe?, lead: Lead
    ) async throws -> Laid {
        let past = try repository.pageHistory(in: edition)
        let cards = opening ? Array(waiting.cards.prefix(limit)) : waiting.cards
        let choices = cards.map(\.choice)
        let store = PictureFactsStore(database: database)
        var pictures = (try? store.pictures(for: choices.map(\.originRevisionID))) ?? .init()
        let repeats = (try? store.repeatedPictures(among: choices.map(\.originRecordID))) ?? []
        if !opening, let media {
            let missing = await Self.missing(in: pictures, among: choices, limit: limit, media: media)
            if !missing.isEmpty {
                let deadline = time.now() + patience
                let read = await value(before: deadline) { await media.readPictures(for: missing, until: deadline) }
                // An answer a moment too late is still written down, picture by picture.
                pictures = (try? store.pictures(for: choices.map(\.originRevisionID))) ?? pictures
                pictures.facts.merge(read ?? [:]) { _, new in new }
            }
        }
        try Task.checkCancellation()

        let top = recipe?.look?.filled(over: look) ?? look
        var laneLooks: [String: FeedLook] = [:]
        for lane in recipe?.lanes ?? [] { laneLooks[lane.key] = lane.look?.filledAsLane(over: top) ?? top }
        var lanes: [Int64: String] = [:]
        let stories = choices.enumerated().map { index, choice -> StoryFacts in
            let item = choice.candidate, info = source(item.sourceKey)
            lanes[Int64(index)] = choice.lane
            let summary = item.headline.map { String(item.filterText.dropFirst($0.count)) } ?? item.filterText
            let said = info?.language?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceLanguage = said.flatMap { $0.isEmpty || $0.lowercased() == "und" ? nil : $0 }
            return StoryFacts(
                id: Int64(index), source: info?.name ?? item.sourceKey.catalogIdentity, topic: info?.topic,
                media: kind(item), title: item.headline ?? "",
                text: summary.trimmingCharacters(in: .whitespacesAndNewlines),
                // A minute begun counts, so that what is longer than twenty minutes is never twenty.
                minutes: item.durationSeconds.map { ($0 - 1) / 60 + 1 },
                date: item.sortDateIsFallback ? nil : item.sortDate, picture: pictures.facts[item.originRevisionID],
                pictureIsUnread: Self.isUnread(choice, in: pictures), pictureIsRepeated: repeats.contains(item.originRecordID),
                language: sourceLanguage ?? language?(item), look: choice.lane.flatMap { laneLooks[$0] } ?? top
            )
        }
        let seed = waiting.seed.prefix(8).reduce(UInt64(start)) { ($0 &* 257) &+ UInt64($1) }
        let (pages, lead) = Self.compose(
            stories, lanes: lanes, after: records(of: past), screensRead: past.screensRead, limit: limit, seed: seed,
            lead: lead
        )
        var laid: [PlannedCard] = [], screens = past.screensRead
        for page in pages {
            let first = start + laid.count
            for (slot, index) in page.stories.enumerated() {
                let card = cards[Int(index)]
                laid.append(PlannedCard(
                    ordinal: laid.count, choice: card.choice, isRepeatOccurrence: card.isRepeatOccurrence,
                    previousOccurrenceEdition: card.previousOccurrenceEdition,
                    layout: PublishedLayout(
                        pageStart: first, slot: slot, form: page.form, screensAbove: screens, isPlainCard: page.isPlainCard
                    )
                ))
            }
            screens += page.form.height
        }
        return Laid(
            sequence: EditorialSequence(
                context: waiting.context, editorialRevision: waiting.editorialRevision, seed: waiting.seed,
                status: batch.status, cards: laid, counts: batch.counts,
                relaxations: laid.flatMap { $0.choice.relaxationReasons }, isOpening: opening
            ),
            lead: lead
        )
    }

    private static func isUnread(_ choice: SelectionChoice, in pictures: PictureFactsStore.Known) -> Bool {
        pictures.facts[choice.originRevisionID] == nil && !pictures.without.contains(choice.originRevisionID)
            && choice.candidate.mediaRoles.contains(where: PublishedMediaPlacement.isRenderable)
    }

    /// The stories with something still to know of their pictures, the nearest first: a batch of them where the reader
    /// pays for each, or all that the pages look at.
    private static func missing(
        in pictures: PictureFactsStore.Known, among choices: [SelectionChoice], limit: Int,
        media: any FeedCompositionMediaPreparing
    ) async -> [OriginRevisionID] {
        let near = await media.getsPicturesAhead() ? choices[...] : choices.prefix(limit)
        return near.filter {
            isUnread($0, in: pictures) || pictures.facts[$0.originRevisionID]?.classificationPending == true
        }.map(\.originRevisionID)
    }

    /// Asks for the pictures of the cards that will follow, before anybody waits for them.
    func startReading(_ choices: [SelectionChoice], limit: Int) async {
        guard let media else { return }
        let store = PictureFactsStore(database: database)
        let known = (try? store.pictures(for: choices.map(\.originRevisionID))) ?? .init()
        let missing = await Self.missing(in: known, among: choices, limit: limit, media: media)
        if !missing.isEmpty, !Task.isCancelled { await media.startReading(missing) }
    }

    /// What `work` brings, or nil when the time is over or nobody waits for it any more. It goes on by itself then.
    func value<Value: Sendable>(
        before deadline: ContinuousClock.Instant, _ work: @escaping @Sendable () async -> Value
    ) async -> Value? {
        let (arrival, arrived) = AsyncStream.makeStream(of: Value.self)
        Task {
            arrived.yield(await work())
            arrived.finish()
        }
        let end = Task {
            await time.sleep(deadline)
            arrived.finish()
        }
        defer { end.cancel() }
        for await value in arrival { return value }
        return nil
    }
}
