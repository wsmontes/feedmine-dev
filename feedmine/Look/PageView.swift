import FeedDomain
import SwiftUI

/// What the screen does for the stories of its list.
struct PageActions {
    let onOpen: (FeedItem) -> Void
    let onCopy: () -> Void
    let onPlaybackFailed: () -> Void
    let onViewSource: (FeedItem) -> Void
    let onAddSourceToCollection: (FeedItem) -> Void
    /// A story of a page came on screen or left it. A card on its own is followed by the list.
    let onStoryShown: (String, Bool) -> Void
}

/// One row of the feed: a card as it always was, or a page with its stories.
struct PageView: View, Equatable {
    let page: MainFeedPageRow
    let actions: PageActions
    @Environment(PageSpace.self) private var space
    @Environment(\.dynamicTypeSize) private var textSize

    /// Between the cards a page becomes at the accessibility sizes.
    static let cardStackSpacing: CGFloat = 12

    /// What VoiceOver says of a story: its title, its source, then what plays in it.
    @MainActor
    static func accessibleLabel(for row: MainFeedRow) -> String {
        FeedItemView.spoken(row.item, row.card, day: nil)
    }

    /// The actions only write the screen's state, so an older copy of one does the same.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.page == rhs.page }

    private var pageIdentifier: String {
        if textSize.isAccessibilitySize { return "page-cards" }
        if let form = page.form { return "page-\(form.key)" }
        return "page-card"
    }

    var body: some View {
        Group {
        if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Self.cardStackSpacing) {
                ForEach(page.rows) { row in
                    AccessibleStory(row: row, actions: actions)
                }
            }
        } else if let pieces = page.form?.custom {
            PiecesView(form: pieces, rows: page.rows, width: space.width) { row, drawing in
                PageStory(row: row, drawing: drawing, day: pieces.day(of: row), actions: actions)
            }
        } else if let form = page.form, HouseForms.form(for: form.key) != nil {
            HouseFormView(form: form, rows: page.rows, width: space.width) { row, drawing in
                PageStory(row: row, drawing: drawing, day: nil, actions: actions)
            }
        } else if let row = page.rows.first {
            FeedListRow(
                row: row, onOpen: actions.onOpen, onCopy: actions.onCopy, onPlaybackFailed: actions.onPlaybackFailed,
                onViewSource: actions.onViewSource, onAddSourceToCollection: actions.onAddSourceToCollection
            )
            .equatable()
        }
        }
        .accessibilityIdentifier(pageIdentifier)
    }
}

/// How wide the feed is, and how much of it the screen shows. Only the pages read it, so a change of it redraws no card.
@MainActor
@Observable
final class PageSpace {
    var width = UIScreen.main.bounds.width
    var height = UIScreen.main.bounds.height

    /// How much of a story must be on screen for it to count as shown: what a card must, or what fills half the screen
    /// when that is less.
    func threshold(forHeight story: CGFloat) -> Double {
        min(MainFeedRuntime.cardVisibilityThreshold, story > 0 ? 0.5 * height / story : 1)
    }
}

/// One story of a page at an accessibility size: a card of the feed, on its own, in the order it was published.
private struct AccessibleStory: View {
    let row: MainFeedRow
    let actions: PageActions
    @Environment(PageSpace.self) private var space
    @State private var height: CGFloat = 0

    var body: some View {
        FeedListRow(
            row: row, onOpen: actions.onOpen, onCopy: actions.onCopy, onPlaybackFailed: actions.onPlaybackFailed,
            onViewSource: actions.onViewSource, onAddSourceToCollection: actions.onAddSourceToCollection
        )
        .equatable()
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
        .onScrollVisibilityChange(threshold: space.threshold(forHeight: height)) { visible in
            actions.onStoryShown(row.item.id, visible)
        }
        .onDisappear { actions.onStoryShown(row.item.id, false) }
    }
}

/// One story of a page, with everything its card does.
private struct PageStory: View {
    let row: MainFeedRow
    let drawing: AnyView
    let day: String?
    let actions: PageActions
    @Environment(MainFeedRuntime.self) private var runtime
    @Environment(PageSpace.self) private var space
    @State private var height: CGFloat = 0

    var body: some View {
        FeedItemView(
            item: row.item,
            card: row.card,
            mediaSlot: row.mediaSlot,
            drawing: drawing,
            drawnDay: day,
            onOpen: { actions.onOpen(row.item) },
            onCopy: actions.onCopy,
            onPlaybackFailed: actions.onPlaybackFailed,
            onViewSource: { actions.onViewSource(row.item) },
            onAddSourceToCollection: { actions.onAddSourceToCollection(row.item) }
        )
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
        .onScrollVisibilityChange(threshold: space.threshold(forHeight: height)) { visible in
            if visible { runtime.cardBecameVisible(itemID: row.item.id) }
            actions.onStoryShown(row.item.id, visible)
        }
        .onDisappear { actions.onStoryShown(row.item.id, false) }
    }
}

/// What the reader has on screen, story by story: the list only knows its rows, and a row may be a page taller than the
/// screen.
@MainActor
final class StoriesOnScreen {
    /// As the list reports them.
    var rows: [String] = []
    private var stories: Set<String> = []

    func note(_ story: String, isShown: Bool) {
        if isShown { stories.insert(story) } else { stories.remove(story) }
    }

    /// - Parameter pageOfStory: the page each story is drawn in, of those that are in one.
    func ids(pageOfStory: [String: String]) -> [String] {
        guard !pageOfStory.isEmpty else { return rows }
        return rows.filter { pageOfStory[$0] == nil } + stories.filter { pageOfStory[$0] != nil }
    }
}
