import Foundation
@testable import FeedDomain

/// The stories the magazine was first tried on, without their titles, names or addresses.
enum LookStories {
    struct Entry: Decodable {
        struct Picture: Decodable {
            let width: Int, height: Int, textShare: Double, faces: [UnitRect], subject: UnitRect?
            let labels: [String], calmAbove: Double, calmBelow: Double, tint: String
        }

        let id: Int64, source: String, single: Bool, topic: String?, media: String, title: String
        let minutes: Int?, textLength: Int, day: String?, expectedKind: String, picture: Picture?

        var story: StoryFacts {
            StoryFacts(
                id: id, source: source, topic: topic,
                media: ["podcast": "audio", "article": "text", "short": "video"][media] ?? media,
                title: title, text: String(repeating: "a", count: textLength), minutes: minutes,
                date: day.flatMap { try? Date($0, strategy: .iso8601.year().month().day()) },
                picture: picture.map {
                    PictureFacts(
                        width: $0.width, height: $0.height, textShare: $0.textShare, faces: $0.faces,
                        subject: $0.subject, labels: $0.labels, isCalmAbove: $0.calmAbove < 15,
                        isCalmBelow: $0.calmBelow < 15, isDrawing: expectedKind == "drawing", tint: $0.tint
                    )
                },
                pictureIsRepeated: expectedKind == "repeated", isShortVideo: media == "short", look: .magazine
            )
        }
    }

    static let entries: [Entry] = {
        let file = Bundle.module.resourceURL!.appendingPathComponent("LookFixtures/stories.json")
        return try! JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
    }()

    static let mixed = entries.filter { !$0.single }.map(\.story)
    static let single = entries.filter(\.single).map(\.story)
    /// 26 episodes with one cover.
    static let oneCover = single.filter(\.pictureIsRepeated)

    static let materials: [(name: String, stories: [StoryFacts])] = {
        var materials: [(name: String, stories: [StoryFacts])] = [("mixed", mixed)]
        for source in Set(single.map(\.source)).sorted() {
            materials.append((source, single.filter { $0.source == source }))
        }
        materials.append(("audio", mixed.filter { $0.media == "audio" }))
        materials.append(("no photo", mixed.filter { $0.pictureKind != .own }))
        return materials
    }()

    static let calm = FeedLook(
        base: .magazine, image: 0.65, density: 0.35, boldness: 0.15, variety: 0.7,
        rhythm: .init(opening: 0.6, rest: 0.25, settleAfter: 2, peakEvery: 12),
        never: ["comic", "questions", "slanted", "headline"]
    )
    static let faces = CustomForm(
        name: "Rostos", arrange: .grid, count: 3, columns: 3,
        picture: .styled(.init(shape: .circle, focus: .face)), title: .init(size: .small), background: "#f2c14e",
        energy: 0.6, needs: .init(shows: ["face"])
    )
    static let looks: [(name: String, look: FeedLook)] = [
        ("magazine", .magazine), ("cards", .cards), ("calm", calm),
        ("compact", FeedLook(
            base: .magazine, image: 0.35, density: 1, boldness: 0.4, variety: 0.7,
            rhythm: .init(opening: 0.6, rest: 0.3, settleAfter: 1, peakEvery: 9)
        )),
        ("pictures", FeedLook(
            base: .magazine, image: 1, density: 0.2, boldness: 0.8, variety: 0.8,
            rhythm: .init(opening: 1, rest: 0.7, settleAfter: 6, peakEvery: 4)
        )),
        ("rules", FeedLook(
            base: .cards,
            rules: [
                .init(when: .init(picture: ["own"], shows: ["face"]), use: ["faces"]),
                .init(when: .init(topic: ["science"]), use: ["card"]),
                .init(when: .init(media: ["audio"]), use: ["duration-bars", "records", "card"]),
                .init(when: .init(topic: ["books"]), use: ["shelf", "object"]),
            ],
            custom: ["faces": faces]
        )),
    ].map { ($0.0, $0.1.filled(over: $0.1.base == .cards ? .cards : .magazine)) }

    /// As the feed hands them over: formats take turns, topics have a quota, and each source speaks once per round.
    static func arrive(_ pool: [StoryFacts], seed: UInt64, look: FeedLook = .magazine) -> [StoryFacts] {
        let quota = [
            "news": 11, "stories": 17, "science": 17, "history": 17, "ideas": 17, "books": 23, "arts": 23, "money": 49,
            "sport": 49, "games": 86,
        ]
        var chance = SplitMix(state: seed)
        var lines = Dictionary(grouping: pool, by: \.source).sorted { $0.key < $1.key }.map { source, stories in
            (source: source, luck: Double(chance.next() >> 11), stories: stories.sorted { $0.id < $1.id }[...], round: 0)
        }
        var lastMedia: [String: Int] = [:], lastTopic: [String: Int] = [:], topic = ""
        return (1...max(1, pool.count)).compactMap { turn in
            let ranked = lines.indices.compactMap { index -> (index: Int, key: [Double])? in
                guard let story = lines[index].stories.first else { return nil }
                let own = story.topic ?? "", every = quota[own] ?? 34
                return (index, [
                    Double(lines[index].round), Double(lastMedia[story.media] ?? -1), own == topic ? 1 : 0,
                    -Double(turn - (lastTopic[own] ?? -every) - every) / Double(every), lines[index].luck,
                ])
            }
            guard let next = ranked.min(by: { $0.key.lexicographicallyPrecedes($1.key) })?.index else { return nil }
            var story = lines[next].stories.removeFirst()
            lines[next].round += 1
            topic = story.topic ?? ""
            lastMedia[story.media] = turn
            lastTopic[topic] = turn
            story.look = look
            return story
        }
    }
}

extension [StoryFacts] {
    func wearing(_ look: FeedLook) -> [StoryFacts] {
        map {
            var story = $0
            story.look = look
            return story
        }
    }
}

struct SplitMix {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
