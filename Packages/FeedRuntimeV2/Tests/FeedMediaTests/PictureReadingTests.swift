import CoreGraphics
import CoreText
import FeedDomain
import Foundation
import ImageIO
import XCTest
import FeedMedia

final class PictureReadingTests: XCTestCase {
    private func png(text: Bool) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1024, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 640))
        if text {
            let title = NSAttributedString(string: "BOOK STORE", attributes: [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 130, nil),
            ])
            context.textPosition = CGPoint(x: 60, y: 280)
            CTLineDraw(CTLineCreateWithAttributedString(title), context)
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testLargeTextPreventsACrop() throws {
        let facts = try PictureReader().read(png(text: true))
        XCTAssertGreaterThanOrEqual(facts.textShare, 0.03)
        XCTAssertEqual(facts.width, 1024)
        XCTAssertEqual(facts.height, 640)
    }

    func testOpeningKeepsTextProtectionAndDefersOnlyClassification() throws {
        let bytes = try png(text: true)
        let opening = try PictureReader().read(bytes, classify: false)
        XCTAssertTrue(opening.hasText)
        XCTAssertTrue(opening.labels.isEmpty)
        XCTAssertTrue(opening.classificationPending == true)
        let full = try PictureReader().read(bytes)
        XCTAssertNotEqual(full.classificationPending, true)
        XCTAssertEqual(opening.width, full.width)
    }

    func testFlatImageIsCalm() throws {
        let facts = try PictureReader().read(png(text: false))
        XCTAssertTrue(facts.isCalmAbove && facts.isCalmBelow)
        XCTAssertEqual(facts.tint, "#ffffff")
        XCTAssertFalse(facts.hasText)
    }

    func testEmptyAndBrokenImagesFail() {
        for data in [Data(), Data([1, 2, 3])] {
            XCTAssertThrowsError(try PictureReader().read(data))
        }
    }
}
