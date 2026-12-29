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
        minutes: Int? = nil, picture: PictureFacts?, isShortVideo: Bool = false
    ) -> StoryFacts {
        StoryFacts(
            id: id, source: source ?? "source-\(id)", media: media, title: title, minutes: minutes,
            picture: picture, isShortVideo: isShortVideo, look: .magazine
        )
    }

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
            return [story(1, media: "video", picture: facts(width: 900, height: 1600), isShortVideo: true)]
        case "tall-column":
            return [story(1, picture: facts(width: 900, height: 1600, text: textShare))]
        case "close-up":
            return [story(1, picture: facts(width: 1800, height: 1200, text: textShare, subject: UnitRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)))]
        case "magnifier":
            return [story(1, picture: facts(width: 1200, height: 1200, text: textShare, subject: UnitRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4)))]
        case "bite":
            return [story(1, picture: facts(width: 1600, height: 900, text: textShare))]
        case "stamp":
            return [story(1, picture: facts(width: 400, height: 300))]
        case "horizon":
            let anchor = story(1, source: "a", picture: facts(width: 1200, height: 800, text: textShare, labels: ["mountain"]))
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
        default:
            return []
        }
    }

    /// Every form takes its material, and nothing else.
    func testEveryFormPicksTheStoriesItsMaterialFits() {
        for form in HouseForms.pictureLed {
            let picked = HouseForms.pick(form.key, from: material(form.key))
            XCTAssertEqual(picked?.count, form.count, form.key)
            XCTAssertNil(HouseForms.pick(form.key, from: []), form.key)
            let plain = (1...max(form.count, 1)).map {
                story(Int64($0), picture: nil)
            }
            XCTAssertNil(HouseForms.pick(form.key, from: plain), form.key)
        }
    }

    /// A form that cuts or covers a picture refuses writing inside it.
    func testFormsThatCutPictureRefuseWritingInsideIt() {
        for form in HouseForms.pictureLed where HouseForms.cutsPicture(form.key) {
            let picked = HouseForms.pick(form.key, from: material(form.key, textShare: 0.04))
            XCTAssertNil(picked, form.key)
        }
        // A form that keeps the whole picture can take writing inside it.
        let whole = material("framed-photo", textShare: 0.1)
        XCTAssertEqual(HouseForms.pick("framed-photo", from: whole)?.count, 1)
    }
}
