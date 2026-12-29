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
    @Environment(PageWidth.self) private var screen

    /// The actions only write the screen's state, so an older copy of one does the same.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.page == rhs.page }

    var body: some View {
        if let pieces = page.form?.custom {
            PiecesView(form: pieces, rows: page.rows, width: screen.points) { row, drawing in
                PageStory(row: row, drawing: drawing, actions: actions)
            }
        } else if let row = page.rows.first {
            FeedListRow(
                row: row, onOpen: actions.onOpen, onCopy: actions.onCopy, onPlaybackFailed: actions.onPlaybackFailed,
                onViewSource: actions.onViewSource, onAddSourceToCollection: actions.onAddSourceToCollection
            )
            .equatable()
        }
    }
}

/// How wide the feed is. Only the pages read it, so a change of it redraws no card.
@MainActor
@Observable
final class PageWidth {
    var points = UIScreen.main.bounds.width
}

/// One story of a page, with everything its card does.
private struct PageStory: View {
    let row: MainFeedRow
    let drawing: AnyView
    let actions: PageActions
    @Environment(MainFeedRuntime.self) private var runtime

    var body: some View {
        FeedItemView(
            item: row.item,
            card: row.card,
            mediaSlot: row.mediaSlot,
            drawing: drawing,
            onOpen: { actions.onOpen(row.item) },
            onCopy: actions.onCopy,
            onPlaybackFailed: actions.onPlaybackFailed,
            onViewSource: { actions.onViewSource(row.item) },
            onAddSourceToCollection: { actions.onAddSourceToCollection(row.item) }
        )
        .onScrollVisibilityChange(threshold: MainFeedRuntime.cardVisibilityThreshold) { visible in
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
