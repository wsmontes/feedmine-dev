import Foundation

/// Represents a persistent search that is currently active (search_active = 1).
/// Used to build the composite feed with multi-search scoring.
struct ActiveSearch: Identifiable, Hashable {
    let id: Int64
    let name: String
    let searchQuery: String
    let region: String?
    let category: String?

    /// Returns the number of dimensions this search matches for a given item.
    func matches(_ item: FeedItem, itemRegion: String) -> Int {
        var score = 0
        if let r = region, itemRegion == r { score += 1 }
        if let c = category, item.category == c { score += 1 }
        // Text match is checked separately via FTS5 at query time
        return score
    }
}
