import SwiftUI

// MARK: - Color Extension (OKLCH + Hex)

extension Color {
    /// Create a Color from OKLCH components (perceptual color space).
    init(oklchL l: Double, chroma c: Double, hue h: Double) {
        // Convert OKLCH → sRGB (simplified: uses OKLab intermediate)
        let hRad = h * .pi / 180.0
        let a = c * cos(hRad)
        let b = c * sin(hRad)

        // OKLab to linear sRGB
        let l_ = l + 0.3963377774 * a + 0.2158037573 * b
        let m_ = l - 0.1055613458 * a - 0.0638541728 * b
        let s_ = l - 0.0894841775 * a - 1.2914855480 * b

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let r = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let g = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let d = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        self.init(
            red: Double(max(0, min(1, r))),
            green: Double(max(0, min(1, g))),
            blue: Double(max(0, min(1, d)))
        )
    }

    /// Convenience from hex string (kept for migration, prefer OKLCH).
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }

    init(light: UIColor, dark: UIColor) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }
}

extension String {
    /// This built-in name in the reader's language. The names of filters, presets and topics are also the
    /// keys they are stored and matched by, so they are translated only where they are shown.
    var shown: String { NSLocalizedString(self, comment: "") }
}

extension UIColor {
    /// This colour mixed toward `end` only as far as WCAG's contrast `ratio` against `background` asks.
    func moved(toward end: UIColor, until ratio: Double, against background: UIColor) -> UIColor {
        let (from, to, page) = (components, end.components, background.luminance)
        for step in 0...50 {
            let share = CGFloat(step) / 50
            let mixed = UIColor(
                red: from.0 + (to.0 - from.0) * share,
                green: from.1 + (to.1 - from.1) * share,
                blue: from.2 + (to.2 - from.2) * share,
                alpha: 1
            )
            let own = mixed.luminance
            if (max(own, page) + 0.05) / (min(own, page) + 0.05) >= ratio { return mixed }
        }
        return end
    }

    private var components: (CGFloat, CGFloat, CGFloat) {
        var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        getRed(&red, green: &green, blue: &blue, alpha: nil)
        return (red, green, blue)
    }

    private var luminance: Double {
        func linear(_ part: CGFloat) -> Double {
            part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
        }
        let (red, green, blue) = components
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

// MARK: - Layer 1: Primitives (OKLCH-based color scales)

/// Raw color scales in OKLCH. Independent of theme or circadian phase.
enum PrimitiveColor {
    // Neutral gray scale (chroma ~0, just lightness)
    static func neutral(_ level: Int) -> Color {
        let l = scaleLightness(level)
        return Color(oklchL: l, chroma: 0, hue: 0)
    }

    // Warm scale (amber, h=50)
    static func warm(_ level: Int) -> Color {
        let l = scaleLightness(level)
        let c = min(0.15, Double(level) / 600.0)
        return Color(oklchL: l, chroma: c, hue: 50)
    }

    // Cool scale (blue, h=260)

    // Brand accent scale (matches Warm Earth brand gradient)
    static func accent(_ level: Int) -> Color {
        let l = scaleLightness(level)
        let c = min(0.20, Double(level) / 500.0)
        let h = lerp(from: 50, to: 25, t: Double(level) / 1000.0)  // amber → deeper coral
        return Color(oklchL: l, chroma: c, hue: h)
    }
}

// MARK: - Layer 2: Semantic Tokens

// MARK: - Layer 3: Component Tokens

/// Concrete UI element tokens. Reference semantic tokens only.
enum ComponentToken {
    // Feed card (static)

    // Swipe actions

    // Category badges
    static func categoryColor(for category: String) -> Color {
        switch category.lowercased() {
        case "tech", "technology":     return Color(hex: "#5B7FA5")
        case "news":                   return Color(hex: "#B8685C")
        case "science":                return Color(hex: "#6B9E7A")
        case "design":                 return Color(hex: "#8B7BA8")
        case "culture":                return Color(hex: "#C4854A")
        default:                       return PrimitiveColor.neutral(500)
        }
    }

    static func categoryColor(for category: String?) -> Color {
        guard let category else { return PrimitiveColor.neutral(500) }
        return categoryColor(for: category)
    }

    // Category gradients (for placeholders)

    // Briefing card

    // Carousel

    // Share overlay

    // Badges

    // Media badges
}

// MARK: - Math Helper

/// OKLCH lightness for one step of the `100…950` primitive scales.
///
/// OKLCH `L` runs 0 (black) to 1 (white), and the scale is its inverse: step 100 is the lightest
/// (L = 0.90), step 950 the darkest (L = 0.05). The previous `(100 - level) / 100` only agreed with that
/// domain below step 100 — it produced 0 at step 100 and negative values above it, which
/// `Color(oklchL:)` clamps to black, so every neutral from 100 up (borders, elevated surface, muted text,
/// the `categoryColor` fallback) rendered black (S13).
private func scaleLightness(_ level: Int) -> Double {
    Double(1000 - level) / 1000.0
}

private func lerp(from a: Double, to b: Double, t: Double) -> Double {
    a + (b - a) * max(0, min(1, t))
}

// MARK: - Readable text

extension ShapeStyle where Self == Color {
    /// Text of less weight that can still be read. The system's secondary gray is 3.3:1 on a grouped page, under
    /// the 4.5:1 small text needs; this is above 7:1 in light and dark.
    static var quiet: Color { Color.primary.opacity(0.68) }
}

extension Section where Parent == Text, Content: View, Footer == EmptyView {
    /// A titled section whose title can be read: the system draws it in its secondary gray.
    init(quiet title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(content: content, header: { Text(title).foregroundStyle(.quiet) })
    }
}

/// A name and its value on one line, or one under the other in very large text, where a line holds neither.
struct SpreadRow<Name: View, Value: View>: View {
    @Environment(\.dynamicTypeSize) private var textSize
    @ViewBuilder let name: Name
    @ViewBuilder let value: Value

    var body: some View {
        let stacked = textSize.isAccessibilitySize
        let row = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout())
        row {
            name
            if !stacked { Spacer() }
            value
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SheetHeight: ViewModifier {
    @Environment(\.dynamicTypeSize) private var textSize
    let detents: Set<PresentationDetent>

    func body(content: Content) -> some View {
        content.presentationDetents(textSize.isAccessibilitySize ? [.large] : detents)
    }
}

extension View {
    /// A sheet's heights. With very large text half a screen holds two rows, so it opens whole.
    func sheetHeights(_ detents: Set<PresentationDetent>) -> some View {
        modifier(SheetHeight(detents: detents))
    }
}
