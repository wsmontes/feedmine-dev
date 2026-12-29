import FeedDomain
import Foundation
import GRDB

/// An analysis is reusable across recipes and sources, but only for the exact same bytes.
public struct PictureFactsStore: Sendable {
    private let database: RuntimeDatabase

    public init(database: RuntimeDatabase) { self.database = database }

    public func save(_ facts: PictureFacts, digest: String) throws {
        let json = String(decoding: try JSONEncoder().encode(facts), as: UTF8.self)
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO picture_facts(content_digest, version, facts) VALUES (?, ?, ?)
                ON CONFLICT(content_digest) DO UPDATE SET version = excluded.version, facts = excluded.facts
                """, arguments: [digest, PictureFacts.version, json])
        }
    }

    public func facts(for digests: [String]) throws -> [String: PictureFacts] {
        guard !digests.isEmpty else { return [:] }
        let ids = Set(digests)
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT content_digest, facts FROM picture_facts
                WHERE version = ? AND content_digest IN (\(marks))
                """, arguments: StatementArguments([PictureFacts.version]) + StatementArguments(ids))
            let decoder = JSONDecoder()
            var result: [String: PictureFacts] = [:]
            for row in rows {
                let json: String = row["facts"]
                // A damaged cache entry should only cost one new reading.
                result[row["content_digest"]] = try? decoder.decode(PictureFacts.self, from: Data(json.utf8))
            }
            return result
        }
    }

    /// Remembers which picture a story is drawn with. Without a digest, that it has none worth showing.
    public func link(_ revision: OriginRevisionID, to digest: String?) throws {
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO story_picture(origin_revision_id, content_digest) VALUES (?, ?)
                ON CONFLICT(origin_revision_id) DO UPDATE SET content_digest = excluded.content_digest
                WHERE content_digest IS NOT excluded.content_digest
                """, arguments: [revision.rawValue, digest])
        }
    }

    /// What is known of the pictures of some stories. One in neither was not measured yet.
    public struct Known: Sendable {
        public var facts: [OriginRevisionID: PictureFacts] = [:]
        /// Their picture is an icon: a card is better without it.
        public var without: Set<OriginRevisionID> = []

        public init() {}
    }

    public func pictures(for revisions: [OriginRevisionID]) throws -> Known {
        guard !revisions.isEmpty else { return Known() }
        return try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.origin_revision_id, p.content_digest, f.facts FROM story_picture p
                LEFT JOIN picture_facts f ON f.content_digest = p.content_digest AND f.version = ?
                WHERE p.origin_revision_id IN (\(databaseQuestionMarks(count: revisions.count)))
                """, arguments: StatementArguments([PictureFacts.version]) + StatementArguments(revisions.map(\.rawValue)))
            let decoder = JSONDecoder()
            return try rows.reduce(into: Known()) { known, row in
                let revision = try OriginRevisionID(row["origin_revision_id"])
                if let json: String = row["facts"] {
                    known.facts[revision] = try? decoder.decode(PictureFacts.self, from: Data(json.utf8))
                } else if (row["content_digest"] as String?) == nil {
                    known.without.insert(revision)
                }
            }
        }
    }

    /// The candidates of the last stories of each source these stories came from, and their own. What one fetch brings
    /// is observed at once, so the date it says comes first, and then the order of the feed.
    static func latestPicturesSQL(count: Int) -> String {
        let marks = databaseQuestionMarks(count: count)
        return """
            WITH members AS (
                SELECT DISTINCT sm.source_id, sm.origin_record_id
                FROM (SELECT DISTINCT source_id FROM source_membership WHERE origin_record_id IN (\(marks))) t
                JOIN source_membership sm ON sm.source_id = t.source_id
            ), recent AS (
                SELECT e.source_id, s.origin_record_id, s.origin_revision_id,
                    ROW_NUMBER() OVER (
                        PARTITION BY e.source_id
                        ORDER BY COALESCE(s.published_at_claim, s.observed_at) DESC, s.origin_record_id
                    ) <= 20 AS is_recent
                FROM members e CROSS JOIN selection_supply s ON s.origin_record_id = e.origin_record_id
            )
            SELECT r.source_id, r.origin_record_id, r.is_recent, m.*, a.content_digest,
                l.content_digest AS linked_digest
            FROM recent r CROSS JOIN media_candidate m ON m.origin_revision_id = r.origin_revision_id
            LEFT JOIN media_preparation p ON p.origin_revision_id = m.origin_revision_id
                AND p.role = m.role AND p.candidate_key = m.role || '#' || m.position AND p.state = 'prepared'
            LEFT JOIN asset_version a ON a.asset_version_id = p.asset_version_id
            LEFT JOIN story_picture l ON l.origin_revision_id = r.origin_revision_id
            WHERE r.is_recent OR r.origin_record_id IN (\(marks))
            ORDER BY m.position, m.id
            """
    }

    /// The stories whose picture is also that of two others among the latest of their source.
    public func repeatedPictures(among records: [OriginRecordID]) throws -> Set<OriginRecordID> {
        guard !records.isEmpty else { return [] }
        struct Story: Hashable {
            let source: Int64
            let record: Int64
        }
        struct Pictures {
            var isRecent = false
            var candidates: [MediaCandidateSnapshot] = []
            var digests: [String: String] = [:]
            /// The bytes of the one it is drawn with, read before it was published.
            var read: String?

            /// The one it is drawn with, by its address and, when it was read, by its bytes: a cover may be served
            /// under several addresses.
            var names: [String] {
                guard let index = MediaCandidateSnapshot.preferredIndex(in: candidates) else { return [] }
                let drawn = candidates[index]
                return ["url:" + drawn.resourceURL] + [digests[drawn.candidateKey], read].compactMap { $0.map { "digest:" + $0 } }
            }
        }
        let ids = Array(Set(records.map(\.rawValue)))
        return try database.read { db in
            var stories: [Story: Pictures] = [:]
            for row in try Row.fetchAll(
                db, sql: Self.latestPicturesSQL(count: ids.count), arguments: StatementArguments(ids + ids)
            ) {
                guard let candidate = MediaCandidateSnapshot(row, of: try OriginRevisionID(row["origin_revision_id"]))
                else { continue }
                let story = Story(source: row["source_id"], record: row["origin_record_id"])
                stories[story, default: Pictures()].isRecent = row["is_recent"]
                stories[story]?.candidates.append(candidate)
                stories[story]?.read = row["linked_digest"]
                if let digest: String = row["content_digest"] { stories[story]?.digests[candidate.candidateKey] = digest }
            }
            struct Name: Hashable {
                let source: Int64
                let name: String
            }
            let shown = stories.mapValues(\.names)
            var showing: [Name: Set<Int64>] = [:]
            for (story, names) in shown where stories[story]?.isRecent == true {
                for name in names { showing[Name(source: story.source, name: name), default: []].insert(story.record) }
            }
            let asked = Set(ids)
            return try shown.reduce(into: []) { repeated, entry in
                let (story, names) = entry
                guard asked.contains(story.record) else { return }
                let others = names.reduce(into: Set<Int64>()) {
                    $0.formUnion(showing[Name(source: story.source, name: $1)] ?? [])
                }.subtracting([story.record])
                if others.count >= 2 { repeated.insert(try OriginRecordID(story.record)) }
            }
        }
    }
}
