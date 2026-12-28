import FeedDomain
import FeedStorage
import Foundation
import GRDB
import XCTest

final class PictureFactsStoreTests: RuntimeV2TestCase {
    private var store: PictureFactsStore { PictureFactsStore(database: database) }
    private let digest = String(repeating: "a", count: 64)

    private func stories(_ count: Int, source: String = "first", start: Int = 0, sameURL: Bool = true) throws -> [OriginRecordID] {
        let key = try ensureSource(source)
        return try (start..<(start + count)).map { i in
            let row = try insertSupplyRow(
                objectKey: "\(source)-\(i)", sourceIDs: [key], observedAt: Int64(i), mediaRoles: [.image]
            )
            if sameURL {
                try database.write { db in
                    try db.execute(sql: "UPDATE media_candidate SET resource_url = 'https://example.test/art' WHERE origin_record_id = ?",
                                   arguments: [row.recordID])
                }
            }
            return try OriginRecordID(row.recordID)
        }
    }

    func testACoverInThreeStoriesIsRepeated() throws {
        let records = try stories(3)
        XCTAssertEqual(try store.repeatedPictures(among: [records[1]]), [records[1]])
        XCTAssertEqual(try store.repeatedPictures(among: records), Set(records))
    }

    func testTwoStoriesAreNotEnough() throws {
        let records = try stories(2) + stories(1, source: "other")
        XCTAssertTrue(try store.repeatedPictures(among: records).isEmpty)
    }

    func testOnlyTheTwentyLatestStoriesCount() throws {
        let records = try stories(3)
        _ = try stories(18, start: 3, sameURL: false)
        XCTAssertTrue(try store.repeatedPictures(among: records).isEmpty)
    }

    func testDifferentURLsWithEqualBytes() throws {
        let records = try stories(3, sameURL: false)
        let digest = digest
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO asset_version (content_digest, byte_count, mime_type, recipe_version, storage_class,
                    durability_state, created_at_ms) VALUES (?, 10, 'image/png', 1, 'cached', 'missing', 1)
                """, arguments: [digest])
            try db.execute(sql: """
                INSERT INTO media_preparation (origin_revision_id, candidate_key, role, state, asset_version_id,
                    decision_revision, updated_at_ms)
                SELECT origin_revision_id, 'image#0', 'image', 'prepared', ?, 1, 1 FROM media_candidate
                """, arguments: [db.lastInsertedRowID])
        }
        XCTAssertEqual(try store.repeatedPictures(among: records), Set(records))
    }

    func testOnlyCurrentFactsAreReturned() throws {
        let a = PictureFacts(width: 1200, height: 630, labels: ["cat"])
        try store.save(a, digest: digest)
        XCTAssertEqual(try store.facts(for: [digest, digest, "missing"]), [digest: a])
        try database.write { try $0.execute(sql: "UPDATE picture_facts SET version = 0") }
        XCTAssertTrue(try store.facts(for: [digest]).isEmpty)
        try store.save(a, digest: digest)
        XCTAssertEqual(try store.facts(for: [digest]), [digest: a])
    }

    func testUpgradeFromV10KeepsStories() throws {
        let db = try DatabaseQueue()
        try RuntimeMigrations.through("v10_published_lane").migrate(db)
        try db.write { try $0.execute(sql: """
            INSERT INTO source (editorial_key,canonicalization_version,display_title,created_at)
            VALUES ('source',1,'News',1)
            """) }
        try RuntimeMigrations.current.migrate(db)
        try db.read {
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT display_title FROM source"), "News")
            XCTAssertTrue(try $0.tableExists("picture_facts"))
        }
    }
}
