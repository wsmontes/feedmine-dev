import FeedDomain
@testable import FeedStorage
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

    /// The story itself may be older than the twenty: what counts is what the others show.
    func testOnlyTheTwentyLatestStoriesCount() throws {
        let covered = try stories(3)
        _ = try stories(17, start: 3, sameURL: false)
        XCTAssertEqual(try store.repeatedPictures(among: covered), Set(covered), "all three are among the twenty")
        _ = try stories(1, start: 20, sameURL: false)
        XCTAssertEqual(try store.repeatedPictures(among: covered), [covered[0]], "two others are, for the oldest only")
        _ = try stories(1, start: 21, sameURL: false)
        XCTAssertTrue(try store.repeatedPictures(among: covered).isEmpty)
    }

    /// Everything a feed brings the first time was observed at the same instant.
    func testOneFetchOfAProgramWithOneCover() throws {
        let key = try ensureSource("program")
        let records = try (0..<300).map { i in
            let row = try insertSupplyRow(
                objectKey: "episode-\(i)", sourceIDs: [key], publishedAtClaim: Int64(10_000 - i), observedAt: 20_000,
                mediaRoles: [.image]
            )
            // The covers of before are others: only those of the newest say what the program looks like now.
            try database.write { db in
                try db.execute(sql: "UPDATE media_candidate SET resource_url = ? WHERE origin_record_id = ?",
                               arguments: [i < 100 ? "https://example.test/art" : "https://example.test/\(i)", row.recordID])
            }
            return try OriginRecordID(row.recordID)
        }
        XCTAssertEqual(try store.repeatedPictures(among: [records[0]]), [records[0]])
        XCTAssertEqual(try store.repeatedPictures(among: records), Set(records[..<100]))
    }

    /// Without a date of their own, those of one fetch come in the order the feed gave them.
    func testStoriesObservedTogetherCountInTheOrderOfTheFeed() throws {
        let key = try ensureSource("undated")
        let records = try (0..<60).map { i in
            let row = try insertSupplyRow(objectKey: "u-\(i)", sourceIDs: [key], observedAt: 5, mediaRoles: [.image])
            if i < 3 {
                try database.write { db in
                    try db.execute(sql: "UPDATE media_candidate SET resource_url = 'https://example.test/art' WHERE origin_record_id = ?",
                                   arguments: [row.recordID])
                }
            }
            return try OriginRecordID(row.recordID)
        }
        XCTAssertEqual(try store.repeatedPictures(among: records), Set(records[..<3]))
    }

    /// A program's mark beside each photo is not the picture the story is drawn with.
    func testOnlyThePictureTheStoryIsDrawnWithCounts() throws {
        let key = try ensureSource("site")
        let records = try (0..<4).map { i in
            let row = try insertSupplyRow(
                objectKey: "s-\(i)", sourceIDs: [key], observedAt: Int64(i), mediaRoles: [.thumbnail, .image]
            )
            try database.write { db in
                try db.execute(sql: """
                    UPDATE media_candidate SET resource_url = 'https://example.test/mark'
                    WHERE origin_record_id = ? AND role = 'thumbnail'
                    """, arguments: [row.recordID])
            }
            return try OriginRecordID(row.recordID)
        }
        XCTAssertTrue(try store.repeatedPictures(among: records).isEmpty)
        // Of two sizes the wider one is drawn.
        try database.write { db in
            try db.execute(sql: "UPDATE media_candidate SET role = 'image', position = 5, pixel_width = 900 WHERE role = 'thumbnail'")
        }
        XCTAssertEqual(try store.repeatedPictures(among: records), Set(records))
    }

    func testRepeatedCoversAreFoundThroughIndexes() throws {
        let plan = try database.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + PictureFactsStore.latestPicturesSQL(count: 2), arguments: [1, 2, 1, 2]
            ).map { $0["detail"] as String }
        }
        for table in ["source_membership", "selection_supply", "s", "sm", "m", "p", "a"] {
            XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN \(table)") && !$0.contains("INDEX") }, "\(plan)")
        }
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
        try database.write { try $0.execute(sql: "UPDATE picture_facts SET version = 1") }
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
