import CoreGraphics
import Foundation

/// Image and selection operations behind the Image menu.
///
/// Flip, rotate and crop are exact integer permutations of the pixel array —
/// no resampling, so rotating four times returns the identical file. Only the
/// operations that genuinely change sampling (resize, skew) go through Core
/// Graphics, and even then nearest-neighbour is offered so pixel art survives.
public enum ImageTransform {

    public enum Rotation: Int, CaseIterable, Sendable {
        case clockwise90 = 90
        case half = 180
        case counterClockwise90 = 270

        public var displayName: String {
            switch self {
            case .clockwise90: "Rotate 90° right"
            case .half: "Rotate 180°"
            case .counterClockwise90: "Rotate 90° left"
            }
        }
    }

    public enum Scaling: String, CaseIterable, Sendable, Identifiable {
        /// Blocky and exact. The right default for pixel art and screenshots.
        case nearest
        /// Interpolated. The right choice for photographs.
        case smooth

        public var id: String { rawValue }
        public var displayName: String {
            switch self {
            case .nearest: "Sharp (nearest neighbour)"
            case .smooth: "Smooth"
            }
        }
    }

    // MARK: - Exact permutations

    /// The same permutation moves the pixels and the marquee's coverage bytes.
    public enum Exact: Sendable {
        case flipHorizontal, flipVertical, rotate(Rotation)

        var name: String {
            switch self {
            case .flipHorizontal: "Flip horizontal"
            case .flipVertical: "Flip vertical"
            case let .rotate(rotation): rotation.displayName
            }
        }

        /// Keep the centre fixed to the nearest pixel. Rounding the difference
        /// toward zero makes opposite turns cancel even with mixed odd/even sides.
        func frame(for box: PixelRect) -> PixelRect {
            switch self {
            case .flipHorizontal, .flipVertical, .rotate(.half):
                return box
            case .rotate:
                let shift = (box.width - box.height) / 2
                return PixelRect(x: box.x + shift, y: box.y - shift, width: box.height, height: box.width)
            }
        }

        private func permute<T>(_ source: [T], width: Int, height: Int) -> [T] {
            var result = source
            for y in 0..<height {
                for x in 0..<width {
                    let index = y * width + x
                    let target = switch self {
                    case .flipHorizontal: y * width + (width - 1 - x)
                    case .flipVertical: (height - 1 - y) * width + x
                    case .rotate(.half): source.count - 1 - index
                    case .rotate(.clockwise90): x * height + (height - 1 - y)
                    case .rotate(.counterClockwise90): (width - 1 - x) * height + y
                    }
                    result[target] = source[index]
                }
            }
            return result
        }

        func applied(to bitmap: Bitmap) -> Bitmap {
            let size = frame(for: bitmap.bounds)
            // A permutation preserves the validated pixel count and side lengths.
            return Bitmap(width: size.width, height: size.height,
                          pixels: permute(bitmap.pixels, width: bitmap.width, height: bitmap.height))!
        }

        /// Slide a turn back onto the page at an edge. If even that would
        /// discard selected pixels, let the caller decline the edit.
        func destination(of selection: Selection, in canvas: PixelRect) -> Selection? {
            let box = selection.bounds
            var target = frame(for: box)
            guard !box.isEmpty, box.intersection(canvas) == box,
                  target.width <= canvas.width, target.height <= canvas.height else { return nil }
            target.x = max(canvas.minX, min(target.x, canvas.maxX - target.width))
            target.y = max(canvas.minY, min(target.y, canvas.maxY - target.height))
            let mask = selection.mask.map { permute($0, width: box.width, height: box.height) }
            return Selection(bounds: target, mask: mask)
        }
    }

    public static func flippedHorizontally(_ bitmap: Bitmap) -> Bitmap {
        Exact.flipHorizontal.applied(to: bitmap)
    }

    public static func flippedVertically(_ bitmap: Bitmap) -> Bitmap {
        Exact.flipVertical.applied(to: bitmap)
    }

    public static func rotated(_ bitmap: Bitmap, by rotation: Rotation) -> Bitmap {
        Exact.rotate(rotation).applied(to: bitmap)
    }

    /// Crop to `rect`, clipped to the image.
    public static func cropped(_ bitmap: Bitmap, to rect: PixelRect) -> Bitmap? {
        let extracted = bitmap.extract(rect)
        guard !extracted.rect.isEmpty else { return nil }
        return Bitmap(
            width: extracted.rect.width,
            height: extracted.rect.height,
            pixels: extracted.pixels
        )
    }

    /// Trim a uniform border, returning `nil` when there is nothing to trim.
    ///
    /// The common case is a pasted screenshot sitting in a slab of desktop:
    /// selecting that edge by hand is fiddly and easy to get one pixel wrong,
    /// and this is exact. The border colour is taken from the top-left pixel,
    /// which is what "the surrounding colour" means for a rectangular image.
    public static func trimmingUniformBorder(_ bitmap: Bitmap, tolerance: Int = 6) -> Bitmap? {
        let border = bitmap.unsafePixel(at: .zero)

        func rowIsBorder(_ y: Int) -> Bool {
            (0..<bitmap.width).allSatisfy {
                Raster.matches(bitmap.unsafePixel(at: PixelPoint(x: $0, y: y)), border, tolerance: tolerance)
            }
        }
        var top = 0
        while top < bitmap.height, rowIsBorder(top) { top += 1 }
        // Entirely one colour: trimming would leave nothing, so decline.
        guard top < bitmap.height else { return nil }

        var bottom = bitmap.height - 1
        while bottom > top, rowIsBorder(bottom) { bottom -= 1 }

        // Only the rows that survived the first pass. The rows above `top` and
        // below `bottom` are already known to be border, so including them in
        // the column scan re-reads pixels whose answer is settled — on a
        // screenshot with a thick top bar that is most of the image, walked
        // down the memory-hostile axis.
        func columnIsBorder(_ x: Int) -> Bool {
            (top...bottom).allSatisfy {
                Raster.matches(bitmap.unsafePixel(at: PixelPoint(x: x, y: $0)), border, tolerance: tolerance)
            }
        }

        var left = 0
        while left < bitmap.width, columnIsBorder(left) { left += 1 }
        var right = bitmap.width - 1
        while right > left, columnIsBorder(right) { right -= 1 }

        let rect = PixelRect(
            x: left, y: top, width: right - left + 1, height: bottom - top + 1
        )
        guard rect != bitmap.bounds, !rect.isEmpty else { return nil }
        return cropped(bitmap, to: rect)
    }

    // MARK: - Canvas size

    /// Change the canvas size without scaling the artwork, anchored top-left —
    /// the "Attributes" operation. Growing reveals `fill`; shrinking crops.
    public static func resizedCanvas(
        _ bitmap: Bitmap, to size: (width: Int, height: Int), fill: PaintColour = .white
    ) -> Bitmap {
        guard Bitmap.isSizeSupported(width: size.width, height: size.height) else {
            return bitmap
        }
        var out = Bitmap(width: size.width, height: size.height, fill: fill.rgba8)
        // Replace rather than blend: a transparent source pixel must stay
        // transparent, not pick up the new canvas fill.
        let copyWidth = min(bitmap.width, size.width)
        let copyHeight = min(bitmap.height, size.height)
        for y in 0..<copyHeight {
            for x in 0..<copyWidth {
                out.setPixel(
                    bitmap.unsafePixel(at: PixelPoint(x: x, y: y)),
                    at: PixelPoint(x: x, y: y)
                )
            }
        }
        return out
    }

    /// Grow the canvas so `rect` fits inside it, returning the new bitmap and
    /// how far the original artwork moved.
    ///
    /// `resizedCanvas` can only ever extend right and down, because it anchors
    /// the original at the origin. Content dragged off the *top-left* needs the
    /// existing artwork to shift instead — so this returns the offset, and every
    /// coordinate the caller is still holding (a selection, a floating origin)
    /// has to be moved by it.
    public static func canvasGrown(
        _ bitmap: Bitmap, toInclude rect: PixelRect, fill: PaintColour = .white
    ) -> (canvas: Bitmap, offset: (dx: Int, dy: Int))? {
        let union = bitmap.bounds.union(rect)
        guard union != bitmap.bounds else { return (bitmap, (0, 0)) }
        guard Bitmap.isSizeSupported(width: union.width, height: union.height) else { return nil }

        let dx = -union.minX
        let dy = -union.minY
        var out = Bitmap(width: union.width, height: union.height, fill: fill.rgba8)
        // Replace rather than blend, for the same reason `resizedCanvas` does:
        // a transparent source pixel must stay transparent instead of picking
        // up the new canvas fill.
        for y in 0..<bitmap.height {
            for x in 0..<bitmap.width {
                out.setPixel(
                    bitmap.unsafePixel(at: PixelPoint(x: x, y: y)),
                    at: PixelPoint(x: x + dx, y: y + dy)
                )
            }
        }
        return (out, (dx, dy))
    }

    // MARK: - Resampling

    /// Scale the artwork to a new pixel size.
    public static func scaled(
        _ bitmap: Bitmap,
        to size: (width: Int, height: Int),
        using scaling: Scaling = .smooth
    ) -> Bitmap? {
        guard Bitmap.isSizeSupported(width: size.width, height: size.height) else {
            return nil
        }
        if size.width == bitmap.width && size.height == bitmap.height { return bitmap }

        if scaling == .nearest {
            var out = Bitmap(width: size.width, height: size.height, fill: .clear)
            for y in 0..<size.height {
                let srcY = min(bitmap.height - 1, y * bitmap.height / size.height)
                for x in 0..<size.width {
                    let srcX = min(bitmap.width - 1, x * bitmap.width / size.width)
                    out.setPixel(
                        bitmap.unsafePixel(at: PixelPoint(x: srcX, y: srcY)),
                        at: PixelPoint(x: x, y: y)
                    )
                }
            }
            return out
        }

        guard let image = bitmap.makeCGImage() else { return nil }
        // NOT drawWithCoreGraphics: that flips the context for path drawing,
        // and a CGImage sent through the flip comes out upside down.
        return Bitmap(cgImage: image, resizedTo: size)
    }

    /// Scale by percentage, as the Stretch/Skew dialog expresses it.
    public static func scaled(
        _ bitmap: Bitmap,
        horizontalPercent: Double,
        verticalPercent: Double,
        using scaling: Scaling = .smooth
    ) -> Bitmap? {
        let rawWidth = (Double(bitmap.width) * horizontalPercent / 100).rounded()
        let rawHeight = (Double(bitmap.height) * verticalPercent / 100).rounded()
        guard rawWidth.isFinite, rawHeight.isFinite,
              rawWidth >= 1, rawHeight >= 1,
              rawWidth <= Double(Bitmap.maximumDimension),
              rawHeight <= Double(Bitmap.maximumDimension)
        else { return nil }
        let width = Int(rawWidth)
        let height = Int(rawHeight)
        guard Bitmap.isSizeSupported(width: width, height: height) else { return nil }
        return scaled(bitmap, to: (width, height), using: scaling)
    }

    /// Rotate by an arbitrary angle, growing the canvas so no corner is cut off.
    ///
    /// The quarter turns in `rotated(_:by:)` stay separate and stay exact: they
    /// are a pure index permutation, so every pixel survives untouched. This
    /// one resamples, which is unavoidable at any other angle — a rotated pixel
    /// grid does not land on a pixel grid — so it is deliberately *not* the
    /// implementation of the 90° cases. Rotating by 90 twice through here would
    /// soften the image; through `rotated` it is lossless.
    ///
    /// The canvas grows to the rotated bounding box and the corners it exposes
    /// are filled, because the alternative is silently cropping the picture the
    /// user asked to straighten.
    public static func rotated(
        _ bitmap: Bitmap,
        degrees: Double,
        fill: PaintColour = .white
    ) -> Bitmap? {
        // Anything landing on a quarter turn goes the lossless way.
        let normalised = degrees.truncatingRemainder(dividingBy: 360)
        let wrapped = normalised < 0 ? normalised + 360 : normalised
        if wrapped.rounded() == wrapped, let quarter = Rotation(rawValue: Int(wrapped)) {
            return rotated(bitmap, by: quarter)
        }

        let radians = wrapped * .pi / 180
        let cosine = abs(cos(radians))
        let sine = abs(sin(radians))
        let rawWidth = Double(bitmap.width) * cosine + Double(bitmap.height) * sine
        let rawHeight = Double(bitmap.width) * sine + Double(bitmap.height) * cosine

        guard rawWidth.isFinite, rawHeight.isFinite else { return nil }
        let newWidth = Int(rawWidth.rounded(.up))
        let newHeight = Int(rawHeight.rounded(.up))
        guard Bitmap.isSizeSupported(width: newWidth, height: newHeight),
              let image = bitmap.makeCGImage()
        else { return nil }

        var out = Bitmap(width: newWidth, height: newHeight, fill: fill.rgba8)
        out.drawWithCoreGraphics { context in
            context.interpolationQuality = .high
            // Rotate about the centre of the *new* canvas, then draw the source
            // centred on that origin — so the growth is shared equally on all
            // four sides instead of pushing the image into one corner.
            context.translateBy(x: CGFloat(newWidth) / 2, y: CGFloat(newHeight) / 2)
            context.rotate(by: CGFloat(radians))
            // Counter-flip: the surrounding context is flipped for canvas
            // coordinates, and a CGImage drawn through that lands upside down.
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(
                x: -Double(bitmap.width) / 2, y: -Double(bitmap.height) / 2,
                width: Double(bitmap.width), height: Double(bitmap.height)
            ))
        }
        return out
    }

    /// Skew by degrees on each axis, growing the canvas to fit the result.
    public static func skewed(
        _ bitmap: Bitmap,
        horizontalDegrees: Double,
        verticalDegrees: Double,
        fill: PaintColour = .white
    ) -> Bitmap? {
        let hRadians = horizontalDegrees * .pi / 180
        let vRadians = verticalDegrees * .pi / 180
        let tanH = tan(max(-1.4, min(1.4, hRadians)))
        let tanV = tan(max(-1.4, min(1.4, vRadians)))
        guard tanH != 0 || tanV != 0 else { return bitmap }

        let rawWidth = Double(bitmap.width) + abs(tanH) * Double(bitmap.height)
        let rawHeight = Double(bitmap.height) + abs(tanV) * Double(bitmap.width)
        guard rawWidth.isFinite, rawHeight.isFinite,
              rawWidth >= 1, rawHeight >= 1,
              rawWidth <= Double(Bitmap.maximumDimension),
              rawHeight <= Double(Bitmap.maximumDimension)
        else { return nil }
        let newWidth = Int(rawWidth)
        let newHeight = Int(rawHeight)
        guard Bitmap.isSizeSupported(width: newWidth, height: newHeight),
              let image = bitmap.makeCGImage()
        else { return nil }

        var out = Bitmap(width: newWidth, height: newHeight, fill: fill.rgba8)
        out.drawWithCoreGraphics { context in
            context.interpolationQuality = .high
            // Shift so the sheared image lands fully inside the grown canvas
            // rather than half of it hanging off the top-left.
            let offsetX = tanH < 0 ? abs(tanH) * Double(bitmap.height) : 0
            let offsetY = tanV < 0 ? abs(tanV) * Double(bitmap.width) : 0
            context.translateBy(x: CGFloat(offsetX), y: CGFloat(offsetY))
            context.concatenate(CGAffineTransform(1, CGFloat(tanV), CGFloat(tanH), 1, 0, 0))
            // Counter-flip: the surrounding context is flipped for canvas
            // coordinates, and a CGImage drawn through that lands upside down.
            context.translateBy(x: 0, y: CGFloat(bitmap.height))
            context.scaleBy(x: 1, y: -1)
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
            )
        }
        return out
    }
}
