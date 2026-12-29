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

    /// Read already published photos in one pass, without loading their image bytes.
    public func pictures(for revisions: [OriginRevisionID]) throws -> [OriginRevisionID: PictureFacts] {
        guard !revisions.isEmpty else { return [:] }
        let marks = Array(repeating: "?", count: revisions.count).joined(separator: ",")
        return try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.origin_revision_id, f.facts FROM media_preparation m
                JOIN asset_version a ON a.asset_version_id = m.asset_version_id
                JOIN picture_facts f ON f.content_digest = a.content_digest
                WHERE m.state = 'prepared' AND f.version = ? AND m.origin_revision_id IN (\(marks))
                AND m.role IN ('image','poster','thumbnail')
                """, arguments: StatementArguments([PictureFacts.version]) + StatementArguments(revisions.map(\.rawValue)))
            let decoder = JSONDecoder()
            var result: [OriginRevisionID: PictureFacts] = [:]
            for row in rows {
                let json: String = row["facts"]
                result[try OriginRevisionID(row["origin_revision_id"])] = try? decoder.decode(PictureFacts.self, from: Data(json.utf8))
            }
            return result
        }
    }

    /// Count distinct stories, not alternate sizes, revisions or visits to the same episode.
    public func repeatedPictures(among records: [OriginRecordID]) throws -> Set<OriginRecordID> {
        guard !records.isEmpty else { return [] }
        let ids = Set(records.map(\.rawValue))
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                WITH sources AS (
                    SELECT DISTINCT source_id FROM source_membership WHERE origin_record_id IN (\(marks))
                ), recent AS (
                    SELECT sm.source_id, s.origin_record_id, s.origin_revision_id,
                        ROW_NUMBER() OVER (PARTITION BY sm.source_id ORDER BY s.observed_at DESC, s.origin_record_id DESC) AS n
                    FROM sources t JOIN source_membership sm ON sm.source_id = t.source_id
                    JOIN selection_supply s ON s.origin_record_id = sm.origin_record_id
                )
                SELECT r.source_id, r.origin_record_id, m.resource_url, a.content_digest
                FROM recent r JOIN media_candidate m ON m.origin_revision_id = r.origin_revision_id
                LEFT JOIN media_preparation p ON p.origin_revision_id = m.origin_revision_id
                    AND p.role = m.role AND p.candidate_key = m.role || '#' || m.position AND p.state = 'prepared'
                LEFT JOIN asset_version a ON a.asset_version_id = p.asset_version_id
                WHERE r.n <= 20 AND m.role IN ('image','poster','thumbnail')
                """, arguments: StatementArguments(ids))
            var bySource: [Int64: [String: Set<Int64>]] = [:]
            for row in rows {
                let source: Int64 = row["source_id"], record: Int64 = row["origin_record_id"]
                let url: String = row["resource_url"]
                bySource[source, default: [:]]["url:" + url, default: []].insert(record)
                if let digest: String = row["content_digest"] {
                    bySource[source, default: [:]]["digest:" + digest, default: []].insert(record)
                }
            }
            var repeated = Set<Int64>()
            for pictures in bySource.values {
                for group in pictures.values where group.count >= 3 { repeated.formUnion(group) }
            }
            return Set(records.filter { repeated.contains($0.rawValue) })
        }
    }
}
