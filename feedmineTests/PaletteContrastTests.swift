import SwiftUI
import XCTest
@testable import feedmine

/// Every palette, at every hour, in light and in dark: the page must let its text be read (WCAG AA, 4.5:1).
@MainActor
final class PaletteContrastTests: XCTestCase {

    private let schemes: [UIUserInterfaceStyle] = [.light, .dark]

    func testThePageCarriesTheSystemsTextInLightAndDark() {
        everyPalette { family, period, scheme, name in
            let text = rgb(Color.primary, scheme)
            XCTAssertGreaterThanOrEqual(contrast(text, rgb(family.pageTint(for: period), scheme)), 7, name)
        }
    }

    func testInkIsReadableOnThePageAndOnItsOwnTint() {
        everyPalette { family, period, scheme, name in
            let ink = rgb(family.ink(for: period), scheme)
            let page = rgb(family.pageTint(for: period), scheme)
            XCTAssertGreaterThanOrEqual(contrast(ink, page), 4.5, name)
            // The sheets are the system's grouped lists, whose cells are lighter than a dark page.
            let cell = rgb(Color(uiColor: .tertiarySystemBackground), scheme)
            XCTAssertGreaterThanOrEqual(contrast(ink, cell), 4.5, "\(name) on a list")
            // A search term is ink on a tenth of itself.
            let chip = zip(ink, page).map { $0 * 0.1 + $1 * 0.9 }
            XCTAssertGreaterThanOrEqual(contrast(ink, chip), 4.5, "\(name) on its own tint")
        }
    }

    func testAFillCarriesWhiteText() {
        everyPalette { family, period, scheme, name in
            XCTAssertGreaterThanOrEqual(contrast(rgb(family.fill(for: period), scheme), [1, 1, 1]), 4.5, name)
        }
    }

    private func everyPalette(_ check: (PaletteFamily, CircadianPeriod, UIUserInterfaceStyle, String) -> Void) {
        for family in PaletteFamily.allCases {
            for period in [CircadianPeriod.dawn, .morning, .afternoon, .evening, .night] {
                for scheme in schemes {
                    check(family, period, scheme, "\(family) \(period) \(scheme == .dark ? "dark" : "light")")
                }
            }
        }
    }

    private func rgb(_ color: Color, _ scheme: UIUserInterfaceStyle) -> [CGFloat] {
        let resolved = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme))
        var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        resolved.getRed(&red, green: &green, blue: &blue, alpha: nil)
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
