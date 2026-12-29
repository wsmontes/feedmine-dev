import FeedDomain
import SwiftUI

/// A picture cut to a proportion around what matters in it. The focus is never cut: when it is larger than the frame, the
/// picture gets smaller and the frame shows beside it.
struct FocusedImage: View {
    let image: RenderImage
    /// Width over height.
    let ratio: CGFloat
    let focus: UnitRect?
    /// Comes close to the focus instead of showing as much of the picture as fits.
    var comesClose = false

    var body: some View {
        let size = image.image.size
        let part = Self.part(
            of: size.height > 0 && size.width > 0 ? size.width / size.height : ratio, in: ratio, keeping: focus,
            comesClose: comesClose, pixels: size.width * image.image.scale
        )
        CutLayout(part: part, ratio: ratio) { Image(uiImage: image.image).resizable() }
            .clipped()
            // A picture is not mirrored where the text goes from right to left, and neither is the place of its focus.
            .environment(\.layoutDirection, .leftToRight)
            // Clipping hides what is beyond the frame, and still lets it take the taps of its neighbours.
            .allowsHitTesting(false)
    }

    /// What fills the frame, in fractions of the picture. It reaches beyond the picture only where the focus asks for it.
    static func part(
        of aspect: CGFloat, in ratio: CGFloat, keeping focus: UnitRect?, comesClose: Bool = false, pixels: CGFloat = 0
    ) -> CGRect {
        var width = min(1, ratio / aspect)
        /// The height that goes with a width of one.
        let slope = aspect / ratio
        guard let focus = focus?.inPicture else {
            return CGRect(x: (1 - width) / 2, y: (1 - width * slope) / 2, width: width, height: width * slope)
        }
        if comesClose {
            // Room around a face, and pixels enough for it not to blur.
            width = min(width, max(focus.width / 0.42, focus.height / 0.6 / slope, 0.22, pixels > 0 ? 300 / pixels : 0))
        }
        width = max(width, focus.width, focus.height / slope)
        let height = width * slope
        func start(_ wanted: CGFloat, _ low: CGFloat, _ high: CGFloat, _ length: CGFloat) -> CGFloat {
            guard length < 1 else { return (1 - length) / 2 }
            return min(max(min(max(wanted, high - length), low), 0), 1 - length)
        }
        return CGRect(
            x: start(focus.midX - width / 2, focus.minX, focus.maxX, width),
            // A face looks right a little above the middle.
            y: start(focus.midY - height * (comesClose ? 0.45 : 0.5), focus.minY, focus.maxY, height),
            width: width, height: height
        )
    }
}

extension PictureFacts {
    /// What a cut to `ratio` must keep: the faces, or the largest when they do not all fit; without any, the subject, or its
    /// middle when it is larger than the cut.
    func kept(in ratio: CGFloat, for focus: CustomForm.PictureStyle.Focus) -> UnitRect? {
        guard let aspect else { return nil }
        let width = min(1, ratio / aspect), height = width * aspect / ratio
        func fits(_ part: CGRect) -> Bool { part.width <= width && part.height <= height }
        let known = faces.map(\.inPicture)
        if let largest = known.max(by: { $0.width * $0.height < $1.width * $1.height }) {
            let all = known.reduce(largest) { $0.union($1) }
            return UnitRect(focus == .subject && fits(all) ? all : largest)
        }
        guard let subject = subject?.inPicture else { return nil }
        return UnitRect(fits(subject) ? subject : CGRect(x: subject.midX, y: subject.midY, width: 0, height: 0))
    }
}

extension UnitRect {
    fileprivate init(_ rect: CGRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }

    /// Measures may go a little over the edges.
    fileprivate var inPicture: CGRect {
        let left = min(max(x, 0), 1), top = min(max(y, 0), 1)
        return CGRect(x: left, y: top, width: min(max(x + width, left), 1) - left, height: min(max(y + height, top), 1) - top)
    }
}

/// Places the picture so that `part` of it is the frame, in one pass.
private struct CutLayout: Layout {
    let part: CGRect
    let ratio: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        return CGSize(width: width, height: width / ratio)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let whole = CGSize(width: bounds.width / part.width, height: bounds.height / part.height)
        for picture in subviews {
            picture.place(
                at: CGPoint(x: bounds.minX - part.minX * whole.width, y: bounds.minY - part.minY * whole.height),
                proposal: ProposedViewSize(whole)
            )
        }
    }
}
