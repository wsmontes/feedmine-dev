import FeedDomain
import SwiftUI

/// The picture-led forms with their own drawing: the picture carries the page and the type follows it.
struct HouseFormView<Story: View>: View {
    let form: PageForm
    let rows: [MainFeedRow]
    /// Of the page, edge to edge.
    let width: CGFloat
    @ViewBuilder let story: (MainFeedRow, AnyView) -> Story
    @Environment(\.dynamicTypeSize) private var textSize

    /// Edge-to-edge on the page, as the prototype draws these.
    private var isFullBleed: Bool {
        ["full-page", "full-photo", "cinema", "close-up", "diptych", "horizon"].contains(form.key)
    }
    private var margin: CGFloat { isFullBleed ? 0 : 18 }
    private var content: CGFloat { max(1, min(width, 620) - 2 * margin) }
    private var vertical: (top: CGFloat, bottom: CGFloat) { isFullBleed ? (0, 0) : (20, 24) }

    var body: some View {
        if HouseForms.typeLed.contains(where: { $0.key == form.key }) {
            TypeFormView(form: form, rows: rows, width: width, story: story)
        } else {
            let paint = PictureFormPaint(key: form.key, first: rows.first)
            formBody(paint)
                .frame(width: content, alignment: .leading)
                .padding(EdgeInsets(top: vertical.top, leading: margin, bottom: vertical.bottom, trailing: margin))
                .frame(maxWidth: .infinity)
                .foregroundStyle(paint.ink)
                .background(paint.background)
                .accessibilityElement(children: .contain)
        }
    }

    private func target(_ row: MainFeedRow, _ content: some View) -> AnyView {
        AnyView(story(row, AnyView(content.frame(minHeight: 44, alignment: .topLeading))))
    }

    // One switch over the form names, as PiecesView does for its arrangements.
    // swiftlint:disable:next cyclomatic_complexity
    @ViewBuilder
    private func formBody(_ paint: PictureFormPaint) -> some View {
        switch form.key {
        case "full-page":
            if let row = rows.first { target(row, fullPage(row, paint)) }
        case "full-photo":
            if let row = rows.first { target(row, fullPhoto(row, paint)) }
        case "framed-photo":
            if let row = rows.first { target(row, framedPhoto(row, paint)) }
        case "cinema":
            if let row = rows.first { target(row, cinema(row, paint)) }
        case "tall-poster":
            if let row = rows.first { target(row, tallPoster(row, paint)) }
        case "tall-column":
            if let row = rows.first { target(row, tallColumn(row, paint)) }
        case "close-up":
            if let row = rows.first { target(row, closeUp(row, paint)) }
        case "magnifier":
            if let row = rows.first { target(row, magnifier(row, paint)) }
        case "bite":
            if let row = rows.first { target(row, bite(row, paint)) }
        case "stamp":
            if let row = rows.first { target(row, stamp(row, paint)) }
        case "horizon":
            horizon(paint)
        case "diptych":
            diptych(paint)
        case "photo-essay":
            photoEssay(paint)
        default:
            EmptyView()
        }
    }

    // MARK: - One-story picture forms

    private func fullPage(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let calmTop = row.facts?.isCalmAbove == true && row.facts?.isCalmBelow != true && (row.facts?.faces.isEmpty ?? true)
        let tint = row.facts?.tint ?? LookColor.color(of: row.item.sourceTitle)
        let ink = LookColor.ink(on: tint)
        let canOverlay = row.facts?.hasText == false
        let image = HousePicture(row: row, fixedRatio: canOverlay ? nil : nil, focus: .subject)
        let type = VStack(alignment: .leading, spacing: 6) {
            HouseTitle(row: row, size: .large, width: content - 32, ink: ink)
            HouseMeta(row: row, ink: ink)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: tint))
        return Group {
            if canOverlay {
                image.overlay(alignment: calmTop ? .top : .bottom) { type }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    image
                    type
                }
            }
        }
    }

    private func fullPhoto(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let textWidth = max(1, content - 36)
        return VStack(alignment: .leading, spacing: 12) {
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
            HouseTitle(row: row, size: .medium, width: textWidth, ink: paint.ink)
                .padding(.horizontal, 18)
            HouseMeta(row: row, ink: paint.ink)
                .padding(.horizontal, 18)
        }
        .padding(.bottom, 12)
    }

    private func framedPhoto(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let textWidth = max(1, content - 36)
        return VStack(alignment: .leading, spacing: 12) {
            HouseTitle(row: row, size: .large, width: textWidth, ink: paint.ink)
                .padding(.horizontal, 18)
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
                .padding(.horizontal, 16)
            HouseMeta(row: row, ink: paint.ink)
                .padding(.horizontal, 18)
        }
        .padding(.vertical, 12)
    }

    private func cinema(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let textWidth = max(1, content - 36)
        return VStack(alignment: .leading, spacing: 12) {
            HousePicture(row: row, fixedRatio: 16.0 / 9, focus: .subject)
            HouseTitle(row: row, size: .large, width: textWidth, ink: paint.ink)
                .padding(.horizontal, 18)
            HouseMeta(row: row, ink: paint.ink)
                .padding(.horizontal, 18)
        }
        .padding(.top, 4)
        .padding(.bottom, 16)
    }

    private func tallPoster(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let canOverlay = row.facts?.hasText == false
        let image = HousePicture(row: row, fixedRatio: max(0.6, row.facts?.aspect ?? 0.65), focus: .subject)
        let type = VStack(alignment: .leading, spacing: 6) {
            HouseTitle(row: row, size: .large, width: content - 32, ink: .white)
            HouseMeta(row: row, ink: .white)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        return Group {
            if canOverlay {
                image.overlay(alignment: .bottom) {
                    type.background(Color.black.opacity(0.92))
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    image
                    type.background(Color.black)
                }
            }
        }
    }

    private func tallColumn(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let photoWidth = floor(content * 0.58)
        return HStack(alignment: .top, spacing: 14) {
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
                .frame(width: photoWidth)
            VStack(alignment: .leading, spacing: 8) {
                HouseTitle(row: row, size: .medium, width: content - photoWidth - 14, ink: paint.ink)
                HouseMeta(row: row, ink: paint.ink)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func closeUp(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let small: CGFloat = 92
        let textWidth = max(1, content - 36 - small - 14)
        return VStack(alignment: .leading, spacing: 14) {
            HousePicture(
                row: row, fixedRatio: 1.35, focus: .subject, comesClose: true
            )
            HStack(alignment: .top, spacing: 14) {
                HousePicture(row: row, fixedRatio: nil, focus: .subject)
                    .frame(width: small)
                VStack(alignment: .leading, spacing: 6) {
                    HouseTitle(row: row, size: .medium, width: textWidth, ink: paint.ink)
                    HouseMeta(row: row, ink: paint.ink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 18)
        }
        .padding(.bottom, 12)
    }

    private func magnifier(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                HousePicture(row: row, fixedRatio: nil, focus: .subject)
                if let image = row.mediaSlot.localImage {
                    FocusedImage(image: image, ratio: 1, focus: row.facts?.kept(in: 1, for: .subject), comesClose: true)
                        .frame(width: 104, height: 104)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
                        .padding(12)
                        .accessibilityHidden(true)
                }
            }
            HouseTitle(row: row, size: .medium, width: content, ink: paint.ink)
            HouseMeta(row: row, ink: paint.ink)
        }
    }

    private func bite(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let panelWidth = max(1, content - 28)
        let textWidth = max(1, panelWidth - 28)
        return VStack(alignment: .leading, spacing: -46) {
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
            VStack(alignment: .leading, spacing: 6) {
                HouseTitle(row: row, size: .large, width: textWidth, ink: .primary)
                HouseMeta(row: row, ink: .primary)
            }
            .padding(14)
            .frame(width: panelWidth, alignment: .leading)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            .padding(.horizontal, 14)
        }
    }

    private func stamp(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let thumb: CGFloat = 112
        return HStack(alignment: .top, spacing: 16) {
            HousePicture(row: row, fixedRatio: 1, focus: .subject)
                .frame(width: thumb)
            VStack(alignment: .leading, spacing: 6) {
                HouseTitle(row: row, size: .medium, width: content - thumb - 16, ink: paint.ink)
                HouseMeta(row: row, ink: paint.ink)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Set picture forms

    @ViewBuilder
    private func horizon(_ paint: PictureFormPaint) -> some View {
        if let lead = rows.first, rows.count >= 2 {
            VStack(alignment: .leading, spacing: 10) {
                target(lead, horizonLead(lead, paint))
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Array(rows.dropFirst().prefix(2).enumerated()), id: \.offset) { _, row in
                        target(row, horizonSmall(row, paint))
                    }
                }
            }
        } else if let lead = rows.first {
            target(lead, horizonLead(lead, paint))
        }
    }

    private func horizonLead(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let textWidth = max(1, content - 36)
        return VStack(alignment: .leading, spacing: 10) {
            HousePicture(row: row, fixedRatio: 1.05, focus: .subject)
            HouseTitle(row: row, size: .large, width: textWidth, ink: paint.ink)
                .padding(.horizontal, 18)
            HouseMeta(row: row, ink: paint.ink)
                .padding(.horizontal, 18)
        }
        .padding(.bottom, 6)
    }

    private func horizonSmall(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HousePicture(row: row, fixedRatio: 1.2, focus: .subject)
            HouseTitle(row: row, size: .small, width: (content - 10) / 2, ink: paint.ink)
            HouseMeta(row: row, ink: paint.ink)
        }
        .frame(width: (content - 10) / 2, alignment: .leading)
    }

    @ViewBuilder
    private func diptych(_ paint: PictureFormPaint) -> some View {
        let columns = Array(rows.prefix(2))
        HStack(alignment: .top, spacing: 6) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, row in
                target(row, diptychColumn(row, paint))
            }
        }
    }

    private func diptychColumn(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let column = (content - 6) / 2
        let textWidth = max(1, column - 16)
        return VStack(alignment: .leading, spacing: 8) {
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
            HouseTitle(row: row, size: .medium, width: textWidth, ink: paint.ink)
                .padding(.horizontal, 8)
            HouseMeta(row: row, ink: paint.ink)
                .padding(.horizontal, 8)
        }
        .frame(width: column, alignment: .leading)
    }

    @ViewBuilder
    private func photoEssay(_ paint: PictureFormPaint) -> some View {
        let stories = Array(rows.prefix(3))
        if let lead = stories.first {
            VStack(alignment: .leading, spacing: 10) {
                target(lead, photoEssayLead(lead, paint))
                let rest = Array(stories.dropFirst())
                if !rest.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(Array(rest.enumerated()), id: \.offset) { _, row in
                            target(row, essayColumn(row, paint))
                        }
                    }
                }
            }
        }
    }

    private func photoEssayLead(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        let textWidth = max(1, content - 36)
        return VStack(alignment: .leading, spacing: 8) {
            HouseMeta(row: row, ink: paint.ink)
                .padding(.horizontal, 18)
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
            HouseTitle(row: row, size: .medium, width: textWidth, ink: paint.ink)
                .padding(.horizontal, 18)
        }
    }

    private func essayColumn(_ row: MainFeedRow, _ paint: PictureFormPaint) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HousePicture(row: row, fixedRatio: nil, focus: .subject)
            HouseTitle(row: row, size: .small, width: (content - 6) / 2, ink: paint.ink)
            HouseMeta(row: row, ink: paint.ink)
        }
        .frame(width: (content - 6) / 2, alignment: .leading)
    }
}

// MARK: - Paint and drawing pieces

/// Colors of a picture-led form. The ink is always the readable one for its ground.
struct PictureFormPaint {
    let backgroundHex: String?
    let background: Color?
    let ink: Color

    init(key: String, first: MainFeedRow?) {
        let hex = PictureFormColors.backgroundHex(for: key, first: first)
        backgroundHex = hex
        background = hex.map { Color(hex: $0) }
        ink = hex.map(LookColor.ink) ?? .primary
    }
}

enum PictureFormColors {
    static func backgroundHex(for key: String, first: MainFeedRow?) -> String? {
        switch key {
        case "full-page", "cinema", "tall-poster": "#000000"
        case "magnifier": "#101a2b"
        case "horizon": "#e3eadb"
        default: nil
        }
    }

    /// Text on an image always sits on this solid panel, so the contrast does not depend on the picture.
    static let overlayPanel = "#000000"
    static let overlayInk = "#ffffff"

    static func contrast(for key: String, first: MainFeedRow?) -> CGFloat {
        guard let hex = backgroundHex(for: key, first: first) else {
            // Paper: the system's primary ink on its system background is at least 4.5 in both schemes.
            return 21
        }
        let inkHex = LookColor.inkHex(on: hex)
        return LookColor.contrast(hex, inkHex)
    }
}

private struct HouseTitle: View {
    let row: MainFeedRow
    let size: CustomForm.TitleStyle.Size
    let width: CGFloat
    let ink: Color
    @Environment(\.dynamicTypeSize) private var textSize
    @AppStorage("fontSize") private var fontSize = "medium"

    var body: some View {
        let points = PageTitle.size(
            of: row.item.title, size, slot: 0, leads: false, in: width, textSize: textSize,
            appScale: PageFontSize.title(for: fontSize)
        )
        Text(row.item.title)
            .font(PageTitle.font(size: points))
            .foregroundStyle(ink)
            .multilineTextAlignment(.leading)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
    }
}

private struct HouseMeta: View {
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

/// A picture in its own proportion, or cut to a fixed one around what matters in it. The place is there before the
/// pixels are, so nothing moves when they arrive.
struct HousePicture: View {
    let row: MainFeedRow
    /// Nil keeps the picture whole in its own proportion.
    let fixedRatio: CGFloat?
    var focus: CustomForm.PictureStyle.Focus = .subject
    var comesClose = false

    var body: some View {
        let natural = row.facts?.aspect ?? row.card.page?.picture?.aspectRatio ?? 1.5
        // Writing inside a picture, or a picture nobody measured, is never cut, whatever the form asks.
        let cuts = fixedRatio != nil && row.facts?.hasText == false
        let ratio = cuts ? (fixedRatio ?? natural) : natural
        let kept = cuts ? row.facts?.kept(in: ratio, for: focus) : nil
        Rectangle()
            .fill(Color(.secondarySystemFill))
            .aspectRatio(ratio, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay {
                if let local = row.mediaSlot.localImage {
                    if cuts || (comesClose && row.facts?.hasText == false) {
                        FocusedImage(image: local, ratio: ratio, focus: kept, comesClose: comesClose)
                    } else {
                        Image(uiImage: local.image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

extension LookColor {
    /// The readable ink for a ground, as its hex value.
    static func inkHex(on hex: String) -> String {
        contrast(hex, "#000000") >= contrast(hex, "#ffffff") ? "#000000" : "#ffffff"
    }

    /// WCAG contrast between two `#rrggbb` colors.
    static func contrast(_ first: String, _ second: String) -> CGFloat {
        let one = luminance(first), two = luminance(second)
        return (max(one, two) + 0.05) / (min(one, two) + 0.05)
    }

    private static func luminance(_ hex: String) -> CGFloat {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(cleaned, radix: 16) ?? 0
        let parts: [CGFloat] = [16, 8, 0].map { CGFloat((value >> UInt64($0)) & 0xff) / 255 }
        let linear = parts.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
