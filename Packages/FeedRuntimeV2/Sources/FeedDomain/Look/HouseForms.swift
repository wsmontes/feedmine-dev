import Foundation

/// A house form: a form this app brings, whose drawing knows its material. The recipe names it; the composer
/// asks the form itself whether the material on hand fits.
public struct HouseForm: Hashable, Sendable {
    public let key: String
    public let count: Int
    public let energy: Double
    public let height: Double
    public let isPictureLed: Bool
    public let weight: Double
}

/// The house forms that come with a drawing in this build, grouped by what leads the page.
public enum HouseForms {
    /// Picture-led forms. Type-led and set forms join in their own files.
    public static let pictureLed: [HouseForm] = [
        form("full-page", count: 1, energy: 1, height: 0.75, picture: true, weight: 88),
        form("full-photo", count: 1, energy: 0.65, height: 0.5, picture: true, weight: 66),
        form("framed-photo", count: 1, energy: 0.65, height: 0.5, picture: true, weight: 60),
        form("cinema", count: 1, energy: 1, height: 0.75, picture: true, weight: 74),
        form("tall-poster", count: 1, energy: 1, height: 0.75, picture: true, weight: 80),
        form("tall-column", count: 1, energy: 0.65, height: 0.5, picture: true, weight: 76),
        form("close-up", count: 1, energy: 1, height: 0.75, picture: true, weight: 81),
        form("magnifier", count: 1, energy: 1, height: 0.75, picture: true, weight: 96),
        form("bite", count: 1, energy: 1, height: 0.75, picture: true, weight: 77),
        form("stamp", count: 1, energy: 0.2, height: 0.2, picture: false, weight: 58),
        form("horizon", count: 3, energy: 0.7, height: 0.8, picture: true, weight: 92),
        form("diptych", count: 2, energy: 0.65, height: 0.75, picture: true, weight: 84),
        form("photo-essay", count: 3, energy: 0.65, height: 0.75, picture: true, weight: 94),
    ]

    /// Type-led and episode forms. Their materials are the title, the episode and the cover.
    public static let typeLed: [HouseForm] = [
        form("headline", count: 1, energy: 0.6, height: 0.5, picture: false, weight: 65),
        form("front-page", count: 5, energy: 0.7, height: 0.8, picture: true, weight: 92),
        form("first-lines", count: 1, energy: 0.4, height: 0.5, picture: false, weight: 70),
        form("questions", count: 3, energy: 0.7, height: 0.8, picture: false, weight: 92),
        form("fading-titles", count: 4, energy: 0.7, height: 0.8, picture: false, weight: 92),
        form("poem", count: 4, energy: 0.4, height: 0.8, picture: false, weight: 88),
        form("notes", count: 3, energy: 0.2, height: 0.4, picture: false, weight: 67),
        form("ledger", count: 5, energy: 0.2, height: 0.4, picture: true, weight: 92),
        form("title-and-thumb", count: 1, energy: 0.4, height: 0.5, picture: false, weight: 62),
        form("series", count: 3, energy: 0.4, height: 0.8, picture: false, weight: 80),
        form("voice", count: 1, energy: 0.6, height: 0.5, picture: false, weight: 63),
        form("band", count: 1, energy: 0.2, height: 0.2, picture: false, weight: 56),
        form("episode-cover", count: 1, energy: 1, height: 0.75, picture: true, weight: 76),
        form("fallback", count: 1, energy: 0.2, height: 0.5, picture: false, weight: 20),
    ]

    /// All house forms with a drawing in this build.
    public static let all: [HouseForm] = pictureLed + typeLed

    private static func form(
        _ key: String, count: Int, energy: Double, height: Double, picture: Bool, weight: Double
    ) -> HouseForm {
        HouseForm(
            key: key, count: count, energy: energy, height: height, isPictureLed: picture, weight: weight
        )
    }

    public static func form(for key: String) -> HouseForm? {
        all.first { $0.key == key }
    }

    /// Two-picture and three-picture forms with their own drawing; the rest of the material tests are per story.
    private static let cleanForms: Set<String> = [
        "full-page", "full-photo", "close-up", "magnifier", "bite", "horizon", "photo-essay", "front-page",
    ]

    /// Whether the story has the material this form needs, on its own.
    public static func accepts(_ key: String, _ story: StoryFacts) -> Bool {
        switch key {
        case "full-page":
            return clean(story) && !short(story) && (aspect(story) ?? 0) < 0.9 && width(story) >= 850
        case "full-photo":
            return clean(story) && !short(story) && (aspect(story) ?? 0) >= 0.9
        case "framed-photo":
            return own(story) && isText(story) && (aspect(story) ?? 0) >= 0.75
        case "cinema":
            return isVideo(story) && !short(story) && own(story)
        case "tall-poster":
            return short(story) && own(story)
        case "tall-column":
            return own(story) && !short(story) && (aspect(story) ?? 1) < 0.9 && textShare(story) < 0.06
        case "close-up":
            return clean(story) && isText(story) && width(story) >= 1500 && noFaces(story)
                && subjectShare(story).map { $0 < 0.5 } == true
        case "magnifier":
            let ratio = aspect(story) ?? 0
            return clean(story) && width(story) >= 1000 && noFaces(story) && ratio >= 0.8 && ratio < 1.9
                && subjectShare(story).map { $0 < 0.75 } == true
        case "bite":
            return clean(story) && !short(story) && (aspect(story) ?? 0) >= 0.75 && width(story) >= 640
                && !faces(story).contains { $0.y + $0.height > 0.8 && $0.x < 0.75 }
        case "stamp":
            guard isText(story), story.picture != nil else { return false }
            switch story.pictureKind {
            case .small, .poor, .drawing: return true
            default: return false
            }
        case "horizon":
            // Every picture with a short title may join: one of them becomes the landscape lead.
            return story.picture != nil && story.title.count < 95
        case "diptych":
            return own(story) && !short(story) && !isVideo(story) && width(story) >= 850
                && (aspect(story) ?? 2) <= 1.1 && textShare(story) < 0.2
        case "photo-essay":
            return clean(story) && !isVideo(story) && !short(story) && width(story) >= 640
        case "headline":
            return titleReady(story) && isText(story) && noOwnPicture(story)
                && story.title.count > 14 && story.title.count < 90
        case "front-page":
            return titleReady(story) && story.title.count < 95
        case "first-lines":
            return titleReady(story) && isText(story) && noOwnPicture(story)
                && (story.text?.count ?? 0) >= 120
        case "questions":
            return titleReady(story) && story.title.count < 75
        case "fading-titles":
            return titleReady(story) && story.media == "audio" && story.title.count < 62
        case "poem":
            return titleReady(story) && isText(story) && noOwnPicture(story) && story.title.count < 26
        case "notes":
            return titleReady(story) && isText(story) && noOwnPicture(story)
        case "ledger":
            return titleReady(story) && story.title.count < 95
        case "title-and-thumb":
            guard titleReady(story), story.picture != nil else { return false }
            switch story.pictureKind {
            case .own, .repeated, nil: return false
            default: return true
            }
        case "series":
            return titleReady(story) && story.media == "audio" && story.pictureKind == .repeated
        case "voice":
            return titleReady(story) && story.media == "audio" && story.pictureKind == .repeated
                && story.title.count > 18 && story.title.count < 76
        case "band":
            return titleReady(story) && story.media == "audio" && story.pictureKind != .own
        case "episode-cover":
            return titleReady(story) && story.media == "audio" && own(story) && textShare(story) >= 0.03
        case "fallback":
            return titleReady(story)
        default:
            return false
        }
    }

    /// Picks the stories for one page from the material on hand, in order of arrival where the form says nothing else.
    public static func pick(_ key: String, from stories: [StoryFacts]) -> [StoryFacts]? {
        let picked = pickIndices(key, from: Array(stories.indices), stories: stories)
        return picked?.map { stories[$0] }
    }

    /// The same, by position in `stories`.
    static func pickIndices(_ key: String, from indices: [Int], stories: [StoryFacts]) -> [Int]? {
        guard let form = form(for: key) else { return nil }
        switch key {
        case "horizon":
            guard let anchor = indices.first(where: { horizonAnchor(stories[$0]) }) else { return nil }
            let rest = indices.filter { $0 != anchor && accepts("horizon", stories[$0]) }
            guard let others = spread(2, from: rest, stories: stories) else { return nil }
            return [anchor] + others
        case "diptych":
            for source in sources(indices, stories: stories) {
                let own = source.filter { accepts("diptych", stories[$0]) }
                for (first, second) in pairs(own)
                where abs((aspect(stories[first]) ?? 0) - (aspect(stories[second]) ?? 0)) < 0.12 {
                    return [min(first, second), max(first, second)]
                }
            }
            return nil
        case "photo-essay":
            return sameSourcePick(3, from: indices, stories: stories, key: "photo-essay")
        case "front-page":
            guard let anchor = indices.first(where: { frontPageAnchor(stories[$0]) }) else { return nil }
            let rest = indices.filter {
                $0 != anchor && accepts("front-page", stories[$0])
                    && stories[$0].source != stories[anchor].source
            }
            guard let others = spread(4, from: rest, stories: stories) else { return nil }
            return [anchor] + others
        case "questions":
            let ranked = indices.filter { accepts("questions", stories[$0]) }.sorted { left, right in
                let one = stories[left].title.contains("?"), two = stories[right].title.contains("?")
                if one != two { return one }
                return left < right
            }
            return spread(3, from: ranked, stories: stories)
        case "fading-titles":
            let ranked = indices.filter { accepts("fading-titles", stories[$0]) }
            return spread(4, from: ranked, stories: stories)
        case "poem":
            return sameSourcePick(4, from: indices, stories: stories, key: "poem")
        case "notes":
            return spread(3, from: indices.filter { accepts("notes", stories[$0]) }, stories: stories)
        case "ledger":
            return spread(5, from: indices.filter { accepts("ledger", stories[$0]) }, stories: stories)
        case "series":
            return sameSourcePick(3, from: indices, stories: stories, key: "series")
        default:
            let matching = indices.filter { accepts(key, stories[$0]) }
            guard matching.count >= form.count else { return nil }
            guard form.count == 1 else { return Array(matching.prefix(form.count)) }
            return [matching[0]]
        }
    }

    /// The forms whose drawing cuts or covers part of a picture: writing inside it would be lost.
    public static func cutsPicture(_ key: String) -> Bool { cleanForms.contains(key) }

    /// The ground the form always has, when it is a fixed color; nil when it follows the paper or the story.
    public static func fixedBackground(_ key: String) -> String? {
        switch key {
        case "cinema", "tall-poster": "#000000"
        case "magnifier": "#101a2b"
        case "horizon": "#e3eadb"
        case "fading-titles": "#7c2419"
        case "questions": "#5b3f7c"
        case "ledger": "#e2efe0"
        default: nil
        }
    }

    /// A grave story is never dressed up: paper, black or white, a whole picture, no crop, tilt, join or live colour.
    public static func isSober(_ key: String) -> Bool {
        switch key {
        case "full-photo", "framed-photo", "cinema", "tall-poster", "tall-column", "bite", "stamp", "diptych",
            "photo-essay", "first-lines", "notes", "episode-cover", "fallback":
            return true
        default:
            return false
        }
    }

    // MARK: - Material helpers

    private static func titleReady(_ story: StoryFacts) -> Bool {
        !story.pictureIsUnread && story.title.contains { !$0.isWhitespace }
    }
    private static func own(_ story: StoryFacts) -> Bool { story.pictureKind == .own }
    private static func noOwnPicture(_ story: StoryFacts) -> Bool {
        guard let kind = story.pictureKind else { return false }
        return kind == .none || kind == .poor
    }
    private static func clean(_ story: StoryFacts) -> Bool { own(story) && textShare(story) < 0.03 }
    private static func isText(_ story: StoryFacts) -> Bool { story.media == "text" }
    private static func isVideo(_ story: StoryFacts) -> Bool { story.media == "video" }
    private static func short(_ story: StoryFacts) -> Bool { story.isShortVideo }
    private static func aspect(_ story: StoryFacts) -> Double? { story.picture.flatMap(\.aspect) }
    private static func width(_ story: StoryFacts) -> Int { story.picture?.width ?? 0 }
    private static func textShare(_ story: StoryFacts) -> Double { story.picture?.textShare ?? 0 }
    private static func faces(_ story: StoryFacts) -> [UnitRect] { story.picture?.faces ?? [] }
    private static func noFaces(_ story: StoryFacts) -> Bool { faces(story).isEmpty }
    private static func subjectShare(_ story: StoryFacts) -> Double? {
        story.picture?.subject.map { $0.width * $0.height }
    }
    private static func shows(_ story: StoryFacts, _ subject: String) -> Bool {
        story.shows(subject) == true
    }
    private static func horizonAnchor(_ story: StoryFacts) -> Bool {
        clean(story) && width(story) >= 850 && noFaces(story)
            && (shows(story, "animal") || shows(story, "landscape"))
    }
    private static func frontPageAnchor(_ story: StoryFacts) -> Bool {
        clean(story) && (aspect(story) ?? 0) > 1 && !short(story)
    }
    private static func sameSourcePick(
        _ count: Int, from indices: [Int], stories: [StoryFacts], key: String
    ) -> [Int]? {
        for source in sources(indices, stories: stories) {
            let own = source.filter { accepts(key, stories[$0]) }
            if own.count >= count { return Array(own.prefix(count)) }
        }
        return nil
    }

    private static func sources(_ indices: [Int], stories: [StoryFacts]) -> [[Int]] {
        var ordered: [String] = []
        var groups: [String: [Int]] = [:]
        for index in indices {
            let source = stories[index].source
            if groups[source] == nil { ordered.append(source) }
            groups[source, default: []].append(index)
        }
        return ordered.compactMap { groups[$0] }
    }

    private static func pairs(_ indices: [Int]) -> [(Int, Int)] {
        guard indices.count >= 2 else { return [] }
        var found: [(Int, Int)] = []
        for first in 0..<(indices.count - 1) {
            for second in (first + 1)..<indices.count { found.append((indices[first], indices[second])) }
        }
        return found
    }

    /// One of each source while there are sources, then a second of each, as the pieces composer does.
    private static func spread(_ count: Int, from indices: [Int], stories: [StoryFacts]) -> [Int]? {
        var picked: [Int] = [], sourceCounts: [String: Int] = [:]
        for turn in 1...max(1, count) {
            for index in indices where picked.count < count && !picked.contains(index) {
                let source = stories[index].source
                if (sourceCounts[source] ?? 0) < turn {
                    picked.append(index)
                    sourceCounts[source, default: 0] += 1
                }
            }
        }
        return picked.count == count ? picked : nil
    }
}
