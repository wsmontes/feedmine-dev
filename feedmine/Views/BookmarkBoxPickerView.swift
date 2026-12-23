import SwiftUI

/// Context menu content with all bookmark boxes for saving an item.
struct BookmarkBoxContextMenu: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(MainFeedRuntime.self) private var runtime
    let itemID: String

    var body: some View {
        let boxes = loader.bookmarkLists
        Group {
            if boxes.isEmpty {
                Button {
                    runtime.toggleBookmark(itemID: itemID)
                } label: {
                    Label("Save to Favorites", systemImage: "bookmark")
                }
            }
            ForEach(Array(boxes.prefix(5))) { box in
                Button {
                    runtime.toggleBookmark(itemID: itemID, in: box.id)
                } label: {
                    Label(box.name, systemImage: box.id == (loader.preferredBookmarkListID ?? boxes.first(where: { $0.isDefault })?.id) ? "folder.fill" : "folder")
                }
            }
        }
    }
}
