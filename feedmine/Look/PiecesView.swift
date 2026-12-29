import FeedDomain
import SwiftUI

/// Draws a page from the pieces kept with it. Every size comes from the width and from what was published, so the page has
/// its height before any picture arrives.
struct PiecesView<Story: View>: View {
    let form: CustomForm
    let rows: [MainFeedRow]
    /// Of the page, edge to edge.
    let width: CGFloat
    /// Makes one story what the reader touches.
    @ViewBuilder let story: (MainFeedRow, AnyView) -> Story

    @Environment(\.dynamicTypeSize) private var textSize
    @AppStorage("fontSize") private var fontSize = "medium"

    private var titleScale: CGFloat { PageFontSize.title(for: fontSize) }
    private var bodyScale: CGFloat { PageFontSize.body(for: fontSize) }

    var body: some View {
        let paint = PagePaint(form: form, first: rows.first)
        arranged(paint)
            .frame(width: content, alignment: .leading)
            .padding(EdgeInsets(top: 20, leading: Self.margin, bottom: 24, trailing: Self.margin))
            .frame(maxWidth: .infinity)
            .foregroundStyle(paint.ink)
            .background(paint.background)
            .accessibilityElement(children: .contain)
    }

    private static var margin: CGFloat { 18 }
    /// On a wide screen the column stays in the middle.
    private var content: CGFloat { max(1, min(width, 620) - 2 * Self.margin) }

    // MARK: - Arrangements

    @ViewBuilder
    private func arranged(_ paint: PagePaint) -> some View {
        let leads = form.lead == true && rows.count > 1
        let rest = Array(rows.indices.dropFirst(leads ? 1 : 0))
        VStack(alignment: .leading, spacing: 20) {
            if leads { cell(0, content, size: commonSize([0], in: content), paint) }
            switch form.arrange ?? .stack {
            case .stack: column(rest, content, paint)
            case .grid: grid(rest, across: columns(form.columns ?? 2, of: rest, gap: 14), paint)
            case .mural: mural(rest, paint)
            case .side, .zigzag: beside(rest, paint)
            case .cascade: cascade(rest, paint)
            }
        }
    }

    private func column(_ slots: [Int], _ width: CGFloat, size: CGFloat? = nil, _ paint: PagePaint) -> some View {
        let size = size ?? commonSize(slots, in: width)
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(slots, id: \.self) { cell($0, width, size: size, paint) }
        }
    }

    private func share(of columns: Int, gap: CGFloat) -> CGFloat {
        ((content - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
    }

    /// Fewer than asked when a word of a title would not fit in one of them.
    private func columns(_ wanted: Int, of slots: [Int], gap: CGFloat) -> Int {
        (1...max(1, wanted)).last { count in
            count == 1 || slots.allSatisfy { fits(rows[$0], in: share(of: count, gap: gap)) }
        } ?? 1
    }

    private func fits(_ row: MainFeedRow, in width: CGFloat) -> Bool {
        PageTitle.fits(row.item.title, in: width, textSize: textSize, appScale: titleScale)
    }

    private func grid(_ slots: [Int], across columns: Int, _ paint: PagePaint) -> some View {
        let width = share(of: columns, gap: 14), size = commonSize(slots, in: width)
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(Array(stride(from: 0, to: slots.count, by: columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: 14) {
                    ForEach(slots[start..<min(start + columns, slots.count)], id: \.self) { cell($0, width, size: size, paint) }
                }
            }
        }
    }

    /// The stories go down the first column and then the second, cut where the two come out closest in height.
    @ViewBuilder
    private func mural(_ slots: [Int], _ paint: PagePaint) -> some View {
        if slots.count > 1, columns(2, of: slots, gap: 12) == 2 {
            let width = share(of: 2, gap: 12), size = commonSize(slots, in: width)
            let heights = slots.map { slot -> CGFloat in
                (StoryPicture(rows[slot], form.pictureStyle, in: width)?.height ?? 0) + 100
            }
            let cut = (1..<slots.count).min { one, other in
                func gap(_ cut: Int) -> CGFloat {
                    abs(heights[..<cut].reduce(0, +) - heights[cut...].reduce(0, +))
                }
                return gap(one) < gap(other)
            } ?? 1
            HStack(alignment: .top, spacing: 12) {
                column(Array(slots[..<cut]), width, size: size, paint)
                column(Array(slots[cut...]), width, size: size, paint)
            }
        } else {
            column(slots, content, paint)
        }
    }

    @ViewBuilder
    private func beside(_ slots: [Int], _ paint: PagePaint) -> some View {
        let share: CGFloat = switch form.pictureStyle?.size {
        case .small: 0.3
        case .half: 0.5
        case .full, nil: 0.42
        }
        let picture = (content * share).rounded(.down), text = content - picture - 15
        let isBeside = slots.allSatisfy { fits(rows[$0], in: text) }
        let size = commonSize(slots, in: isBeside ? text : content)
        VStack(alignment: .leading, spacing: 18) {
            ForEach(slots, id: \.self) { slot in
                if isBeside, let picture = StoryPicture(rows[slot], form.pictureStyle, in: picture, isWidthOfPicture: true) {
                    placed(slot, content, paint) {
                        HStack(alignment: .center, spacing: 15) {
                            if form.arrange == .zigzag, slot % 2 == 1 {
                                words(slot, text, size: size, paint)
                                picture
                            } else {
                                picture
                                words(slot, text, size: size, paint)
                            }
                        }
                    }
                } else {
                    cell(slot, content, size: size, paint)
                }
            }
        }
    }

    private func cascade(_ slots: [Int], _ paint: PagePaint) -> some View {
        let narrow = (content * 0.76).rounded(.down)
        let width = slots.allSatisfy { fits(rows[$0], in: narrow) } ? narrow : content
        let size = commonSize(slots, in: width)
        let step = slots.count > 1 ? (content - width) / CGFloat(slots.count - 1) : 0
        return VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(slots.enumerated()), id: \.element) { place, slot in
                cell(slot, width, size: size, paint).padding(.leading, step * CGFloat(place))
            }
        }
    }

    // MARK: - One story

    /// A story with its picture above the title, under it or behind it.
    /// - Parameter size: of the title. Nil when it is its own, by its place in the page.
    private func cell(_ slot: Int, _ width: CGFloat, size: CGFloat?, _ paint: PagePaint) -> some View {
        let picture = StoryPicture(rows[slot], form.pictureStyle, in: width)
        return placed(slot, width, paint) {
            if let picture, form.title?.place == .over, let framed = titleOver(picture, slot, width, size: size) {
                framed
            } else {
                VStack(alignment: side, spacing: 10) {
                    if form.title?.place != .above { picture }
                    words(slot, width, size: size, paint)
                    if form.title?.place == .above { picture }
                }
            }
        }
    }

    private func placed(
        _ slot: Int, _ width: CGFloat, _ paint: PagePaint, @ViewBuilder _ drawing: () -> some View
    ) -> some View {
        story(rows[slot], AnyView(
            drawing()
                .frame(width: width, alignment: Alignment(horizontal: side, vertical: .center))
                .frame(minHeight: 44, alignment: .top)
                // The same as the page, so that the story lifted by a long press can still be read.
                .background { paint.background?.padding(-4) }
        ))
        .accessibilitySortPriority(Double(-slot))
    }

    private func words(_ slot: Int, _ width: CGFloat, size: CGFloat?, _ paint: PagePaint, over: Bool = false) -> some View {
        let row = rows[slot]
        return VStack(alignment: side, spacing: 0) {
            if !row.item.title.allSatisfy(\.isWhitespace) {
                Text(row.item.title)
                    .font(PageTitle.font(size: size ?? titleSize(slot, width)))
                    .multilineTextAlignment(aligned)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(row.card.isRead && !over ? paint.read : over ? .white : paint.ink)
            }
            switch form.measure {
            case .duration: bar(of: row, width)
            case .date: day(of: row)
            case nil: EmptyView()
            }
            StoryLine(row: row, width: width).padding(.top, 9)
        }
        .frame(width: width, alignment: Alignment(horizontal: side, vertical: .center))
    }

    /// Stories with equal parts of the page have their titles in one size, the largest that serves them all.
    private func commonSize(_ slots: [Int], in width: CGFloat) -> CGFloat? {
        guard form.title?.size != .descending else { return nil }
        return slots.map { slot in
            var column = width
            if form.title?.place == .over, let picture = StoryPicture(rows[slot], form.pictureStyle, in: width),
               let over = widthOver(picture, slot, width) { column = over }
            return titleSize(slot, column)
        }.min()
    }

    private func titleSize(_ slot: Int, _ width: CGFloat) -> CGFloat {
        PageTitle.size(
            of: rows[slot].item.title, form.title?.size ?? .medium, slot: slot, leads: form.lead == true && slot == 0,
            in: width, textSize: textSize, appScale: titleScale
        )
    }

    /// As long as the episode is beside the longest of the page.
    @ViewBuilder
    private func bar(of row: MainFeedRow, _ width: CGFloat) -> some View {
        if let own = row.item.duration, let longest = rows.compactMap(\.item.duration).max(), longest > 0 {
            Capsule()
                .frame(width: width * max(0.04, own / longest), height: 7)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func day(of row: MainFeedRow) -> some View {
        if let day = form.day(of: row) {
            Text(day)
                .font(.system(size: CircadianEngine.scaled(14 * bodyScale, for: textSize)))
                .padding(.top, 4)
        }
    }

    /// Dark enough under the first line of the title for white to be read on any picture.
    static var shade: Double { 0.65 }

    /// Nil where the title would not fit on it, or would cover writing, or nobody looked: it then goes under the picture.
    private func widthOver(_ picture: StoryPicture, _ slot: Int, _ width: CGFloat) -> CGFloat? {
        let text = picture.width - 2 * min(20, width * 0.08)
        guard rows[slot].facts?.hasText == false, picture.isRectangle, picture.width > width * 0.8, fits(rows[slot], in: text) else { return nil }
        return text
    }

    private func titleOver(_ picture: StoryPicture, _ slot: Int, _ width: CGFloat, size: CGFloat?) -> AnyView? {
        guard let text = widthOver(picture, slot, width) else { return nil }
        let margin = (picture.width - text) / 2
        let lead = min(90, picture.width * 0.3)
        return AnyView(
            words(slot, text, size: size, PagePaint.dark, over: true)
                .foregroundStyle(.white)
                .padding(EdgeInsets(top: lead, leading: margin, bottom: margin, trailing: margin))
                .background {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black.opacity(Self.shade)], startPoint: .top, endPoint: .bottom)
                            .frame(height: lead)
                        LinearGradient(
                            colors: [.black.opacity(Self.shade), .black.opacity(0.9)], startPoint: .top, endPoint: .bottom
                        )
                    }
                }
                // A title taller than the picture goes on over black.
                .frame(minHeight: picture.height, alignment: .bottom)
                .background(alignment: .top) { picture.pixels }
                .background(.black)
                .modifier(picture.border)
        )
    }

    private var side: HorizontalAlignment {
        switch form.title?.align {
        case .center: .center
        case .right: .trailing
        case .left, nil: .leading
        }
    }

    private var aligned: TextAlignment {
        switch form.title?.align {
        case .center: .center
        case .right: .trailing
        case .left, nil: .leading
        }
    }
}

// MARK: - Color

enum LookColor {
    /// Black or white, whichever is read best on it: at least 4.5:1 on any color.
    static func ink(on hex: String) -> Color {
        let luminance = UIColor(Color(hex: hex)).luminance
        return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? .black : .white
    }

    /// For a story whose picture says no color. The same source has always the same one.
    static func color(of source: String) -> String {
        let colors = ["#a83227", "#24486b", "#2f5d3a", "#5b3f7c", "#0f6a70", "#1f242e"]
        return colors[Int(source.unicodeScalars.reduce(UInt32(7)) { $0 &* 31 &+ $1.value } % UInt32(colors.count))]
    }
}

/// The colors of a page. On paper they are those of the feed, light or dark; on a color they are always the same.
struct PagePaint {
    let background: Color?
    let ink: Color
    /// A title already read. On a color it stays as it was, or it might not be readable.
    let read: Color

    static let dark = PagePaint(on: "#000000")

    init(form: CustomForm, first: MainFeedRow?) {
        let hex: String? = switch form.background {
        case nil, "paper": nil
        case "black": "#000000"
        case "white": "#ffffff"
        case "picture": first?.facts?.tint ?? LookColor.color(of: first?.item.sourceTitle ?? "")
        case let color?: color
        }
        self.init(on: hex)
    }

    private init(on hex: String?) {
        background = hex.map { Color(hex: $0) }
        ink = hex.map(LookColor.ink) ?? .primary
        read = hex == nil ? .quiet : ink
    }
}

// MARK: - Type

/// The app's own text size setting, small, medium or large, as it reaches the pieces of a page.
enum PageFontSize {
    /// Titles shrink and grow as the card titles do (14, 17 and 20 at medium's 17).
    static func title(for fontSize: String) -> CGFloat {
        switch fontSize {
        case "small": 0.82
        case "large": 1.18
        default: 1
        }
    }

    /// Source, duration and day follow the card body (12, 13 and 15).
    static func body(for fontSize: String) -> CGFloat {
        switch fontSize {
        case "small": 0.92
        case "large": 1.15
        default: 1
        }
    }
}

enum PageMotion {
    /// The fade of a picture that arrives, or none when the reader asked for less motion.
    static func pictureFade(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.25)
    }
}

@MainActor
enum PageTitle {
    struct Measure: Hashable {
        let title: String
        let width: CGFloat
        let textSize: DynamicTypeSize
        let appScale: CGFloat
        /// Nil for whether it fits at all.
        let start: CGFloat?
    }

    static let mostKept = 1_000
    /// A page is drawn again and again as it scrolls, and splitting its titles is most of the work of it.
    static var kept: [Measure: CGFloat] = [:]

    private static func keeping(_ measure: Measure, _ work: () -> CGFloat) -> CGFloat {
        if let known = kept[measure] { return known }
        // Those of the pages on screen come back at the next drawing.
        if kept.count >= mostKept { kept = [:] }
        let result = work()
        kept[measure] = result
        return result
    }

    static func font(size: CGFloat) -> Font { .system(size: size, weight: .bold, design: .serif) }

    /// The size of a title in its column. A long one starts smaller, and one with a word wider than the column shrinks until
    /// the word fits; past the minimum it takes more lines.
    static func size(
        of title: String, _ size: CustomForm.TitleStyle.Size, slot: Int, leads: Bool, in width: CGFloat,
        textSize: DynamicTypeSize, appScale: CGFloat = 1
    ) -> CGFloat {
        let steps: [CGFloat] = [17, 23, 31, 42]
        let wanted: CGFloat
        switch size {
        case .small: wanted = steps[leads ? 1 : 0]
        case .medium: wanted = steps[leads ? 2 : 1]
        case .large: wanted = steps[leads ? 3 : 2]
        case .huge: wanted = steps[3]
        case .descending: wanted = [36, 27, 22, 18, 17][min(slot, 4)]
        }
        let length = title.count
        let share: CGFloat = length > 90 ? 0.68 : length > 60 ? 0.8 : length > 36 ? 0.9 : 1
        let start = CircadianEngine.scaled(max(15, wanted * share) * appScale, for: textSize)
        return keeping(Measure(title: title, width: width, textSize: textSize, appScale: appScale, start: start)) {
            let words = words(of: title), smallest = smallest(textSize, appScale: appScale)
            var fitted = start
            // Letters are not drawn in proportion at every size, so the answer is measured again.
            for _ in 0..<4 where fitted > smallest {
                let widest = widest(of: words, at: fitted)
                if widest <= width - 1 { break }
                fitted = max(smallest, min(fitted - 0.5, (fitted * (width - 1) / widest * 2).rounded(.down) / 2))
            }
            return fitted
        }
    }

    /// Whether no word has to be broken in a column this wide.
    static func fits(_ title: String, in width: CGFloat, textSize: DynamicTypeSize, appScale: CGFloat = 1) -> Bool {
        keeping(Measure(title: title, width: width, textSize: textSize, appScale: appScale, start: nil)) {
            widest(of: words(of: title), at: smallest(textSize, appScale: appScale)) <= width - 1 ? 1 : 0
        } == 1
    }

    /// Only for the sake of a word: length alone never takes a title under 15.
    private static func smallest(_ textSize: DynamicTypeSize, appScale: CGFloat = 1) -> CGFloat {
        CircadianEngine.scaled(13 * appScale, for: textSize)
    }

    /// The parts a line may not break, which in Chinese are not what is between spaces.
    static func words(of title: String) -> [String] {
        let text = title as CFString
        let tokenizer = CFStringTokenizerCreate(
            nil, text, CFRange(location: 0, length: CFStringGetLength(text)), kCFStringTokenizerUnitLineBreak, nil
        )
        var words: [String] = []
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let word = (title as NSString).substring(with: NSRange(location: range.location, length: range.length))
            words.append(word.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return words
    }

    private static func widest(of words: [String], at size: CGFloat) -> CGFloat {
        let plain = UIFont.systemFont(ofSize: size, weight: .bold)
        let font = plain.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: size) } ?? plain
        return words.reduce(0) { max($0, ($1 as NSString).size(withAttributes: [.font: font]).width) }
    }
}

/// Who published the story, and what plays in it. It keeps its height whatever the names.
private struct StoryLine: View {
    let row: MainFeedRow
    let width: CGFloat
    @Environment(\.dynamicTypeSize) private var textSize
    @AppStorage("fontSize") private var fontSize = "medium"

    var body: some View {
        let layout = width < 220
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 5) {
                if row.card.isBookmarked { Image(systemName: "bookmark.fill").imageScale(.small) }
                Text(row.item.sourceTitle).fontWeight(.semibold)
            }
            if let playing = row.card.affordances.playing {
                HStack(spacing: 5) {
                    Image(systemName: "play.fill").imageScale(.small)
                    Text(playing)
                }
                .fixedSize()
            }
        }
        .lineLimit(1)
        .font(.system(size: CircadianEngine.scaled(14 * PageFontSize.body(for: fontSize), for: textSize)))
    }
}

extension CustomForm {
    /// The day a form that draws it writes under the title.
    @MainActor
    func day(of row: MainFeedRow) -> String? {
        guard measure == .date, let date = row.card.publishedAt else { return nil }
        let style = Date.FormatStyle.dateTime.day().month()
        return date.formatted(Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) ? style : style.year())
    }
}

extension CardPresentation.Affordances {
    /// How long the episode is, or what the story is when it plays.
    var playing: String? {
        if badges.contains(.podcast) { return durationLabel ?? String(localized: "Podcast") }
        return badges.contains(.video) ? String(localized: "Video") : nil
    }
}

// MARK: - Picture

/// The place of a story's picture, which is there before the picture is and stays when it does not come.
struct StoryPicture: View {
    let width: CGFloat
    let height: CGFloat
    let isRectangle: Bool

    private let row: MainFeedRow
    private let style: CustomForm.PictureStyle

    /// Nil for a story published without one.
    init?(_ row: MainFeedRow, _ style: CustomForm.PictureStyle?, in space: CGFloat, isWidthOfPicture: Bool = false) {
        guard let style, let published = row.card.page?.picture else { return nil }
        self.row = row
        self.style = style
        let own = published.aspectRatio ?? row.facts?.aspect ?? 16.0 / 9
        let shaped: Double? = switch style.shape {
        case nil, .own: nil
        case .circle, .square: 1
        case .portrait: 0.8
        case .photo: 1.5
        case .video: 16.0 / 9
        case .wide: 2
        }
        // One nobody measured may have writing in it.
        let isCut = shaped != nil && row.facts?.hasText == false
        isRectangle = !(isCut && style.shape == .circle)
        let share: CGFloat = switch style.size {
        case .small: 0.3
        case .half: 0.5
        case .full, nil: 1
        }
        // A small one is not blown up.
        let widest = published.pixelWidth.map { CGFloat(max($0, 48)) } ?? .infinity
        width = min((space * (isWidthOfPicture ? 1 : share)).rounded(.down), widest)
        let edge = PictureBorder.edge(of: style.frame)
        height = ((width - 2 * edge) / CGFloat(isCut ? shaped ?? own : own)).rounded() + 2 * edge
    }

    var body: some View { pixels.modifier(border) }

    var border: PictureBorder { PictureBorder(style: style, isRound: !isRectangle) }

    /// Without its border.
    var pixels: some View {
        let edge = PictureBorder.edge(of: style.frame)
        return PicturePixels(row: row, style: style, size: CGSize(width: width - 2 * edge, height: height - 2 * edge))
    }
}

private struct PicturePixels: View {
    let row: MainFeedRow
    let style: CustomForm.PictureStyle
    let size: CGSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ratio = size.width / size.height
        let image = row.mediaSlot.localImage
        let tint = row.facts?.tint
        Rectangle()
            .fill(tint.map { Color(hex: $0) } ?? Color.primary.opacity(0.08))
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: min(28, size.width / 4)))
                    .foregroundStyle(tint.map(LookColor.ink) ?? .primary)
                    .opacity(0.5)
            }
            .overlay {
                if let image {
                    FocusedImage(
                        image: image, ratio: ratio, focus: row.facts?.kept(in: ratio, for: style.focus ?? .subject),
                        comesClose: style.focus == .face && row.facts?.faces.isEmpty == false && isShaped
                    )
                    // Behind a logo with no background.
                    .background(Color(.secondarySystemBackground))
                    .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height)
            .animation(PageMotion.pictureFade(reduceMotion: reduceMotion), value: image == nil)
            .accessibilityHidden(true)
    }

    private var isShaped: Bool { style.shape != nil && style.shape != .own }

    private var symbol: String {
        switch row.card.affordances.placeholder {
        case .article: "newspaper"
        case .video: "play.rectangle"
        case .podcast: "headphones"
        case .forum: "bubble.left.and.bubble.right"
        }
    }
}

/// What goes around a picture.
struct PictureBorder: ViewModifier {
    let style: CustomForm.PictureStyle
    let isRound: Bool

    static func edge(of frame: CustomForm.PictureStyle.Frame?) -> CGFloat {
        switch frame {
        case .white: 7
        case .black: 3
        case .shadow, .round, .some(.none), nil: 0
        }
    }

    func body(content: Content) -> some View {
        let shape = isRound ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: style.frame == .round ? 16 : 0))
        content
            .clipShape(shape)
            .padding(Self.edge(of: style.frame))
            .background {
                switch style.frame {
                case .white: shape.fill(.white)
                case .black: shape.fill(.black)
                case .shadow: shape.fill(.black).shadow(color: .black.opacity(0.35), radius: 10, y: 8)
                case .round, .some(.none), nil: EmptyView()
                }
            }
            .rotationEffect(.degrees(style.tilt ?? 0))
    }
}
