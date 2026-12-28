import Foundation

/// The `look` of a feed or of a lane. What cannot work together is a problem too: drawn anyway, it would leave out
/// something the reader asked for without a word.
extension RecipeWalk {
    private static let fields = [
        "base", "image", "density", "boldness", "variety", "rhythm", "sets", "forms", "never", "rules", "custom", "prefer",
    ]
    private static let ofTheWholeFeed = ["variety", "rhythm", "sets"]
    private static let maximumRules = 30
    static let maximumOwnForms = 20
    static let longestFormName = 40
    /// More names than one look can know.
    private static let maximumNames = 100
    private static let traits = [
        "lead:picture", "lead:type", "size:large", "size:small", "company:alone", "company:grouped", "tone:bold",
        "tone:quiet",
    ]
    private static let pictures = ["own", "repeated", "none", "small", "poor", "drawing"]
    private static let shapes = ["tall", "square", "wide"]
    private static let subjects = ["face", "food", "animal", "landscape", "building", "book", "vehicle", "text"]
    private static let backgrounds = ["paper", "picture", "black", "white"]
    /// The formats with nothing to play.
    private static let withoutDuration: Set = ["text", "forum"]

    mutating func look(_ owner: NSDictionary, _ path: String, isLane: Bool) -> FeedLook? {
        guard let object = part(owner, "look", path) else { return nil }
        let path = join(path, "look")
        var look = FeedLook()
        look.base = choice(object, "base", path)
        look.image = number(object, "image", path, 0...1)
        look.density = number(object, "density", path, 0...1)
        look.boldness = number(object, "boldness", path, 0...1)
        if isLane {
            for key in Self.ofTheWholeFeed where object[key] != nil {
                say(join(path, key), "belongs to the whole feed; write it in the \"look\" at the top of the recipe")
            }
        } else {
            look.variety = number(object, "variety", path, 0...1)
            look.rhythm = rhythm(object, path)
            if let sets = part(object, "sets", path) {
                look.reach = integer(sets, "reach", join(path, "sets"), 1...120)
                checkFields(sets, join(path, "sets"), ["reach"])
            }
        }
        let own = Set((object["custom"] as? NSDictionary).map(RecipeReader.keys) ?? [])
        let known = KnownForms(own: own, ofTheFeed: formsOfTheFeed)
        look.forms = weights(object, "forms", path, keepingZeros: isLane) { known.contains($0) } advice: {
            known.advice(on: $0)
        }
        look.never = texts(object, "never", path, most: Self.maximumNames) {
            known.contains($0) && !FormName.always.contains($0)
        } advice: {
            FormName.always.contains($0)
                ? "\(RecipeReader.quoted($0)) is what a story gets when nothing else fits; it cannot be banned"
                : known.advice(on: $0, except: FormName.always)
        }
        // A name refused in `never` bans nothing.
        let banned = Set(look.never.filter(known.contains)).subtracting(FormName.always)
        look.rules = items(object, "rules", path, most: Self.maximumRules).map { item in
            let rule = rule(item.value, item.path, known)
            // Between a lane and its feed it is no mistake: `never` simply wins.
            if !rule.use.isEmpty, banned.isSuperset(of: rule.use) {
                say(join(item.path, "use"), "\"never\" bans every form of this rule; take one of them out of \"never\"")
            }
            return rule
        }
        look.custom = custom(object, path)
        look.prefer = weights(object, "prefer", path, keepingZeros: isLane) { Self.traits.contains($0) } advice: { _ in
            "is not a trait. Use \(Self.listed(Self.traits))"
        }
        checkFields(object, path, Self.fields)
        return look
    }

    private mutating func rhythm(_ owner: NSDictionary, _ path: String) -> FeedLook.Rhythm {
        guard let object = part(owner, "rhythm", path) else { return FeedLook.Rhythm() }
        let path = join(path, "rhythm")
        let rhythm = FeedLook.Rhythm(
            opening: number(object, "opening", path, 0...1), rest: number(object, "rest", path, 0...1),
            settleAfter: integer(object, "settleAfter", path, 0...40),
            peakEvery: integer(object, "peakEvery", path, 0...40)
        )
        checkFields(object, path, ["opening", "rest", "settleAfter", "peakEvery"])
        return rhythm
    }

    private mutating func rule(_ value: Any, _ path: String, _ known: KnownForms) -> FeedLook.Rule {
        var rule = FeedLook.Rule(when: StoryCondition(), use: [])
        guard let object = object(value, path) else { return rule }
        if let when = object["when"] {
            rule.when = story(when, join(path, "when"), level: 1)
        } else {
            say(join(path, "when"), "missing; use {} for every story")
        }
        rule.use = texts(object, "use", path, most: Self.maximumNames, isRequired: true) { known.contains($0) } advice: {
            known.advice(on: $0)
        }
        if !Self.isAllText(object, "use", rule.use) { rule.use = [] }
        checkFields(object, path, ["when", "use"])
        return rule
    }

    private mutating func story(_ value: Any, _ path: String, level: Int) -> StoryCondition {
        var condition = StoryCondition()
        guard let object = object(value, path), mayRead(path, level: level) else { return condition }
        condition.topic = values(object, "topic", path, .topic, most: 50)
        condition.media = values(object, "media", path, .media, most: 50)
        if !Self.isAllText(object, "media", condition.media) { condition.media = [] }
        condition.picture = facts(object, "picture", path, Self.pictures)
        condition.shape = facts(object, "shape", path, Self.shapes)
        condition.shows = facts(object, "shows", path, Self.subjects)
        condition.names = texts(object, "names", path, most: 200, longest: 120)
        condition.titleOver = integer(object, "titleOver", path, 1...500)
        condition.titleUnder = integer(object, "titleUnder", path, 1...500)
        condition.longerThan = integer(object, "longerThan", path, 0...1440)
        // Whole numbers, neither included.
        if let over = condition.titleOver, let under = condition.titleUnder, under - over < 2 {
            say(join(path, "titleUnder"), "no title has more than \(over) and fewer than \(under) characters")
        }
        // `not` before the lists: the conditions are counted in the order of recipe_check.py.
        condition.not = object["not"].map { story($0, join(path, "not"), level: level + 1) }
        condition.all = items(object, "all", path, most: 20).map { story($0.value, $0.path, level: level + 1) }
        condition.any = items(object, "any", path, most: 20).map { story($0.value, $0.path, level: level + 1) }
        checkFields(object, path, [
            "topic", "media", "picture", "shape", "shows", "names", "titleOver", "titleUnder", "longerThan", "all", "any",
            "not",
        ])
        return condition
    }

    // MARK: - The reader's own forms

    private mutating func custom(_ owner: NSDictionary, _ path: String) -> [String: CustomForm] {
        guard let object = part(owner, "custom", path) else { return [:] }
        let path = join(path, "custom")
        if object.count > Self.maximumOwnForms {
            say(path, "has \(object.count) entries; the most is \(Self.maximumOwnForms)")
        }
        var forms: [String: CustomForm] = [:]
        for key in RecipeReader.keys(object) {
            let place = join(path, key)
            if !RecipeVocabulary.matches(key, "^[a-z0-9-]{2,\(Self.longestFormName)}$") {
                say(place, "a form's name has 2 to \(Self.longestFormName) lowercase letters, digits and hyphens")
            } else if FormName.all.contains(key) {
                say(place, "already exists as a form of the app; choose another name")
            }
            if let value = object[key], let form = self.object(value, place) { forms[key] = self.form(form, place) }
        }
        return forms
    }

    private mutating func form(_ object: NSDictionary, _ path: String) -> CustomForm {
        let form = CustomForm(
            name: text(object, "name", path, most: 80),
            arrange: choice(object, "arrange", path),
            count: integer(object, "count", path, 1...6),
            columns: integer(object, "columns", path, 1...3),
            lead: flag(object, "lead", path),
            picture: picture(object, path),
            title: title(object, path),
            background: background(object, path),
            measure: choice(object, "measure", path),
            energy: number(object, "energy", path, 0...1),
            weight: number(object, "weight", path, 0...100),
            needs: object["needs"].map { story($0, join(path, "needs"), level: 1) },
            why: text(object, "why", path, most: 200)
        )
        // An `arrange` that is wrong by itself says so already.
        if object["columns"] != nil, form.arrange != .grid, object["arrange"] == nil || form.arrange != nil {
            say(join(path, "columns"), "only a grid has columns; add \"arrange\": \"grid\" or leave it out")
        }
        if form.title?.place == .over, form.picture == .noPicture {
            say(join(join(path, "title"), "place"), "\"over\" writes on the picture, and \"picture\" is false")
        }
        if form.measure == .duration, let needs = form.needs, Self.hasNoDuration(needs) {
            say(join(path, "measure"), "the stories \"needs\" accepts, of \"text\" or \"forum\", have no duration")
        }
        checkFields(object, path, [
            "name", "arrange", "count", "columns", "lead", "picture", "title", "background", "measure", "energy",
            "weight", "needs", "why",
        ])
        return form
    }

    /// Whether every story the condition accepts is of a format with nothing to play.
    private static func hasNoDuration(_ condition: StoryCondition) -> Bool {
        !condition.media.isEmpty && withoutDuration.isSuperset(of: condition.media)
            || condition.all.contains(where: hasNoDuration)
            || !condition.any.isEmpty && condition.any.allSatisfy(hasNoDuration)
    }

    private mutating func picture(_ owner: NSDictionary, _ path: String) -> CustomForm.Picture? {
        guard let value = owner["picture"] else { return nil }
        if RecipeReader.flag(value) == false { return .noPicture }
        guard value is NSDictionary else {
            say(join(path, "picture"), "must be false, for no picture, or an object, { }")
            return nil
        }
        guard let object = part(owner, "picture", path) else { return nil }
        let path = join(path, "picture")
        let style = CustomForm.PictureStyle(
            shape: choice(object, "shape", path), focus: choice(object, "focus", path), size: choice(object, "size", path),
            frame: choice(object, "frame", path), tilt: number(object, "tilt", path, -10...10)
        )
        checkFields(object, path, ["shape", "focus", "size", "frame", "tilt"])
        return .styled(style)
    }

    private mutating func title(_ owner: NSDictionary, _ path: String) -> CustomForm.TitleStyle? {
        guard let object = part(owner, "title", path) else { return nil }
        let path = join(path, "title")
        let style = CustomForm.TitleStyle(
            place: choice(object, "place", path), size: choice(object, "size", path), align: choice(object, "align", path)
        )
        checkFields(object, path, ["place", "size", "align"])
        return style
    }

    private mutating func background(_ owner: NSDictionary, _ path: String) -> String? {
        guard let value = owner["background"] else { return nil }
        guard let background = value as? String,
              Self.backgrounds.contains(background) || RecipeVocabulary.matches(background, "^#[0-9A-Fa-f]{6}$") else {
            say(join(path, "background"),
                "must be one of: \(Self.backgrounds.joined(separator: ", ")), or a color written as #f2c14e")
            return nil
        }
        return background
    }

    // MARK: - Fields

    /// An object with something in it. An empty one would pass for clearing what the feed says, which it does not do.
    private mutating func part(_ owner: NSDictionary, _ key: String, _ path: String) -> NSDictionary? {
        guard let value = owner[key], let object = object(value, join(path, key)) else { return nil }
        if object.count == 0 { say(join(path, key), "is empty; leave it out") }
        return object
    }

    /// False when `read` lacks something that was not text. That is said already, and nothing should be concluded from
    /// what is left of the list.
    private static func isAllText(_ owner: NSDictionary, _ key: String, _ read: [String]) -> Bool {
        ((owner[key] as? NSArray)?.count ?? 0) == read.count
    }

    private mutating func choice<Value: RawRepresentable & CaseIterable>(
        _ owner: NSDictionary, _ key: String, _ path: String
    ) -> Value? where Value.RawValue == String {
        guard let value = owner[key] else { return nil }
        if let choice = (value as? String).flatMap(Value.init(rawValue:)) { return choice }
        say(join(path, key), "must be one of: \(Value.allCases.map(\.rawValue).joined(separator: ", "))")
        return nil
    }

    private mutating func flag(_ owner: NSDictionary, _ key: String, _ path: String) -> Bool? {
        guard let value = owner[key] else { return nil }
        if let flag = RecipeReader.flag(value) { return flag }
        say(join(path, key), "must be true or false")
        return nil
    }

    private mutating func facts(
        _ owner: NSDictionary, _ key: String, _ path: String, _ accepted: [String]
    ) -> [String] {
        texts(owner, key, path, most: accepted.count) { accepted.contains($0) } advice: {
            "\(RecipeReader.quoted($0)) is not known here. Use \(Self.listed(accepted))"
        }
    }

    /// - Parameter keepingZeros: in a lane, where a weight of 0 cancels the feed's.
    private mutating func weights(
        _ owner: NSDictionary, _ key: String, _ path: String, keepingZeros: Bool, accepts: (String) -> Bool,
        advice: (String) -> String
    ) -> [String: Double] {
        guard let object = part(owner, key, path) else { return [:] }
        let path = join(path, key)
        var weights: [String: Double] = [:]
        for key in RecipeReader.keys(object) {
            guard accepts(key) else {
                say(join(path, key), advice(key))
                continue
            }
            if let weight = number(object, key, path, -3...3), keepingZeros || weight != 0 { weights[key] = weight }
        }
        return weights
    }
}

/// The forms a look may name. Not joined in one set: a hostile file could ask for that once per lane.
private struct KnownForms {
    let own: Set<String>
    let ofTheFeed: Set<String>

    func contains(_ name: String) -> Bool {
        FormName.all.contains(name) || own.contains(name) || ofTheFeed.contains(name)
    }

    func advice(on name: String, except refused: Set<String> = []) -> String {
        let candidates = FormName.all.union(Self.worthSearching(own)).union(Self.worthSearching(ofTheFeed))
        let close = RecipeVocabulary.closest(to: name, among: Array(candidates.subtracting(refused)))
        return "\(RecipeReader.quoted(name)) is not a form; " + (close.isEmpty
            ? "use a name listed in the schema under \"form\", or one you describe in \"custom\""
            : "did you mean \(RecipeWalk.listed(close))?")
    }

    /// The search compares letter by letter, for every mistake: more or longer names than a look may have would
    /// freeze the reader.
    private static func worthSearching(_ names: Set<String>) -> [String] {
        names.count > RecipeWalk.maximumOwnForms ? [] : names.filter { $0.utf8.count <= RecipeWalk.longestFormName }
    }
}

private func join(_ path: String, _ key: String) -> String { RecipeReader.join(path, key) }
