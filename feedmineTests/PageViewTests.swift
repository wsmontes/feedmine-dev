import FeedUIBridge
import SwiftUI
import XCTest
@testable import FeedDomain
@testable import feedmine

/// The pages the engine publishes, as the screen draws them.
@MainActor
final class PageViewTests: XCTestCase {

    // MARK: - From cards to pages

    func testStoriesPublishedAsOnePageAreOneRowOfTheList() throws {
        let presentation = try presentation(showing: 0..<9) { ordinal in
            ordinal < 4 ? (0, try house("mural")) : ordinal < 5 ? nil : (5, try house("dates"))
        }
        let pages = presentation.sections.flatMap(\.pages)
        XCTAssertEqual(pages.map(\.form?.key), ["mural", nil, "dates"])
        XCTAssertEqual(pages.map { $0.rows.map(\.card.absoluteOrdinal) }, [[0, 1, 2, 3], [4], [5, 6, 7, 8]])
        XCTAssertEqual(pages.map(\.id), [0, 4, 5].map { rows(presentation)[$0].id }, "a page goes by its first story")
        XCTAssertEqual(presentation.pageOfStory.count, 8)
        XCTAssertEqual(presentation.pageOfStory[rows(presentation)[7].id], rows(presentation)[5].id)
    }

    func testAFeedOfCardsHasOneRowForEachCardUnderItsOwnName() throws {
        let presentation = try presentation(showing: 0..<6) { _ in nil }
        let pages = presentation.sections.flatMap(\.pages)
        XCTAssertTrue(pages.allSatisfy { $0.form == nil && $0.rows.count == 1 })
        XCTAssertEqual(pages.map(\.id), rows(presentation).map(\.id))
        XCTAssertTrue(presentation.pageOfStory.isEmpty)
        XCTAssertTrue(rows(presentation).allSatisfy { $0.facts == nil })
    }

    func testAPageThatLosesAStoryBecomesCardsInTheSameOrder() throws {
        let presentation = try presentation(showing: 0..<8) { (($0 / 4) * 4, try house("mural")) }
        XCTAssertEqual(presentation.sections.flatMap(\.pages).map(\.form?.key), ["mural", "mural"])
        presentation.turnedOff = { $0 == "https://source.test/2" }
        presentation.sourcesChanged()
        let pages = presentation.sections.flatMap(\.pages)
        XCTAssertEqual(pages.map(\.form?.key), [nil, nil, nil, "mural"])
        XCTAssertEqual(pages.flatMap(\.rows).map(\.card.absoluteOrdinal), [0, 1, 3, 4, 5, 6, 7])
    }

    /// The window of the session ends anywhere. Half a page drawn as cards would become a page in front of the reader.
    func testAPageWaitsForItsLastStory() throws {
        let page: (Int) throws -> (Int, PageForm)? = { (($0 / 4) * 4, try self.house("mural")) }
        let presentation = try presentation(showing: 0..<6, in: page)
        XCTAssertEqual(rows(presentation).map(\.card.absoluteOrdinal), [0, 1, 2, 3])
        XCTAssertFalse(presentation.hidesEveryCard)
        try show(1..<8, in: presentation, sequence: 2, page)
        XCTAssertEqual(rows(presentation).map(\.card.absoluteOrdinal), Array(0..<8))
        XCTAssertEqual(presentation.sections.flatMap(\.pages).map(\.form?.key), ["mural", "mural"])
    }

    func testAFormWithNoDrawingHereIsCards() throws {
        let form = PageForm(key: "plates", count: 3, energy: 0.7, height: 0.8, isPictureLed: true, custom: nil)
        let presentation = try presentation(showing: 0..<3) { _ in (0, form) }
        XCTAssertEqual(presentation.sections.flatMap(\.pages).map(\.form), [nil, nil, nil])
    }

    /// Measures that come after a page was drawn wait for its next time: its cuts and its colors stay.
    func testAPageKeepsTheMeasuresItWasFirstDrawnWith() throws {
        let page: (Int) throws -> (Int, PageForm)? = { _ in (0, try self.house("mural")) }
        let presentation = try presentation(showing: 0..<4, in: page)
        XCTAssertNil(rows(presentation)[0].facts)
        try show(0..<4, in: presentation, sequence: 2, facts: PictureFacts(width: 600, height: 400, tint: "#ff0000"), page)
        XCTAssertNil(rows(presentation)[0].facts)

        let other = try self.presentation(showing: 0..<4, facts: PictureFacts(width: 600, height: 400), in: page)
        XCTAssertNotNil(rows(other)[0].facts)
        try show(4..<8, in: other, sequence: 2, { _ in (4, try self.house("mural")) })
        XCTAssertNotNil(rows(other)[0].facts, "a page passed keeps them without its pixels")
    }

    func testAStoryOfATallPageIsOnScreenByItself() {
        let screen = StoriesOnScreen()
        screen.rows = ["card", "a"]
        XCTAssertEqual(screen.ids(pageOfStory: [:]), ["card", "a"])
        let pages = ["a": "a", "b": "a", "c": "a"]
        XCTAssertEqual(screen.ids(pageOfStory: pages), ["card"], "a page on screen says nothing of its stories")
        screen.note("b", isShown: true)
        screen.note("gone", isShown: true)
        screen.rows = []
        XCTAssertEqual(screen.ids(pageOfStory: pages), ["b"])
        screen.note("b", isShown: false)
        XCTAssertEqual(screen.ids(pageOfStory: pages), [])
    }

    // MARK: - Color

    func testInkCanBeReadOnAnyColor() {
        var seed: UInt64 = 7
        let colors = (0..<200).map { _ in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return String(format: "#%06x", Int(seed >> 40))
        }
        for color in colors + ["#000000", "#ffffff", "#757575", "#767676", "#777777"] {
            XCTAssertGreaterThanOrEqual(contrast(rgb(LookColor.ink(on: color)), rgb(Color(hex: color))), 4.5, color)
        }
    }

    /// White over the shade, on a picture that is itself white.
    func testATitleOverAPictureCanBeRead() {
        let shaded = CGFloat(1 - PiecesView<EmptyView>.shade)
        XCTAssertGreaterThanOrEqual(contrast([1, 1, 1], [shaded, shaded, shaded]), 4.5)
    }

    // MARK: - Cuts

    func testACutHoldsTheWholeFaceInEveryShape() {
        let faces = [
            UnitRect(x: 0, y: 0, width: 0.2, height: 0.2), UnitRect(x: 0.8, y: 0.75, width: 0.2, height: 0.25),
            UnitRect(x: 0.4, y: 0.1, width: 0.2, height: 0.5), UnitRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9),
        ]
        for aspect in [0.5, 0.8, 1, 1.5, 2.4] as [CGFloat] {
            for ratio in [1, 0.8, 16.0 / 9] as [CGFloat] {
                for face in faces {
                    for comesClose in [false, true] {
                        let part = FocusedImage.part(of: aspect, in: ratio, keeping: face, comesClose: comesClose, pixels: 1000)
                        let name = "\(face) of \(aspect) in \(ratio)"
                        XCTAssertLessThanOrEqual(part.minX, face.x + 0.0001, name)
                        XCTAssertLessThanOrEqual(part.minY, face.y + 0.0001, name)
                        XCTAssertGreaterThanOrEqual(part.maxX, face.x + face.width - 0.0001, name)
                        XCTAssertGreaterThanOrEqual(part.maxY, face.y + face.height - 0.0001, name)
                        XCTAssertEqual(part.width * aspect / part.height, ratio, accuracy: 0.001, "not stretched: \(name)")
                    }
                }
            }
        }
    }

    /// The same, on the pixels: a red face in a corner of a blue picture.
    func testTheFaceIsDrawnWhole() throws {
        let picture = image(600, 300, .blue) { UIColor.red.setFill(); $0.fill(CGRect(x: 480, y: 30, width: 90, height: 90)) }
        let face = UnitRect(x: 0.8, y: 0.1, width: 0.15, height: 0.3)
        for ratio in [1, 0.8, 16.0 / 9] as [CGFloat] {
            for direction in [LayoutDirection.leftToRight, .rightToLeft] {
                let drawn = try render(
                    FocusedImage(image: RenderImage(cacheKey: "p", image: picture), ratio: ratio, focus: face)
                        .frame(width: 180).environment(\.layoutDirection, direction)
                )
                XCTAssertEqual(drawn.size.width / drawn.size.height, ratio, accuracy: 0.02)
                // The picture fills the frame, so its scale is known, and with it how many pixels are of the face.
                let scale = max(drawn.size.width / 600, drawn.size.height / 300)
                let red = try pixels(of: drawn).count { $0.0 > 200 && $0.2 < 60 }
                XCTAssertEqual(CGFloat(red), pow(90 * scale, 2), accuracy: pow(90 * scale, 2) * 0.12, "\(ratio) \(direction)")
            }
        }
    }

    func testWhatACutKeepsComesFromTheFacesFirst() {
        let small = UnitRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1), large = UnitRect(x: 0.7, y: 0.1, width: 0.2, height: 0.3)
        var facts = PictureFacts(width: 1000, height: 1000, faces: [small, large], subject: UnitRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(facts.kept(in: 1, for: .subject)?.width ?? 0, 0.8, accuracy: 0.001, "both faces")
        XCTAssertEqual(facts.kept(in: 0.5, for: .subject)?.x ?? 0, 0.7, accuracy: 0.001, "they do not fit: the largest")
        XCTAssertEqual(facts.kept(in: 1, for: .face)?.x ?? 0, 0.7, accuracy: 0.001)
        facts.faces = []
        XCTAssertEqual(facts.kept(in: 2, for: .subject), UnitRect(x: 0.5, y: 0.5, width: 0, height: 0), "its middle")
    }

    // MARK: - Drawing

    private let titles = [
        "Lua", "Donaudampfschifffahrtsgesellschaftskapitän erzählt",
        "The very long story of a town that decided to move its own river, stone by stone, over eleven winters and one spring",
        "一座小城决定用十一个冬天把自己的河流一块石头一块石头地搬走",
        "Constitucionalidade e responsabilidades", "كيف قررت مدينة صغيرة أن تنقل نهرها",
    ]

    func testEveryHouseFormIsDrawnWithItsTitlesWhole() throws {
        for form in PageForm.drawn.map(\.page) {
            for start in titles.indices {
                let own = (0..<form.count).map { titles[(start + $0) % titles.count] }
                let page = try own.enumerated().map { try row($0, title: $1, form: form) }
                let (drawn, texts) = try renderReadingText(pieces(form, page))
                XCTAssertGreaterThan(drawn.size.height, CGFloat(form.count) * 44, form.key)
                XCTAssertEqual(drawn.size.width, 390, form.key)
                XCTAssertFalse(texts.isEmpty, form.key)
                for text in texts { XCTAssertFalse(text.isTruncated && text.flatMap { $0 }.count > 40, form.key) }
                try assertTitlesAreWhole(own, in: texts, form.key)
            }
        }
    }

    /// In any piece that narrows the column, a word is never broken.
    func testNoArrangementBreaksAWord() throws {
        for arrange in CustomForm.Arrangement.allCases {
            for size in CustomForm.TitleStyle.Size.allCases {
                for place in CustomForm.TitleStyle.Place.allCases {
                    let custom = CustomForm(
                        arrange: arrange, count: 6, columns: arrange == .grid ? 3 : nil, lead: true,
                        picture: .styled(.init(shape: .square)), title: .init(place: place, size: size)
                    )
                    let form = PageForm(key: "own", count: 6, energy: 0.5, height: 0.75, isPictureLed: true, custom: custom.saidInFull)
                    let page = try titles.enumerated().map { try row($0, title: $1, form: form, facts: PictureFacts(width: 900, height: 600)) }
                    let name = "\(arrange) \(size) \(place)"
                    try assertTitlesAreWhole(titles, in: renderReadingText(pieces(form, page)).texts, name)
                }
            }
        }
    }

    /// Stories with equal parts of a page are set alike, whatever the length of their titles. Only a lead is larger, and
    /// only `descending` changes from one to the next.
    func testEqualStoriesHaveTitlesOfOneSize() throws {
        let titles = [
            "Moon", "A title that is a little longer than the others around it",
            "The very long story of a town that decided to move its own river, stone by stone, over eleven winters",
            "Constitucionalidade", "Another short one",
        ]
        func sizes(_ custom: CustomForm, picture: @escaping (Int) -> (Int, Int)? = { _ in (900, 600) }) throws -> [CGFloat] {
            let form = PageForm(key: "own", count: 5, energy: 0.5, height: 0.7, isPictureLed: true, custom: custom.saidInFull)
            let page = try titles.enumerated().map {
                try row($0, title: $1, form: form, picture: picture($0), facts: PictureFacts(width: 900, height: 600))
            }
            let texts = try renderReadingText(pieces(form, page)).texts
            return try titles.map { title in
                let own = try XCTUnwrap(texts.first { (characters(of: $0).joined().max() ?? -1) == title.count - 1 }, title)
                return try XCTUnwrap(own.first).typographicBounds.ascent.rounded()
            }
        }
        var forms = PageForm.drawn.compactMap(\.page.custom).filter { $0.title?.size != .descending }
        for arrange in CustomForm.Arrangement.allCases {
            for place in CustomForm.TitleStyle.Place.allCases {
                forms.append(CustomForm(arrange: arrange, picture: .styled(.init(shape: .square)), title: .init(place: place, size: .large)))
            }
        }
        for custom in forms {
            let name = "\(custom.arrange!) \(custom.title?.place?.rawValue ?? "")"
            XCTAssertEqual(Set(try sizes(custom)).count, 1, name)
            // One without its picture has a wider column, and is still set like the others.
            XCTAssertEqual(Set(try sizes(custom) { $0 == 0 ? nil : $0 == 1 ? (300, 200) : (900, 600) }).count, 1, name)
        }
        let led = try sizes(CustomForm(arrange: .grid, columns: 2, lead: true, picture: .noPicture, title: .init(size: .small)))
        XCTAssertGreaterThan(led[0], led[1])
        XCTAssertEqual(Set(led.dropFirst()).count, 1)
        XCTAssertGreaterThan(Set(try sizes(CustomForm(picture: .noPicture, title: .init(size: .descending)))).count, 2)
    }

    func testATitleShrinksOnlyToItsMinimum() {
        func size(_ title: String, _ width: CGFloat) -> CGFloat {
            PageTitle.size(of: title, .huge, slot: 0, leads: false, in: width, textSize: .large)
        }
        XCTAssertEqual(size("Lua", 354), 42)
        XCTAssertLessThan(size("Constitucionalidade", 200), 42)
        XCTAssertEqual(size("Donaudampfschifffahrtsgesellschaftskapitän", 100), 13)
        XCTAssertFalse(PageTitle.fits("Donaudampfschifffahrtsgesellschaftskapitän", in: 100, textSize: .large))
        XCTAssertGreaterThan(size(titles[3], 200), 30, "a line of Chinese breaks between any two characters")
    }

    /// The place is there before the picture, so what comes late, or never, moves nothing.
    func testThePageHasItsHeightWithoutItsPictures() throws {
        for form in PageForm.drawn.map(\.page) where form.custom?.pictureStyle != nil {
            func height(_ hasPixels: Bool) throws -> CGFloat {
                try render(pieces(form, try (0..<form.count).map {
                    try row($0, title: "Title \($0)", form: form, hasPixels: hasPixels, facts: PictureFacts(width: 900, height: 600))
                })).size.height
            }
            XCTAssertEqual(try height(true), try height(false), form.key)
        }
    }

    func testAStoryPublishedWithoutAPictureLeavesNoHole() throws {
        let form = try house("quiet-photo")
        func height(_ hasPicture: Bool) throws -> CGFloat {
            try render(pieces(form, [try row(0, title: "Title", form: form, picture: hasPicture ? (900, 600) : nil)])).size.height
        }
        // The picture and the space under it are gone, and nothing else.
        XCTAssertEqual(try height(true) - height(false), 354 / 1.5 + 10, accuracy: 1)
        XCTAssertLessThan(try height(false), 110)
    }

    /// One with writing in it, or that nobody measured, is drawn in its own proportion whatever the form asks.
    func testAPictureWithWritingIsNeverCut() throws {
        let style = CustomForm.PictureStyle(shape: .circle, focus: .subject, size: .full)
        let form = try house("quiet-photo")
        func picture(_ facts: PictureFacts?) throws -> StoryPicture {
            try XCTUnwrap(StoryPicture(try row(0, title: "T", form: form, facts: facts), style, in: 300))
        }
        XCTAssertEqual(try picture(PictureFacts(width: 900, height: 600, textShare: 0.1)).height, 200)
        XCTAssertEqual(try picture(nil).height, 200)
        XCTAssertEqual(try picture(PictureFacts(width: 900, height: 600)).height, 300)
    }

    func testABarIsAsLongAsItsEpisode() throws {
        let form = try house("duration-bars")
        let page = try [600, 1200, 300, 2400].enumerated().map { index, seconds in
            try row(index, title: "Episode \(index)", form: form, facts: PictureFacts(width: 9, height: 9, tint: "#ffffff"), seconds: seconds)
        }
        XCTAssertEqual(page.map(\.card.affordances.playing), ["10 min", "20 min", "5 min", "40 min"])
        let drawn = try render(pieces(form, page))
        let width = Int(drawn.size.width), all = try pixels(of: drawn)
        // The longest dark run of each line of pixels: the bars are the only ones longer than a letter.
        var bars: [Int] = []
        for y in 0..<Int(drawn.size.height) {
            var run = 0, longest = 0
            for x in 0..<width {
                run = all[y * width + x].0 < 40 ? run + 1 : 0
                longest = max(longest, run)
            }
            if longest > 35, bars.last != longest { bars.append(longest) }
        }
        for wanted in [88, 177, 44, 354] { XCTAssertTrue(bars.contains { abs($0 - wanted) <= 2 }, "\(wanted) in \(bars)") }
    }

    /// Draws every form with real pictures, light and dark, for a person to look at. The pictures are never in the
    /// repository: `TEST_RUNNER_PAGE_GALLERY` names a folder with them.
    func testDrawTheGallery() throws {
        guard let path = ProcessInfo.processInfo.environment["PAGE_GALLERY"] else { throw XCTSkip("no pictures given") }
        struct Story: Decodable {
            let source, title: String, media: String, picture: String?, seconds: Int?, day: Int, facts: PictureFacts?
        }
        struct Page: Decodable { let name: String, custom: CustomForm?, stories: [Story] }
        let folder = URL(filePath: path)
        for page in try JSONDecoder().decode([Page].self, from: Data(contentsOf: folder.appending(path: "pages.json"))) {
            let form = try page.custom.map {
                PageForm(key: page.name, count: page.stories.count, energy: 0.5, height: 0.7, isPictureLed: true, custom: $0.saidInFull)
            } ?? house(page.name)
            let rows = try page.stories.enumerated().map { index, story in
                let image = story.picture.flatMap { UIImage(contentsOfFile: folder.appending(path: $0).path) }
                return try row(
                    index, title: story.title, form: form, source: story.source, media: story.media,
                    picture: story.facts.map { ($0.width, $0.height) }, image: image, facts: story.facts,
                    seconds: story.seconds, published: Date(timeIntervalSinceNow: -86_400 * Double(story.day))
                )
            }
            for scheme in [ColorScheme.light, .dark] {
                let paper = PaletteFamily.allCases[0].pageTint(for: .morning)
                let drawn = try render(pieces(form, rows).background(paper).environment(\.colorScheme, scheme), scale: 2)
                try XCTUnwrap(drawn.pngData()).write(to: folder.appending(path: "\(page.name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }

    /// Nothing is written on a picture nobody looked at, or that has writing of its own.
    func testATitleGoesOverAPictureOnlyWhenItIsKnownToHaveNoWriting() throws {
        let custom = CustomForm(picture: .styled(.init(shape: .own)), title: .init(place: .over)).saidInFull
        let form = PageForm(key: "own", count: 1, energy: 0.5, height: 0.5, isPictureLed: true, custom: custom)
        func height(_ facts: PictureFacts?) throws -> CGFloat {
            try render(pieces(form, [try row(0, title: "Title", form: form, facts: facts)])).size.height
        }
        // 354 wide, in the proportion of the picture, with the margins of the page: nothing under it.
        let picture = 354 / 1.5 + 44
        XCTAssertEqual(try height(PictureFacts(width: 900, height: 600)), picture, accuracy: 1)
        XCTAssertGreaterThan(try height(nil), picture + 30)
        XCTAssertGreaterThan(try height(PictureFacts(width: 900, height: 600, textShare: 0.1)), picture + 30)
    }

    /// The story is one element for VoiceOver, so what is drawn of it is said, in the language of the app.
    func testAStorySaysWhatIsDrawnOfIt() throws {
        let form = try house("dates"), date = Date(timeIntervalSince1970: 1_700_000_000)
        let plain = try row(0, title: "Title", form: form, source: "Paper", published: date)
        let day = try XCTUnwrap(form.custom?.day(of: plain))
        XCTAssertTrue(day.contains("2023"))
        XCTAssertEqual(
            FeedItemView.spoken(plain.item, plain.card, day: day), String(localized: "\("Title") from \("Paper")") + ", " + day
        )
        XCTAssertNil(try house("mural").custom?.day(of: plain))
        let saved = try row(0, title: "Title", form: form, source: "Paper", seconds: 600, isSaved: true)
        XCTAssertEqual(
            FeedItemView.spoken(saved.item, saved.card, day: nil),
            [String(localized: "\("Title") from \("Paper")"), String(localized: "bookmarked"), "10 min"].joined(separator: ", ")
        )
        let portuguese = try XCTUnwrap(Bundle.main.path(forResource: "pt-BR", ofType: "lproj").flatMap(Bundle.init(path:)))
        for key in ["bookmarked", "%@ from %@"] {
            XCTAssertNotEqual(portuguese.localizedString(forKey: key, value: key, table: nil), key)
        }
    }

    /// Splitting and measuring a title happens once for a width and a text size, however often its page is drawn.
    func testTheMeasureOfATitleIsKept() {
        PageTitle.kept = [:]
        func size(_ title: String, _ width: CGFloat = 200, _ textSize: DynamicTypeSize = .large) -> CGFloat {
            PageTitle.size(of: title, .huge, slot: 0, leads: false, in: width, textSize: textSize)
        }
        let first = size("Constitucionalidade")
        XCTAssertEqual(PageTitle.kept.count, 1)
        XCTAssertEqual(size("Constitucionalidade"), first)
        XCTAssertEqual(PageTitle.kept.count, 1)
        XCTAssertLessThan(size("Constitucionalidade", 150), first)
        XCTAssertGreaterThan(size("Lua", 200, .accessibility3), size("Lua"))
        XCTAssertTrue(PageTitle.fits("Constitucionalidade", in: 200, textSize: .large))
        XCTAssertFalse(PageTitle.fits("Constitucionalidade", in: 40, textSize: .large))
        XCTAssertEqual(PageTitle.kept.count, 6)
        // What is kept is what is answered.
        for key in PageTitle.kept.keys where key.start != nil { PageTitle.kept[key] = 99 }
        XCTAssertEqual(size("Constitucionalidade"), 99)
        for index in 0..<(PageTitle.mostKept + 50) { _ = PageTitle.fits("\(index)", in: 200, textSize: .large) }
        XCTAssertLessThanOrEqual(PageTitle.kept.count, PageTitle.mostKept)
        PageTitle.kept = [:]
    }

    /// Read from the top to the end, as the reader does.
    func testEveryStoryOfAPageIsRecordedOnce() async throws {
        let seen = Seen()
        let presentation = try presentation(showing: 0..<24, size: (900, 600), seen: seen) { (($0 / 4) * 4, try house("mural")) }
        try await scrollThrough(presentation)
        XCTAssertEqual(seen.cards.sorted(), rows(presentation).map(\.card.id.rawValue))
    }

    /// Half of one that is taller than two screens is never on screen at once.
    func testAStoryTallerThanTheScreenIsRecordedOnce() async throws {
        let seen = Seen()
        let presentation = try presentation(showing: 0..<3, size: (354, 3_000), seen: seen) { ($0, try house("quiet-photo")) }
        try await scrollThrough(presentation)
        XCTAssertEqual(seen.cards.sorted(), rows(presentation).map(\.card.id.rawValue))
    }

    private final class Seen { var cards: [Int64] = [] }

    private func scrollThrough(_ presentation: MainFeedPresentation) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let pages = presentation.sections.flatMap(\.pages)
        let list = ScrollView {
            LazyVStack(spacing: 12) { ForEach(pages) { PageView(page: $0, actions: self.actions) } }
        }
        window.rootViewController = UIHostingController(rootView: inScreen(list, try FeedStore(inMemory: true), presentation))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(300))
        func scroll(in view: UIView) -> UIScrollView? {
            view as? UIScrollView ?? view.subviews.lazy.compactMap { scroll(in: $0) }.first
        }
        let found = try XCTUnwrap(scroll(in: window))
        while found.contentOffset.y + found.bounds.height < found.contentSize.height {
            found.contentOffset.y += 120
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertGreaterThan(found.contentOffset.y, found.bounds.height, "it scrolled")
    }

    /// The feed of cards is drawn by the very row it had, pixel by pixel.
    func testACardOnItsOwnIsDrawnAsItAlwaysWas() throws {
        let presentation = try presentation(showing: 0..<1) { _ in nil }
        let page = try XCTUnwrap(presentation.sections.first?.pages.first)
        let row = FeedListRow(
            row: try XCTUnwrap(page.rows.first), onOpen: { _ in }, onCopy: {}, onPlaybackFailed: {}, onViewSource: { _ in },
            onAddSourceToCollection: { _ in }
        )
        let store = try FeedStore(inMemory: true)
        func drawn(_ view: some View) throws -> UIImage { try render(inScreen(view, store, presentation)) }
        let before = try drawn(row), now = try drawn(PageView(page: page, actions: actions))
        XCTAssertGreaterThan(before.size.height, 44)
        XCTAssertEqual(before.size, now.size)
        XCTAssertEqual(before.pngData(), now.pngData())
    }

    /// Every kind of card a feed of cards has, for its height.
    private func plainCards() throws -> [(name: String, row: MainFeedRow)] {
        let long = "The very long story of a town that decided to move its own river, stone by stone, over eleven winters"
        func made(_ title: String, _ media: String = "text", picture: Bool = false, pixels: Bool = false, saved: Bool = false) throws -> MainFeedRow {
            var card = try card(0, title: title, media: media, page: nil, isSaved: saved)
            if picture {
                card = CardPresentation(
                    id: card.id, absoluteOrdinal: 0, title: title, subtitle: nil, media: .local(assetDigest: "d"), layout: .hero,
                    isBookmarked: saved, isRead: false, publishedAt: card.publishedAt, sourceTitle: card.sourceTitle, link: card.link
                )
            }
            return MainFeedPresentation.sessionRow(
                for: card, image: pixels ? RenderImage(cacheKey: "d", image: image(90, 60, .systemTeal) { _ in }) : nil,
                audio: media == "audio" ? "https://example.test/a.mp3" : nil
            )
        }
        return [
            ("short", try made("Moon")), ("long", try made(long)), ("saved", try made("Moon", saved: true)),
            ("video", try made("Moon", "video")), ("podcast", try made("Moon", "audio")),
            ("picture", try made("Moon", picture: true, pixels: true)), ("picture away", try made(long, picture: true)),
            ("podcast with picture", try made(long, "audio", picture: true, pixels: true)),
        ]
    }

    private func plainHeights(_ view: (MainFeedRow) -> some View) throws -> [String: CGFloat] {
        var heights: [String: CGFloat] = [:]
        for layout in [FeedLoader.FeedLayout.card, .list] {
            for (name, row) in try plainCards() {
                let loader = FeedLoader(store: try FeedStore(inMemory: true))
                loader.layout = layout
                let drawn = view(row).frame(width: 390).environment(loader)
                    .environment(MainFeedRuntime.testing(router: MainFeedIntentRouter(), presentation: try presentation(showing: 0..<1) { _ in nil }) { _, _ in })
                    .environment(PageSpace())
                heights["\(layout) \(name)"] = UIHostingController(rootView: drawn).sizeThatFits(in: CGSize(width: 390, height: 20_000)).height
            }
        }
        return heights
    }

    /// Measured on the views of commit 0f48303a, the last one without pages, in the evening layout.
    func testCardsHaveTheHeightsTheyHadBeforePages() throws {
        let before: [String: CGFloat] = [
            "card long": 139, "card picture": 320, "card picture away": 340.33, "card podcast": 120.33,
            "card podcast with picture": 342, "card saved": 118.67, "card short": 118.67, "card video": 118.67,
            "list long": 97.67, "list picture": 80.33, "list picture away": 97.67, "list podcast": 77.67,
            "list podcast with picture": 97.67, "list saved": 77.67, "list short": 77.67, "list video": 77.67,
        ]
        let now = try plainHeights { row in
            PageView(page: MainFeedPageRow.pages(of: [row])[0], actions: actions).equatable()
        }
        XCTAssertEqual(Set(now.keys), Set(before.keys))
        // The card's own padding follows the layout of the hour the app opened in; the evening had 18.
        let shift = CircadianEngine.shared.cardPadding - 18
        for (name, height) in before {
            let wanted = name.hasPrefix("card ") ? height + shift : height
            XCTAssertEqual(now[name] ?? 0, wanted, accuracy: 0.01, name)
        }
    }

    /// Through the view that carries the taps and the menu, which adds nothing to what is drawn.
    func testAPageOnTheScreenIsThePageDrawn() throws {
        let presentation = try presentation(showing: 0..<4) { _ in (0, try house("mural")) }
        let page = try XCTUnwrap(presentation.sections.first?.pages.first)
        let store = try FeedStore(inMemory: true)
        let space = PageSpace()
        space.width = 390
        let drawn = try render(inScreen(PageView(page: page, actions: actions), store, presentation, space))
        XCTAssertEqual(drawn.size, try render(pieces(try XCTUnwrap(page.form), page.rows)).size)
    }

    func testEveryStoryIsLargeEnoughToTouch() throws {
        final class Sizes { var all: [CGSize] = [] }
        for form in PageForm.drawn.map(\.page) {
            let sizes = Sizes()
            let rows = try (0..<form.count).map { try row($0, title: "A", form: form, picture: nil) }
            _ = try render(PiecesView(form: try XCTUnwrap(form.custom), rows: rows, width: 390) { _, drawing in
                drawing.background(GeometryReader { space in
                    let _ = sizes.all.append(space.size)
                    Color.clear
                })
            }.frame(width: 390))
            XCTAssertGreaterThanOrEqual(sizes.all.count, form.count, form.key)
            for size in sizes.all { XCTAssertGreaterThanOrEqual(min(size.width, size.height), 44, form.key) }
        }
    }

    // MARK: - Material

    private var actions: PageActions {
        PageActions(
            onOpen: { _ in }, onCopy: {}, onPlaybackFailed: {}, onViewSource: { _ in }, onAddSourceToCollection: { _ in },
            onStoryShown: { _, _ in }
        )
    }

    private func inScreen(
        _ view: some View, _ store: FeedStore, _ presentation: MainFeedPresentation, _ space: PageSpace = PageSpace()
    ) -> some View {
        view.frame(width: 390)
            .environment(FeedLoader(store: store))
            .environment(MainFeedRuntime.testing(router: MainFeedIntentRouter(), presentation: presentation) { _, _ in })
            .environment(space)
    }

    private func house(_ key: String) throws -> PageForm {
        try XCTUnwrap(PageForm.drawn.first { $0.key == key }?.page, key)
    }

    private func pieces(_ form: PageForm, _ rows: [MainFeedRow]) throws -> some View {
        PiecesView(form: try XCTUnwrap(form.custom), rows: rows, width: 390) { $1 }.frame(width: 390)
    }

    private func card(
        _ ordinal: Int, title: String, source: String = "Source", media: String = "text", page: CardPage?, published: Date? = Date(),
        isSaved: Bool = false
    ) throws -> CardPresentation {
        CardPresentation(
            id: try PublicationCardID(1_000 + Int64(ordinal)), absoluteOrdinal: ordinal, title: title, subtitle: nil,
            media: page?.picture.map { .local(assetDigest: $0.contentDigest) } ?? .none, layout: .hero,
            isBookmarked: isSaved, isRead: false, publishedAt: published, sourceTitle: source,
            link: URL(string: media == "video" ? "https://www.youtube.com/watch?v=\(ordinal)" : "https://example.test/\(ordinal)"),
            page: page
        )
    }

    private func row(
        _ ordinal: Int, title: String, form: PageForm, source: String = "Source", media: String = "text",
        picture: (Int, Int)? = (900, 600), hasPixels: Bool = true, image given: UIImage? = nil, facts: PictureFacts? = nil,
        seconds: Int? = nil, published: Date? = Date(timeIntervalSince1970: 1_700_000_000), isSaved: Bool = false
    ) throws -> MainFeedRow {
        let reference = picture.map {
            PublishedMediaRef(contentDigest: "d\(ordinal)", recipeVersion: 1, pixelWidth: $0.0, pixelHeight: $0.1, mimeType: "image/jpeg")
        }
        let page = CardPage(layout: PublishedLayout(pageStart: 0, slot: ordinal, form: form, screensAbove: 0), picture: reference)
        let pixels = given ?? (hasPixels ? picture.map { image(CGFloat($0.0) / 10, CGFloat($0.1) / 10, .systemTeal) { _ in } } : nil)
        return MainFeedPresentation.sessionRow(
            for: try card(ordinal, title: title, source: source, media: media, page: page, published: published, isSaved: isSaved),
            image: pixels.map { RenderImage(cacheKey: "d\(ordinal)", image: $0) },
            audio: seconds != nil || media == "audio" ? "https://example.test/\(ordinal).mp3" : nil, facts: facts, seconds: seconds
        )
    }

    private func rows(_ presentation: MainFeedPresentation) -> [MainFeedRow] { presentation.sections.flatMap(\.rows) }

    private let key = "main-feed|preset=everything|box=-"

    private func presentation(
        showing ordinals: Range<Int>, facts: PictureFacts? = nil, size: (Int, Int)? = nil, seen: Seen? = nil,
        in page: (Int) throws -> (Int, PageForm)?
    ) throws -> MainFeedPresentation {
        let store = FeedScreenStore { intent in
            if case .cardVisibility(let observation) = intent { seen?.cards.append(observation.cardID.rawValue) }
        }
        let presentation = MainFeedPresentation(
            store: store, sessionStamp: SessionStamp(42), contexts: SurfaceContextAdapters(editionSeed: 1_000)
        )
        presentation.beginSession(contextKey: key)
        try show(ordinals, in: presentation, sequence: 1, facts: facts, size: size, page)
        return presentation
    }

    private func show(
        _ ordinals: Range<Int>, in presentation: MainFeedPresentation, sequence: UInt64, facts: PictureFacts? = nil,
        size: (Int, Int)? = nil, _ page: (Int) throws -> (Int, PageForm)?
    ) throws {
        let cards = try ordinals.map { ordinal in
            try card(ordinal, title: "\(ordinal)", page: try page(ordinal).map { start, form in
                CardPage(
                    layout: PublishedLayout(pageStart: start, slot: ordinal - start, form: form, screensAbove: 0),
                    picture: PublishedMediaRef(
                        contentDigest: "d\(ordinal)", recipeVersion: 1, pixelWidth: size?.0, pixelHeight: size?.1,
                        mimeType: "image/jpeg"
                    )
                )
            })
        }
        let snapshot = FeedPresentationSnapshot(
            sessionStamp: SessionStamp(4_242), sequence: sequence, contextKey: key, editionID: try EditionID(1),
            editorialRevision: nil, renderEnvironment: .unspecified, cards: cards
        )
        XCTAssertNotNil(presentation.applySnapshot(
            snapshot, sources: Dictionary(uniqueKeysWithValues: cards.map { ($0.id, "https://source.test/\($0.absoluteOrdinal)") }),
            facts: facts.map { facts in Dictionary(uniqueKeysWithValues: cards.map { ($0.id, facts) }) } ?? [:]
        ))
    }

    // MARK: - Reading what was drawn

    private func render(_ view: some View, scale: CGFloat = 1) throws -> UIImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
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

    /// The places in the text of what each line draws.
    private func characters(of text: Text.Layout) -> [[Int]] {
        let lines = text.map { $0.flatMap(\.characterIndices) }
        guard let first = lines.joined().min() else { return [] }
        return lines.map { $0.map { first.distance(to: $0) } }
    }

    /// Every title is there with all its letters, and each of its lines starts where a line may.
    private func assertTitlesAreWhole(_ titles: [String], in texts: [Text.Layout], _ name: String) throws {
        let lines = texts.map(characters)
        for title in titles {
            let length = (title as NSString).length
            let own = zip(texts, lines).first { ($1.joined().max() ?? -1) == length - 1 }
            let (text, drawn) = try XCTUnwrap(own, "\(title) is not whole in \(name)")
            XCTAssertFalse(text.isTruncated, "\(title) in \(name)")
            var starts: Set<Int> = [0], start = 0
            for word in PageTitle.words(of: title) {
                let range = (title as NSString).range(of: word, range: NSRange(location: start, length: length - start))
                starts.insert(range.location)
                start = range.upperBound
            }
            for line in drawn { XCTAssertTrue(starts.contains(line.min() ?? 0), "\(title) breaks at \(line.min() ?? 0) in \(name)") }
        }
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

    private func rgb(_ color: Color) -> [CGFloat] {
        var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: nil)
        return [red, green, blue]
    }

    private func contrast(_ a: [CGFloat], _ b: [CGFloat]) -> CGFloat {
        func luminance(_ c: [CGFloat]) -> CGFloat {
            let linear = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}
