import FeedDomain
import Foundation

// MARK: - The topics of a Smart Feed

/// A Smart Feed keeps its topics as folders of the catalogue. Here they become what a recipe says: a topic, a country,
/// or a topic of a country. A folder that is neither is given back, to be named to the reader.
struct SmartFeedPlaces: Equatable {
    /// Every one of these is a way in: a source of any of them is in the feed.
    private(set) var topics: [String] = []
    private(set) var conditions: [FeedRecipe.Condition] = []
    private(set) var unsaid: [String] = []

    /// - Parameter filed: the topics of the sources in a folder, as the catalogue files them.
    init(nodes: [String], vocabulary: RecipeVocabulary, filed: (String) -> [String]) {
        var regions: [String] = []
        for node in nodes {
            let parts = node.split(separator: "/").map(String.init)
            if parts == ["countries"] {
                conditions.append(.init(not: .init(region: ["global"])))
            } else if parts.first == "countries" {
                let region = "countries/\(parts[1])"
                guard vocabulary.accepts(region, for: .region) else { unsaid.append(node); continue }
                if parts.count == 2 {
                    regions.append(region)
                } else if let topic = Self.topic(of: filed(node)) {
                    conditions.append(.init(topic: [topic], region: [region]))
                } else {
                    unsaid.append(node)
                }
            } else if let topic = Self.topic(of: filed(node)) {
                topics.append(topic)
            } else {
                unsaid.append(node)
            }
        }
        if !regions.isEmpty { conditions.insert(.init(region: regions), at: 0) }
    }

    /// The topic, or the subtopic, that all of them share.
    private static func topic(of filed: [String]) -> String? {
        let paths = Set(filed)
        if paths.count == 1 { return paths.first }
        let heads = Set(paths.compactMap { $0.split(separator: "/").first.map(String.init) })
        return heads.count == 1 ? heads.first : nil
    }

    func recipe(
        from smart: SmartFeed, collection: [String], vocabulary: RecipeVocabulary, name: (String) -> String
    ) -> (recipe: FeedRecipe, leftOut: [RecipeConversion.LeftOut]) {
        let old = smart.definition
        // Without the folders: they are said here, and a country would be reported as a topic nobody knows.
        let definition = SmartFeedDefinition(
            query: old.query, requiredSearchTerms: old.requiredSearchTerms, excludedSearchTerms: old.excludedSearchTerms,
            includeSources: old.includeSources, includeContents: old.includeContents, region: old.region,
            languages: old.languages, contentType: old.contentType, sourceCollectionID: old.sourceCollectionID,
            excludedKeywords: old.excludedKeywords
        )
        let bare = SmartFeed(
            id: smart.id, name: smart.name, definition: definition, createdAt: smart.createdAt,
            cachedItemCount: smart.cachedItemCount
        )
        var (recipe, leftOut) = RecipeConversion.recipe(
            from: bare, collection: collection, topics: conditions.isEmpty ? topics : [], vocabulary: vocabulary
        )
        if !unsaid.isEmpty { leftOut.append(.topics(unsaid.map(name))) }
        guard !conditions.isEmpty else { return (recipe, leftOut) }

        let ways = (topics.isEmpty ? [] : [FeedRecipe.Condition(topic: topics)]) + conditions
        var from = recipe.lanes[0].from
        if ways.count == 1, from.region.isEmpty, ways[0] == .init(region: ways[0].region) {
            from.region = ways[0].region
        } else {
            let size = 20
            let any = ways.count <= size ? ways : stride(from: 0, to: ways.count, by: size).map {
                FeedRecipe.Condition(any: Array(ways[$0..<min($0 + size, ways.count)]))
            }
            // The search terms already use one of the two lists.
            if from.any.isEmpty { from.any = any } else { from.all.append(.init(any: any)) }
        }
        recipe.lanes[0].from = from
        return (recipe, leftOut)
    }
}

// MARK: - The file

enum RecipeExport {
    static let fileExtension = "feedmine"

    /// A file named after the feed, to hand to the share sheet.
    static func file(_ recipe: FeedRecipe) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recipes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName(recipe.name)).appendingPathExtension(fileExtension)
        try Data(recipe.text.utf8).write(to: url, options: .atomic)
        return url
    }

    /// The feed's name without what a file system, here or on a computer, refuses.
    static func fileName(_ name: String) -> String {
        let refused = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let clean = name.components(separatedBy: refused).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        // 255 bytes is the most a name may have, its extension included.
        var short = ""
        for character in clean where short.utf8.count + character.utf8.count <= 200 { short.append(character) }
        return short.contains { $0 != "-" } ? short : "FeedMine"
    }

    /// What the reader should know before the file leaves.
    /// - Parameter added: how many addresses in it the reader added. Such a one may hold a private key.
    static func notes(leftOut: [RecipeConversion.LeftOut], added: Int) -> [String] {
        var notes = leftOut.map(note)
        if added > 0 {
            notes.append(String(localized: "This file includes \(added) addresses you added. Check that they are not private."))
        }
        return notes
    }

    private static func note(_ leftOut: RecipeConversion.LeftOut) -> String {
        func list(_ values: [String]) -> String {
            values.prefix(5).joined(separator: ", ") + (values.count > 5 ? "…" : "")
        }
        switch leftOut {
        case .sources(let count):
            return String(localized: "Left out: \(count) sources that a recipe cannot hold.")
        case .requiredTerms(let terms):
            return String(localized: "Left out, search terms: \(list(terms))")
        case .excludedWords(let words):
            return String(localized: "Left out, excluded words: \(list(words))")
        case .topics(let topics):
            return String(localized: "Left out, topics: \(list(topics))")
        case .region(let region):
            let name = CountryStore.countryName(for: region.replacingOccurrences(of: "countries/", with: ""))
            return String(localized: "Left out, country: \(name)")
        case .languages(let codes):
            let names = codes.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
            return String(localized: "Left out, languages: \(list(names))")
        }
    }

    /// Every address the recipe names, wherever in it.
    static func addresses(in recipe: FeedRecipe) -> Set<String> {
        func addresses(_ condition: FeedRecipe.Condition?) -> [String] {
            guard let condition else { return [] }
            return condition.sources + (condition.all + condition.any).flatMap { addresses($0) } + addresses(condition.not)
        }
        return Set(
            addresses(recipe.exclude.matching)
                + recipe.lanes.flatMap { addresses($0.from) + addresses($0.exclude.matching) }
        )
    }
}
