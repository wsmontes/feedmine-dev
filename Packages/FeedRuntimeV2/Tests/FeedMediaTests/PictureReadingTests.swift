import CoreGraphics
import CoreText
import FeedDomain
import Foundation
import ImageIO
import XCTest
@testable import FeedMedia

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

    /// Draws from the top left, as a picture is looked at.
    private func picture(
        _ width: Int = 480, _ height: Int = 320, isTransparent: Bool = false, _ draw: (CGContext) -> Void
    ) throws -> CGImage {
        let alpha: CGImageAlphaInfo = isTransparent ? .premultipliedLast : .noneSkipLast
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue
        ))
        context.translateBy(x: 0, y: Double(height))
        context.scaleBy(x: 1, y: -1)
        draw(context)
        return try XCTUnwrap(context.makeImage())
    }

    private func file(_ images: [CGImage], type: String = "public.png", orientation: Int = 1) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, type as CFString, images.count, nil)
        )
        for image in images {
            CGImageDestinationAddImage(
                destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary
            )
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func fill(_ context: CGContext, _ gray: Double, _ area: CGRect) {
        context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
        context.fill(area)
    }

    /// Light that changes everywhere, as in a photo. In color the channels do not change together.
    private func photo(isGray: Bool) throws -> CGImage {
        try picture { context in
            for y in 0..<40 {
                for x in 0..<60 {
                    let light = [0.0, 1.7, 3.1].map { 0.5 + 0.4 * sin(Double(x) / 9 + $0) * cos(Double(y) / 7 - $0) }
                    context.setFillColor(
                        red: light[0], green: light[isGray ? 0 : 1], blue: light[isGray ? 0 : 2], alpha: 1
                    )
                    context.fill(CGRect(x: x * 8, y: y * 8, width: 8, height: 8))
                }
            }
        }
    }

    func testAGrayPhotoIsNotADrawing() throws {
        XCTAssertFalse(try PictureReader().read(file([photo(isGray: true)])).isDrawing)
        XCTAssertFalse(try PictureReader().read(file([photo(isGray: false)])).isDrawing)
    }

    func testAFlatIllustrationIsADrawing() throws {
        let art = try picture { context in
            context.setFillColor(red: 0.95, green: 0.8, blue: 0.3, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
            context.setFillColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1)
            context.fillEllipse(in: CGRect(x: 60, y: 60, width: 140, height: 140))
            context.setFillColor(red: 0.8, green: 0.2, blue: 0.2, alpha: 1)
            context.fill(CGRect(x: 260, y: 120, width: 120, height: 100))
        }
        XCTAssertTrue(try PictureReader().read(file([art])).isDrawing)
    }

    /// Slow light over a sky is calm however much it changes from one side to the other. A fine pattern is not.
    func testCalmIsAboutNeighborsAndNotAboutTheWholeBand() throws {
        let sky = try picture(480, 480) { context in
            for x in 0..<480 { self.fill(context, Double(x) / 480, CGRect(x: x, y: 0, width: 1, height: 320)) }
            for y in 32..<48 {
                for x in 0..<48 {
                    self.fill(context, (x + y).isMultiple(of: 2) ? 0.35 : 0.65, CGRect(x: x * 10, y: y * 10, width: 10, height: 10))
                }
            }
        }
        let facts = try PictureReader().read(file([sky]))
        XCTAssertTrue(facts.isCalmAbove)
        XCTAssertFalse(facts.isCalmBelow)
    }

    /// Fourteen rows of forty-eight above, sixteen below.
    func testTheBandsAreThoseOfTheStudy() throws {
        func rows(_ busy: Range<Int>) throws -> PictureFacts {
            try PictureReader().read(file([picture(480, 480) { context in
                self.fill(context, 0.5, CGRect(x: 0, y: 0, width: 480, height: 480))
                for y in busy {
                    for x in 0..<48 {
                        self.fill(context, x.isMultiple(of: 2) ? 0 : 1, CGRect(x: x * 10, y: y * 10, width: 10, height: 10))
                    }
                }
            }]))
        }
        let middle = try rows(16..<30)
        XCTAssertTrue(middle.isCalmAbove && middle.isCalmBelow)
        let above = try rows(8..<14)
        XCTAssertFalse(above.isCalmAbove)
        XCTAssertTrue(above.isCalmBelow)
        let below = try rows(33..<38)
        XCTAssertTrue(below.isCalmAbove)
        XCTAssertFalse(below.isCalmBelow)
    }

    func testBlackWordsOnATransparentPictureAreSeen() throws {
        let title = NSAttributedString(string: "BOOK STORE", attributes: [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 130, nil),
        ])
        let logo = try picture(1024, 640, isTransparent: true) { context in
            context.translateBy(x: 0, y: 640)
            context.scaleBy(x: 1, y: -1)
            context.textPosition = CGPoint(x: 60, y: 280)
            CTLineDraw(CTLineCreateWithAttributedString(title), context)
        }
        let facts = try PictureReader().read(file([logo]))
        XCTAssertTrue(facts.hasText)
        XCTAssertGreaterThan(try XCTUnwrap(Int(facts.tint.dropFirst().prefix(2), radix: 16)), 180, "the paper is white")
    }

    func testTextIsCountedOnceWhereBoxesOverlap() {
        func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> UnitRect {
            UnitRect(x: x, y: y, width: width, height: height)
        }
        XCTAssertEqual(PictureReader.area(of: [box(0, 0, 0.5, 0.5), box(0, 0, 0.5, 0.5)]), 0.25, accuracy: 1e-9)
        XCTAssertEqual(PictureReader.area(of: [box(0, 0, 0.4, 0.4), box(0.2, 0.2, 0.4, 0.4)]), 0.28, accuracy: 1e-9)
        XCTAssertEqual(PictureReader.area(of: [box(0, 0, 0.1, 1), box(0.5, 0, 0.1, 1)]), 0.2, accuracy: 1e-9)
        XCTAssertEqual(PictureReader.area(of: []), 0)
    }

    /// Vision counts from the bottom. Faces and subject go through the same place.
    func testBoxesAreCountedFromTheTopAndEmptyOnesAreDropped() {
        let boxes = PictureReader.boxes([
            CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.2), CGRect(x: 0.5, y: 0.5, width: 0, height: 0.2),
            CGRect(x: 1.2, y: 0.5, width: 0.2, height: 0.2), CGRect(x: 0.9, y: -0.1, width: 0.3, height: 0.3),
        ])
        XCTAssertEqual(boxes.count, 2)
        XCTAssertEqual(boxes[0].x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(boxes[0].y, 0.1, accuracy: 1e-9)
        XCTAssertEqual(boxes[1].y, 0.8, accuracy: 1e-9)
        XCTAssertEqual(boxes[1].width, 0.1, accuracy: 1e-9)
        XCTAssertEqual(boxes[1].height, 0.2, accuracy: 1e-9)
    }

    private func spot(atTheTop: Bool) throws -> CGImage {
        try picture { context in
            self.fill(context, 0.5, CGRect(x: 0, y: 0, width: 480, height: 320))
            context.setFillColor(red: 1, green: 0.1, blue: 0, alpha: 1)
            context.fillEllipse(in: CGRect(x: 200, y: atTheTop ? 20 : 220, width: 80, height: 80))
        }
    }

    func testTheSubjectIsWhereItIsSeen() throws {
        let above = try XCTUnwrap(PictureReader().read(file([spot(atTheTop: true)])).subject)
        XCTAssertLessThan(above.y + above.height / 2, 0.5)
        let below = try XCTUnwrap(PictureReader().read(file([spot(atTheTop: false)])).subject)
        XCTAssertGreaterThan(below.y + below.height / 2, 0.5)
    }

    /// A phone held upright keeps the picture lying down and says how to turn it.
    func testATurnedPictureIsReadUpright() throws {
        let lying = try picture { context in
            self.fill(context, 0.5, CGRect(x: 0, y: 0, width: 480, height: 320))
            // The left side, which is the top once turned to the right.
            for y in 0..<32 {
                for x in 0..<14 {
                    self.fill(context, (x + y).isMultiple(of: 2) ? 0 : 1, CGRect(x: x * 10, y: y * 10, width: 10, height: 10))
                }
            }
        }
        let facts = try PictureReader().read(file([lying], type: "public.jpeg", orientation: 6))
        XCTAssertEqual([facts.width, facts.height], [320, 480])
        XCTAssertFalse(facts.isCalmAbove)
        XCTAssertTrue(facts.isCalmBelow)
    }

    func testAnAnimationIsItsFirstFrame() throws {
        let frames = try [0.0, 1.0].map { gray in
            try picture { self.fill($0, gray, CGRect(x: 0, y: 0, width: 480, height: 320)) }
        }
        let facts = try PictureReader().read(file(frames, type: "com.compuserve.gif"))
        XCTAssertEqual(facts.tint, "#000000")
    }

    /// What Vision cannot look at still has a size and colors, so nobody asks again.
    func testAPictureTooSmallForVisionIsStillMeasured() throws {
        for size in [(1, 1), (2, 2), (728, 2), (2, 600), (1200, 3), (8, 8), (16, 16), (600, 16)] {
            let line = try picture(size.0, size.1) { self.fill($0, 1, CGRect(x: 0, y: 0, width: 1200, height: 1200)) }
            let facts = try PictureReader().read(file([line]))
            XCTAssertEqual([facts.width, facts.height], [size.0, size.1])
            XCTAssertEqual(facts.tint, "#ffffff")
            XCTAssertNil(facts.classificationPending)
        }
    }

    func testEmptyAndBrokenImagesFail() {
        for data in [Data(), Data([1, 2, 3])] {
            XCTAssertThrowsError(try PictureReader().read(data))
        }
    }
}
