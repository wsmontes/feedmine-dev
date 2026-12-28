import CoreGraphics
import FeedDomain
import Foundation
import ImageIO
import Vision

/// Read the original size but give every request the same small, upright image.
public struct PictureReader: Sendable {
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
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw ImageDecodingError.undecodablePayload }
        let turned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let words = VNRecognizeTextRequest()
        words.recognitionLevel = .fast
        words.usesLanguageCorrection = false
        let faces = VNDetectFaceRectanglesRequest()
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let labels = classify ? VNClassifyImageRequest() : nil
        var requests: [VNRequest] = [words, faces, attention]
        if let labels { requests.append(labels) }
        try VNImageRequestHandler(cgImage: image).perform(requests)
        let text = (words.results ?? []).reduce(0.0) { $0 + $1.boundingBox.width * $1.boundingBox.height }
        let people = (faces.results ?? []).map { Self.rect($0.boundingBox) }
        let subject = attention.results?.first?.salientObjects?.first.map { Self.rect($0.boundingBox) }
        let colors = try Self.sample(image)
        var facts = PictureFacts(
            width: turned ? height : width, height: turned ? width : height, textShare: min(1, text),
            faces: people, subject: subject,
            labels: (labels?.results ?? []).filter { $0.confidence >= 0.3 }.map { $0.identifier.lowercased() },
            isCalmAbove: colors.above, isCalmBelow: colors.below, isDrawing: colors.drawing, tint: colors.tint
        )
        if !classify { facts.classificationPending = true }
        return facts
    }

    private static func rect(_ box: CGRect) -> UnitRect {
        let r = box.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !r.isNull else { return UnitRect(x: 0, y: 0, width: 0, height: 0) }
        return UnitRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// A quiet edge varies little in brightness. Few distinct colors suggest flat artwork.
    private static func sample(_ image: CGImage) throws -> (above: Bool, below: Bool, drawing: Bool, tint: String) {
        let size = 32
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { throw ImageDecodingError.undecodablePayload }
        let area = CGRect(x: 0, y: 0, width: size, height: size)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(area)
        context.draw(image, in: area)
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var tones = Set<Int>(), sums = [0, 0, 0], light = [Double]()
        let count = size * size
        for i in 0..<count {
            let r = Int(bytes[4 * i]), g = Int(bytes[4 * i + 1]), b = Int(bytes[4 * i + 2])
            sums[0] += r
            sums[1] += g
            sums[2] += b
            tones.insert((r >> 4) * 256 + (g >> 4) * 16 + (b >> 4))
            light.append(Double(21 * r + 72 * g + 7 * b) / 100)
        }
        func calm(_ band: ArraySlice<Double>) -> Bool {
            let average = band.reduce(0, +) / Double(band.count)
            return band.reduce(0) { $0 + abs($1 - average) } / Double(band.count) < 22
        }
        let tint = "#" + sums.map { String(format: "%02x", $0 / count) }.joined()
        return (calm(light.prefix(count / 4)), calm(light.suffix(count / 4)), tones.count <= 16, tint)
    }
}
