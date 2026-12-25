import AppIntents
import CoreSpotlight
import Foundation

/// A story as the system knows it: Siri names it, Spotlight finds it and a shortcut passes it on.
struct StoryEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Story")
    static let defaultQuery = StoryQuery()

    let id: String
    @Property(title: "Title") var title: String
    @Property(title: "Source") var source: String
    @Property(title: "Summary") var summary: String
    @Property(title: "Date") var date: Date?
    @Property(title: "Link") var link: URL?

    init(_ item: FeedItem) {
        id = item.id
        title = item.title
        source = item.sourceTitle
        summary = item.excerpt
        date = item.statedDate
        link = URL(string: item.url)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(source)")
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = title
        attributes.displayName = title
        attributes.contentDescription = summary
        attributes.keywords = [source]
        attributes.contentCreationDate = date
        return attributes
    }
}

struct StoryQuery: EntityStringQuery {
    @Dependency private var library: AssistantLibrary

    func entities(for identifiers: [String]) async throws -> [StoryEntity] {
        await library.stories(ids: identifiers).map(StoryEntity.init)
    }

    func entities(matching string: String) async throws -> [StoryEntity] {
        await library.stories(about: string).map(StoryEntity.init)
    }

    func suggestedEntities() async throws -> [StoryEntity] {
        await library.today().map(StoryEntity.init)
    }
}

/// The answer to a request for stories: the list for a shortcut, the first ones aloud.
private func answer(_ items: [FeedItem]) -> some IntentResult & ReturnsValue<[StoryEntity]> & ProvidesDialog {
    let first = items.prefix(3).map { $0.sourceTitle.isEmpty ? $0.title : "\($0.sourceTitle): \($0.title)" }
    let dialog: IntentDialog = items.isEmpty
        ? "FeedMine has nothing about that on this device yet."
        : "\(first.joined(separator: ".\n"))"
    return .result(value: items.map(StoryEntity.init), dialog: dialog)
}

struct TodayStoriesIntent: AppIntent {
    static let title: LocalizedStringResource = "Today’s news"
    static let description = IntentDescription("The last day’s stories from your sources.")
    @Dependency private var library: AssistantLibrary

    func perform() async throws -> some IntentResult & ReturnsValue<[StoryEntity]> & ProvidesDialog {
        answer(await library.today())
    }
}

struct StoriesAboutIntent: AppIntent {
    static let title: LocalizedStringResource = "Find stories"
    static let description = IntentDescription("Stories on this device about a subject.")
    @Parameter(title: "Subject", requestValueDialog: "About what?") var subject: String
    @Dependency private var library: AssistantLibrary

    static var parameterSummary: some ParameterSummary { Summary("Find stories about \(\.$subject)") }

    func perform() async throws -> some IntentResult & ReturnsValue<[StoryEntity]> & ProvidesDialog {
        answer(await library.stories(about: subject))
    }
}

struct SavedStoriesIntent: AppIntent {
    static let title: LocalizedStringResource = "Saved stories"
    static let description = IntentDescription("The stories you saved, the latest first.")
    @Dependency private var library: AssistantLibrary

    func perform() async throws -> some IntentResult & ReturnsValue<[StoryEntity]> & ProvidesDialog {
        answer(await library.saved())
    }
}

struct OpenedStoriesIntent: AppIntent {
    static let title: LocalizedStringResource = "Stories I opened"
    static let description = IntentDescription("The stories you opened, the latest first.")
    @Parameter(title: "Subject") var subject: String?
    @Dependency private var library: AssistantLibrary

    func perform() async throws -> some IntentResult & ReturnsValue<[StoryEntity]> & ProvidesDialog {
        answer(await library.opened(about: subject))
    }
}

struct OpenStoryIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open story"
    @Parameter(title: "Story") var target: StoryEntity
    @Dependency private var library: AssistantLibrary

    func perform() async throws -> some IntentResult {
        let item = await library.stories(ids: [target.id]).first
        await MainActor.run { AssistantRequests.shared.story = item }
        return .result()
    }
}

/// "Search FeedMine for …", said to Siri: the app's own search opens with it.
@AppIntent(schema: .system.search)
struct SearchFeedMineIntent: ShowInAppSearchResultsIntent {
    static let searchScopes: [StringSearchScope] = [.general]
    var criteria: StringSearchCriteria

    @MainActor
    func perform() async throws -> some IntentResult {
        AssistantRequests.shared.search = criteria.term
        return .result()
    }
}

/// The step of a shortcut before the assistant's: the reader's question goes in, and out comes the text to ask.
struct PrepareQuestionIntent: AppIntent {
    static let title: LocalizedStringResource = "Prepare a question for an assistant"
    static let description = IntentDescription("Your question with the stories on this device that may answer it.")
    @Parameter(title: "Question", requestValueDialog: "What would you like to know?") var question: String
    @Dependency private var library: AssistantLibrary

    static var parameterSummary: some ParameterSummary { Summary("Prepare \(\.$question)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: await library.brief(for: question))
    }
}

/// Said to Siri or typed in Spotlight from the moment the app is installed.
struct FeedMineShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TodayStoriesIntent(),
            phrases: ["Today’s news in \(.applicationName)", "What’s new in \(.applicationName)"],
            shortTitle: "Today’s news", systemImageName: "newspaper"
        )
        AppShortcut(
            intent: StoriesAboutIntent(),
            phrases: ["Find stories in \(.applicationName)", "Ask \(.applicationName) about a subject"],
            shortTitle: "Find stories", systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: SavedStoriesIntent(),
            phrases: ["My saved stories in \(.applicationName)", "What did I save in \(.applicationName)"],
            shortTitle: "Saved stories", systemImageName: "bookmark"
        )
        AppShortcut(
            intent: OpenedStoriesIntent(),
            phrases: ["Stories I opened in \(.applicationName)", "What did I read in \(.applicationName)"],
            shortTitle: "Stories I opened", systemImageName: "clock"
        )
    }
}
