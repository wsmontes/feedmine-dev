import Foundation

/// How a feed is drawn: the `look` block of a recipe, of the whole feed or of one lane. A field left out is taken
/// from the look below (the lane's from the feed's, the feed's from the app's), so nothing here has a default.
public struct FeedLook: Hashable, Codable, Sendable {
    public enum Base: String, Codable, Sendable, CaseIterable {
        /// The cards, in order of arrival.
        case cards
        /// The composer chooses among the forms.
        case magazine
    }

    /// Screens to strength, over the whole feed.
    public struct Rhythm: Hashable, Codable, Sendable {
        public var opening: Double?
        public var rest: Double?
        public var settleAfter: Int?
        public var peakEvery: Int?

        public init(opening: Double? = nil, rest: Double? = nil, settleAfter: Int? = nil, peakEvery: Int? = nil) {
            self.opening = opening
            self.rest = rest
            self.settleAfter = settleAfter
            self.peakEvery = peakEvery
        }
    }

    /// A story like `when` is drawn in one of the forms of `use`.
    public struct Rule: Hashable, Codable, Sendable {
        public var when: StoryCondition
        public var use: [String]

        public init(when: StoryCondition, use: [String]) {
            self.when = when
            self.use = use
        }
    }

    public var base: Base?
    public var image: Double?
    public var density: Double?
    public var boldness: Double?
    public var variety: Double?
    public var rhythm: Rhythm
    /// How many stories ahead a page may be made of: `sets.reach` in the text.
    public var reach: Int?
    /// A form's name to a weight from -3 to 3.
    public var forms: [String: Double]
    public var never: [String]
    /// The first that fits a story wins.
    public var rules: [Rule]
    /// The reader's own forms, by name.
    public var custom: [String: CustomForm]
    /// A visual trait, such as "lead:picture", to a weight from -3 to 3.
    public var prefer: [String: Double]

    public init(
        base: Base? = nil, image: Double? = nil, density: Double? = nil, boldness: Double? = nil,
        variety: Double? = nil, rhythm: Rhythm = Rhythm(), reach: Int? = nil, forms: [String: Double] = [:],
        never: [String] = [], rules: [Rule] = [], custom: [String: CustomForm] = [:], prefer: [String: Double] = [:]
    ) {
        self.base = base
        self.image = image
        self.density = density
        self.boldness = boldness
        self.variety = variety
        self.rhythm = rhythm
        self.reach = reach
        self.forms = forms
        self.never = never
        self.rules = rules
        self.custom = custom
        self.prefer = prefer
    }

    public static let magazine = FeedLook(
        base: .magazine, image: 0.6, density: 0.5, boldness: 0.6, variety: 0.8,
        rhythm: Rhythm(opening: 1, rest: 0.4, settleAfter: 4, peakEvery: 7), reach: 60
    )
    public static let cards = FeedLook(base: .cards)

    /// This look without `variety`, `rhythm` and `reach`: they belong to the whole feed, so a lane has none.
    var ofALane: FeedLook {
        var own = self
        own.variety = nil
        own.rhythm = Rhythm()
        own.reach = nil
        return own
    }

    /// False when the feed is the cards alone, with nothing to choose. Ask a look already filled: one that says no
    /// `base` of its own has not been told it is the cards.
    public var composes: Bool { base != .cards || !rules.isEmpty }

    /// A lane's look over its feed's, already filled or not.
    public func filledAsLane(over feed: FeedLook) -> FeedLook { ofALane.filled(over: feed) }

    /// This look with what it leaves out taken from `below`: the feed's over the app's. A lane's is
    /// `filledAsLane(over:)`. `never` and `rules` are replaced whole when said;
    /// `forms`, `custom` and `prefer` are joined key by key.
    public func filled(over below: FeedLook) -> FeedLook {
        FeedLook(
            base: base ?? below.base,
            image: image ?? below.image,
            density: density ?? below.density,
            boldness: boldness ?? below.boldness,
            variety: variety ?? below.variety,
            rhythm: Rhythm(
                opening: rhythm.opening ?? below.rhythm.opening,
                rest: rhythm.rest ?? below.rhythm.rest,
                settleAfter: rhythm.settleAfter ?? below.rhythm.settleAfter,
                peakEvery: rhythm.peakEvery ?? below.rhythm.peakEvery
            ),
            reach: reach ?? below.reach,
            forms: below.forms.merging(forms) { _, own in own },
            never: never.isEmpty ? below.never : never,
            rules: rules.isEmpty ? below.rules : rules,
            custom: below.custom.merging(custom) { _, own in own },
            prefer: below.prefer.merging(prefer) { _, own in own }
        )
    }
}

/// What a story must be like, for a rule or a form. As in `FeedRecipe.Condition`, values in one list mean any of
/// them, several fields mean all of them, and with no field it accepts everything.
public struct StoryCondition: Hashable, Codable, Sendable {
    public var topic: [String]
    public var media: [String]
    public var picture: [String]
    public var shape: [String]
    public var shows: [String]
    public var names: [String]
    /// In characters.
    public var titleOver: Int?
    public var titleUnder: Int?
    /// In minutes.
    public var longerThan: Int?
    public var all: [StoryCondition]
    public var any: [StoryCondition]
    /// A struct cannot hold itself, so the one condition is kept in an array.
    private var negated: [StoryCondition]
    public var not: StoryCondition? {
        get { negated.first }
        set { negated = newValue.map { [$0] } ?? [] }
    }

    public init(
        topic: [String] = [], media: [String] = [], picture: [String] = [], shape: [String] = [],
        shows: [String] = [], names: [String] = [], titleOver: Int? = nil, titleUnder: Int? = nil,
        longerThan: Int? = nil, all: [StoryCondition] = [], any: [StoryCondition] = [], not: StoryCondition? = nil
    ) {
        self.topic = topic
        self.media = media
        self.picture = picture
        self.shape = shape
        self.shows = shows
        self.names = names
        self.titleOver = titleOver
        self.titleUnder = titleUnder
        self.longerThan = longerThan
        self.all = all
        self.any = any
        self.negated = not.map { [$0] } ?? []
    }
}

/// A form made of pieces. What is left out is for whoever draws it to choose.
public struct CustomForm: Hashable, Codable, Sendable {
    public enum Arrangement: String, Codable, Sendable, CaseIterable { case stack, grid, mural, side, zigzag, cascade }
    /// What the form draws besides the title: a bar for the duration, or the day.
    public enum Measure: String, Codable, Sendable, CaseIterable { case duration, date }

    public enum Picture: Hashable, Codable, Sendable {
        /// `false` in the text: the form has no picture.
        case noPicture
        case styled(PictureStyle)
    }

    public struct PictureStyle: Hashable, Codable, Sendable {
        public enum Shape: String, Codable, Sendable, CaseIterable {
            case own
            case square = "1:1"
            case portrait = "4:5"
            case photo = "3:2"
            case video = "16:9"
            case wide = "2:1"
            case circle
        }
        public enum Focus: String, Codable, Sendable, CaseIterable { case subject, face }
        public enum Size: String, Codable, Sendable, CaseIterable { case small, half, full }
        public enum Frame: String, Codable, Sendable, CaseIterable { case none, white, black, shadow, round }

        public var shape: Shape?
        public var focus: Focus?
        public var size: Size?
        public var frame: Frame?
        /// In degrees.
        public var tilt: Double?

        public init(
            shape: Shape? = nil, focus: Focus? = nil, size: Size? = nil, frame: Frame? = nil, tilt: Double? = nil
        ) {
            self.shape = shape
            self.focus = focus
            self.size = size
            self.frame = frame
            self.tilt = tilt
        }
    }

    public struct TitleStyle: Hashable, Codable, Sendable {
        public enum Place: String, Codable, Sendable, CaseIterable { case above, below, over }
        public enum Size: String, Codable, Sendable, CaseIterable {
            case small, medium, large, huge
            /// Smaller with each story of the page.
            case descending
        }
        public enum Alignment: String, Codable, Sendable, CaseIterable { case left, center, right }

        public var place: Place?
        public var size: Size?
        public var align: Alignment?

        public init(place: Place? = nil, size: Size? = nil, align: Alignment? = nil) {
            self.place = place
            self.size = size
            self.align = align
        }
    }

    /// What the reader calls it.
    public var name: String?
    public var arrange: Arrangement?
    /// How many stories.
    public var count: Int?
    public var columns: Int?
    /// The first story is larger.
    public var lead: Bool?
    /// Nil: not said, which is not the same as no picture.
    public var picture: Picture? { didSet { picture = picture.unless(.styled(PictureStyle())) } }
    public var title: TitleStyle? { didSet { title = title.unless(TitleStyle()) } }
    /// As written: "paper", "picture", "black", "white" or "#rrggbb".
    public var background: String?
    public var measure: Measure?
    /// 0 to 1: where in the rhythm it fits.
    public var energy: Double?
    /// How strong a candidate it is beside the other forms.
    public var weight: Double?
    public var needs: StoryCondition? { didSet { needs = needs.unless(StoryCondition()) } }
    /// Said to the reader who asks why a page came out this way.
    public var why: String?

    public init(
        name: String? = nil, arrange: Arrangement? = nil, count: Int? = nil, columns: Int? = nil,
        lead: Bool? = nil, picture: Picture? = nil, title: TitleStyle? = nil, background: String? = nil,
        measure: Measure? = nil, energy: Double? = nil, weight: Double? = nil, needs: StoryCondition? = nil,
        why: String? = nil
    ) {
        self.name = name
        self.arrange = arrange
        self.count = count
        self.columns = columns
        self.lead = lead
        self.picture = picture.unless(.styled(PictureStyle()))
        self.title = title.unless(TitleStyle())
        self.background = background
        self.measure = measure
        self.energy = energy
        self.weight = weight
        self.needs = needs.unless(StoryCondition())
        self.why = why
    }
}

extension Optional where Wrapped: Equatable {
    /// A part with nothing in it is one not said: it is not written, so it would not be read back.
    func unless(_ empty: Wrapped) -> Wrapped? { self == empty ? nil : self }
}
