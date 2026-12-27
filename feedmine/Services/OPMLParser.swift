import FeedDomain
import Foundation
import GRDB

struct OPMLParser {
    /// The sources of the active catalogue. Its database already holds them, whether it came with the app or from a
    /// later synchronization; the OPML files are read only when it cannot be.
    static func parseAll() async -> OPMLParseResult {
        // What earlier versions kept to avoid reading the files again: about 35 MB the reader gets back.
        Task.detached(priority: .background) {
            guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            for name in ["opml-parse-cache.plist", "taxonomy_cache.json"] {
                try? FileManager.default.removeItem(at: caches.appendingPathComponent(name))
            }
        }
        if let url = CatalogRuntime.activeCatalogURL() {
            let endMetric = FeedMetrics.beginInterval("Catalog.read")
            defer { endMetric() }
            do {
                return try loadCatalog(at: url)
            } catch {
                Log.feed.error("Catalogue database unreadable, reading the OPML files: \(error)")
            }
        }
        return await fullParse(feedsURL: CatalogRuntime.activeFeedsURL())
    }

    /// Reads a compiled catalogue. Sources come in the order of the files, and the first place that lists one owns it,
    /// exactly as `fullParse` does.
    static func loadCatalog(at url: URL) throws -> OPMLParseResult {
        var configuration = Configuration()
        configuration.readonly = true
        return try DatabaseQueue(path: url.path, configuration: configuration).read { db in
            struct Placement {
                let region: String
                let category: String
                let title: String?
                let language: String?
                let kind: String?
            }
            var order: [Int64] = []
            var owners: [Int64: Placement] = [:]
            var countries: [Int64: Set<String>] = [:]
            var regions: [String: String] = [:]
            var categories: [String: String] = [:]
            var placementCount = 0
            let placements = try Row.fetchCursor(db, sql: """
                SELECT source_id, opml_file, node_name, title_override, language_override, media_kind_override
                FROM catalog_placement ORDER BY id
                """)
            while let row = try placements.next() {
                placementCount += 1
                let id: Int64 = row[0]
                let file: String = row[1]
                let region: String
                if let known = regions[file] {
                    region = known
                } else {
                    let fileURL = URL(fileURLWithPath: "/Feeds/" + file)
                    region = Self.region(for: fileURL, fileName: fileURL.deletingPathExtension().lastPathComponent)
                    regions[file] = region
                }
                if let owner = owners[id] {
                    for place in [owner.region, region] where place.hasPrefix("countries/") {
                        countries[id, default: []].insert(place.split(separator: "/").prefix(2).joined(separator: "/"))
                    }
                    continue
                }
                let name: String = row[2]
                let category = categories[name] ?? name
                categories[name] = category
                owners[id] = Placement(region: region, category: category, title: row[3], language: row[4], kind: row[5])
                order.append(id)
            }

            var sources: [Int64: FeedSource] = [:]
            sources.reserveCapacity(order.count)
            var shared: Set<String> = []
            var topics: [String: String] = [:]
            // The contact columns are newer than the first catalogues, and the topic newer still.
            let columns = Set(try db.columns(in: "catalog_source").map(\.name))
            let contacts = ["contact_email", "contact_name", "contact_source", "contact_type"]
                .map { columns.contains($0) ? $0 : "NULL" }.joined(separator: ", ")
            let topicColumn = try SQLiteCatalogCompiler.hasTopics(db) ? "topic" : "NULL"
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, key, title, declared_url, media_kind, language, description, tags, nature, activity,
                       quality_score, default_enabled, \(contacts), site_url, \(topicColumn)
                FROM catalog_source
                """)
            while let row = try rows.next() {
                let id: Int64 = row[0]
                guard let place = owners[id] else { continue }
                let key: String = row[1]
                let language: String? = place.language ?? row[5]
                let tags: String? = row[7]
                let path: String? = row[17]
                let topic = path.map { path in
                    if let known = topics[path] { return known }
                    let topic = Self.topic(atPath: path)
                    topics[path] = topic
                    return topic
                }
                let source = FeedSource(
                    title: (place.title ?? row[2]).trimmingPrefix("\u{FEFF}").description,
                    url: row[3],
                    category: place.category,
                    region: place.region,
                    mediaKind: MediaKind(rawValue: place.kind ?? row[4]) ?? .text,
                    language: language == "und" ? nil : language,
                    sourceDescription: row[6],
                    tags: tags.map(Self.tags) ?? [],
                    nature: row[8],
                    activity: row[9],
                    qualityScore: row[10],
                    defaultEnabled: row[11],
                    contactEmail: row[12],
                    contactName: row[13],
                    contactSource: row[14],
                    contactType: row[15],
                    siteURL: row[16],
                    topic: topic,
                    // Catalogues built before the port rule was the same on both sides kept the default port here.
                    id: key.contains(":443") || key.contains(":80") ? nil : key
                )
                sources[id] = source
                if let listed = countries[id], listed.count > 1 { shared.insert(source.id) }
            }
            guard !sources.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            func counted(_ key: String) throws -> Int? {
                try String.fetchOne(db, sql: "SELECT value FROM catalog_metadata WHERE key = ?", arguments: [key]).flatMap { Int($0) }
            }
            return OPMLParseResult(
                sources: order.compactMap { sources[$0] },
                sharedCountrySourceURLs: shared,
                fileCount: try counted("file_count") ?? regions.count,
                failedFileCount: try counted("failed_file_count") ?? 0,
                invalidSourceCount: try counted("invalid_source_count") ?? 0,
                duplicateSourceCount: placementCount - sources.count
            )
        }
    }

    /// The tags of an outline, written as one comma-separated text.
    static func tags(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// What a recipe may ask for, from the schema the app carries. Read once.
    static let recipeVocabulary: RecipeVocabulary? = {
        guard let url = Bundle.main.url(forResource: "recipe-1.schema", withExtension: "json"),
              let schema = try? Data(contentsOf: url) else { return nil }
        return try? RecipeVocabulary(schema: schema)
    }()

    /// The topic of an outline, as the recipe's schema writes it.
    static func topicSlug(_ topic: String?, _ subtopic: String?) -> String? {
        topicPath(topic, subtopic).map(Self.topic(atPath:))
    }

    /// The same, before the schema is asked. The catalogue's database keeps this one (scripts/build_catalog.py writes
    /// it too), so that a new schema needs no new catalogue.
    static func topicPath(_ topic: String?, _ subtopic: String?) -> String? {
        guard let topic = slug(topic) else { return nil }
        guard let subtopic = slug(subtopic) else { return topic }
        return topic + "/" + subtopic
    }

    /// The schema leaves out the subtopic of a topic that has only one, and cannot know one that came after it.
    static func topic(atPath path: String) -> String {
        guard let recipeVocabulary, !recipeVocabulary.accepts(path, for: .topic) else { return path }
        return path.split(separator: "/").first.map(String.init) ?? path
    }

    /// By the rule of scripts/recipe_schema.py: lower case, and one hyphen for whatever is not a-z or 0-9.
    private static func slug(_ name: String?) -> String? {
        guard let name else { return nil }
        let words = name.lowercased().utf8.split { !(97...122).contains($0) && !(48...57).contains($0) }
        return words.isEmpty ? nil : words.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "-")
    }

    /// Reads every OPML file under a folder.
    static func fullParse(feedsURL: URL?) async -> OPMLParseResult {
        // Bundle.urls(...) does not recurse, so we walk Feeds/ manually to reach Feeds/countries/{c}/… feeds.
        let endFullParseMetric = FeedMetrics.beginInterval("OPML.fullParse")
        defer { endFullParseMetric() }
        var opmlFiles: [URL] = []
        if let feedsURL,
           let enumerator = FileManager.default.enumerator(at: feedsURL, includingPropertiesForKeys: nil) {
            while let fileURL = enumerator.nextObject() as? URL {
                if fileURL.pathExtension == "opml" {
                    opmlFiles.append(fileURL)
                }
            }
        }

        // Sort files for a STABLE, deterministic parse order. Dedup keeps the
        // first occurrence of a duplicated feed URL, so ordering decides which
        // region/category owns it — that ownership must not change across
        // launches. (Randomizing fetch order, if wanted, belongs in the
        // scheduler, not here where it corrupts canonical source metadata.)
        opmlFiles.sort { $0.path < $1.path }

        guard !opmlFiles.isEmpty else {
            return OPMLParseResult(
                sources: [],
                sharedCountrySourceURLs: [],
                fileCount: 0,
                failedFileCount: 0,
                invalidSourceCount: 0,
                duplicateSourceCount: 0
            )
        }

        // Parse concurrently but BOUNDED to ~core count in flight. Each parseFile
        // does synchronous blocking I/O (Data(contentsOf:) + XMLParser); spawning
        // one task per file (~1900) would over-subscribe the cooperative thread
        // pool and open ~1900 descriptors at once. A sliding window keeps at most
        // `maxConcurrency` tasks live while still collating results by original
        // index, so dedup ownership stays byte-identical to a serial parse.
        // Honors cancellation: if the parent task is cancelled mid-parse we stop
        // adding work.
        var perFile = [(sources: [FeedSource], invalids: Int, failed: Bool)?](
            repeating: nil, count: opmlFiles.count
        )
        let maxConcurrency = max(2, ProcessInfo.processInfo.activeProcessorCount)
        await withTaskGroup(of: (index: Int, sources: [FeedSource], invalids: Int, failed: Bool).self) { group in
            var submitted = 0
            let seed = min(maxConcurrency, opmlFiles.count)
            while submitted < seed {
                let idx = submitted, url = opmlFiles[idx]
                group.addTask { Self.parseOne(idx, url) }
                submitted += 1
            }
            while let result = await group.next() {
                perFile[result.index] = (result.sources, result.invalids, result.failed)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if submitted < opmlFiles.count {
                    let idx = submitted, url = opmlFiles[idx]
                    group.addTask { Self.parseOne(idx, url) }
                    submitted += 1
                }
            }
        }

        // Flatten in the deterministic file-sorted order.
        var allSources: [FeedSource] = []
        var failedFileCount = 0
        var invalidSourceCount = 0
        for entry in perFile {
            guard let entry else { continue }
            allSources.append(contentsOf: entry.sources)
            invalidSourceCount += entry.invalids
            if entry.failed { failedFileCount += 1 }
        }

        let sharedCountrySourceURLs = sharedCountrySourceURLs(in: allSources)
        let deduped = deduplicateSources(allSources)
        let duplicateSourceCount = allSources.count - deduped.count

        let result = OPMLParseResult(
            sources: deduped,
            sharedCountrySourceURLs: sharedCountrySourceURLs,
            fileCount: opmlFiles.count,
            failedFileCount: failedFileCount,
            invalidSourceCount: invalidSourceCount,
            duplicateSourceCount: duplicateSourceCount
        )
        FeedMetrics.event(
            "OPML.parseCounts",
            "files=\(opmlFiles.count) sources=\(deduped.count) duplicates=\(duplicateSourceCount) invalid=\(invalidSourceCount)"
        )
        return result
    }

    /// Parse a single OPML file into sources, tagged with its derived region.
    /// Pure and Sendable — safe to run as a concurrent child task.
    private static func parseOne(_ index: Int, _ fileURL: URL) -> (index: Int, sources: [FeedSource], invalids: Int, failed: Bool) {
        let fileName = fileURL.deletingPathExtension().lastPathComponent
        let region = region(for: fileURL, fileName: fileName)
        do {
            let kind = mediaKind(for: fileName)
            let (sources, invalids) = try parseFile(
                url: fileURL,
                fallbackCategory: fileName.capitalized,
                region: region,
                mediaKind: kind
            )
            return (index, sources, invalids, false)
        } catch {
            Log.feed.error("Failed to parse \(fileURL.lastPathComponent): \(error)")
            return (index, [], 0, true)
        }
    }

    // MARK: - Private

    /// Encode a file's region from its path/name:
    /// - "global" for root/category feeds (flat, no parent directory)
    /// - "countries/{country}" for a country-level feed (e.g. brazil.opml in brazil/)
    /// - "countries/{country}/{region}" for a sub-region feed (e.g. brazil-acre.opml)
    /// - "topic/{group}" for a feed in a topic subdirectory (e.g. Sports/soccer.opml)
    /// - "topic/{group}/{subgroup}" for nested topic subdirectories
    private static func region(for fileURL: URL, fileName: String) -> String {
        let components = fileURL.pathComponents
        // Check for countries/ first (existing behavior preserved)
        if let countriesIdx = components.lastIndex(where: { orderedPathName($0) == "countries" }),
           countriesIdx + 1 < components.count {
            let countryDir = components[countriesIdx + 1]
            if fileName == countryDir {
                return "countries/\(countryDir)"
            }
            if fileName.hasPrefix("\(countryDir)-") {
                let regionSlug = String(fileName.dropFirst(countryDir.count + 1))
                return "countries/\(countryDir)/\(regionSlug)"
            }
            return "countries/\(countryDir)"
        }
        // Check if file is inside a subdirectory of Feeds/ (excluding languages/)
        if let feedsIdx = components.lastIndex(of: "Feeds"),
           feedsIdx + 2 < components.count {
            let relative = Array(components[(feedsIdx + 1)...])
            // Skip languages/ — those are language variants of global topics
            if relative.first == "languages" { return "global" }
            // Skip countries/ (handled above)
            if relative.first == "countries" { return "global" }
            // Encode the directory path as a topic region
            if relative.count >= 2 {
                let dirPath = relative.dropLast().joined(separator: "/")
                return "topic/\(dirPath)"
            }
        }
        return "global"
    }

    /// Numeric path prefixes express editorial menu order and are not part of
    /// the semantic folder name (`90_countries` is the Countries branch).
    private static func orderedPathName(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: #"^\d+[ _-]+"#,
            with: "",
            options: .regularExpression
        )
    }

    /// Extract <language> from the OPML <head> section by scanning the raw XML.
    private static func extractLanguage(from data: Data) -> String? {
        // Quick scan — look for <language>en</language> in the first 2KB
        let head = String(data: data.prefix(2048), encoding: .utf8) ?? ""
        guard let range = head.range(of: "<language>"),
              let endRange = head.range(of: "</language>", range: range.upperBound..<head.endIndex) else {
            return nil
        }
        let lang = String(head[range.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return lang.isEmpty ? nil : lang
    }

    private static func parseFile(url: URL, fallbackCategory: String, region: String, mediaKind: MediaKind = .text) throws -> (sources: [FeedSource], invalidCount: Int) {
        let data = try Data(contentsOf: url)
        let fileLanguage = extractLanguage(from: data)
        let parser = XMLParser(data: data)
        let delegate = OPMLDelegate(fallbackCategory: fallbackCategory, region: region, mediaKind: mediaKind,
                                    fileLanguage: fileLanguage)
        parser.delegate = delegate
        // P2-13: Require successful parse.
        guard parser.parse(), parser.parserError == nil else {
            throw parser.parserError ?? NSError(domain: "OPMLParser", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to parse OPML at \(url.path)"])
        }

        return (delegate.sources, delegate.invalidSourceCount)
    }

    static func deduplicateSources(_ sources: [FeedSource]) -> [FeedSource] {
        var seen: Set<String> = []
        var result: [FeedSource] = []

        for source in sources {
            let key = source.id
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(source)
        }

        return result
    }

    /// Finds feeds repeated in separate country catalogs before URL
    /// deduplication discards their original locations.
    static func sharedCountrySourceURLs(in sources: [FeedSource]) -> Set<String> {
        let countriesByURL = sources.reduce(into: [String: Set<String>]()) { result, source in
            let parts = source.region.split(separator: "/", omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0] == "countries" else { return }
            result[source.id, default: []].insert("\(parts[0])/\(parts[1])")
        }
        return Set(countriesByURL.compactMap { url, countries in
            countries.count > 1 ? url : nil
        })
    }

    /// Derive the media kind from an OPML filename, so the scheduler can
    /// differentiate podcast/video/text sources at the collection level.
    static func mediaKind(for fileName: String) -> MediaKind {
        let lower = fileName.lowercased()
        if lower.contains("podcast") { return .audio }
        if lower.contains("youtube") { return .video }
        if lower.contains("reddit") || lower.contains("forum") { return .forum }
        return .text
    }

    /// The kind of one source, by the rule of scripts/build_catalog.py: a declared audio, video or forum is a decision;
    /// "text" is only what nobody classified, so the address and then the file still tell.
    static func mediaKind(declared: String?, url: String, file: MediaKind) -> MediaKind {
        let declared = declared.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if let kind = declared.flatMap(MediaKind.init(rawValue:)), kind != .text { return kind }
        let url = url.lowercased()
        if url.contains("youtube.com/feeds") { return .video }
        if url.contains("anchor.fm") || url.contains("spreaker.com") || url.contains("podcast") { return .audio }
        if url.contains("reddit.com/r/") { return .forum }
        return file
    }

    /// Escape text for safe inclusion in an XML attribute value. `&` must be
    /// replaced first, or the entities produced by the later replacements would
    /// themselves be re-escaped. Without this, titles/URLs containing `"`, `&`,
    /// or `<` produce malformed OPML that fails to re-import.
    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// Thread-safe cache for repeated normalization of the same URL strings.
    /// Called 30+ times across the codebase on a small working set of URLs.
    /// NSCache is inherently thread-safe; the annotation silences the Swift 6
    /// warning about the unannotated ObjC type.
    private static nonisolated(unsafe) let normalizedURLCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 5000
        return c
    }()

    private static let identityQueryParameters = Set([
        "utm_source", "utm_medium", "utm_campaign", "utm_term",
        "utm_content", "ref", "source", "fbclid", "gclid",
        "mc_cid", "mc_eid", "ref_src", "temp_url_sig",
        "temp_url_expires", "expires", "cfid", "cftoken",
        "jsessionid", "phpsessid",
        // Additional auth/session params that must not affect identity
        "token", "sig", "key", "auth", "apikey", "api_key",
        "signature", "access_token", "refresh_token",
    ])

    /// OPML is XML, so only the five XML named entities plus numeric entities
    /// are portable. This deliberately mirrors scripts/catalog_identity.py
    /// instead of Foundation's broader, platform-dependent HTML decoding.
    private static func decodeURLXMLEntities(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<3 {
            var decoded = value
                .replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
                .replacingOccurrences(of: "&lt;", with: "<", options: .caseInsensitive)
                .replacingOccurrences(of: "&gt;", with: ">", options: .caseInsensitive)
                .replacingOccurrences(of: "&quot;", with: "\"", options: .caseInsensitive)
                .replacingOccurrences(of: "&apos;", with: "'", options: .caseInsensitive)

            while let range = decoded.range(
                of: #"&#(?:[0-9]+|[xX][0-9A-Fa-f]+);"#,
                options: .regularExpression
            ) {
                let entity = String(decoded[range])
                let payload = entity.dropFirst(2).dropLast()
                let radix: Int
                let digits: Substring
                if payload.first == "x" || payload.first == "X" {
                    radix = 16
                    digits = payload.dropFirst()
                } else {
                    radix = 10
                    digits = payload
                }
                guard let scalarValue = UInt32(digits, radix: radix),
                      scalarValue <= 0x10FFFF,
                      !(0xD800...0xDFFF).contains(scalarValue),
                      let scalar = UnicodeScalar(scalarValue) else {
                    // Remove the invalid entity so the loop advances past
                    // it. A bare `continue` would re-match the same
                    // unconsumed range and spin forever (CRITICAL fix).
                    decoded.replaceSubrange(range, with: "")
                    continue
                }
                decoded.replaceSubrange(range, with: String(scalar))
            }
            guard decoded != value else { break }
            value = decoded
        }
        return value
    }

    private static func normalizePercentEncoding(_ value: String, safe: CharacterSet) -> String {
        let scalars = Array(value.unicodeScalars)
        let hexadecimal = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        var result = ""
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "%", index + 2 < scalars.count,
               hexadecimal.contains(scalars[index + 1]),
               hexadecimal.contains(scalars[index + 2]) {
                result += "%"
                result += String(scalars[index + 1]).uppercased()
                result += String(scalars[index + 2]).uppercased()
                index += 3
                continue
            }
            if scalar.isASCII, safe.contains(scalar) {
                result.append(Character(String(scalar)))
            } else {
                for byte in String(scalar).utf8 {
                    result += String(format: "%%%02X", byte)
                }
            }
            index += 1
        }
        return result
    }

    private static var pathSafeCharacters: CharacterSet {
        CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789" +
            "-._~!$&'()*+,;=/:@"
        )
    }

    private static var querySafeCharacters: CharacterSet {
        pathSafeCharacters.union(CharacterSet(charactersIn: "?"))
    }

    private static var userInfoSafeCharacters: CharacterSet {
        CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789" +
            "-._~!$&'()*+,;=:"
        )
    }

    private static func hasValidPort(in raw: String) -> Bool {
        guard let schemeEnd = raw.range(of: "://")?.upperBound else { return false }
        let remainder = raw[schemeEnd...]
        let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? raw.endIndex
        var authority = String(raw[schemeEnd..<authorityEnd])
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return false }
            let suffix = authority[authority.index(after: close)...]
            guard !suffix.isEmpty else { return true }
            guard suffix.first == ":" else { return false }
            return validPortDigits(suffix.dropFirst())
        }
        let colonCount = authority.reduce(into: 0) { count, character in
            if character == ":" { count += 1 }
        }
        if colonCount == 0 { return !authority.isEmpty }
        guard colonCount == 1, let colon = authority.lastIndex(of: ":") else { return false }
        return validPortDigits(authority[authority.index(after: colon)...])
    }

    private static func validPortDigits<S: StringProtocol>(_ digits: S) -> Bool {
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber),
              let port = Int(digits), (1...65535).contains(port) else { return false }
        return true
    }

    /// P1-05: Reject hosts where percent-decoding reveals authority delimiters.
    private static func validateDecodedHost(_ host: String, percentEncodedHost: String?) -> Bool {
        guard !host.isEmpty else { return false }
        let forbidden: Set<Character> = ["/", "?", "#", "@", "[", "]"]
        for char in forbidden {
            if host.contains(char) { return false }
        }
        // Colons are only valid inside bracketed IPv6 literals.
        if host.contains(":") {
            guard let encoded = percentEncodedHost,
                  encoded.hasPrefix("[") else { return false }
        }
        return true
    }

    private static func encodedHost(_ rawHost: String, stripWWW: Bool, isIPv6: Bool) -> String? {
        var host = rawHost.lowercased()
        if isIPv6 {
            return "[\(host)]"
        }
        if stripWWW, host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        var hostComponents = URLComponents()
        hostComponents.scheme = "https"
        hostComponents.host = host
        guard let encoded = hostComponents.string,
              encoded.hasPrefix("https://") else { return nil }
        return String(encoded.dropFirst("https://".count))
    }

    private static func filteredIdentityQuery(_ rawQuery: String?) -> String? {
        guard let rawQuery else { return nil }
        let retained = rawQuery.split(separator: "&", omittingEmptySubsequences: true).compactMap {
            segment -> String? in
            let rawName = String(segment.split(separator: "=", maxSplits: 1,
                                               omittingEmptySubsequences: false).first ?? "")
            let name = (rawName.removingPercentEncoding ?? rawName)
                .replacingOccurrences(of: "+", with: " ")
                .lowercased()
            guard !identityQueryParameters.contains(name), !name.hasPrefix("x-amz-") else {
                return nil
            }
            return normalizePercentEncoding(String(segment), safe: querySafeCharacters)
        }
        return retained.isEmpty ? nil : retained.joined(separator: "&")
    }

    private static func transformedURL(_ raw: String, identity: Bool) -> String {
        let decoded = decodeURLXMLEntities(raw)

        // P1-05: Always validate the host BEFORE any early return on port
        // validity. A URL with a bad port and percent-decoded host delimiters
        // must still be rejected — the host check must not be gated on port
        // validity (code review finding 1.1).
        if let components = URLComponents(string: decoded),
           let rawHost = components.host {
            guard validateDecodedHost(rawHost, percentEncodedHost: components.percentEncodedHost) else {
                return decoded
            }
        }

        guard hasValidPort(in: decoded),
              let components = URLComponents(string: decoded),
              let originalScheme = components.scheme?.lowercased(),
              originalScheme == "http" || originalScheme == "https",
              let rawHost = components.host else {
            return decoded
        }
        if let port = components.port, !(1...65535).contains(port) {
            return decoded
        }

        // P1-05: bracket-aware IPv6 detection
        let isIPv6 = components.percentEncodedHost?.hasPrefix("[") ?? false
        guard let host = encodedHost(rawHost, stripWWW: identity, isIPv6: isIPv6) else {
            return decoded
        }

        var authority = ""
        if let user = components.percentEncodedUser {
            authority += normalizePercentEncoding(user, safe: userInfoSafeCharacters)
            if let password = components.percentEncodedPassword {
                authority += ":" + normalizePercentEncoding(password, safe: userInfoSafeCharacters)
            }
            authority += "@"
        }
        authority += host
        // Omit default ports from identity — https://x:443 and https://x
        // are the same feed and must dedup to the same key.
        if let port = components.port,
           !(identity && ((originalScheme == "https" && port == 443)
                       || (originalScheme == "http" && port == 80))) {
            authority += ":\(port)"
        }

        var path = normalizePercentEncoding(components.percentEncodedPath, safe: pathSafeCharacters)
        // P1-06: remove ALL trailing slashes for idempotency
        if identity { while path.hasSuffix("/") { path.removeLast() } }
        let query: String?
        if identity {
            query = filteredIdentityQuery(components.percentEncodedQuery)
        } else if let rawQuery = components.percentEncodedQuery {
            query = normalizePercentEncoding(rawQuery, safe: querySafeCharacters)
        } else {
            query = nil
        }
        return "\(identity ? "https" : originalScheme)://\(authority)\(path)" +
            (query.map { "?\($0)" } ?? "")
    }

    static func normalizeURL(_ raw: String) -> String {
        // Fast path: cache hit
        if let cached = normalizedURLCache.object(forKey: raw as NSString) {
            return cached as String
        }
        let result = transformedURL(raw, identity: true)
        normalizedURLCache.setObject(result as NSString, forKey: raw as NSString)
        return result
    }

    /// URL used for HTTP requests. Unlike normalizeURL, this preserves signed
    /// and authorization parameters, the original scheme, www and trailing /
    /// while still repairing XML entities and invalid lone percent signs.
    static func requestURL(_ raw: String) -> String {
        transformedURL(raw, identity: false)
    }
}

// MARK: - XMLParser Delegate

private final class OPMLDelegate: NSObject, XMLParserDelegate {
    let fallbackCategory: String
    let region: String
    let mediaKind: MediaKind
    var sources: [FeedSource] = []
    var invalidSourceCount = 0

    private var categoryStack: [String] = []
    private var outlinePushStack: [Bool] = []  // tracks which opens pushed a category
    private var languageStack: [String?] = []
    private var fileLanguage: String?  // from <head><language>

    init(fallbackCategory: String, region: String = "global", mediaKind: MediaKind = .text,
         fileLanguage: String? = nil) {
        self.fallbackCategory = fallbackCategory
        self.region = region
        self.mediaKind = mediaKind
        self.fileLanguage = fileLanguage
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        guard elementName == "outline" else { return }

        let xmlUrl = attributeDict["xmlUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = attributeDict["title"] ?? attributeDict["text"] ?? ""

        let language = attributeDict["language"]

        if xmlUrl.isEmpty {
            // Category container — push onto stack, record that we pushed
            let category = attributeDict["title"] ?? attributeDict["text"]
            if let cat = category, !cat.isEmpty {
                categoryStack.append(cat)
                // Push language: outline attr → parent → file-level (all nil-safe)
                languageStack.append(language ?? languageStack.last ?? fileLanguage)
                outlinePushStack.append(true)
            } else {
                outlinePushStack.append(false)
            }
            return
        }

        // Feed source — did NOT push a category
        outlinePushStack.append(false)

        // Validate URL has scheme and host
        guard let components = URLComponents(string: xmlUrl),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            invalidSourceCount += 1
            return
        }

        let category = categoryStack.last ?? fallbackCategory
        let rawLanguage = language ?? languageStack.last ?? fileLanguage
        let resolvedLanguage = rawLanguage == "und" ? nil : rawLanguage
        let tags = OPMLParser.tags(attributeDict["category"] ?? "")
        let defaultEnabled = attributeDict["feedmineDefaultEnabled"]?.lowercased() != "false"
        let qualityScore = attributeDict["feedmineQualityScore"].flatMap(Int.init)

        sources.append(
            FeedSource(
                title: title.isEmpty ? category : title,
                url: xmlUrl,
                category: category,
                region: region,
                mediaKind: OPMLParser.mediaKind(
                    declared: attributeDict["feedmineMediaKind"], url: xmlUrl, file: mediaKind
                ),
                language: resolvedLanguage,
                sourceDescription: attributeDict["description"],
                tags: tags,
                nature: attributeDict["feedmineNature"],
                activity: attributeDict["feedmineActivity"],
                qualityScore: qualityScore,
                defaultEnabled: defaultEnabled,
                contactEmail: attributeDict["feedmineContactEmail"],
                contactName: attributeDict["feedmineContactName"],
                contactSource: attributeDict["feedmineContactSource"],
                contactType: attributeDict["feedmineContactType"],
                siteURL: attributeDict["htmlUrl"].flatMap { $0.isEmpty ? nil : $0 },
                topic: OPMLParser.topicSlug(attributeDict["feedmineTopic"], attributeDict["feedmineSubcategory"])
            )
        )
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName == "outline" else { return }

        let didPushCategory = outlinePushStack.popLast() ?? false
        if didPushCategory, !categoryStack.isEmpty {
            categoryStack.removeLast()
        }
        if didPushCategory, !languageStack.isEmpty {
            languageStack.removeLast()
        }
    }
}
