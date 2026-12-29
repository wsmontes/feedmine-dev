import XCTest
@testable import FeedDomain

final class HouseFormsTests: XCTestCase {
    private func facts(
        width: Int = 1200, height: Int = 900, text: Double = 0, faces: [UnitRect] = [],
        subject: UnitRect? = UnitRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3), labels: [String] = []
    ) -> PictureFacts {
        PictureFacts(
            width: width, height: height, textShare: text, faces: faces, subject: subject, labels: labels,
            isCalmAbove: false, isCalmBelow: false
        )
    }

    private func story(
        _ id: Int64, source: String? = nil, media: String = "text", title: String = "A short title",
        text: String? = nil, minutes: Int? = nil, picture: PictureFacts? = nil,
        isShortVideo: Bool = false, isRepeated: Bool = false
    ) -> StoryFacts {
        StoryFacts(
            id: id, source: source ?? "source-\(id)", media: media, title: title, text: text, minutes: minutes,
            picture: picture, pictureIsRepeated: isRepeated, isShortVideo: isShortVideo, look: .magazine
        )
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func material(_ key: String, textShare: Double = 0) -> [StoryFacts] {
        switch key {
        case "full-page":
            return [story(1, picture: facts(width: 1000, height: 1600, text: textShare))]
        case "full-photo":
            return [story(1, picture: facts(width: 1600, height: 900, text: textShare))]
        case "framed-photo":
            return [story(1, picture: facts(width: 1000, height: 1200, text: textShare))]
        case "cinema":
            return [story(1, media: "video", picture: facts(width: 1600, height: 900))]
        case "tall-poster":
            return [story(
                1, media: "video", picture: facts(width: 900, height: 1600, text: textShare), isShortVideo: true
            )]
        case "tall-column":
            return [story(1, picture: facts(width: 900, height: 1600, text: textShare))]
        case "close-up":
            return [story(1, picture: facts(
                width: 1800, height: 1200, text: textShare,
                subject: UnitRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)
            ))]
        case "magnifier":
            return [story(1, picture: facts(
                width: 1200, height: 1200, text: textShare,
                subject: UnitRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4)
            ))]
        case "bite":
            return [story(1, picture: facts(width: 1600, height: 900, text: textShare))]
        case "stamp":
            return [story(1, picture: facts(width: 400, height: 300))]
        case "horizon":
            let anchor = story(
                1, source: "a",
                picture: facts(width: 1200, height: 800, text: textShare, labels: ["mountain"])
            )
            let second = story(2, source: "b", picture: facts(width: 900, height: 900, text: textShare))
            let third = story(3, source: "c", picture: facts(width: 900, height: 900, text: textShare))
            return [anchor, second, third]
        case "diptych":
            return [
                story(1, source: "same", picture: facts(width: 1400, height: 1400, text: textShare)),
                story(2, source: "same", picture: facts(width: 1400, height: 1400, text: textShare)),
            ]
        case "photo-essay":
            return (1...3).map {
                story(Int64($0), source: "same", picture: facts(width: 1200, height: 900, text: textShare))
            }
        case "headline":
            return [story(1, title: "A headline about the city today")]
        case "front-page":
            let anchor = story(1, source: "a", picture: facts(width: 1200, height: 800, text: textShare))
            return [anchor] + (2...5).map { story(Int64($0), source: "s\($0)", title: "Brief story") }
        case "first-lines":
            return [story(1, text: String(repeating: "a", count: 120))]
        case "questions":
            return (1...3).map { story(Int64($0), title: "Why does it happen?") }
        case "fading-titles":
            return (1...4).map { story(Int64($0), media: "audio", title: "Short episode") }
        case "poem":
            return (1...4).map { story(Int64($0), source: "same", title: "Moon") }
        case "notes":
            return (1...3).map { story(Int64($0), title: "A note") }
        case "ledger":
            return (1...5).map { story(Int64($0), title: "A ledger line") }
        case "title-and-thumb":
            return [story(1, picture: facts(width: 400, height: 300))]
        case "series":
            return (1...3).map {
                story(Int64($0), source: "same", media: "audio", picture: facts(width: 800, height: 800), isRepeated: true)
            }
        case "voice":
            return [story(
                1, media: "audio", title: "A voice with a longer title",
                picture: facts(width: 800, height: 800), isRepeated: true
            )]
        case "band":
            return [story(1, media: "audio", picture: facts(width: 800, height: 800), isRepeated: true)]
        case "episode-cover":
            return [story(1, media: "audio", picture: facts(width: 1200, height: 900, text: 0.1))]
        case "fallback":
            return [story(1)]
        default:
            return []
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func withoutMaterial(_ key: String) -> [StoryFacts] {
        switch key {
        case "headline":
            return [story(1, title: String(repeating: "a", count: 100))]
        case "front-page":
            return (1...5).map { story(Int64($0)) }
        case "first-lines":
            return [story(1, text: "short")]
        case "questions":
            return (1...3).map { story(Int64($0), title: String(repeating: "Long title ", count: 10)) }
        case "fading-titles":
            return (1...4).map { story(Int64($0), media: "audio", title: String(repeating: "Long episode ", count: 8)) }
        case "poem":
            return (1...4).map { story(Int64($0), title: "A title longer than twenty six chars") }
        case "notes":
            return (1...3).map { story(Int64($0), picture: facts()) }
        case "ledger":
            return (1...5).map { story(Int64($0), title: String(repeating: "Long ledger ", count: 10)) }
        case "title-and-thumb":
            return [story(1, picture: facts())]
        case "series":
            return (1...3).map { story(Int64($0), media: "audio", picture: facts()) }
        case "voice":
            return [story(1, media: "audio", title: "Short", picture: facts(), isRepeated: true)]
        case "band":
            return [story(1, media: "audio", picture: facts())]
        case "episode-cover":
            return [story(1, media: "audio", picture: facts())]
        case "fallback":
            return []
        default:
            return (1...max(HouseForms.form(for: key)?.count ?? 1, 1)).map { story(Int64($0)) }
        }
    }

    /// Every form takes its material, and nothing else.
    func testEveryFormPicksTheStoriesItsMaterialFits() {
        for form in HouseForms.all {
            let picked = HouseForms.pick(form.key, from: material(form.key))
            XCTAssertEqual(picked?.count, form.count, form.key)
            XCTAssertNil(HouseForms.pick(form.key, from: []), form.key)
            if form.key != "fallback" {
                XCTAssertNil(HouseForms.pick(form.key, from: withoutMaterial(form.key)), form.key)
            }
        }
    }

    /// A form that cuts or covers a picture refuses writing inside it.
    func testFormsThatCutPictureRefuseWritingInsideIt() {
        for form in HouseForms.all where HouseForms.cutsPicture(form.key) {
            let picked = HouseForms.pick(form.key, from: material(form.key, textShare: 0.04))
            XCTAssertNil(picked, form.key)
        }
        // A form that keeps the whole picture can take writing inside it.
        let whole = material("framed-photo", textShare: 0.1)
        XCTAssertEqual(HouseForms.pick("framed-photo", from: whole)?.count, 1)
    }
}
