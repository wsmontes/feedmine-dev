import Foundation

struct OPMLCatalogScanner: Sendable {
    /// A row's order is its file's place times this, plus its place in the file.
    static let rowsPerFile = 1_000_000

    let rootURL: URL

    /// Hands over the sources one file at a time, so that reading the whole tree holds one file in memory, not all.
    func forEachFile(_ body: ([CatalogSourceOccurrence]) throws -> Void) throws {
        for (fileIndex, fileURL) in try opmlFiles().enumerated() {
            try autoreleasepool { try body(occurrences(in: fileURL, at: fileIndex)) }
        }
    }

    /// Every file, in the order the catalogue has them.
    func relativePaths() throws -> [String] {
        try opmlFiles().map { Self.relativePath(for: $0, rootURL: rootURL) }
    }

    func occurrences(inFile relativePath: String, at fileIndex: Int) throws -> [CatalogSourceOccurrence] {
        try occurrences(in: rootURL.appendingPathComponent(relativePath), at: fileIndex)
    }

    private func occurrences(in fileURL: URL, at fileIndex: Int) throws -> [CatalogSourceOccurrence] {
        let relativePath = Self.relativePath(for: fileURL, rootURL: rootURL)
        let fileName = fileURL.deletingPathExtension().lastPathComponent
        let fileData = try Data(contentsOf: fileURL)
        let parser = XMLParser(data: fileData)
        let delegate = CatalogOPMLDelegate(
            folderNodes: Self.folderNodes(for: relativePath, fileName: fileName),
            fallbackCategory: fileName.capitalized,
            opmlFile: relativePath,
            fileIndex: fileIndex,
            fileLanguage: Self.extractLanguage(from: fileData),
            defaultMediaKind: OPMLParser.mediaKind(for: fileName)
        )
        parser.delegate = delegate
        parser.parse()
        if let error = parser.parserError {
            throw error
        }
        return delegate.occurrences
    }

    private func opmlFiles() throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [URL] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension.lowercased() == "opml" {
            files.append(fileURL)
        }
        return files.sorted { $0.path < $1.path }
    }

    static func relativePath(for fileURL: URL, rootURL: URL) -> String {
        let root = rootURL.standardizedFileURL.path
        let path = fileURL.standardizedFileURL.path
        if path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return fileURL.lastPathComponent
    }

    static func folderNodes(for relativePath: String, fileName: String) -> [CatalogInputNode] {
        let directoryParts = relativePath
            .split(separator: "/")
            .dropLast()
            .map(String.init)

        if let first = directoryParts.first, semanticPathName(first) == "countries" {
            var nodes = [CatalogInputNode(name: "Countries", kind: .topic, keyComponent: CatalogIdentity.slug(first))]
            let countryParts = Array(directoryParts.dropFirst())
            for (index, part) in countryParts.enumerated() {
                nodes.append(CatalogInputNode(
                    name: displayName(fromSlug: part),
                    kind: index == 0 ? .country : .region,
                    keyComponent: part
                ))
            }
            if let country = countryParts.first {
                appendCountryFileNode(fileName: fileName, country: country, to: &nodes)
            }
            return nodes
        }

        if directoryParts.first == "languages", directoryParts.count >= 2 {
            var nodes = [CatalogInputNode(name: "Languages", kind: .topic, keyComponent: "languages")]
            for (index, part) in directoryParts.dropFirst().enumerated() {
                nodes.append(CatalogInputNode(
                    name: displayName(fromSlug: part),
                    kind: index == 0 ? .language : .subcategory,
                    keyComponent: part
                ))
            }
            appendFileNodeIfNeeded(fileName: fileName, kind: .subcategory, to: &nodes)
            return nodes
        }

        if !directoryParts.isEmpty {
            var nodes = directoryParts.enumerated().map { index, part in
                CatalogInputNode(
                    name: displayName(fromSlug: part),
                    kind: index == 0 ? .topic : .subcategory,
                    keyComponent: CatalogIdentity.slug(part)
                )
            }
            appendFileNodeIfNeeded(fileName: fileName, kind: .subcategory, to: &nodes)
            return nodes
        }

        return [
            CatalogInputNode(name: "Global", kind: .topic, keyComponent: "global"),
            CatalogInputNode(name: displayName(fromSlug: fileName), kind: .subcategory, keyComponent: CatalogIdentity.slug(fileName)),
        ]
    }

    static func extractLanguage(from data: Data) -> String? {
        let head = String(data: data.prefix(2048), encoding: .utf8) ?? ""
        guard let range = head.range(of: "<language>"),
              let endRange = head.range(of: "</language>", range: range.upperBound..<head.endIndex) else {
            return nil
        }
        let lang = String(head[range.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return lang.isEmpty ? nil : lang
    }

    private static func displayName(fromSlug slug: String) -> String {
        slug.replacingOccurrences(
            of: #"^\d+[ _-]+"#,
            with: "",
            options: .regularExpression
        )
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .capitalized
    }

    private static func semanticPathName(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: #"^\d+[ _-]+"#,
            with: "",
            options: .regularExpression
        ).lowercased()
    }

    private static func appendCountryFileNode(
        fileName: String,
        country: String,
        to nodes: inout [CatalogInputNode]
    ) {
        let key: String
        if fileName == country {
            return
        } else if fileName.hasPrefix("\(country)-") {
            key = String(fileName.dropFirst(country.count + 1))
        } else {
            key = CatalogIdentity.slug(fileName)
        }
        appendFileNodeIfNeeded(fileName: key, kind: .region, to: &nodes)
    }

    private static func appendFileNodeIfNeeded(
        fileName: String,
        kind: CatalogNodeKind,
        to nodes: inout [CatalogInputNode]
    ) {
        let key = CatalogIdentity.slug(fileName)
        guard nodes.last?.keyComponent != key else { return }
        nodes.append(CatalogInputNode(name: displayName(fromSlug: fileName), kind: kind, keyComponent: key))
    }
}

private final class CatalogOPMLDelegate: NSObject, XMLParserDelegate {
    private let folderNodes: [CatalogInputNode]
    private let fallbackCategory: String
    private let opmlFile: String
    private let fileIndex: Int
    private let fileLanguage: String?
    private let defaultMediaKind: MediaKind

    private var outlineStack: [(name: String, language: String?)] = []
    private var outlinePushStack: [Bool] = []
    private var order = 0

    var occurrences: [CatalogSourceOccurrence] = []

    init(
        folderNodes: [CatalogInputNode],
        fallbackCategory: String,
        opmlFile: String,
        fileIndex: Int,
        fileLanguage: String?,
        defaultMediaKind: MediaKind
    ) {
        self.folderNodes = folderNodes
        self.fallbackCategory = fallbackCategory
        self.opmlFile = opmlFile
        self.fileIndex = fileIndex
        self.fileLanguage = fileLanguage
        self.defaultMediaKind = defaultMediaKind
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard elementName == "outline" else { return }
        let xmlURL = attributeDict["xmlUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = attributeDict["title"] ?? attributeDict["text"] ?? fallbackCategory
        let rawLanguage = attributeDict["language"] ?? outlineStack.last?.language ?? fileLanguage
        let language = rawLanguage == "und" ? nil : rawLanguage

        guard !xmlURL.isEmpty else {
            if !name.isEmpty {
                outlineStack.append((name, language))
                outlinePushStack.append(true)
            } else {
                outlinePushStack.append(false)
            }
            return
        }

        outlinePushStack.append(false)
        guard let components = URLComponents(string: xmlURL),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              components.host != nil else {
            return
        }

        let categoryNodes = outlineStack.map {
            CatalogInputNode(
                name: $0.name,
                kind: .subcategory,
                language: $0.language
            )
        }
        let nodePath = (folderNodes + categoryNodes).isEmpty
            ? [CatalogInputNode(name: fallbackCategory, kind: .topic)]
            : folderNodes + categoryNodes
        let title = name.isEmpty ? (outlineStack.last?.name ?? fallbackCategory) : name
        let mediaKind = OPMLParser.mediaKind(
            declared: attributeDict["feedmineMediaKind"], url: xmlURL, file: defaultMediaKind
        )
        let tags = OPMLParser.tags(attributeDict["category"] ?? "")

        occurrences.append(CatalogSourceOccurrence(
            title: title,
            declaredURL: xmlURL,
            mediaKind: mediaKind,
            language: language,
            nodePath: nodePath,
            opmlFile: opmlFile,
            sortOrder: fileIndex * OPMLCatalogScanner.rowsPerFile + order,
            titleOverride: title,
            languageOverride: language,
            mediaKindOverride: mediaKind,
            siteURL: attributeDict["htmlUrl"],
            sourceDescription: attributeDict["description"],
            tags: tags,
            nature: attributeDict["feedmineNature"],
            activity: attributeDict["feedmineActivity"],
            latestItemAt: attributeDict["feedmineLatestItemAt"],
            qualityScore: attributeDict["feedmineQualityScore"].flatMap(Int.init),
            defaultEnabled: attributeDict["feedmineDefaultEnabled"]?.lowercased() != "false",
            contactEmail: attributeDict["feedmineContactEmail"],
            contactName: attributeDict["feedmineContactName"],
            contactSource: attributeDict["feedmineContactSource"],
            contactType: attributeDict["feedmineContactType"],
            topic: OPMLParser.topicPath(attributeDict["feedmineTopic"], attributeDict["feedmineSubcategory"])
        ))
        order += 1
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName == "outline" else { return }
        let didPush = outlinePushStack.popLast() ?? false
        if didPush, !outlineStack.isEmpty {
            outlineStack.removeLast()
        }
    }
}
