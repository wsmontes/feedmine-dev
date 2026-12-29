import FeedDomain
import FeedUIBridge
import SwiftUI
import XCTest
@testable import feedmine

/// The picture-led forms with their own drawing, at both widths, with short and long titles, in both themes.
@MainActor
final class HouseFormDrawingTests: XCTestCase {
    private let shortTitle = "Twenty letters title"
    private let longTitle = "The very long story of a town that decided to move its own river, stone by stone, over eleven winters and one spring, and then kept on going into the hills east"

    func testEveryPictureFormDrawsWholeTitlesAtBothWidthsAndThemes() throws {
        for house in HouseForms.all {
            let form = PageForm(
                key: house.key, count: house.count, energy: house.energy, height: house.height,
                isPictureLed: house.isPictureLed, custom: nil
            )
            for width in [375.0, 430.0] as [CGFloat] {
                for title in [shortTitle, longTitle] {
                let rows = try (0..<form.count).map { index in
                    try row(index, title: title, form: form, source: "Source \(index)", image: photoWithFace().0)
                }
                    for scheme in [ColorScheme.light, .dark] {
                        let view = HouseFormView(form: form, rows: rows, width: width) { _, drawing in drawing }
                            .environment(\.colorScheme, scheme)
                        let (drawn, texts) = try renderReadingText(view)
                        let name = "\(form.key) \(Int(width)) \(title.count) \(scheme == .light ? "light" : "dark")"
                        XCTAssertGreaterThanOrEqual(drawn.size.height, CGFloat(form.count) * 44, name)
                        XCTAssertEqual(drawn.size.width, width, accuracy: 0.5, name)
                        let drawnTitles = texts.map { text -> (length: Int, truncated: Bool) in
                            let lines = text.map { $0.flatMap(\.characterIndices) }
                            guard let first = lines.joined().min(),
                                  let last = lines.flatMap({ $0 }).max() else { return (0, text.isTruncated) }
                            return (first.distance(to: last) + 1, text.isTruncated)
                        }
                        let length = (title as NSString).length
                        if form.key == "headline" {
                            // Capitular: the first letter is a drop cap and the rest is the title line.
                            let rest = drawnTitles.filter { $0.length == length - 1 && !$0.truncated }
                            XCTAssertGreaterThanOrEqual(rest.count, 1, "\(name): the headline is whole")
                            XCTAssertFalse(drawnTitles.contains { $0.length > 20 && $0.truncated }, "\(name): a title was cut")
                        } else {
                            let whole = drawnTitles.filter { $0.length == length && !$0.truncated }
                            XCTAssertGreaterThanOrEqual(whole.count, form.count, "\(name): every title is whole")
                            XCTAssertFalse(drawnTitles.contains { $0.length > 20 && $0.truncated }, "\(name): a title was cut")
                        }
                    }
                }
            }
            let contrast = HouseForms.typeLed.contains { $0.key == house.key }
                ? TypeFormColors.contrast(for: house.key, first: nil)
                : PictureFormColors.contrast(for: house.key, first: nil)
            XCTAssertGreaterThanOrEqual(contrast, 4.5, house.key)
        }
        XCTAssertGreaterThanOrEqual(
            LookColor.contrast(PictureFormColors.overlayPanel, PictureFormColors.overlayInk), 4.5
        )
    }

    // MARK: - Cropping and focus

    private func photoWithFace() -> (UIImage, UnitRect) {
        let face = UnitRect(x: 0.7, y: 0.1, width: 0.15, height: 0.2)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 840, y: 90, width: 180, height: 180))
        }
        return (image, face)
    }

    private func hasRed(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            return false
        }
        let width = cg.width, height = cg.height, rowBytes = cg.bytesPerRow
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let offset = y * rowBytes + x * 4
                if bytes[offset] > 200 && bytes[offset + 1] < 100 && bytes[offset + 2] < 100 { return true }
            }
        }
        return false
    }

    func testAPictureIsNeverCutWhenItsFactsAreMissingOrShowWriting() throws {
        let form = PageForm(key: "full-photo", count: 1, energy: 0.5, height: 0.5, isPictureLed: true, custom: nil)
        let image = photoWithFace().0
        let missing = try row(0, title: "Title", form: form, source: "S", unmeasured: true, image: image)
        let drawn = try render(HousePicture(row: missing, fixedRatio: 0.5).frame(width: 200))
        XCTAssertEqual(drawn.size.width / drawn.size.height, 4.0 / 3.0, accuracy: 0.03)
        let writing = try row(
            0, title: "Title", form: form, source: "S",
            facts: PictureFacts(width: 1200, height: 900, textShare: 0.2, faces: [], subject: nil, labels: [],
                isCalmAbove: false, isCalmBelow: false),
            image: image
        )
        let shown = try render(HousePicture(row: writing, fixedRatio: 0.5).frame(width: 200))
        XCTAssertEqual(shown.size.width / shown.size.height, 4.0 / 3.0, accuracy: 0.03)
    }

    func testACutKeepsTheFace() throws {
        let (image, face) = photoWithFace()
        let form = PageForm(key: "full-photo", count: 1, energy: 0.5, height: 0.5, isPictureLed: true, custom: nil)
        let facts = PictureFacts(
            width: 1200, height: 900, textShare: 0, faces: [face], subject: nil, labels: [],
            isCalmAbove: false, isCalmBelow: false
        )
        let row = try row(0, title: "Title", form: form, source: "S", facts: facts, image: image)
        let drawn = try render(HousePicture(row: row, fixedRatio: 0.5).frame(width: 200))
        XCTAssertEqual(drawn.size.width / drawn.size.height, 0.5, accuracy: 0.03)
        XCTAssertTrue(hasRed(drawn), "the kept cut must show the face, not the middle")
    }

    func testABitePanelStaysOnThePage() throws {
        let form = PageForm(
            key: "bite", count: 1, energy: 1, height: 0.75, isPictureLed: true, custom: nil
        )
        let row = try row(0, title: longTitle, form: form, source: "Source", image: photoWithFace().0)
        let drawn = try render(HouseFormView(form: form, rows: [row], width: 375) { _, drawing in drawing })
        let imageHeight = (375.0 - 36.0) / (1200.0 / 900.0)
        XCTAssertGreaterThan(
            drawn.size.height, imageHeight + 20,
            "the title panel sits below the photo with 46 pt overlap instead of spilling over it"
        )
    }

    // MARK: - Stories and drawing

    private func card(
        _ ordinal: Int, title: String, source: String, media: String, page: CardPage
    ) throws -> CardPresentation {
        CardPresentation(
            id: try PublicationCardID(1_000 + Int64(ordinal)), absoluteOrdinal: ordinal, title: title, subtitle: nil,
            media: .local(assetDigest: "d\(ordinal)"), layout: .hero, isBookmarked: false, isRead: false,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), sourceTitle: source,
            link: URL(string: "https://example.test/\(ordinal)"), page: page
        )
    }

    private func row(
        _ ordinal: Int, title: String, form: PageForm, source: String, facts stated: PictureFacts? = nil,
        unmeasured: Bool = false, image: UIImage? = nil
    ) throws -> MainFeedRow {
        let reference = PublishedMediaRef(
            contentDigest: "d\(ordinal)", recipeVersion: 1, pixelWidth: 1200, pixelHeight: 900, mimeType: "image/jpeg"
        )
        let page = CardPage(
            layout: PublishedLayout(pageStart: 0, slot: ordinal, form: form, screensAbove: 0), picture: reference
        )
        let facts: PictureFacts? = unmeasured ? nil : (stated ?? PictureFacts(
            width: 1200, height: 900, textShare: 0, faces: [],
            subject: UnitRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3), labels: [],
            isCalmAbove: false, isCalmBelow: false
        ))
        return MainFeedPresentation.sessionRow(
            for: try card(ordinal, title: title, source: source, media: "text", page: page),
            image: image.map { RenderImage(cacheKey: "d\(ordinal)", image: $0) },
            audio: nil, facts: facts, seconds: nil
        )
    }

    private func render(_ view: some View) throws -> UIImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return try XCTUnwrap(renderer.uiImage)
    }

    private final class Texts { var layouts: [Text.Layout] = [] }

    private func renderReadingText(_ view: some View) throws -> (image: UIImage, texts: [Text.Layout]) {
        let texts = Texts()
        let image = try render(view.overlayPreferenceValue(Text.LayoutKey.self) { drawn in
            let _ = texts.layouts = drawn.map(\.layout)
            Color.clear
        })
        return (image, texts.layouts)
    }
}
