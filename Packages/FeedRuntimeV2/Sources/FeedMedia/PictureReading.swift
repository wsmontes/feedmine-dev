import CoreGraphics
import FeedDomain
import Foundation
import ImageIO
import Vision

/// Read the original size but give every request the same small, upright image.
public struct PictureReader: Sendable {
    /// Vision refuses a picture of a point or two, and there is nothing to see in a line.
    private static let smallestSide = 16

    public init() {}

    public func read(_ bytes: Data, classify: Bool = true) throws -> PictureFacts {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw ImageDecodingError.undecodablePayload }
        let image = try Self.onPaper(thumbnail)
        let turned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let words = VNRecognizeTextRequest()
        words.recognitionLevel = .fast
        words.usesLanguageCorrection = false
        let faces = VNDetectFaceRectanglesRequest()
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let labels = classify ? VNClassifyImageRequest() : nil
        let canBeSeen = min(image.width, image.height) >= Self.smallestSide
        if canBeSeen {
            var requests: [VNRequest] = [words, faces, attention]
            if let labels { requests.append(labels) }
            try VNImageRequestHandler(cgImage: image).perform(requests)
        }
        let colors = try Self.sample(image)
        var facts = PictureFacts(
            width: turned ? height : width, height: turned ? width : height,
            textShare: Self.area(of: Self.boxes((words.results ?? []).map(\.boundingBox))),
            faces: Self.boxes((faces.results ?? []).map(\.boundingBox)),
            subject: Self.boxes((attention.results?.first?.salientObjects ?? []).prefix(1).map(\.boundingBox)).first,
            labels: (labels?.results ?? []).filter { $0.confidence >= 0.3 }.map { $0.identifier.lowercased() },
            isCalmAbove: colors.above, isCalmBelow: colors.below, isDrawing: colors.drawing, tint: colors.tint
        )
        if !classify, canBeSeen { facts.classificationPending = true }
        return facts
    }

    /// Black words on nothing would be black on black to whoever ignores transparency.
    private static func onPaper(_ image: CGImage) throws -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default:
            guard let flat = canvas(image.width, image.height, with: image)?.makeImage()
            else { throw ImageDecodingError.undecodablePayload }
            return flat
        }
    }

    private static func canvas(_ width: Int, _ height: Int, with image: CGImage) -> CGContext? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(area)
        context.draw(image, in: area)
        return context
    }

    /// Vision counts from the bottom, the page from the top. A box without an inside says nothing.
    static func boxes(_ boxes: [CGRect]) -> [UnitRect] {
        boxes.compactMap { box in
            let r = box.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !r.isNull, r.width > 0, r.height > 0 else { return nil }
            return UnitRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
        }
    }

    /// What the boxes cover together: the lines of a title overlap.
    static func area(of boxes: [UnitRect]) -> Double {
        let edges = Set(boxes.flatMap { [$0.x, $0.x + $0.width] }).sorted()
        return zip(edges, edges.dropFirst()).reduce(0) { total, strip in
            let inside = boxes.filter { $0.x <= strip.0 && $0.x + $0.width >= strip.1 }.sorted { $0.y < $1.y }
            var height = 0.0, bottom = 0.0
            for box in inside {
                height += max(0, box.y + box.height - max(bottom, box.y))
                bottom = max(bottom, box.y + box.height)
            }
            return total + height * (strip.1 - strip.0)
        }
    }

    /// The numbers are those of the study the forms were chosen with.
    private static func sample(_ image: CGImage) throws -> (above: Bool, below: Bool, drawing: Bool, tint: String) {
        let size = 48, count = size * size
        guard let context = canvas(size, size, with: image), let data = context.data
        else { throw ImageDecodingError.undecodablePayload }
        // The context owns the points, and nothing below names it.
        defer { withExtendedLifetime(context) {} }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var sums = [0, 0, 0], light = [Double]()
        var tones = Set<Int>(), exact: [Int: Int] = [:]
        for i in 0..<count {
            let r = Int(bytes[4 * i]), g = Int(bytes[4 * i + 1]), b = Int(bytes[4 * i + 2])
            sums[0] += r
            sums[1] += g
            sums[2] += b
            tones.insert((r / 24) << 16 | (g / 24) << 8 | b / 24)
            exact[r << 16 | g << 8 | b, default: 0] += 1
            light.append(Double(299 * r + 587 * g + 114 * b) / 1000)
        }
        /// How much each point differs from the one above it and the one before it.
        func isCalm(_ rows: Range<Int>) -> Bool {
            var change = 0.0
            for y in rows {
                for x in 0..<size {
                    let here = light[y * size + x]
                    if y > 0 { change += abs(here - light[(y - 1) * size + x]) }
                    if x > 0 { change += abs(here - light[y * size + x - 1]) }
                }
            }
            return change / Double(rows.count * size) < 15
        }
        // Few colors alone would take every gray photo, and one color alone a photo on a white table.
        let most = exact.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? 0
        let alike = exact.reduce(0) { total, color in
            let isNear = [16, 8, 0].allSatisfy { abs((color.key >> $0) & 0xFF - (most >> $0) & 0xFF) <= 1 }
            return isNear ? total + color.value : total
        }
        let tint = "#" + sums.map { String(format: "%02x", $0 / count) }.joined()
        return (isCalm(0..<14), isCalm(size - 16..<size), alike * 2 > count && tones.count < 30, tint)
    }
}
