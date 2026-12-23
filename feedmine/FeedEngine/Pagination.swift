import Foundation

// MARK: - FeedEngine Pagination Types
//
// Keyset pagination with versioned cursors — offset pagination is never used.
// Cursors from an older catalog version are rejected with cursorExpired.

/// Opaque keyset cursor for catalog page navigation.
/// The public cursor is an opaque token — UI code does not depend on its fields.
struct CatalogCursor: Codable, Equatable, Sendable {
    /// Catalog version this cursor was created against.
    let catalogVersion: Int64
    /// Sort key of the last item on the previous page.
    let sortKey: String
    /// Entity ID of the last item on the previous page.
    let entityID: UInt32
}

/// A bounded page returned by catalog browse/search operations.
///
/// A page may contain nodes, sources, or both depending on the query. The UI
/// never receives the complete catalog or a full subtree.
struct CatalogPage: Equatable, Sendable {
    let nodes: [CatalogNodeSummary]
    let sources: [SourceSummary]
    let nextCursor: CatalogCursor?
    /// Approximate total count — may be nil if count query is expensive.
    let estimatedTotalCount: Int?
}

/// Opaque keyset cursor for timeline pagination.
/// Uses (sortTimestamp, itemID) tuple — date alone is not stable because
/// many items share the same timestamp.
struct TimelineCursor: Codable, Equatable, Sendable {
    let itemID: String
}

/// A page of feed items for the content timeline.
struct TimelinePage: Equatable, Sendable {
    let items: [TimelineItemSummary]
    let nextCursor: TimelineCursor?
}

/// Typed content scope — prevents expanding a broad taxonomy node
/// into a massive [SourceID] array in Swift.
enum SourceScope: Equatable, Sendable {
    /// All currently enabled sources.
    case allEnabled
    /// Sources within the given taxonomy nodes (resolved in SQL).
    case nodes([CatalogNodeID])
    /// An explicit small set (documented limit: ~100). Callers must enforce.
    case explicitSmallSet([SourceID])
    /// A saved query reference.
    case savedQuery(Int64)
}

/// Shared page-size guardrail for the FeedEngine boundary.
enum FeedEnginePageLimit {
    static let defaultLimit = 50
    static let maximumLimit = 200

    static func bounded(_ requestedLimit: Int) -> Int {
        min(max(requestedLimit, 1), maximumLimit)
    }
}
