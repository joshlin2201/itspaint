import Foundation

extension ImageTransform {
    /// Clamp a normalised channel to `0...1`.
    private static func clamp01(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    /// Per-pixel brightness transform (`amount` in `-1...1`, where `0` is unchanged).
    ///
    /// Operates in straight alpha and re-premultiplies so transparent edges do not fringe,
    /// and leaves fully transparent pixels untouched.
    public static func brightness(_ amount: Double) -> @Sendable (RGBA8) -> RGBA8 {
        { pixel in
            guard pixel.a > 0 else { return .clear }
            let (r, g, b, a) = pixel.unpremultiplied
            return PaintColour(
                red: clamp01(Double(r) / 255 + amount),
                green: clamp01(Double(g) / 255 + amount),
                blue: clamp01(Double(b) / 255 + amount),
                alpha: Double(a) / 255
            ).rgba8
        }
    }

    /// Per-pixel contrast transform (`factor >= 0`, where `1` is unchanged), pivoting around mid-grey (`0.5`).
    public static func contrast(_ factor: Double) -> @Sendable (RGBA8) -> RGBA8 {
        let f = max(0, factor)
        return { pixel in
            guard pixel.a > 0 else { return .clear }
            let (r, g, b, a) = pixel.unpremultiplied
            return PaintColour(
                red: clamp01((Double(r) / 255 - 0.5) * f + 0.5),
                green: clamp01((Double(g) / 255 - 0.5) * f + 0.5),
                blue: clamp01((Double(b) / 255 - 0.5) * f + 0.5),
                alpha: Double(a) / 255
            ).rgba8
        }
    }

    /// Per-pixel saturation transform (`factor >= 0`, where `1` is unchanged and `0` is greyscale).
    public static func saturation(_ factor: Double) -> @Sendable (RGBA8) -> RGBA8 {
        let f = max(0, factor)
        return { pixel in
            guard pixel.a > 0 else { return .clear }
            let (r, g, b, a) = pixel.unpremultiplied
            let rf = Double(r) / 255
            let gf = Double(g) / 255
            let bf = Double(b) / 255
            let luma = 0.2126 * rf + 0.7152 * gf + 0.0722 * bf
            return PaintColour(
                red: clamp01(luma + (rf - luma) * f),
                green: clamp01(luma + (gf - luma) * f),
                blue: clamp01(luma + (bf - luma) * f),
                alpha: Double(a) / 255
            ).rgba8
        }
    }
}
