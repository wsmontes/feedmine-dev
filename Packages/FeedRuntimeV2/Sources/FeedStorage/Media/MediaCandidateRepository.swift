import FeedDomain
import Foundation
import GRDB

/// Canonical media work read by the composition root before publication.
///
/// The publication repository deliberately does not expose resource URLs: a published payload may only
/// know immutable asset identity. This repository sits on the preparation side of that boundary and
/// exposes exactly what FeedMedia needs to turn a remote candidate into local bytes.
public struct MediaCandidateSnapshot: Hashable, Sendable {
    public let originRevisionID: OriginRevisionID
    public let candidateKey: String
    public let role: MediaRole
    public let resourceURL: String
    public let mediaTypeHint: String?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let position: Int

    public init(
        originRevisionID: OriginRevisionID,
        candidateKey: String,
        role: MediaRole,
        resourceURL: String,
        mediaTypeHint: String?,
        pixelWidth: Int?,
        pixelHeight: Int?,
        position: Int
    ) {
        self.originRevisionID = originRevisionID
        self.candidateKey = candidateKey
        self.role = role
        self.resourceURL = resourceURL
        self.mediaTypeHint = mediaTypeHint
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.position = position
    }

    public var declaredAspectRatio: Double? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else { return nil }
        return Double(pixelWidth) / Double(pixelHeight)
    }
}

public struct MediaCandidateRepository: Sendable {
    private let database: RuntimeDatabase

    public init(database: RuntimeDatabase) {
        self.database = database
    }

    /// Where each of these cards plays from, for the ones whose revision declared a recording.
    public func audioAddresses(for cards: [PublicationCardID]) throws -> [PublicationCardID: String] {
        guard !cards.isEmpty else { return [:] }
        return try database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.publication_card_id, m.resource_url
                    FROM published_card c
                    JOIN media_candidate m ON m.origin_revision_id = c.origin_revision_id AND m.role = 'audio'
                    WHERE c.publication_card_id IN (\(databaseQuestionMarks(count: cards.count)))
                    ORDER BY m.position, m.id
                    """,
                arguments: StatementArguments(cards.map(\.rawValue))
            )
            return try Dictionary(
                rows.map { (try PublicationCardID($0["publication_card_id"]), $0["resource_url"]) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    /// How long the recording of each of these cards lasts, in seconds, for the ones that say it.
    public func durations(for cards: [PublicationCardID]) throws -> [PublicationCardID: Int] {
        guard !cards.isEmpty else { return [:] }
        return try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.publication_card_id, MAX(m.duration_seconds) AS seconds
                FROM published_card c
                JOIN media_candidate m ON m.origin_revision_id = c.origin_revision_id AND m.duration_seconds IS NOT NULL
                WHERE c.publication_card_id IN (\(databaseQuestionMarks(count: cards.count)))
                GROUP BY c.publication_card_id
                """, arguments: StatementArguments(cards.map(\.rawValue)))
            return try Dictionary(uniqueKeysWithValues: rows.map {
                (try PublicationCardID($0["publication_card_id"]), $0["seconds"])
            })
        }
    }

    /// Candidates for one exact immutable revision, in connector-declared order.
    public func candidates(originRevisionID: OriginRevisionID) throws -> [MediaCandidateSnapshot] {
        try database.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT role, resource_url, media_type_hint, pixel_width, pixel_height, position
                    FROM media_candidate
                    WHERE origin_revision_id = ?
                    ORDER BY position, id
                    """,
                arguments: [originRevisionID.rawValue]
            ).compactMap { MediaCandidateSnapshot($0, of: originRevisionID) }
        }
    }
}

extension MediaCandidateSnapshot {
    init?(_ row: Row, of revision: OriginRevisionID) {
        guard let role = MediaRole(rawValue: row["role"]) else { return nil }
        let position: Int = row["position"]
        self.init(
            originRevisionID: revision, candidateKey: "\(role.rawValue)#\(position)", role: role,
            resourceURL: row["resource_url"], mediaTypeHint: row["media_type_hint"], pixelWidth: row["pixel_width"],
            pixelHeight: row["pixel_height"], position: position
        )
    }

    /// The widest a card draws, in pixels.
    public static let drawnWidth = 1200
    /// The width taken for a picture whose feed does not say it.
    private static let usualWidth = 640

    /// The one picture a story is drawn with. Prefer a full image, then poster, then thumbnail; among those, the
    /// widest up to a card's width. Connector position breaks ties.
    public static func preferredIndex(in candidates: [MediaCandidateSnapshot]) -> Int? {
        candidates.indices
            .filter { PublishedMediaPlacement.isRenderable(candidates[$0].role) }
            .min { candidates[$0].rank < candidates[$1].rank }
    }

    private var rank: (Int, Int, Int) {
        let priority = switch role {
        case .image: 0
        case .poster: 1
        case .thumbnail: 2
        case .waveform: 3
        case .audio, .video: 4
        }
        return (priority, -min(pixelWidth ?? Self.usualWidth, Self.drawnWidth), position)
    }
}
