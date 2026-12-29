import FeedDomain
import SwiftUI

/// The type-led and episode forms. Type carries the page; pictures are small, repeated or absent.
struct TypeFormView<Story: View>: View {
    let form: PageForm
    let rows: [MainFeedRow]
    let width: CGFloat
    @ViewBuilder let story: (MainFeedRow, AnyView) -> Story
    @Environment(\.dynamicTypeSize) private var textSize

    private static var margin: CGFloat { 18 }
    private var content: CGFloat { max(1, min(width, 620) - 2 * Self.margin) }

    var body: some View {
        let paint = TypeFormPaint(key: form.key, first: rows.first)
        formBody(paint)
            .frame(width: content, alignment: .leading)
            .padding(EdgeInsets(top: 20, leading: Self.margin, bottom: 24, trailing: Self.margin))
            .frame(maxWidth: .infinity)
            .foregroundStyle(paint.ink)
            .background(paint.background)
            .accessibilityElement(children: .contain)
    }

    private func target(_ row: MainFeedRow, _ content: some View) -> AnyView {
        AnyView(story(row, AnyView(content.frame(minHeight: 44, alignment: .topLeading))))
    }

    // swiftlint:disable:next cyclomatic_complexity
    @ViewBuilder
    private func formBody(_ paint: TypeFormPaint) -> some View {
        switch form.key {
        case "headline":
            if let row = rows.first { target(row, headline(row, paint)) }
        case "front-page":
            frontPage(paint)
        case "first-lines":
            if let row = rows.first { target(row, firstLines(row, paint)) }
        case "questions":
            questions(paint)
        case "fading-titles":
            fadingTitles(paint)
        case "poem":
            poem(paint)
        case "notes":
            notes(paint)
        case "ledger":
            ledger(paint)
        case "title-and-thumb":
            if let row = rows.first { target(row, titleAndThumb(row, paint)) }
        case "series":
            series(paint)
        case "voice":
            if let row = rows.first { target(row, voice(row, paint)) }
        case "band":
            if let row = rows.first { target(row, band(row, paint)) }
        case "episode-cover":
            if let row = rows.first { target(row, episodeCover(row, paint)) }
        case "fallback":
            if let row = rows.first { target(row, fallback(row, paint)) }
        default:
            EmptyView()
        }
    }

    // MARK: - One-story type forms

    private func headline(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        let first = String(row.item.title.prefix(1))
        let rest = String(row.item.title.dropFirst())
        return HStack(alignment: .top, spacing: 8) {
            Text(first)
                .font(.system(size: 66, weight: .bold, design: .serif))
                .foregroundStyle(paint.ink)
                .accessibilityHidden(true)
            TypeTitle(
                row: row, text: rest, size: .huge, slot: 0, width: content - 56, ink: paint.ink, heavy: true
            )
        }
    }

    private func firstLines(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        let summary = String(row.item.excerpt.prefix(700))
        return VStack(alignment: .leading, spacing: 12) {
            TypeTitle(row: row, size: .huge, slot: 0, width: content, ink: paint.ink, heavy: true)
            Text(summary)
                .font(.system(size: CircadianEngine.scaled(15, for: textSize)))
                .foregroundStyle(paint.ink)
                .lineSpacing(4)
                .lineLimit(9)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            TypeMeta(row: row, ink: paint.ink)
        }
        .padding(.vertical, 6)
    }

    private func titleAndThumb(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TypeTitle(row: row, size: .huge, slot: 0, width: content, ink: paint.ink, heavy: true)
            HousePicture(row: row, fixedRatio: nil, focus: row.facts?.subject)
                .frame(width: content * 0.44)
            TypeMeta(row: row, ink: paint.ink)
        }
    }

    private func voice(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            TypeTitle(row: row, size: .huge, slot: 0, width: content, ink: paint.ink, heavy: true)
            HStack(alignment: .center, spacing: 12) {
                HousePicture(row: row, fixedRatio: 1, focus: row.facts?.subject)
                    .frame(width: 48)
                TypeMeta(row: row, ink: paint.ink)
            }
        }
        .padding(.vertical, 6)
    }

    private func band(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        HStack(alignment: .center, spacing: 12) {
            HousePicture(row: row, fixedRatio: 1, focus: row.facts?.subject)
                .frame(width: 56)
            VStack(alignment: .leading, spacing: 6) {
                TypeTitle(row: row, size: .medium, slot: 0, width: content - 68, ink: paint.ink)
                TypeMeta(row: row, ink: paint.ink)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func episodeCover(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HousePicture(row: row, fixedRatio: nil, focus: row.facts?.subject)
            TypeTitle(row: row, size: .medium, slot: 0, width: content, ink: paint.ink, heavy: true)
            TypeMeta(row: row, ink: paint.ink)
        }
    }

    private func fallback(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if row.facts != nil || row.card.page?.picture != nil || row.mediaSlot.localImage != nil {
                HousePicture(row: row, fixedRatio: nil, focus: row.facts?.subject)
            }
            TypeTitle(row: row, size: .medium, slot: 0, width: content, ink: paint.ink)
            TypeMeta(row: row, ink: paint.ink)
        }
    }

    // MARK: - Set and list type forms

    @ViewBuilder
    private func frontPage(_ paint: TypeFormPaint) -> some View {
        if let lead = rows.first {
            VStack(alignment: .leading, spacing: 12) {
                target(lead, frontPageLead(lead, paint))
                ForEach(Array(rows.dropFirst().enumerated()), id: \.offset) { _, row in
                    target(row, frontPageBrief(row, paint))
                }
            }
        }
    }

    private func frontPageLead(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HousePicture(row: row, fixedRatio: 1.75, focus: row.facts?.subject)
            TypeTitle(row: row, size: .large, slot: 0, width: content, ink: paint.ink, heavy: true)
            TypeMeta(row: row, ink: paint.ink)
        }
    }

    private func frontPageBrief(_ row: MainFeedRow, _ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TypeTitle(row: row, size: .small, slot: 0, width: content, ink: paint.ink)
            TypeMeta(row: row, ink: paint.ink)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(paint.ink.opacity(0.16)).frame(height: 1) }
    }

    private func questions(_ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                let align: TextAlignment = index % 2 == 1 ? .trailing : .leading
                target(row, VStack(alignment: index % 2 == 1 ? .trailing : .leading, spacing: 6) {
                    TypeTitle(
                        row: row, size: .large, slot: 0, width: content, ink: paint.ink,
                        italic: index % 2 == 1, heavy: index % 2 == 0, align: align
                    )
                    TypeMeta(row: row, ink: paint.ink)
                })
            }
        }
    }

    private func fadingTitles(_ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                target(row, VStack(alignment: .leading, spacing: 4) {
                    TypeTitle(
                        row: row, size: .descending, slot: index, width: content, ink: paint.ink,
                        heavy: index % 2 == 0
                    )
                    TypeMeta(row: row, ink: paint.ink)
                })
            }
        }
    }

    private func poem(_ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                let align: TextAlignment = index % 2 == 1 ? .trailing : .leading
                target(row, VStack(alignment: index % 2 == 1 ? .trailing : .leading, spacing: 4) {
                    TypeTitle(
                        row: row, size: .huge, slot: 0, width: content, ink: paint.ink,
                        italic: index % 2 == 1, heavy: index % 2 == 0, align: align
                    )
                    TypeMeta(row: row, ink: paint.ink)
                })
            }
        }
    }

    private func notes(_ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                target(row, VStack(alignment: .leading, spacing: 4) {
                    TypeTitle(row: row, size: .medium, slot: 0, width: content, ink: paint.ink, heavy: true)
                    TypeMeta(row: row, ink: paint.ink)
                })
                if index < rows.count - 1 {
                    Rectangle().fill(paint.ink.opacity(0.16)).frame(height: 1)
                }
            }
        }
    }

    private func ledger(_ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                let day = Calendar.current.component(.day, from: row.item.publishedAt)
                target(row, HStack(alignment: .top, spacing: 12) {
                    Text(String(day))
                        .font(.system(size: 22, weight: .bold, design: .serif))
                        .monospacedDigit()
                        .frame(width: 34, alignment: .leading)
                        .foregroundStyle(paint.ink)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        TypeTitle(row: row, size: .small, slot: 0, width: content - 46, ink: paint.ink)
                        TypeMeta(row: row, ink: paint.ink)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                })
                if index < rows.count - 1 {
                    Rectangle().fill(paint.ink.opacity(0.16)).frame(height: 1)
                }
            }
        }
    }

    private func series(_ paint: TypeFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let first = rows.first {
                Text(first.item.sourceTitle)
                    .font(.system(size: 17, weight: .bold, design: .serif))
                    .foregroundStyle(paint.ink)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                target(row, HStack(alignment: .top, spacing: 12) {
                    HousePicture(row: row, fixedRatio: 1, focus: row.facts?.subject)
                        .frame(width: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        TypeTitle(row: row, size: .medium, slot: 0, width: content - 68, ink: paint.ink)
                        TypeMeta(row: row, ink: paint.ink)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                })
                if index < rows.count - 1 {
                    Rectangle().fill(paint.ink.opacity(0.16)).frame(height: 1)
                }
            }
        }
    }
}

// MARK: - Paint and type

struct TypeFormPaint {
    let backgroundHex: String?
    let background: Color?
    let ink: Color

    init(key: String, first: MainFeedRow?) {
        let hex = TypeFormColors.backgroundHex(for: key, first: first)
        backgroundHex = hex
        background = hex.map { Color(hex: $0) }
        ink = hex.map(LookColor.ink) ?? .primary
    }
}

enum TypeFormColors {
    static func backgroundHex(for key: String, first: MainFeedRow?) -> String? {
        switch key {
        case "fading-titles": "#7c2419"
        case "questions": "#5b3f7c"
        case "ledger": "#e2efe0"
        case "headline", "poem", "band": LookColor.color(of: first?.item.sourceTitle ?? "")
        case "voice": first?.facts?.tint ?? LookColor.color(of: first?.item.sourceTitle ?? "")
        default: nil
        }
    }

    static func contrast(for key: String, first: MainFeedRow?) -> CGFloat {
        guard let hex = backgroundHex(for: key, first: first) else { return 21 }
        return LookColor.contrast(hex, LookColor.inkHex(on: hex))
    }
}

private struct TypeTitle: View {
    let row: MainFeedRow
    var text: String? = nil
    let size: CustomForm.TitleStyle.Size
    let slot: Int
    let width: CGFloat
    let ink: Color
    var italic = false
    var heavy = false
    var align: TextAlignment = .leading
    @Environment(\.dynamicTypeSize) private var textSize
    @AppStorage("fontSize") private var fontSize = "medium"

    var body: some View {
        let shown = text ?? row.item.title
        let points = PageTitle.size(
            of: shown, size, slot: slot, leads: false, in: width, textSize: textSize,
            appScale: PageFontSize.title(for: fontSize)
        )
        let font = Font.system(size: points, weight: heavy ? .bold : .semibold, design: .serif)
        Text(shown)
            .font(italic ? font.italic() : font)
            .foregroundStyle(ink)
            .multilineTextAlignment(align)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(
                maxWidth: .infinity,
                alignment: align == .trailing ? .trailing : align == .center ? .center : .leading
            )
            .accessibilityHidden(true)
    }
}

private struct TypeMeta: View {
    let row: MainFeedRow
    let ink: Color
    @Environment(\.dynamicTypeSize) private var textSize
    @AppStorage("fontSize") private var fontSize = "medium"

    var body: some View {
        let parts = [row.item.sourceTitle, row.item.durationFormatted].compactMap { $0 }.filter { !$0.isEmpty }
        Text(parts.joined(separator: " · "))
            .font(.system(size: CircadianEngine.scaled(12 * PageFontSize.body(for: fontSize), for: textSize)))
            .foregroundStyle(ink)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
    }
}
