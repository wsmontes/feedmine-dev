import XCTest
@testable import FeedDomain

final class PageComposerTests: XCTestCase {
    private func compose(
        _ stories: [StoryFacts], after: [PageRecord] = [], screens: Double = 0, limit: Int = .max, seed: UInt64 = 4,
        varies: Bool = false
    ) -> [LaidPage] {
        PageComposer.compose(
            stories, after: after, screensRead: screens, limit: limit, seed: seed, variesForLearning: varies
        )
    }

    private func story(
        _ id: Int64, source: String? = nil, topic: String? = nil, media: String = "text", title: String = "A title",
        minutes: Int? = nil, date: Date? = Date(timeIntervalSince1970: 0), picture: PictureFacts? = nil,
        isRepeated: Bool = false, look: FeedLook = .magazine
    ) -> StoryFacts {
        StoryFacts(
            id: id, source: source ?? "source \(id)", topic: topic, media: media, title: title, minutes: minutes,
            date: date, picture: picture, pictureIsRepeated: isRepeated, look: look
        )
    }

    private func photo(
        _ width: Int = 1600, _ height: Int = 900, text: Double = 0, faces: Int = 0, labels: [String] = []
    ) -> PictureFacts {
        PictureFacts(
            width: width, height: height, textShare: text,
            faces: Array(repeating: UnitRect(x: 0.4, y: 0.2, width: 0.2, height: 0.3), count: faces), labels: labels
        )
    }

    private func record(_ page: LaidPage, _ stories: [Int64: StoryFacts]) -> PageRecord {
        let own = page.stories.compactMap { stories[$0] }
        return PageRecord(form: page.form, sources: own.map(\.source), topics: own.compactMap(\.topic))
    }

    /// The pages with the screens above each.
    private func placed(_ pages: [LaidPage]) -> [(screen: Double, page: LaidPage)] {
        var screen = 0.0
        return pages.map { page in
            defer { screen += page.form.height }
            return (screen, page)
        }
    }

    private func energy(_ pages: [LaidPage], _ screens: Range<Double>) -> Double {
        let own = placed(pages).filter { screens.contains($0.screen) }.map(\.page.form.energy)
        return own.reduce(0, +) / Double(max(1, own.count))
    }

    // MARK: - The stories

    func testNoStoryIsLostOrRepeated() {
        for (material, pool) in LookStories.materials {
            for seed in 1...6 as ClosedRange<UInt64> {
                let arrived = LookStories.arrive(pool, seed: seed)
                for (name, look) in LookStories.looks {
                    let stories = arrived.wearing(look)
                    let pages = compose(stories, seed: seed)
                    XCTAssertEqual(pages.flatMap(\.stories).sorted(), stories.map(\.id).sorted(), "\(material), \(name)")
                    XCTAssertTrue(pages.allSatisfy { $0.form.count == $0.stories.count }, "\(material), \(name)")
                }
            }
        }
    }

    /// The feed asks for a few stories at a time and gives back what was left out.
    func testNoStoryWaitsForEver() {
        for seed in 1...6 as ClosedRange<UInt64> {
            let arrived = LookStories.arrive(LookStories.mixed, seed: seed)
            for (name, look) in LookStories.looks {
                var waiting = arrived.wearing(look)
                let all = Dictionary(uniqueKeysWithValues: waiting.map { ($0.id, $0) })
                var after: [PageRecord] = [], screens = 0.0, calls: [Int64: Int] = [:]
                while waiting.count >= 60 {
                    let window = Array(waiting.prefix(60))
                    let pages = compose(window, after: after.suffix(20), screens: screens, limit: 24, seed: seed)
                    let used = Set(pages.flatMap(\.stories))
                    XCTAssertTrue((20...24).contains(used.count), "\(name), \(seed): \(used.count)")
                    for story in window { calls[story.id, default: 0] += 1 }
                    after += pages.map { record($0, all) }
                    screens += pages.map(\.form.height).reduce(0, +)
                    waiting.removeAll { used.contains($0.id) }
                }
                let longest = calls.values.max() ?? 0
                XCTAssertLessThanOrEqual(longest, 5, "\(name), \(seed)")
            }
        }
    }

    func testCardsKeepTheOrderOfArrival() {
        let look = FeedLook(
            base: .cards, rules: [.init(when: .init(media: ["audio"]), use: ["duration-bars"])]
        )
        let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: look)
        let place = Dictionary(uniqueKeysWithValues: stories.enumerated().map { ($1.id, $0) })
        let pages = compose(stories)
        XCTAssertTrue(pages.contains { $0.form.key == "duration-bars" })
        for form in ["card", "duration-bars"] {
            let own = pages.filter { $0.form.key == form }.flatMap(\.stories).map { place[$0]! }
            if form == "card" { XCTAssertEqual(own.count, Set(own).count) }
            XCTAssertEqual(own, own.sorted(), form)
        }
        // Every page starts with the first story still waiting.
        var shown: Set<Int64> = []
        for page in pages {
            XCTAssertEqual(page.stories.first, stories.first { !shown.contains($0.id) }?.id)
            shown.formUnion(page.stories)
        }
    }

    func testCardsAloneAreTheFeedOfToday() {
        let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: .cards)
        let pages = compose(stories)
        XCTAssertEqual(pages.map(\.stories), stories.map { [$0.id] })
        XCTAssertEqual(Set(pages.map(\.form.key)), ["card"])
    }

    /// Under cards these do nothing.
    func testCardsIgnoreTheControlsOfTheMagazine() {
        let plain = LookStories.looks.last!.look
        var loud = plain
        loud.image = 1; loud.density = 1; loud.boldness = 1; loud.variety = 0; loud.reach = 1
        loud.rhythm = .init(opening: 1, rest: 1, settleAfter: 40, peakEvery: 1)
        loud.forms = ["duration-bars": -3, "card": 3]
        loud.prefer = ["company:alone": 3]
        let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: plain)
        XCTAssertEqual(compose(stories), compose(stories.wearing(loud)))
    }

    func testTheSameInputGivesTheSamePages() {
        for (name, look) in LookStories.looks {
            let stories = LookStories.arrive(LookStories.mixed, seed: 2, look: look)
            XCTAssertEqual(compose(stories, seed: 2), compose(stories, seed: 2), name)
        }
        let stories = LookStories.arrive(LookStories.mixed, seed: 2)
        XCTAssertNotEqual(compose(stories, seed: 1), compose(stories, seed: 2))
    }

    // MARK: - The rhythm

    func testNoFormTwiceInARow() {
        for (material, pool) in LookStories.materials {
            for seed in 1...6 as ClosedRange<UInt64> {
                let arrived = LookStories.arrive(pool, seed: seed)
                for (name, look) in LookStories.looks where look.base == .magazine {
                    var waiting = arrived.wearing(look), last = ""
                    for page in compose(waiting, seed: seed) {
                        if page.form.key == last {
                            // Nothing else could be made of what the page could look at.
                            let others = compose(Array(waiting.prefix(60)), seed: seed).map(\.form.key)
                            XCTAssertEqual(Set(others), [last], "\(material), \(name), \(seed)")
                        }
                        last = page.form.key
                        waiting.removeAll { page.stories.contains($0.id) }
                    }
                }
            }
        }
    }

    func testNoFormTwiceInARowAcrossCalls() {
        let stories = LookStories.arrive(LookStories.mixed, seed: 4)
        let all = Dictionary(uniqueKeysWithValues: stories.map { ($0.id, $0) })
        let first = compose(stories, limit: 1)[0]
        let next = compose(stories, after: [record(first, all)], limit: 1)[0]
        XCTAssertNotEqual(first.form.key, next.form.key)
    }

    func testTheOpeningIsStrongerThanTheMiddle() {
        let differences = (1...6 as ClosedRange<UInt64>).map { seed in
            let pages = compose(LookStories.arrive(LookStories.mixed, seed: seed), seed: seed)
            return energy(pages, 0..<4) - energy(pages, 8..<60)
        }
        for difference in differences { XCTAssertGreaterThanOrEqual(difference, 0.1) }
        // The nine forms drawn so far have no strong page of one story: the prototype, left with them alone, gets 0.113
        // to 0.122. This starts to fail, and must go, when the strong ones are drawn.
        XCTExpectFailure("the strongest forms are not drawn yet") {
            for difference in differences { XCTAssertGreaterThanOrEqual(difference, 0.12) }
        }
    }

    func testCalmOpensNoWeakerThanItGoesOn() {
        for seed in 1...6 as ClosedRange<UInt64> {
            let pages = compose(LookStories.arrive(LookStories.mixed, seed: seed, look: LookStories.calm), seed: seed)
            let opening = energy(pages, 0..<4), middle = energy(pages, 8..<60)
            XCTAssertGreaterThanOrEqual(opening, middle, "seed \(seed)")
        }
    }

    func testARhythmWithoutPeaksOrOpening() {
        var look = FeedLook.magazine
        look.rhythm = .init(opening: 0, rest: 0, settleAfter: 0, peakEvery: 0)
        let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: look)
        XCTAssertEqual(compose(stories).flatMap(\.stories).count, stories.count)
        XCTAssertFalse(compose(stories, screens: .nan, limit: 5).isEmpty)
        XCTAssertFalse(compose(stories, screens: .infinity, limit: 5).isEmpty)
    }

    func testOneSourceStillVaries() {
        let stories = LookStories.arrive(LookStories.oneCover, seed: 4)
        XCTAssertEqual(stories.count, 26)
        let forms = Set(compose(stories).map(\.form.key))
        // All that can be drawn without a picture of the story's own.
        XCTAssertEqual(forms, ["card", "lead-and-list", "duration-bars", "dates", "title-columns"])
        // No sixth is drawn yet. This starts to fail, and must go, with the first that is.
        XCTExpectFailure("only five of the forms drawn so far take a repeated cover") {
            XCTAssertGreaterThanOrEqual(forms.count, 6)
        }
    }

    func testASourceWithOneOrTwoStories() {
        for (material, pool) in LookStories.materials {
            for count in 1...2 {
                let stories = LookStories.arrive(Array(pool.prefix(count)), seed: 4)
                let pages = compose(stories)
                XCTAssertEqual(pages.flatMap(\.stories).sorted(), stories.map(\.id).sorted(), material)
                XCTAssertTrue(pages.allSatisfy { $0.form.count <= count }, material)
            }
        }
    }

    // MARK: - The pictures

    func testThePictureIsWhatItWasThoughtToBe() {
        // The prototype judged some by eye; here only the width counts, so those near the line may cross it.
        let crossed = LookStories.entries.filter {
            ($0.expectedKind == "own") != ($0.story.pictureKind == .own)
        }
        XCTAssertEqual(crossed.count, 10)
        XCTAssertTrue(crossed.allSatisfy { (470...620).contains($0.picture?.width ?? 0) })
        for kind in ["none", "repeated", "drawing", "poor"] {
            for entry in LookStories.entries where entry.expectedKind == kind {
                XCTAssertEqual(entry.story.pictureKind.rawValue, kind)
            }
        }
        XCTAssertEqual(story(1, picture: photo(319)).pictureKind, .poor)
        XCTAssertEqual(story(1, picture: photo(320)).pictureKind, .small)
        XCTAssertEqual(story(1, picture: photo(559)).pictureKind, .small)
        XCTAssertEqual(story(1, picture: photo(560)).pictureKind, .own)
        XCTAssertEqual(story(1, picture: photo(899, 1000)).pictureShape, .tall)
        XCTAssertEqual(story(1, picture: photo(900, 1000)).pictureShape, .square)
        XCTAssertEqual(story(1, picture: photo(1200, 1000)).pictureShape, .square)
        XCTAssertEqual(story(1, picture: photo(1201, 1000)).pictureShape, .wide)
    }

    func testPicturesNotReadYetUseAGeneralForm() {
        var stories = LookStories.arrive(LookStories.mixed, seed: 4)
        for index in stories.indices { stories[index].picture = nil }
        let general: Set = ["card", "lead-and-list", "duration-bars", "dates", "title-columns"]
        let pages = compose(stories)
        XCTAssertTrue(general.isSuperset(of: pages.map(\.form.key)))
        // The photo may come while the card is on its way: it is shown, whole.
        for page in pages where page.form.key == "card" { XCTAssertEqual(page.form.custom?.pictureStyle?.shape, .own) }
    }

    func testPicturesWithTextAreNeverCropped() {
        var look = FeedLook.magazine
        look.custom = Dictionary(uniqueKeysWithValues: CustomForm.PictureStyle.Shape.allCases.map {
            ("cut-\($0.rawValue.filter(\.isNumber))\($0 == .circle ? "circle" : "")", CustomForm(
                count: 2, picture: .styled(.init(shape: $0)), weight: 100
            ))
        })
        look.custom["written-over"] = CustomForm(title: .init(place: .over), weight: 100)
        func cuts(_ form: PageForm) -> Bool {
            let shape = form.custom?.pictureStyle?.shape
            return shape != .own && shape != nil || form.custom?.title?.place == .over
        }
        for size in [(1600, 1000), (900, 1600)] {
            let plain = (1...60).map { story($0, picture: photo(size.0, size.1), look: look) }
            XCTAssertTrue(compose(plain).contains { cuts($0.form) })
            let written = (1...60).map { story($0, picture: photo(size.0, size.1, text: 0.03), look: look) }
            XCTAssertFalse(compose(written).contains { cuts($0.form) })
        }
    }

    /// Nothing is lost of a square cover in a square.
    func testAPictureThatAlreadyHasTheShapeIsNotCut() {
        let look = FeedLook(
            base: .cards, rules: [.init(when: .init(), use: ["covers"])],
            custom: ["covers": CustomForm(count: 2, picture: .styled(.init(shape: .square)))]
        )
        let cover = photo(3000, 3000, text: 0.2)
        XCTAssertEqual(compose([1, 2].map { story($0, picture: cover, look: look) }).map(\.form.key), ["covers"])
        let wide = photo(3000, 2800, text: 0.2)
        XCTAssertEqual(compose([1, 2].map { story($0, picture: wide, look: look) }).map(\.form.key), ["card", "card"])
    }

    func testAPictureOfImpossibleSizeIsNoPicture() {
        for (width, height) in [(0, 900), (1600, 0), (-5, 10)] {
            let broken = story(1, picture: photo(width, height))
            XCTAssertEqual(broken.pictureKind, .none)
            XCTAssertNil(broken.pictureShape)
            XCTAssertEqual(compose([broken]).map(\.stories), [[1]])
        }
    }

    // MARK: - Looks and rules

    func testAPageHasOneLook() {
        var words = FeedLook.magazine, pictures = FeedLook.magazine
        words.image = 0
        pictures.image = 1
        let looks = [words, pictures, LookStories.looks.last!.look, .cards]
        var stories = LookStories.arrive(LookStories.mixed, seed: 4)
        for index in stories.indices { stories[index].look = looks[index % 4] }
        let look = Dictionary(uniqueKeysWithValues: stories.map { ($0.id, $0.look) })
        let pages = compose(stories)
        XCTAssertEqual(pages.flatMap(\.stories).count, stories.count)
        XCTAssertTrue(pages.contains { $0.stories.count > 1 })
        for page in pages { XCTAssertEqual(Set(page.stories.map { look[$0]! }).count, 1) }
        for page in pages where look[page.stories[0]] == .cards { XCTAssertEqual(page.form.key, "card") }
    }

    func testARuleWithoutStoriesIsReported() {
        for base in FeedLook.Base.allCases {
            var look: FeedLook = base == .cards ? .cards : .magazine
            look.rules = [.init(when: .init(topic: ["chess"]), use: ["mural"])]
            let pages = compose(LookStories.arrive(LookStories.mixed, seed: 4, look: look), limit: 24)
            XCTAssertFalse(pages.isEmpty)
            for page in pages { XCTAssertEqual(page.unmetRules, [0]) }
        }
    }

    func testARuleThatWasMetIsNotReported() {
        for base in FeedLook.Base.allCases {
            var look: FeedLook = base == .cards ? .cards : .magazine
            look.rules = [
                .init(when: .init(topic: ["chess"]), use: ["mural"]),
                .init(when: .init(media: ["audio"]), use: ["duration-bars"]),
            ]
            let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: look)
            let pages = compose(stories, limit: 24)
            XCTAssertTrue(pages.contains { $0.form.key == "duration-bars" })
            for page in pages { XCTAssertEqual(page.unmetRules, [0]) }
        }
    }

    /// A story with a rule waits for its form while there is material for it.
    func testARuleIsKeptWhileThereIsMaterial() {
        var look = FeedLook.magazine
        look.rules = [.init(when: .init(media: ["audio"]), use: ["duration-bars"])]
        let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: look)
        let audio = Set(stories.filter { $0.media == "audio" && $0.minutes != nil }.map(\.id))
        let others = compose(stories).filter { $0.form.key != "duration-bars" }.flatMap(\.stories)
        XCTAssertLessThan(audio.intersection(others).count, 4)
    }

    func testNeverWinsOverARule() {
        var look = FeedLook.cards
        look.rules = [.init(when: .init(), use: ["dates"])]
        look.never = ["dates", "card"]
        let pages = compose((1...8).map { story($0, look: look) })
        XCTAssertEqual(pages.map(\.form.key), Array(repeating: "card", count: 8))
        XCTAssertEqual(pages.first?.unmetRules, [0])
    }

    /// Mixing recipes drops a rule that can never act, and the lane must be drawn the same.
    func testARuleThatCannotActDoesNotHideTheNext() {
        for unusable in ["dates", "plates", "gone"] {
            var look = FeedLook.cards
            look.never = ["dates"]
            look.rules = [
                .init(when: .init(media: ["text"]), use: [unusable]), .init(when: .init(), use: ["title-columns"]),
            ]
            let pages = compose((1...8).map { story($0, look: look) })
            XCTAssertEqual(pages.map(\.form.key), ["title-columns", "title-columns"], unusable)
            XCTAssertEqual(pages[0].unmetRules, [0])
        }
    }

    func testAFormNotDrawnYetIsNeverUsed() {
        let drawn = Set(PageForm.drawn.map(\.key))
        XCTAssertTrue(FormName.all.isSuperset(of: drawn))
        var look = FeedLook.magazine
        look.forms = Dictionary(uniqueKeysWithValues: FormName.all.subtracting(drawn).map { ($0, 3) })
        let pages = compose(LookStories.arrive(LookStories.mixed, seed: 4, look: look))
        XCTAssertTrue(drawn.isSuperset(of: pages.map(\.form.key)))
    }

    /// The page must not need the recipe again.
    func testTheFormIsWrittenOutInFull() throws {
        let pages = LookStories.looks.flatMap { compose(LookStories.arrive(LookStories.mixed, seed: 4, look: $0.look)) }
        XCTAssertTrue(pages.contains { $0.form.key == "faces" })
        for page in pages {
            let custom = try XCTUnwrap(page.form.custom)
            XCTAssertEqual(custom.count, page.stories.count)
            XCTAssertNotNil(custom.arrange)
            XCTAssertNotNil(custom.picture)
            XCTAssertEqual(try JSONDecoder().decode(PageForm.self, from: JSONEncoder().encode(page.form)), page.form)
        }
    }

    func testPreferenceAndWeightsMoveTheChoice() {
        func count(_ look: FeedLook, _ isWanted: (PageForm) -> Bool) -> Int {
            compose(LookStories.arrive(LookStories.mixed, seed: 4, look: look), limit: 120).filter { isWanted($0.form) }.count
        }
        func check(_ change: (inout FeedLook, Double) -> Void, _ isWanted: (PageForm) -> Bool) {
            var more = FeedLook.magazine, less = FeedLook.magazine
            change(&more, 2)
            change(&less, -2)
            XCTAssertGreaterThan(count(more, isWanted), count(less, isWanted))
        }
        for trait in ["lead:picture", "lead:type", "size:large", "size:small", "company:alone", "company:grouped",
                      "tone:bold", "tone:quiet"] {
            check({ $0.prefer[trait] = $1 }) { $0.traits.contains(trait) }
        }
        check({ $0.forms["mural"] = $1 }) { $0.key == "mural" }
    }

    func testOnePageInTenVariesForLearning() {
        var pages = 0, changed = 0
        for seed in 1...8 as ClosedRange<UInt64> {
            var waiting = LookStories.arrive(LookStories.mixed, seed: seed), after: [PageRecord] = [], screens = 0.0
            let all = Dictionary(uniqueKeysWithValues: waiting.map { ($0.id, $0) })
            while !waiting.isEmpty {
                let window = Array(waiting.prefix(60)), past = Array(after.suffix(20))
                let plain = compose(window, after: past, screens: screens, limit: 4, seed: seed)[0]
                let varied = compose(window, after: past, screens: screens, limit: 4, seed: seed, varies: true)[0]
                pages += 1
                changed += plain.form.key == varied.form.key ? 0 : 1
                after.append(record(varied, all))
                screens += varied.form.height
                waiting.removeAll { varied.stories.contains($0.id) }
            }
        }
        XCTAssertGreaterThan(pages, 1000)
        XCTAssertTrue((0.08...0.12).contains(Double(changed) / Double(pages)), "\(changed) of \(pages)")
        for look in [LookStories.looks.last!.look, .cards] {
            let stories = LookStories.arrive(LookStories.mixed, seed: 4, look: look)
            XCTAssertEqual(compose(stories, varies: true), compose(stories))
        }
    }

    // MARK: - Odd input

    func testAnEmptyQueueHasNoPages() {
        XCTAssertEqual(compose([]), [])
        XCTAssertEqual(compose([story(1)], limit: 0), [])
        XCTAssertEqual(compose([story(1)], limit: -3), [])
    }

    func testALimitSmallerThanTheForms() {
        var look = FeedLook.cards
        look.rules = [.init(when: .init(), use: ["dates"])]
        for limit in 1...3 {
            let pages = compose((1...8).map { story($0, look: look) }, limit: limit)
            XCTAssertEqual(pages.flatMap(\.stories), Array(1...Int64(limit)))
            XCTAssertEqual(pages[0].unmetRules, [0])
            let magazine = compose(LookStories.arrive(LookStories.mixed, seed: 4), limit: limit)
            XCTAssertEqual(magazine.flatMap(\.stories).count, limit)
        }
        // With a page already made, a rule's stories wait for the next call instead of losing their form.
        let pages = compose((1...12).map { story($0, look: look) }, limit: 6)
        XCTAssertEqual(pages.map(\.stories), [[1, 2, 3, 4]])
        XCTAssertEqual(pages[0].unmetRules, [])
    }

    func testAPastFormThatNoLongerExists() {
        let gone = PageRecord(
            form: PageForm(key: "gone", count: 9, energy: 7, height: 0, isPictureLed: false, custom: nil), sources: [],
            topics: ["none"]
        )
        let stories = LookStories.arrive(LookStories.mixed, seed: 4)
        XCTAssertEqual(compose(stories, after: [gone, gone], limit: 24).flatMap(\.stories).count, 24)
    }

    /// Without a title or a picture there would be nothing on the line.
    func testAStoryWithoutATitleIsACard() {
        let pages = compose((1...12).map { story($0, title: $0 == 3 ? " " : "") })
        XCTAssertEqual(Set(pages.map(\.form.key)), ["card"])
        XCTAssertEqual(pages.flatMap(\.stories).count, 12)
    }

    func testFiveHundredStories() {
        let stories = (0..<500).map { index -> StoryFacts in
            var story = LookStories.mixed[index % LookStories.mixed.count]
            story.id = Int64(index)
            return story
        }
        XCTAssertEqual(compose(stories).flatMap(\.stories).sorted(), stories.map(\.id))
        XCTAssertEqual(compose(stories, limit: 24).flatMap(\.stories).count, 24)
    }

    func testOwnFormsOfSix() {
        for base in FeedLook.Base.allCases {
            var look: FeedLook = base == .cards ? .cards : .magazine
            look.custom = ["six": CustomForm(count: 6, picture: .noPicture)]
            look.rules = [.init(when: .init(), use: ["six"])]
            let pages = compose((1...20).map { story($0, look: look) })
            XCTAssertEqual(pages.prefix(3).map(\.stories.count), [6, 6, 6])
            XCTAssertEqual(pages.flatMap(\.stories).sorted(), Array(1...20))
        }
    }

    // MARK: - Conditions

    func testConditions() {
        let one = StoryFacts(
            id: 1, source: "Café — Notícias", topic: "science/space", media: "audio", title: "123456789", minutes: 30,
            picture: photo(1600, 900, text: 0.03, faces: 1, labels: ["dog", "seafood"]), look: .magazine
        )
        let yes: [StoryCondition] = [
            .init(), .init(topic: ["science"]), .init(topic: ["books", "science/space"]), .init(media: ["audio"]),
            .init(picture: ["own"]), .init(shape: ["wide"]), .init(shows: ["face"]), .init(shows: ["animal"]),
            .init(shows: ["food"]), .init(shows: ["text"]), .init(names: ["CAFE"]), .init(names: ["café — notícias"]),
            .init(titleOver: 8, titleUnder: 10), .init(longerThan: 29), .init(all: [.init(), .init(media: ["audio"])]),
            .init(any: [.init(media: ["text"]), .init(media: ["audio"])]), .init(not: .init(media: ["text"])),
        ]
        let no: [StoryCondition] = [
            .init(topic: ["scien"]), .init(topic: ["science"], media: ["text"]), .init(picture: ["small", "none"]),
            .init(shape: ["tall"]), .init(shows: ["book", "landscape"]), .init(names: ["Caf"]), .init(titleOver: 9),
            .init(titleUnder: 9), .init(longerThan: 30), .init(all: [.init(), .init(media: ["text"])]),
            .init(any: [.init(media: ["text"])]), .init(not: .init()),
        ]
        for condition in yes { XCTAssertTrue(condition.accepts(one), "\(condition)") }
        for condition in no { XCTAssertFalse(condition.accepts(one), "\(condition)") }
        XCTAssertFalse(StoryCondition(longerThan: 0).accepts(story(1)))
        XCTAssertFalse(StoryCondition(topic: ["science"]).accepts(story(1)))
    }

    // MARK: - Time

    func testAPageTakesUnderTwoMilliseconds() {
        let stories = Array(LookStories.arrive(LookStories.mixed, seed: 4).prefix(60))
        _ = compose(stories)
        var pages = 0
        let time = ContinuousClock().measure {
            while pages < 100 { pages += compose(stories).count }
        }
        XCTAssertLessThan(time / pages, .milliseconds(2))
        print("PageComposer: \(time / pages) a page")
    }
}
