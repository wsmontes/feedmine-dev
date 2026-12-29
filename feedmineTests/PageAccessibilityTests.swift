import FeedUIBridge
import SwiftUI
import XCTest
@testable import FeedDomain
@testable import feedmine

/// Pages at large text, with VoiceOver, without motion, and from right to left.
@MainActor
final class PageAccessibilityTests: XCTestCase {

    func testLargeTextTurnsEveryPageIntoOneColumnOfCards() throws {
        let store = try FeedStore(inMemory: true)
        let runtime = try presentation()
        for key in ["mural", "beside", "title-columns", "dates", "quiet-photo"] {
            let form = try house(key)
            let rows = try (0..<form.count).map { try row($0, title: "Story \($0)", form: form) }
            let page = try XCTUnwrap(MainFeedPageRow.pages(of: rows).first)
            for size in [DynamicTypeSize.accessibility1, .accessibility5] {
                let pageView = PageView(page: page, actions: actions)
                    .environment(\.dynamicTypeSize, size)
                let expected = VStack(alignment: .leading, spacing: PageView.cardStackSpacing) {
                    ForEach(page.rows) { row in
                        PageView(page: MainFeedPageRow(id: row.id, form: nil, rows: [row]), actions: self.actions)
                    }
                }
                .environment(\.dynamicTypeSize, size)
                let drawn = try render(inScreen(pageView, store: store, presentation: runtime))
                let column = try render(inScreen(expected, store: store, presentation: runtime))
                XCTAssertEqual(drawn.size, column.size, "\(key) \(size)")
                XCTAssertEqual(drawn.pngData(), column.pngData(), "\(key) \(size)")
            }
        }
    }

    func testAStoryOffersItsActionsByName() {
        let titles = FeedItemView.accessibilityActionTitles(
            isBookmarked: false, pageTitle: "Open Podcast Page", hasSource: true, hasCollection: true,
            hasImage: true, hasURL: true, outsideOffers: ["Chrome"]
        )
        XCTAssertEqual(titles, [
            "Save to Favorites", "Open Podcast Page", "View Source", "Add Source to Collection",
            "Copy Link", "Share as Image", "Share Link", "Chrome",
        ])
        let saved = FeedItemView.accessibilityActionTitles(
            isBookmarked: true, pageTitle: nil, hasSource: false, hasCollection: false,
            hasImage: false, hasURL: false, outsideOffers: []
        )
        XCTAssertEqual(saved, ["Remove", "Copy Link"])
    }

    func testTheReadingOrderOfAStoryIsTitleSourceAndDuration() throws {
        let form = try house("duration-bars")
        let story = try row(
            0, title: "A long title", form: form, source: "The Source", media: "audio", seconds: 600
        )
        let label = PageView.accessibleLabel(for: story)
        let title = try XCTUnwrap(label.range(of: "A long title"))
        let source = try XCTUnwrap(label.range(of: "The Source"))
        let duration = try XCTUnwrap(label.range(of: "10 min"))
        XCTAssertLessThan(title.lowerBound, source.lowerBound, label)
        XCTAssertLessThan(source.lowerBound, duration.lowerBound, label)
    }

    func testWithReduceMotionNothingEntersAnimated() {
        XCTAssertNil(PageMotion.pictureFade(reduceMotion: true), "with reduce motion on nothing enters animated")
        XCTAssertNotNil(PageMotion.pictureFade(reduceMotion: false), "with motion on the picture still fades in")
    }

    func testRightToLeftStartsSideZigzagAndCascadeOnTheRight() throws {
        let picture = CustomForm.Picture.styled(.init(shape: .own, size: .half))
        let forms: [(String, CustomForm)] = [
            ("side", CustomForm(arrange: .side, count: 2, picture: picture)),
            ("zigzag", CustomForm(arrange: .zigzag, count: 2, picture: picture)),
            ("cascade", CustomForm(arrange: .cascade, count: 2, picture: .styled(.init(shape: .own))))
        ]
        for (name, custom) in forms {
            let form = PageForm(key: name, count: 2, energy: 0.5, height: 0.6, isPictureLed: true, custom: custom.saidInFull)
            let red = image(300, 200, .red) { _ in }
            let rows = try (0..<2).map {
                try row($0, title: "Story \($0)", form: form, image: red, facts: PictureFacts(width: 300, height: 200))
            }
            func firstPictureCenter(_ direction: LayoutDirection) throws -> (x: CGFloat, count: Int) {
                let drawn = try render(
                    try pieces(form, rows).environment(\.layoutDirection, direction), scale: 1
                )
                let width = Int(drawn.size.width)
                let pixels = try pixels(of: drawn)
                let limit = Int(drawn.size.height * 0.4)
                var sum = 0, count = 0
                for row in 0..<min(limit, Int(drawn.size.height)) {
                    for column in 0..<width {
                        let pixel = pixels[row * width + column]
                        if pixel.0 > 170 && pixel.1 < 90 && pixel.2 < 90 {
                            sum += column
                            count += 1
                        }
                    }
                }
                return (count > 0 ? CGFloat(sum) / CGFloat(count) : 0, count)
            }
            let left = try firstPictureCenter(.leftToRight)
            let right = try firstPictureCenter(.rightToLeft)
            XCTAssertGreaterThan(left.count, 100, name)
            XCTAssertGreaterThan(right.count, 100, name)
            XCTAssertLessThan(left.x, 195, "\(name) starts on the left in a left-to-right page")
            XCTAssertGreaterThan(right.x, 195, "\(name) starts on the right in a right-to-left page")
        }
    }

    func testTheAppsTextSizeSettingReachesPages() throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "fontSize")
        defer {
            if let saved { defaults.set(saved, forKey: "fontSize") } else { defaults.removeObject(forKey: "fontSize") }
        }
        let form = PageForm(
            key: "own", count: 1, energy: 0.5, height: 0.5, isPictureLed: false,
            custom: CustomForm(arrange: .stack, count: 1, picture: .noPicture).saidInFull
        )
        let rows = try [row(0, title: "A story with a title long enough to wrap", form: form, picture: nil)]
        func height(_ size: String) throws -> CGFloat {
            defaults.set(size, forKey: "fontSize")
            return try render(try pieces(form, rows)).size.height
        }
        let small = try height("small")
        let medium = try height("medium")
        let large = try height("large")
        XCTAssertEqual(medium, try height("medium"))
        XCTAssertGreaterThan(medium, small + 1, "small text must be smaller than medium")
        XCTAssertGreaterThan(large, medium + 1, "large text must be larger than medium")
    }

    // MARK: - Material

    private var actions: PageActions {
        PageActions(
            onOpen: { _ in }, onCopy: {}, onPlaybackFailed: {}, onViewSource: { _ in }, onAddSourceToCollection: { _ in },
            onStoryShown: { _, _ in }
        )
    }

    private func presentation() throws -> MainFeedPresentation {
        let key = "main-feed|preset=everything|box=-"
        let presentation = MainFeedPresentation(
            store: FeedScreenStore { _ in }, sessionStamp: SessionStamp(42), contexts: SurfaceContextAdapters(editionSeed: 1_000)
        )
        presentation.beginSession(contextKey: key)
        return presentation
    }

    private func inScreen(_ view: some View, store: FeedStore, presentation: MainFeedPresentation) -> some View {
        view.frame(width: 390)
            .environment(FeedLoader(store: store))
            .environment(MainFeedRuntime.testing(router: MainFeedIntentRouter(), presentation: presentation) { _, _ in })
            .environment(PageSpace())
    }

    private func house(_ key: String) throws -> PageForm {
        try XCTUnwrap(PageForm.drawn.first { $0.key == key }?.page, key)
    }

    private func pieces(_ form: PageForm, _ rows: [MainFeedRow]) throws -> some View {
        PiecesView(form: try XCTUnwrap(form.custom), rows: rows, width: 390) { $1 }.frame(width: 390)
    }

    private func card(_ ordinal: Int, title: String, source: String, media: String, page: CardPage?) throws -> CardPresentation {
        CardPresentation(
            id: try PublicationCardID(1_000 + Int64(ordinal)), absoluteOrdinal: ordinal, title: title, subtitle: nil,
            media: page?.picture.map { .local(assetDigest: $0.contentDigest) } ?? .none, layout: .hero,
            isBookmarked: false, isRead: false, publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceTitle: source, link: URL(string: "https://example.test/\(ordinal)"), page: page
        )
    }

    private func row(
        _ ordinal: Int, title: String, form: PageForm, source: String = "Source", media: String = "text",
        picture: (Int, Int)? = (900, 600), hasPixels: Bool = true, image given: UIImage? = nil, facts: PictureFacts? = nil,
        seconds: Int? = nil
    ) throws -> MainFeedRow {
        let reference = picture.map {
            PublishedMediaRef(contentDigest: "d\(ordinal)", recipeVersion: 1, pixelWidth: $0.0, pixelHeight: $0.1, mimeType: "image/jpeg")
        }
        let page = CardPage(layout: PublishedLayout(pageStart: 0, slot: ordinal, form: form, screensAbove: 0), picture: reference)
        let pixels = given ?? (hasPixels ? picture.map { image(CGFloat($0.0) / 10, CGFloat($0.1) / 10, .systemTeal) { _ in } } : nil)
        return MainFeedPresentation.sessionRow(
            for: try card(ordinal, title: title, source: source, media: media, page: page),
            image: pixels.map { RenderImage(cacheKey: "d\(ordinal)", image: $0) },
            audio: seconds != nil || media == "audio" ? "https://example.test/\(ordinal).mp3" : nil, facts: facts, seconds: seconds
        )
    }

    private func render(_ view: some View, scale: CGFloat = 1) throws -> UIImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return try XCTUnwrap(renderer.uiImage)
    }

    private func image(_ width: CGFloat, _ height: CGFloat, _ color: UIColor, _ draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: width, height: height))
            draw($0.cgContext)
        }
    }

    private func pixels(of image: UIImage) throws -> [(UInt8, UInt8, UInt8)] {
        let source = try XCTUnwrap(image.cgImage), count = source.width * source.height
        var bytes = [UInt8](repeating: 0, count: count * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: source.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return (0..<count).map { (bytes[$0 * 4], bytes[$0 * 4 + 1], bytes[$0 * 4 + 2]) }
    }
}
