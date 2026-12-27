import Foundation
import GRDB

enum CatalogCompilationInput: Sendable {
    case occurrences([CatalogSourceOccurrence])
    case opmlRoot(URL)
    case legacySources([FeedSource])

    func forEachBatch(_ body: ([CatalogSourceOccurrence]) throws -> Void) throws {
        switch self {
        case .occurrences(let occurrences):
            try body(occurrences)
        case .opmlRoot(let rootURL):
            try OPMLCatalogScanner(rootURL: rootURL).forEachFile(body)
        case .legacySources(let sources):
            try body(sources.enumerated().map { index, source in
                CatalogSourceOccurrence.legacySource(source, sortOrder: index)
            })
        }
    }
}

struct SQLiteCatalogCompiler: CatalogCompiler {
    let input: CatalogCompilationInput
    let databaseURL: URL

    init(input: CatalogCompilationInput, databaseURL: URL) {
        self.input = input
        self.databaseURL = databaseURL
    }

    func compileFull() async throws -> CatalogCompileReport {
        try await compile()
    }

    func compileIncremental(changes: [CatalogFileChange]) async throws -> CatalogCompileReport {
        guard case .opmlRoot(let rootURL) = input, FileManager.default.fileExists(atPath: databaseURL.path) else {
            return try await compileFull()
        }
        let started = Date()
        do {
            let dbQueue = try DatabaseQueue(path: databaseURL.path)
            try await dbQueue.write { db in
                try Self.apply(changes, from: OPMLCatalogScanner(rootURL: rootURL), db: db)
            }
            try dbQueue.close()
        } catch is NeedsFullCompile {
            // Nothing was written: the transaction went with the error.
            return try await compileFull()
        }
        return try await SQLiteCatalogRepository(databaseURL: databaseURL).compileReport(
            mode: .incremental,
            changedFileCount: changes.filter { $0.change != .deleted }.count,
            deletedFileCount: changes.filter { $0.change == .deleted }.count,
            elapsed: Date().timeIntervalSince(started)
        )
    }

    /// What a changed file says depends on files that did not change, so its rows cannot be replaced on their own.
    private struct NeedsFullCompile: Error {}

    /// Takes out what the changed files had put in the database and puts in what they say now.
    ///
    /// A source or a topic belongs to the first file that names it. Replacing one file's rows is therefore right
    /// only while no other file names the same sources or the same topics, folders apart. That is how the catalogue
    /// is published; anything else is compiled whole.
    private static func apply(_ changes: [CatalogFileChange], from scanner: OPMLCatalogScanner, db: Database) throws {
        let present = Set(try db.columns(in: "catalog_source").map(\.name))
        for column in ["contact_email", "contact_name", "contact_source", "contact_type"] where !present.contains(column) {
            try db.execute(sql: "ALTER TABLE catalog_source ADD COLUMN \(column) TEXT")
        }
        if try !hasTopics(db) { try addTopics(from: scanner, db: db) }

        var parents: [Int64: Int64] = [:]
        var nodes: [Int64: (key: String, name: String, kind: Int, language: String?, sourceCount: Int)] = [:]
        let nodeRows = try Row.fetchCursor(db, sql: "SELECT id, key, name, kind, language, source_count, parent_id FROM catalog_node")
        while let row = try nodeRows.next() {
            let id: Int64 = row[0]
            nodes[id] = (row[1], row[2], row[3], row[4], row[5])
            parents[id] = row[6] as Int64?
        }
        func chain(from node: Int64) -> [Int64] {
            var chain = [node]
            while let parent = parents[chain[chain.count - 1]] { chain.append(parent) }
            return chain
        }

        // Out with the old.
        var sourceIDs: Set<Int64> = []
        var sourcesByNode: [Int64: Set<Int64>] = [:]
        var ownNodes: Set<Int64> = []
        for path in Set(changes.map(\.relativePath)) {
            let folderDepth = path.split(separator: "/").count - 1
            let rows = try Row.fetchCursor(
                db, sql: "SELECT source_id, node_id FROM catalog_placement WHERE opml_file = ?", arguments: [path]
            )
            while let row = try rows.next() {
                let source: Int64 = row[0]
                sourceIDs.insert(source)
                let chain = chain(from: row[1])
                for (index, node) in chain.enumerated() {
                    sourcesByNode[node, default: []].insert(source)
                    // The root is the last of the chain and the folders come right before it.
                    if chain.count - 1 - index > folderDepth { ownNodes.insert(node) }
                }
            }
            try db.execute(sql: "DELETE FROM catalog_placement WHERE opml_file = ?", arguments: [path])
        }
        for source in sourceIDs {
            try requireUnplaced(source, db: db)
            try db.cachedStatement(sql: "DELETE FROM catalog_source_fts WHERE rowid = ?").execute(arguments: [source])
            try db.cachedStatement(sql: "DELETE FROM catalog_source WHERE id = ?").execute(arguments: [source])
        }
        var touched: Set<Int64> = Set(sourcesByNode.keys)
        for (node, sources) in sourcesByNode {
            nodes[node]?.sourceCount -= sources.count
            if ownNodes.contains(node), nodes[node]?.sourceCount != 0 { throw NeedsFullCompile() }
        }
        // Children first: a key is longer than the key of the topic it is in.
        let emptied = touched.filter { nodes[$0]?.sourceCount == 0 && $0 != Int64(CatalogNodeID.root.rawValue) }
        for node in emptied.sorted(by: { nodes[$0]!.key.utf8.count > nodes[$1]!.key.utf8.count }) {
            try db.cachedStatement(sql: "DELETE FROM catalog_node WHERE id = ?").execute(arguments: [node])
            nodes[node] = nil
            parents[node] = nil
        }

        // The files keep their order, which every row carries.
        let paths = try scanner.relativePaths()
        let fileIndexes = Dictionary(uniqueKeysWithValues: paths.enumerated().map { ($1, $0) })
        for row in try Row.fetchAll(db, sql: "SELECT opml_file, MIN(sort_order) FROM catalog_placement GROUP BY opml_file") {
            let path: String = row[0]
            let first: Int = row[1]
            guard let index = fileIndexes[path] else { throw NeedsFullCompile() }
            let shift = (index - first / OPMLCatalogScanner.rowsPerFile) * OPMLCatalogScanner.rowsPerFile
            guard shift != 0 else { continue }
            try db.execute(
                sql: "UPDATE catalog_placement SET sort_order = sort_order + ? WHERE opml_file = ?", arguments: [shift, path]
            )
        }

        try db.execute(sql: "UPDATE catalog_metadata SET value = ? WHERE key = 'file_count'", arguments: ["\(paths.count)"])

        // In with the new.
        sourceIDs = []
        sourcesByNode = [:]
        var keys: [SourceID: SourceKey] = [:]
        var nodeKeys: [CatalogNodeID: NodeKey] = [:]
        for path in Set(changes.filter { $0.change != .deleted }.map(\.relativePath)).sorted() {
            guard let index = fileIndexes[path] else { throw NeedsFullCompile() }
            let occurrences = try scanner.occurrences(inFile: path, at: index).filter { !$0.nodePath.isEmpty }
            var id = try placementIDs(count: occurrences.count, fileIndex: index, db: db)
            for occurrence in occurrences {
                let sourceKey = CatalogIdentity.sourceKey(for: occurrence.declaredURL)
                let sourceID = CatalogIdentity.sourceID(for: sourceKey)
                let source = Int64(sourceID.rawValue)
                try register(id: sourceID, key: sourceKey, in: &keys)
                if sourceIDs.insert(source).inserted {
                    guard try !exists(source, db: db) else { throw NeedsFullCompile() }
                    try insertSource(occurrence, id: sourceID, key: sourceKey, db: db)
                }

                var parentID = CatalogNodeID.root
                var pathComponents: [String] = []
                sourcesByNode[Int64(parentID.rawValue), default: []].insert(source)
                for inputNode in occurrence.nodePath {
                    pathComponents.append(inputNode.keyComponent)
                    let nodeKey = CatalogIdentity.nodeKey(pathComponents: pathComponents)
                    let nodeID = CatalogIdentity.nodeID(for: nodeKey)
                    let node = Int64(nodeID.rawValue)
                    if let known = nodes[node] {
                        if known.key != nodeKey.rawValue { throw NeedsFullCompile() }
                        // Named by this change, the first name stands. Named by another file, both must agree.
                        if nodeKeys[nodeID] == nil, known.name != inputNode.name || known.kind != inputNode.kind.rawValue
                            || known.language != inputNode.language { throw NeedsFullCompile() }
                    } else {
                        try insertNode(CompiledNode(
                            id: nodeID, key: nodeKey, parentID: parentID,
                            name: inputNode.name, kind: inputNode.kind, language: inputNode.language
                        ), db: db)
                        nodes[node] = (nodeKey.rawValue, inputNode.name, inputNode.kind.rawValue, inputNode.language, 0)
                        parents[node] = Int64(parentID.rawValue)
                        nodeKeys[nodeID] = nodeKey
                    }
                    parentID = nodeID
                    sourcesByNode[node, default: []].insert(source)
                }
                try insertPlacement(occurrence, id: id, sourceID: sourceID, nodeID: parentID, db: db)
                id += 1
            }
        }

        touched.formUnion(sourcesByNode.keys)
        for node in touched {
            guard var count = nodes[node]?.sourceCount else { continue }
            count += sourcesByNode[node]?.count ?? 0
            try db.cachedStatement(sql: """
                UPDATE catalog_node SET source_count = ?,
                    child_count = (SELECT COUNT(*) FROM catalog_node child WHERE child.parent_id = catalog_node.id)
                WHERE id = ?
                """).execute(arguments: [count, node])
        }
        for source in sourceIDs {
            try db.cachedStatement(sql: ftsInsertion + " WHERE s.id = ?").execute(arguments: [source])
        }
        try insertMetadata(
            db: db,
            sourceCount: Int.fetchOne(db, sql: "SELECT COUNT(*) FROM catalog_source") ?? 0,
            nodeCount: nodes.count,
            placementCount: Int.fetchOne(db, sql: "SELECT COUNT(*) FROM catalog_placement") ?? 0
        )
    }

    /// A catalogue built by an earlier version of the app has no column for the topic.
    static func hasTopics(_ db: Database) throws -> Bool {
        try db.columns(in: "catalog_source").contains { $0.name == "topic" }
    }

    /// The same of a file. One that cannot be read is not said to lack them.
    static func lacksTopics(at url: URL) -> Bool {
        var configuration = Configuration()
        configuration.readonly = true
        return (try? DatabaseQueue(path: url.path, configuration: configuration).read { try !hasTopics($0) }) ?? false
    }

    /// Files that did not change say it too, so all of them are read. Nothing else of a source is written again.
    private static func addTopics(from scanner: OPMLCatalogScanner, db: Database) throws {
        try db.execute(sql: "ALTER TABLE catalog_source ADD COLUMN topic TEXT")
        let update = try db.makeStatement(sql: "UPDATE catalog_source SET topic = ? WHERE id = ?")
        var seen: Set<SourceID> = []
        try scanner.forEachFile { occurrences in
            for occurrence in occurrences where !occurrence.nodePath.isEmpty {
                let id = CatalogIdentity.sourceID(for: CatalogIdentity.sourceKey(for: occurrence.declaredURL))
                guard seen.insert(id).inserted, let topic = occurrence.topic else { continue }
                try update.execute(arguments: [topic, Int64(id.rawValue)])
            }
        }
    }

    private static func requireUnplaced(_ source: Int64, db: Database) throws {
        let placed = try Bool.fetchOne(
            db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM catalog_placement WHERE source_id = ?)"), arguments: [source]
        )
        if placed == true { throw NeedsFullCompile() }
    }

    private static func exists(_ source: Int64, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM catalog_source WHERE id = ?)"), arguments: [source]
        ) ?? false
    }

    /// Rows are read back in the order of their ids, so a file's rows need ids between its neighbours'.
    private static func placementIDs(count: Int, fileIndex: Int, db: Database) throws -> Int {
        let start = fileIndex * OPMLCatalogScanner.rowsPerFile
        let before = try Int.fetchOne(
            db, sql: "SELECT MAX(id) FROM catalog_placement WHERE sort_order < ?", arguments: [start]
        ) ?? 0
        let after = try Int.fetchOne(
            db, sql: "SELECT MIN(id) FROM catalog_placement WHERE sort_order >= ?", arguments: [start]
        ) ?? Int.max
        if after - before > count { return before + 1 }
        // No room. Numbering every row by its order leaves room in every file from here on.
        try db.execute(sql: "UPDATE catalog_placement SET id = -1 - sort_order")
        try db.execute(sql: "UPDATE catalog_placement SET id = -id")
        return start + 1
    }

    private func compile() async throws -> CatalogCompileReport {
        let started = Date()
        let tmpURL = databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(databaseURL.lastPathComponent).tmp")

        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: tmpURL)

        let dbQueue = try DatabaseQueue(path: tmpURL.path)
        try await dbQueue.write { [input] db in
            try SQLiteCatalogSchema.create(in: db)
            try Self.writeCatalog(input, db: db)
        }
        try dbQueue.close()

        if FileManager.default.fileExists(atPath: databaseURL.path) {
            _ = try FileManager.default.replaceItemAt(databaseURL, withItemAt: tmpURL)
        } else {
            try FileManager.default.moveItem(at: tmpURL, to: databaseURL)
        }

        let report = try await SQLiteCatalogRepository(databaseURL: databaseURL).compileReport(
            mode: .full,
            changedFileCount: 0,
            deletedFileCount: 0,
            elapsed: Date().timeIntervalSince(started)
        )
        return report
    }

    /// Rows go to the database as they are read. What stays in memory is what the counts and the collision check
    /// need: the identities, not the sources.
    private static func writeCatalog(_ input: CatalogCompilationInput, db: Database) throws {
        let root = CompiledNode(id: .root, key: NodeKey("root"), parentID: nil, name: "Root", kind: .topic, language: nil)
        var sourceKeyByID: [SourceID: SourceKey] = [:]
        var nodeKeyByID: [CatalogNodeID: NodeKey] = [.root: root.key]
        var childCounts: [CatalogNodeID: Int] = [:]
        var nodeSourceSets: [CatalogNodeID: Set<SourceID>] = [:]
        var placementCount = 0
        try insertNode(root, db: db)

        try input.forEachBatch { occurrences in
            for occurrence in occurrences where !occurrence.nodePath.isEmpty {
                let sourceKey = CatalogIdentity.sourceKey(for: occurrence.declaredURL)
                let sourceID = CatalogIdentity.sourceID(for: sourceKey)
                let isNewSource = sourceKeyByID[sourceID] == nil
                try register(id: sourceID, key: sourceKey, in: &sourceKeyByID)
                if isNewSource {
                    try insertSource(occurrence, id: sourceID, key: sourceKey, db: db)
                }

                var parentID = CatalogNodeID.root
                var pathComponents: [String] = []
                nodeSourceSets[.root, default: []].insert(sourceID)
                for inputNode in occurrence.nodePath {
                    pathComponents.append(inputNode.keyComponent)
                    let nodeKey = CatalogIdentity.nodeKey(pathComponents: pathComponents)
                    let nodeID = CatalogIdentity.nodeID(for: nodeKey)
                    let isNewNode = nodeKeyByID[nodeID] == nil
                    try register(id: nodeID, key: nodeKey, in: &nodeKeyByID)
                    if isNewNode {
                        try insertNode(CompiledNode(
                            id: nodeID,
                            key: nodeKey,
                            parentID: parentID,
                            name: inputNode.name,
                            kind: inputNode.kind,
                            language: inputNode.language
                        ), db: db)
                        childCounts[parentID, default: 0] += 1
                    }
                    parentID = nodeID
                    nodeSourceSets[nodeID, default: []].insert(sourceID)
                }

                placementCount += 1
                try insertPlacement(occurrence, id: placementCount, sourceID: sourceID, nodeID: parentID, db: db)
            }
        }

        for nodeID in nodeKeyByID.keys {
            try db.cachedStatement(sql: "UPDATE catalog_node SET source_count = ?, child_count = ? WHERE id = ?")
                .execute(arguments: [nodeSourceSets[nodeID]?.count ?? 0, childCounts[nodeID] ?? 0, Int64(nodeID.rawValue)])
        }
        try insertMetadata(
            db: db, sourceCount: sourceKeyByID.count, nodeCount: nodeKeyByID.count, placementCount: placementCount
        )
        try db.execute(sql: ftsInsertion + " ORDER BY s.id")
    }

    private static func register<Key: RawRepresentable>(
        id: SourceID,
        key: Key,
        in registry: inout [SourceID: Key]
    ) throws where Key.RawValue == String {
        if let existing = registry[id], existing.rawValue != key.rawValue {
            throw FeedEngineError.identityCollision(kind: "source", id: id.rawValue, existingKey: existing.rawValue, newKey: key.rawValue)
        }
        registry[id] = key
    }

    private static func register<Key: RawRepresentable>(
        id: CatalogNodeID,
        key: Key,
        in registry: inout [CatalogNodeID: Key]
    ) throws where Key.RawValue == String {
        if let existing = registry[id], existing.rawValue != key.rawValue {
            throw FeedEngineError.identityCollision(kind: "node", id: id.rawValue, existingKey: existing.rawValue, newKey: key.rawValue)
        }
        registry[id] = key
    }

    private static func insertMetadata(db: Database, sourceCount: Int, nodeCount: Int, placementCount: Int) throws {
        let catalogVersion = Int64((Date().timeIntervalSince1970 * 1_000_000).rounded())
        let values: [(String, String)] = [
            ("schema_version", "2"),
            ("catalog_version", "\(catalogVersion)"),
            ("source_count", "\(sourceCount)"),
            ("node_count", "\(nodeCount)"),
            ("placement_count", "\(placementCount)"),
            ("duplicate_occurrence_count", "\(placementCount - sourceCount)"),
        ]
        for value in values {
            try db.execute(sql: "INSERT OR REPLACE INTO catalog_metadata (key, value) VALUES (?, ?)", arguments: [value.0, value.1])
        }
    }

    private static func insertSource(
        _ source: CatalogSourceOccurrence, id: SourceID, key: SourceKey, db: Database
    ) throws {
        try db.cachedStatement(sql: """
            INSERT INTO catalog_source
                (id, key, title, declared_url, request_url, display_host, media_kind, language,
                 site_url, description, tags, nature, activity, latest_item_at, quality_score, default_enabled,
                 contact_email, contact_name, contact_source, contact_type, topic)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [
                Int64(id.rawValue),
                key.rawValue,
                source.title,
                source.declaredURL,
                source.requestURL,
                CatalogIdentity.displayHost(for: source.declaredURL),
                source.mediaKind.rawValue,
                source.language,
                source.siteURL,
                source.sourceDescription,
                source.tags.joined(separator: ","),
                source.nature,
                source.activity,
                source.latestItemAt,
                source.qualityScore,
                source.defaultEnabled ? 1 : 0,
                source.contactEmail,
                source.contactName,
                source.contactSource,
                source.contactType,
                source.topic,
            ])
    }

    private static func insertNode(_ node: CompiledNode, db: Database) throws {
        try db.cachedStatement(sql: """
            INSERT INTO catalog_node
                (id, key, parent_id, name, kind, language)
            VALUES (?, ?, ?, ?, ?, ?)
            """).execute(arguments: [
                Int64(node.id.rawValue),
                node.key.rawValue,
                node.parentID.map { Int64($0.rawValue) },
                node.name,
                node.kind.rawValue,
                node.language,
            ])
    }

    private static func insertPlacement(
        _ occurrence: CatalogSourceOccurrence, id: Int, sourceID: SourceID, nodeID: CatalogNodeID, db: Database
    ) throws {
        try db.cachedStatement(sql: """
            INSERT INTO catalog_placement
                (id, source_id, node_id, node_name, opml_file, sort_order, title_override, language_override, media_kind_override)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [
                id,
                Int64(sourceID.rawValue),
                Int64(nodeID.rawValue),
                occurrence.nodePath.last?.name ?? "Untitled",
                occurrence.opmlFile,
                occurrence.sortOrder,
                occurrence.titleOverride,
                occurrence.languageOverride,
                occurrence.mediaKindOverride?.rawValue,
            ])
    }

    /// The search index is written from the rows already in the database, by the database. The mark of a picked
    /// source (`Showcase`) is the last tag, and not a subject to be found by.
    private static let ftsInsertion = """
        INSERT INTO catalog_source_fts
            (rowid, title, description, tags, display_host, language, media_kind, path)
        SELECT
            s.id, s.title, COALESCE(s.description, ''), replace(CASE
                WHEN instr(s.tags, 'showcase:') > 0 THEN substr(s.tags, 1, instr(s.tags, 'showcase:') - 1)
                WHEN instr(s.tags, 'gem:') > 0 THEN substr(s.tags, 1, instr(s.tags, 'gem:') - 1)
                ELSE s.tags END, ',', ' '), COALESCE(s.display_host, ''),
            COALESCE(s.language, ''), s.media_kind,
            (SELECT group_concat(path, ' ') FROM (
                SELECT replace(n.key, '/', ' ') AS path
                FROM catalog_placement p JOIN catalog_node n ON n.id = p.node_id
                WHERE p.source_id = s.id
                ORDER BY p.id
            ))
        FROM catalog_source s
        """
}

actor SQLiteCatalogRepository: FeedEngineProtocol, CatalogRepository, CatalogSearch {
    private let dbQueue: DatabaseQueue

    init(databaseURL: URL, readOnly: Bool = false) throws {
        var configuration = Configuration()
        configuration.readonly = readOnly
        self.dbQueue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
    }

    func browseCatalog(query: CatalogBrowseQuery, cursor: CatalogCursor?, limit: Int) async throws -> CatalogPage {
        let pageLimit = FeedEnginePageLimit.bounded(limit)
        return try await dbQueue.read { db in
            let parentID = query.parentID ?? .root
            let catalogVersion = try Self.catalogVersion(db: db)
            try Self.validateCursor(cursor, catalogVersion: catalogVersion)
            let rows = try CatalogBrowseRow.fetchAll(
                db,
                sql: Self.browseSQL(
                    includeSources: query.includeSources,
                    hasCursor: cursor != nil,
                    language: query.language
                ),
                arguments: Self.browseArguments(
                    parentID: parentID,
                    includeSources: query.includeSources,
                    language: query.language,
                    cursor: cursor,
                    limit: pageLimit + 1
                )
            )
            return try Self.page(from: rows, catalogVersion: catalogVersion, limit: pageLimit, db: db)
        }
    }

    func searchCatalog(query: CatalogSearchQuery, cursor: CatalogCursor?, limit: Int) async throws -> CatalogPage {
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return CatalogPage(nodes: [], sources: [], nextCursor: nil, estimatedTotalCount: 0)
        }

        let pageLimit = FeedEnginePageLimit.bounded(limit)
        let match = Self.ftsQuery(for: text)
        return try await dbQueue.read { db in
            let catalogVersion = try Self.catalogVersion(db: db)
            try Self.validateCursor(cursor, catalogVersion: catalogVersion)
            let rows = try CatalogBrowseRow.fetchAll(
                db,
                sql: Self.searchSQL(filters: query.filters, hasCursor: cursor != nil),
                arguments: Self.searchArguments(match: match, filters: query.filters, cursor: cursor, limit: pageLimit + 1)
            )
            return try Self.page(from: rows, catalogVersion: catalogVersion, limit: pageLimit, db: db)
        }
    }

    func loadSourceDetails(sourceID: SourceID) async throws -> SourceDetails {
        try await dbQueue.read { db in
            guard let source = try CatalogSourceRecord.fetchOne(
                db,
                sql: "SELECT * FROM catalog_source WHERE id = ?",
                arguments: [Int64(sourceID.rawValue)]
            ) else {
                throw FeedEngineError.sourceNotFound(sourceID)
            }
            let placements = try SourcePlacementSummary.fetchAll(db, sql: """
                SELECT
                    p.id AS id,
                    p.node_id AS nodeID,
                    n.name AS nodeName,
                    p.opml_file AS opmlFile,
                    p.sort_order AS sortOrder,
                    p.title_override AS titleOverride,
                    p.language_override AS languageOverride,
                    p.media_kind_override AS mediaKindOverride
                FROM catalog_placement p
                JOIN catalog_node n ON n.id = p.node_id
                WHERE p.source_id = ?
                ORDER BY p.opml_file, p.sort_order, p.id
                """, arguments: [Int64(sourceID.rawValue)])
            guard let declaredURL = URL(string: source.declaredURL),
                  let requestURL = URL(string: source.requestURL) else {
                throw FeedEngineError.invalidCatalog("Invalid URL stored for source \(sourceID.rawValue)")
            }
            return SourceDetails(
                id: source.id,
                title: source.title,
                declaredURL: declaredURL,
                requestURL: requestURL,
                mediaKind: source.mediaKind,
                language: source.language,
                siteURL: source.siteURL.flatMap(URL.init(string:)),
                sourceDescription: source.sourceDescription,
                tags: source.tags,
                nature: source.nature,
                activity: source.activity,
                latestItemAt: source.latestItemAt,
                qualityScore: source.qualityScore,
                defaultEnabled: source.defaultEnabled,
                contactEmail: source.contactEmail,
                contactName: source.contactName,
                contactSource: source.contactSource,
                contactType: source.contactType,
                placements: placements
            )
        }
    }

    func loadTimeline(query: ContentQuery, cursor: TimelineCursor?, limit: Int) async throws -> TimelinePage {
        throw FeedEngineError.unsupportedTimelineRepository
    }

    func compileReport(
        mode: CatalogCompileReport.Mode,
        changedFileCount: Int,
        deletedFileCount: Int,
        elapsed: TimeInterval
    ) async throws -> CatalogCompileReport {
        try await dbQueue.read { db in
            let sourceCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM catalog_source") ?? 0
            let nodeCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM catalog_node") ?? 0
            let placementCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM catalog_placement") ?? 0
            let duplicateCount = try Int.fetchOne(db, sql: "SELECT MAX(CAST(value AS INTEGER), 0) FROM catalog_metadata WHERE key = 'duplicate_occurrence_count'") ?? 0
            return CatalogCompileReport(
                mode: mode,
                catalogVersion: try Self.catalogVersion(db: db),
                sourceCount: sourceCount,
                nodeCount: nodeCount,
                placementCount: placementCount,
                aliasCount: 0,
                duplicateOccurrenceCount: duplicateCount,
                invalidSourceCount: 0,
                changedFileCount: changedFileCount,
                deletedFileCount: deletedFileCount,
                failedFileCount: 0,
                elapsed: elapsed
            )
        }
    }

    private static func page(
        from rows: [CatalogBrowseRow],
        catalogVersion: Int64,
        limit: Int,
        db: Database
    ) throws -> CatalogPage {
        let pageRows = Array(rows.prefix(limit))
        let overflow = rows.count > limit ? rows[limit - 1] : nil
        var nodes: [CatalogNodeSummary] = []
        var sources: [SourceSummary] = []

        for row in pageRows {
            switch row.entityType {
            case "node":
                if let node = try CatalogNodeRecord.fetchOne(db, sql: "SELECT * FROM catalog_node WHERE id = ?", arguments: [row.entityID]) {
                    nodes.append(node.summary)
                }
            case "source":
                if let source = try CatalogSourceRecord.fetchOne(db, sql: "SELECT * FROM catalog_source WHERE id = ?", arguments: [row.entityID]) {
                    sources.append(source.summary)
                }
            default:
                break
            }
        }

        let nextCursor = overflow.map {
            CatalogCursor(catalogVersion: catalogVersion, sortKey: $0.sortKey, entityID: UInt32($0.entityID))
        }
        return CatalogPage(nodes: nodes, sources: sources, nextCursor: nextCursor, estimatedTotalCount: nil)
    }

    /// A keyset cursor is only meaningful against the catalog version that produced it.
    ///
    /// A rebuilt catalog can reuse a sort key for a different entity, so a cursor from another
    /// version would make the page silently skip or repeat rows and return a next cursor that hides
    /// the mismatch (``Pagination.swift``): reject it before the query runs.
    private static func validateCursor(_ cursor: CatalogCursor?, catalogVersion: Int64) throws {
        guard let cursor, cursor.catalogVersion != catalogVersion else { return }
        throw FeedEngineError.invalidCatalog(
            "Stale catalog cursor: cursor version \(cursor.catalogVersion), catalog version \(catalogVersion)"
        )
    }

    private static func browseSQL(includeSources: Bool, hasCursor: Bool, language: String?) -> String {
        let cursorClause = hasCursor ? "AND (sort_key > ? OR (sort_key = ? AND entity_id > ?))" : ""
        // Same rule the search path already applies (`searchSQL`): the filter is the source's own
        // language. Nodes are deliberately left unfiltered — they are this level's navigation, and a
        // node whose own language is unknown must stay reachable so its matching children can be
        // opened at all.
        let languageClause = language == nil ? "" : "AND s.language = ?"
        let sourceUnion = includeSources ? """
            UNION ALL
            SELECT DISTINCT
                'source' AS entity_type,
                s.id AS entity_id,
                '1:' || printf('%012d', MIN(p.sort_order)) || ':' || lower(COALESCE(p.title_override, s.title)) AS sort_key
            FROM catalog_placement p
            JOIN catalog_source s ON s.id = p.source_id
            WHERE p.node_id = ?
            \(languageClause)
            GROUP BY s.id
            """ : ""

        return """
            WITH entities AS (
                SELECT
                    'node' AS entity_type,
                    n.id AS entity_id,
                    '0:' || lower(n.key) AS sort_key
                FROM catalog_node n
                WHERE n.parent_id = ?
                \(sourceUnion)
            )
            SELECT entity_type, entity_id, sort_key
            FROM entities
            WHERE 1 = 1 \(cursorClause)
            ORDER BY sort_key, entity_id
            LIMIT ?
            """
    }

    private static func browseArguments(
        parentID: CatalogNodeID,
        includeSources: Bool,
        language: String?,
        cursor: CatalogCursor?,
        limit: Int
    ) -> StatementArguments {
        var args: [any DatabaseValueConvertible] = [Int64(parentID.rawValue)]
        if includeSources {
            args.append(Int64(parentID.rawValue))
            if let language {
                args.append(language)
            }
        }
        if let cursor {
            args.append(cursor.sortKey)
            args.append(cursor.sortKey)
            args.append(Int64(cursor.entityID))
        }
        args.append(limit)
        return StatementArguments(args)
    }

    private static func searchSQL(filters: CatalogSearchFilters, hasCursor: Bool) -> String {
        let cursorClause = hasCursor ? "AND (sort_key > ? OR (sort_key = ? AND s.id > ?))" : ""
        let kindClause = filters.kind == nil ? "" : "AND EXISTS (SELECT 1 FROM catalog_placement p JOIN catalog_node n ON n.id = p.node_id WHERE p.source_id = s.id AND n.kind = ?)"
        let languageClause = filters.language == nil ? "" : "AND s.language = ?"
        let regionClause = filters.region == nil ? "" : "AND EXISTS (SELECT 1 FROM catalog_placement p JOIN catalog_node n ON n.id = p.node_id WHERE p.source_id = s.id AND n.key LIKE ?)"
        return """
            SELECT
                'source' AS entity_type,
                s.id AS entity_id,
                printf('%01d:%03d:%s', CASE WHEN s.default_enabled = 1 THEN 0 ELSE 1 END,
                       100 - COALESCE(s.quality_score, 0), lower(s.title)) AS sort_key
            FROM catalog_source_fts f
            JOIN catalog_source s ON s.id = f.rowid
            WHERE catalog_source_fts MATCH ?
            \(kindClause)
            \(languageClause)
            \(regionClause)
            \(cursorClause)
            ORDER BY sort_key, s.id
            LIMIT ?
            """
    }

    private static func searchArguments(
        match: String,
        filters: CatalogSearchFilters,
        cursor: CatalogCursor?,
        limit: Int
    ) -> StatementArguments {
        var args: [any DatabaseValueConvertible] = [match]
        if let kind = filters.kind {
            args.append(kind.rawValue)
        }
        if let language = filters.language {
            args.append(language)
        }
        if let region = filters.region {
            args.append("\(region)%")
        }
        if let cursor {
            args.append(cursor.sortKey)
            args.append(cursor.sortKey)
            args.append(Int64(cursor.entityID))
        }
        args.append(limit)
        return StatementArguments(args)
    }

    private static func ftsQuery(for text: String) -> String {
        let terms = text
            .split(whereSeparator: \.isWhitespace)
            .map { term in
                "\"\(String(term).replacingOccurrences(of: "\"", with: "\"\""))\""
            }
        return terms.isEmpty ? "\"\"" : terms.joined(separator: " ")
    }

    private static func catalogVersion(db: Database) throws -> Int64 {
        let raw = try String.fetchOne(db, sql: "SELECT value FROM catalog_metadata WHERE key = 'catalog_version'")
        return Int64(raw ?? "0") ?? 0
    }
}

private enum SQLiteCatalogSchema {
    static func create(in db: Database) throws {
        try db.execute(sql: "PRAGMA foreign_keys = ON")
        try db.execute(sql: """
            CREATE TABLE catalog_metadata (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            )
            """)
        try db.execute(sql: """
            CREATE TABLE catalog_node (
                id INTEGER PRIMARY KEY,
                key TEXT NOT NULL UNIQUE,
                parent_id INTEGER REFERENCES catalog_node(id),
                name TEXT NOT NULL,
                kind INTEGER NOT NULL,
                source_count INTEGER NOT NULL DEFAULT 0,
                child_count INTEGER NOT NULL DEFAULT 0,
                language TEXT
            )
            """)
        try db.execute(sql: "CREATE INDEX idx_catalog_node_parent_name ON catalog_node(parent_id, name COLLATE NOCASE, id)")
        try db.execute(sql: """
            CREATE TABLE catalog_source (
                id INTEGER PRIMARY KEY,
                key TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                declared_url TEXT NOT NULL,
                request_url TEXT NOT NULL,
                display_host TEXT,
                media_kind TEXT NOT NULL,
                language TEXT,
                site_url TEXT,
                description TEXT,
                tags TEXT,
                nature TEXT,
                activity TEXT,
                latest_item_at TEXT,
                quality_score INTEGER,
                default_enabled INTEGER NOT NULL DEFAULT 1,
                contact_email TEXT,
                contact_name TEXT,
                contact_source TEXT,
                contact_type TEXT,
                topic TEXT
            )
            """)
        try db.execute(sql: "CREATE INDEX idx_catalog_source_title ON catalog_source(title COLLATE NOCASE, id)")
        try db.execute(sql: """
            CREATE TABLE catalog_placement (
                id INTEGER PRIMARY KEY,
                source_id INTEGER NOT NULL REFERENCES catalog_source(id) ON DELETE CASCADE,
                node_id INTEGER NOT NULL REFERENCES catalog_node(id) ON DELETE CASCADE,
                node_name TEXT NOT NULL,
                opml_file TEXT NOT NULL,
                sort_order INTEGER NOT NULL,
                title_override TEXT,
                language_override TEXT,
                media_kind_override TEXT,
                UNIQUE(source_id, node_id, opml_file, sort_order)
            )
            """)
        try db.execute(sql: "CREATE INDEX idx_catalog_placement_node_order ON catalog_placement(node_id, sort_order, source_id)")
        try db.execute(sql: "CREATE INDEX idx_catalog_placement_source ON catalog_placement(source_id)")
        try db.execute(sql: """
            CREATE VIRTUAL TABLE catalog_source_fts USING fts5(
                title,
                description,
                tags,
                display_host,
                language,
                media_kind,
                path
            )
            """)
    }
}

private struct CompiledNode {
    let id: CatalogNodeID
    let key: NodeKey
    let parentID: CatalogNodeID?
    let name: String
    let kind: CatalogNodeKind
    let language: String?
}

private struct CatalogBrowseRow: FetchableRecord {
    let entityType: String
    let entityID: Int64
    let sortKey: String

    init(row: Row) throws {
        entityType = row["entity_type"]
        entityID = row["entity_id"]
        sortKey = row["sort_key"]
    }
}

private struct CatalogNodeRecord: FetchableRecord {
    let id: CatalogNodeID
    let name: String
    let kind: CatalogNodeKind
    let sourceCount: Int
    let childCount: Int
    let language: String?

    init(row: Row) throws {
        let rawID: Int64 = row["id"]
        let rawKind: Int = row["kind"]
        id = CatalogNodeID(rawValue: UInt32(rawID))
        name = row["name"]
        kind = CatalogNodeKind(rawValue: rawKind) ?? .topic
        sourceCount = row["source_count"]
        childCount = row["child_count"]
        language = row["language"]
    }

    var summary: CatalogNodeSummary {
        CatalogNodeSummary(id: id, name: name, kind: kind, sourceCount: sourceCount, childCount: childCount, language: language)
    }
}

private struct CatalogSourceRecord: FetchableRecord {
    let id: SourceID
    let title: String
    let declaredURL: String
    let requestURL: String
    let displayHost: String?
    let mediaKind: MediaKind
    let language: String?
    let siteURL: String?
    let sourceDescription: String?
    let tags: [String]
    let nature: String?
    let activity: String?
    let latestItemAt: String?
    let qualityScore: Int?
    let defaultEnabled: Bool
    let contactEmail: String?
    let contactName: String?
    let contactSource: String?
    let contactType: String?

    init(row: Row) throws {
        let rawID: Int64 = row["id"]
        id = SourceID(rawValue: UInt32(rawID))
        title = row["title"]
        declaredURL = row["declared_url"]
        requestURL = row["request_url"]
        displayHost = row["display_host"]
        mediaKind = MediaKind(rawValue: row["media_kind"]) ?? .text
        language = row["language"]
        siteURL = row["site_url"]
        sourceDescription = row["description"]
        let rawTags: String? = row["tags"]
        tags = (rawTags ?? "").split(separator: ",").map(String.init)
        nature = row["nature"]
        activity = row["activity"]
        latestItemAt = row["latest_item_at"]
        qualityScore = row["quality_score"]
        let enabled: Int = row["default_enabled"] ?? 1
        defaultEnabled = enabled != 0
        contactEmail = row["contact_email"]
        contactName = row["contact_name"]
        contactSource = row["contact_source"]
        contactType = row["contact_type"]
    }

    var summary: SourceSummary {
        SourceSummary(
            id: id, title: title, displayHost: displayHost, mediaKind: mediaKind,
            language: language, sourceDescription: sourceDescription, tags: tags,
            nature: nature, activity: activity, qualityScore: qualityScore,
            defaultEnabled: defaultEnabled,
            contactEmail: contactEmail,
            contactName: contactName,
            contactSource: contactSource,
            contactType: contactType
        )
    }
}

extension SourcePlacementSummary: FetchableRecord {
    init(row: Row) throws {
        let id: Int64 = row["id"]
        let rawNodeID: Int64 = row["nodeID"]
        let nodeName: String = row["nodeName"]
        let opmlFile: String = row["opmlFile"]
        let sortOrder: Int = row["sortOrder"]
        let titleOverride: String? = row["titleOverride"]
        let languageOverride: String? = row["languageOverride"]
        let mediaKindOverride: MediaKind?
        if let raw: String = row["mediaKindOverride"] {
            mediaKindOverride = MediaKind(rawValue: raw)
        } else {
            mediaKindOverride = nil
        }
        self.init(
            id: id,
            nodeID: CatalogNodeID(rawValue: UInt32(rawNodeID)),
            nodeName: nodeName,
            opmlFile: opmlFile,
            sortOrder: sortOrder,
            titleOverride: titleOverride,
            languageOverride: languageOverride,
            mediaKindOverride: mediaKindOverride
        )
    }
}
