import Foundation

/// A part of a picture, in fractions of its size from the top left.
public struct UnitRect: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// What the phone found out about a picture. Measured once and kept with it, never written in a recipe.
public struct PictureFacts: Hashable, Codable, Sendable {
    /// Goes up when the measures change meaning, so that old ones are taken again.
    public static let version = 2

    public var width: Int
    public var height: Int
    /// 0 to 1: how much of it is writing.
    public var textShare: Double
    public var faces: [UnitRect]
    public var subject: UnitRect?
    /// What Vision calls the things in it, when fairly sure.
    public var labels: [String]
    /// Only true when the opening deferred the classification request.
    public var classificationPending: Bool?
    public var isCalmAbove: Bool
    public var isCalmBelow: Bool
    /// A drawing or a simple graphic.
    public var isDrawing: Bool
    /// "#rrggbb".
    public var tint: String

    public init(
        width: Int, height: Int, textShare: Double = 0, faces: [UnitRect] = [], subject: UnitRect? = nil,
        labels: [String] = [], isCalmAbove: Bool = false, isCalmBelow: Bool = false, isDrawing: Bool = false,
        tint: String = "#000000"
    ) {
        self.width = width
        self.height = height
        self.textShare = textShare
        self.faces = faces
        self.subject = subject
        self.labels = labels
        self.isCalmAbove = isCalmAbove
        self.isCalmBelow = isCalmBelow
        self.isDrawing = isDrawing
        self.tint = tint
    }

    /// Such a picture is never cut and nothing is written on it.
    public var hasText: Bool { textShare >= 0.03 }

    /// Width over height. Nil for a size no picture has.
    public var aspect: Double? { width > 0 && height > 0 ? Double(width) / Double(height) : nil }
}

/// What is known of a story when its page is chosen.
public struct StoryFacts: Hashable, Sendable {
    /// Whose picture it is, and whether it can grow.
    public enum PictureKind: String, Sendable, CaseIterable { case own, repeated, none, small, poor, drawing }
    public enum PictureShape: String, Sendable, CaseIterable { case tall, square, wide }

    public var id: Int64
    /// The name the reader sees.
    public var source: String
    public var topic: String?
    /// The language the source speaks, as the recipe names it. Nil when nobody said.
    public var language: String?
    /// As a recipe says it: "audio", "video", "text", "forum".
    public var media: String
    public var title: String
    public var text: String?
    public var minutes: Int?
    public var date: Date?
    /// Nil without a picture, and also while it was not measured.
    public var picture: PictureFacts?
    /// It says it has a picture, and nobody measured it yet: nothing about it is known, not even that it is good.
    public var pictureIsUnread: Bool
    /// One cover for many stories.
    public var pictureIsRepeated: Bool
    /// A video short enough to stand as a portrait poster rather than a cinema frame.
    public var isShortVideo: Bool
    /// Already filled: the lane's over the feed's over the app's.
    public var look: FeedLook

    public init(
        id: Int64, source: String, topic: String? = nil, media: String, title: String, text: String? = nil,
        minutes: Int? = nil, date: Date? = nil, picture: PictureFacts? = nil, pictureIsUnread: Bool = false,
        pictureIsRepeated: Bool = false, isShortVideo: Bool = false, language: String? = nil, look: FeedLook
    ) {
        self.id = id
        self.source = source
        self.topic = topic
        self.language = language
        self.media = media
        self.title = title
        self.text = text
        self.minutes = minutes
        self.date = date
        self.picture = picture
        self.pictureIsUnread = pictureIsUnread && picture == nil
        self.pictureIsRepeated = pictureIsRepeated
        self.isShortVideo = isShortVideo
        self.look = look
    }

    /// Nil while it is not known.
    public var pictureKind: PictureKind? {
        if pictureIsUnread { return nil }
        guard let picture, picture.aspect != nil else { return PictureKind.none }
        if pictureIsRepeated { return .repeated }
        if picture.width < 320 { return .poor }
        if picture.width < 560 { return .small }
        return picture.isDrawing ? .drawing : .own
    }

    public var pictureShape: PictureShape? {
        picture?.aspect.map { $0 < 0.9 ? .tall : $0 > 1.2 ? .wide : .square }
    }

    /// A word of mourning, war, violence, disaster or disease in its title or summary, in its language. A language
    /// without a list is not marked.
    public var isGrave: Bool {
        // The summary can be long; a few hundred letters hold the words a list looks for.
        let summary = String((text ?? "").prefix(200))
        let said = [title, summary].filter { !$0.isEmpty }.joined(separator: "\n")
        return GraveWords.mark(said, language: language) ?? false
    }

    /// Whether the picture shows `subject`, one of the values of `shows`. Nil while nobody looked for it.
    func shows(_ subject: String) -> Bool? {
        guard let picture else { return pictureIsUnread ? nil : false }
        switch subject {
        case "face": return !picture.faces.isEmpty
        case "text": return picture.hasText
        default:
            guard let names = Self.labels[subject] else { return false }
            return names.isDisjoint(with: picture.labels) ? (picture.classificationPending == true ? nil : false) : true
        }
    }

    /// What Vision may call each subject.
    private static let labels: [String: Set<String>] = [
        "food": [
            "food", "drink", "fruit", "vegetable", "meal", "dessert", "baked", "meat", "seafood", "tableware", "bowl",
            "plate",
        ],
        "animal": ["animal", "bird", "mammal", "insect", "fish", "dog", "cat", "feline", "canine"],
        "landscape": ["land", "mountain", "hill", "beach", "forest", "field", "ocean", "sky"],
        "building": ["structure", "building", "house", "tower", "bridge"],
        "book": ["book", "bookshelf"],
        "vehicle": ["vehicle", "car", "motorcycle", "bicycle", "train", "aircraft"],
    ]
}

extension StoryCondition {
    /// What is not known yet is not accepted, and neither is its contrary.
    public func accepts(_ story: StoryFacts) -> Bool {
        PreparedCondition(self).holds(for: story, called: story.plainNames)
    }
}

/// Index names once. A story has few possible names, a condition may have hundreds.
struct PreparedCondition: Sendable {
    private let condition: StoryCondition
    private let names: Set<String>
    private let all, any, negated: [PreparedCondition]

    init(_ condition: StoryCondition) {
        self.condition = condition
        names = Set(condition.names.map(RecipeWords.normalized))
        all = condition.all.map(Self.init)
        any = condition.any.map(Self.init)
        negated = condition.not.map { [Self($0)] } ?? []
    }

    func holds(for story: StoryFacts, called: [String]) -> Bool { answer(for: story, called: called) == true }

    /// Whether it holds, or still may when the picture is known.
    func mayHold(for story: StoryFacts, called: [String]) -> Bool { answer(for: story, called: called) != false }

    /// Nil when it depends on something of the picture that is not known yet.
    private func answer(for story: StoryFacts, called: [String]) -> Bool? {
        guard names.isEmpty || called.contains(where: names.contains), condition.matchesFields(of: story)
        else { return false }
        var isKnown = !(story.pictureIsUnread && condition.asksOfPicture)
        if !condition.shows.isEmpty {
            switch Self.isAny(of: condition.shows, where: story.shows) {
            case false?: return false
            case nil: isKnown = false
            case true?: break
            }
        }
        for one in all {
            switch one.answer(for: story, called: called) {
            case false?: return false
            case nil: isKnown = false
            case true?: break
            }
        }
        if !any.isEmpty {
            switch Self.isAny(of: any, where: { $0.answer(for: story, called: called) }) {
            case false?: return false
            case nil: isKnown = false
            case true?: break
            }
        }
        if let denied = negated.first {
            switch denied.answer(for: story, called: called) {
            case true?: return false
            case nil: isKnown = false
            case false?: break
            }
        }
        return isKnown ? true : nil
    }

    /// One yes is enough, and one unknown is enough to not say no.
    private static func isAny<Value>(of values: [Value], where answer: (Value) -> Bool?) -> Bool? {
        var isKnown = true
        for value in values {
            switch answer(value) {
            case true?: return true
            case nil: isKnown = false
            case false?: break
            }
        }
        return isKnown ? false : nil
    }
}

extension StoryCondition {
    /// Anything but what it shows.
    fileprivate var asksOfPicture: Bool { !picture.isEmpty || !shape.isEmpty }

    /// What is asked of a picture nobody measured is left for later.
    fileprivate func matchesFields(of story: StoryFacts) -> Bool {
        (topic.isEmpty || topic.contains { Self.topic(story.topic, isIn: $0) })
            && (media.isEmpty || media.contains(story.media))
            && (picture.isEmpty || story.pictureKind.map { picture.contains($0.rawValue) } ?? true)
            && (shape.isEmpty || story.pictureIsUnread || story.pictureShape.map { shape.contains($0.rawValue) } ?? false)
            && (titleOver.map { story.title.count > $0 } ?? true)
            && (titleUnder.map { story.title.count < $0 } ?? true)
            && (longerThan.map { (story.minutes ?? 0) > $0 } ?? true)
    }

    /// A topic holds its subtopics.
    private static func topic(_ topic: String?, isIn wanted: String) -> Bool {
        guard let topic = topic?.lowercased() else { return false }
        return topic == wanted || topic.hasPrefix(wanted + "/")
    }
}

extension StoryFacts {
    /// The names a condition may call the source by.
    var plainNames: [String] { RecipeWords.names(ofTitle: RecipeWords.normalized(source)) }
}
