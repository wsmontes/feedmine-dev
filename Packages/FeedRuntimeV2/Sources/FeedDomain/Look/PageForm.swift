import Foundation

/// How one page is drawn. It is kept with the page, so nothing in it is looked up in the recipe again.
public struct PageForm: Hashable, Codable, Sendable {
    public var key: String
    /// How many stories.
    public var count: Int
    /// 0 to 1: how strong the page is.
    public var energy: Double
    /// In screens.
    public var height: Double
    /// The picture leads, not the type.
    public var isPictureLed: Bool
    /// The pieces, all of them said, when the form is made of pieces.
    public var custom: CustomForm?

    public init(key: String, count: Int, energy: Double, height: Double, isPictureLed: Bool, custom: CustomForm?) {
        self.key = key
        self.count = count
        self.energy = energy
        self.height = height
        self.isPictureLed = isPictureLed
        self.custom = custom
    }

    /// One value each of lead, size, company and tone, written as in `prefer`.
    public var traits: Set<String> { Set(orderedTraits) }

    /// In a fixed order, so that a sum of weights is always the same number.
    var orderedTraits: [String] {
        [
            isPictureLed ? "lead:picture" : "lead:type",
            // What each story gets of the screen, not the page.
            height / Double(max(1, count)) >= 0.4 ? "size:large" : "size:small",
            count == 1 ? "company:alone" : "company:grouped",
            energy >= 0.6 ? "tone:bold" : "tone:quiet",
        ]
    }

    /// One story that takes the whole screen.
    var isTall: Bool { count == 1 && energy > 0.8 }

    /// Paper, black or white, a whole picture, no tilt, no crop and no live colour.
    public var isSober: Bool {
        if let custom { return custom.sober() == custom }
        return HouseForms.isSober(key)
    }

    /// The same form without the effects a grave story never gets.
    public func sober() -> PageForm {
        var form = self
        if let custom {
            form.custom = custom.sober()
            return form
        }
        guard !HouseForms.isSober(key), let house = HouseForms.form(for: key) else { return form }
        let picture: CustomForm.Picture = house.isPictureLed
            ? .styled(.init(shape: .own, focus: .subject, size: .full, frame: .none, tilt: 0))
            : .noPicture
        form.custom = CustomForm(
            arrange: .stack, count: house.count, picture: picture, title: .init(size: .medium), background: "paper",
            energy: 0.35
        ).saidInFull
        // The page keeps its height and rhythm: a story marked grave must not move the other stories.
        return form
    }

    /// The color behind the page, when it is always the same one.
    var fixedBackground: String? {
        if let custom {
            return custom.background.flatMap { ["paper", "picture"].contains($0) ? nil : $0.lowercased() }
        }
        return HouseForms.fixedBackground(key)
    }
}

/// One page, with its stories in the order they are drawn.
public struct LaidPage: Hashable, Sendable {
    public var form: PageForm
    public var stories: [Int64]
    /// The rules of the page's look, by position, that nothing offered could meet.
    public var unmetRules: [Int]
    /// A story under `cards` that no rule changed: it is the card of always, and no page.
    public var isPlainCard: Bool

    public init(form: PageForm, stories: [Int64], unmetRules: [Int] = [], isPlainCard: Bool = false) {
        self.form = form
        self.stories = stories
        self.unmetRules = unmetRules
        self.isPlainCard = isPlainCard
    }
}

/// What the next pages need to know of one already published.
public struct PageRecord: Hashable, Codable, Sendable {
    public var form: PageForm
    public var sources: [String]
    public var topics: [String]

    public init(form: PageForm, sources: [String], topics: [String]) {
        self.form = form
        self.sources = sources
        self.topics = topics
    }
}

/// A form as a candidate.
struct FormChoice: Sendable {
    let page: PageForm
    let weight: Double
    let needs: PreparedCondition
    /// The house form's name when it is drawn by the app, empty for a form of pieces.
    let houseKey: String

    var key: String { page.key }

    init(_ key: String, _ custom: CustomForm) {
        let custom = custom.saidInFull
        let count = max(1, custom.count ?? 1)
        page = PageForm(
            key: key, count: count, energy: custom.energy ?? 0, height: count >= 3 ? 0.75 : 0.45,
            isPictureLed: custom.picture != .noPicture, custom: custom
        )
        weight = custom.weight ?? 0
        needs = PreparedCondition(custom.needs ?? StoryCondition())
        houseKey = ""
    }

    init(house: HouseForm) {
        page = PageForm(
            key: house.key, count: house.count, energy: house.energy, height: house.height,
            isPictureLed: house.isPictureLed, custom: nil
        )
        weight = house.weight
        needs = PreparedCondition(StoryCondition())
        houseKey = house.key
    }

    /// Whether the story can be drawn this way, whatever a rule says.
    func fits(_ story: StoryFacts, called: [String]) -> Bool {
        // The way out of every story.
        if key == PageForm.card { return true }
        if !houseKey.isEmpty { return HouseForms.accepts(houseKey, story) }
        guard let custom = page.custom, needs.holds(for: story, called: called) else { return false }
        if custom.measure == .duration, (story.minutes ?? 0) <= 0 { return false }
        if custom.measure == .date, story.date == nil { return false }
        let hasTitle = story.title.contains { !$0.isWhitespace }
        guard let style = custom.pictureStyle else { return hasTitle }
        guard let picture = story.picture, let aspect = picture.aspect else { return false }
        if custom.title?.place == .over, picture.hasText || !hasTitle { return false }
        return !picture.hasText || !style.cuts(aspect)
    }

    /// The form as it is drawn for its first story. Only the card changes: it takes any story, and what is not a good
    /// picture of this story, or has writing in it, stays whole.
    func page(for story: StoryFacts, isMagazine: Bool) -> PageForm {
        guard key == PageForm.card, !(story.pictureKind == .own && story.picture?.hasText == false) else { return page }
        var card = page
        // A picture not measured yet may still arrive, so the card never says it has none.
        card.custom?.picture = .styled(.init(shape: .own, focus: .subject, size: .full, frame: .round, tilt: 0))
        if story.pictureKind != .own {
            card.isPictureLed = false
            // In a magazine this is a pause between pages. Under cards it is a card like any other.
            if isMagazine {
                card.energy = 0.2
                card.height = 0.5
            }
        }
        return card
    }
}

extension CustomForm {
    public var pictureStyle: PictureStyle? { if case .styled(let style) = picture { style } else { nil } }

    /// The same form on paper, with the whole picture and nothing tilted, cut or coloured.
    public func sober() -> CustomForm {
        var form = self
        if let style = pictureStyle {
            var clean = style
            if let shape = style.shape, shape != .own { clean.shape = .own }
            if let tilt = style.tilt, tilt != 0 { clean.tilt = 0 }
            if clean.frame == .round { clean.frame = nil }
            form.picture = .styled(clean)
        }
        if let background = form.background, !["paper", "black", "white"].contains(background.lowercased()) {
            form.background = "paper"
        }
        var title = form.title ?? .init(place: .below, size: .medium, align: .left)
        if title.place == .over {
            title.place = .below
            form.title = title
        }
        return form
    }

    /// With every piece the recipe left out as the app draws it today, so that a kept page never changes.
    var saidInFull: CustomForm {
        var form = self
        form.arrange = arrange ?? .stack
        form.count = count ?? 1
        if form.arrange == .grid { form.columns = columns ?? 2 }
        form.lead = lead ?? false
        if picture != .noPicture {
            form.picture = .styled(.init(
                shape: pictureStyle?.shape ?? .own, focus: pictureStyle?.focus ?? .subject,
                size: pictureStyle?.size ?? .full, frame: pictureStyle?.frame ?? PictureStyle.Frame.none,
                tilt: pictureStyle?.tilt ?? 0
            ))
        }
        form.title = .init(place: title?.place ?? .below, size: title?.size ?? .medium, align: title?.align ?? .left)
        form.background = background ?? "paper"
        form.energy = energy ?? 0.45
        form.weight = weight ?? 82
        return form
    }
}

extension CustomForm.PictureStyle {
    /// Whether a picture of this width over height loses something.
    func cuts(_ aspect: Double) -> Bool {
        let wanted: Double? = switch shape {
        case nil, .own: nil
        case .circle: 0
        case .square: 1
        case .portrait: 0.8
        case .photo: 1.5
        case .video: 16.0 / 9
        case .wide: 2
        }
        return wanted.map { abs(aspect / max($0, 0.01) - 1) > 0.02 } ?? false
    }
}

// MARK: - The forms the app can draw

extension PageForm {
    static let card = "card"

    /// The names of the forms this build knows how to draw.
    public static var drawnKeys: Set<String> { Set(drawn.map(\.key)).union(HouseForms.all.map(\.key)) }

    /// The pieces forms and the house forms with a drawing in this build.
    static let allDrawn: [FormChoice] = drawn + HouseForms.all.map(FormChoice.init(house:))

    /// The pieces forms. A name of `FormName` that is not here and not a house form is never used.
    static let drawn: [FormChoice] = {
        let withoutPhoto = ["repeated", "none", "poor"]
        let whole = CustomForm.Picture.styled(.init(shape: .own))
        return [
            FormChoice(card, CustomForm(
                arrange: .stack, picture: .styled(.init(shape: .video, frame: .round)), energy: 0.4, weight: 30
            )),
            FormChoice("lead-and-list", CustomForm(
                arrange: .stack, count: 4, picture: .noPicture, title: .init(size: .descending), energy: 0.5,
                weight: 84, needs: .init(picture: withoutPhoto)
            )),
            FormChoice("duration-bars", CustomForm(
                arrange: .stack, count: 4, picture: .noPicture, title: .init(size: .small), background: "picture",
                measure: .duration, energy: 0.5, weight: 86, needs: .init(media: ["audio"])
            )),
            FormChoice("dates", CustomForm(
                arrange: .stack, count: 4, picture: .noPicture, title: .init(size: .small), measure: .date,
                energy: 0.2, weight: 78, needs: .init(picture: withoutPhoto)
            )),
            FormChoice("title-columns", CustomForm(
                arrange: .grid, count: 4, columns: 2, picture: .noPicture, title: .init(size: .small), energy: 0.25,
                weight: 80, needs: .init(picture: withoutPhoto, titleUnder: 70)
            )),
            FormChoice("mural", CustomForm(
                arrange: .mural, count: 4, picture: whole, title: .init(size: .small), energy: 0.6, weight: 84,
                needs: .init(picture: ["own"])
            )),
            FormChoice("beside", CustomForm(
                arrange: .zigzag, count: 2, picture: .styled(.init(shape: .own, size: .half)),
                title: .init(size: .small), energy: 0.4, weight: 78,
                needs: .init(picture: ["own"], shape: ["tall", "square"])
            )),
            FormChoice("tall-pair", CustomForm(
                arrange: .grid, count: 2, columns: 2, picture: whole, title: .init(size: .small), background: "black",
                energy: 0.7, weight: 84, needs: .init(media: ["video"], shape: ["tall"])
            )),
            FormChoice("quiet-photo", CustomForm(
                arrange: .stack, count: 1, picture: whole, title: .init(size: .small), energy: 0.35, weight: 66,
                needs: .init(picture: ["own"])
            )),
        ]
    }()
}
