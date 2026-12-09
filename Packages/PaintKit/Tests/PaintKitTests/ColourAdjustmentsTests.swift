import Testing
@testable import PaintKit

@Suite("Colour adjustments")
struct ColourAdjustmentsTests {
    @Test("Fully transparent pixels remain clear across all adjustments")
    func transparentPixelsStayTransparent() {
        #expect(ImageTransform.brightness(0.5)(.clear) == .clear)
        #expect(ImageTransform.brightness(-0.5)(.clear) == .clear)
        #expect(ImageTransform.contrast(2.0)(.clear) == .clear)
        #expect(ImageTransform.contrast(0.0)(.clear) == .clear)
        #expect(ImageTransform.saturation(2.0)(.clear) == .clear)
        #expect(ImageTransform.saturation(0.0)(.clear) == .clear)
    }

    @Test("Brightness shifts channels without premultiplied edge fringing and clamps at bounds")
    func brightnessClampingAndPremultipliedAlpha() {
        let mid = RGBA8(r: 100, g: 120, b: 140, a: 255)
        let brighter = ImageTransform.brightness(0.2)(mid)
        #expect(brighter.r > mid.r && brighter.g > mid.g && brighter.b > mid.b)
        #expect(brighter.a == 255)

        // Clamping at white and black
        #expect(ImageTransform.brightness(1.0)(.white) == .white)
        #expect(ImageTransform.brightness(-1.0)(.black) == .black)

        // Semi-transparent pixel stays bounded by its alpha (valid premultiplied)
        let semi = RGBA8(r: 50, g: 50, b: 50, a: 100)
        let lifted = ImageTransform.brightness(0.5)(semi)
        #expect(lifted.a == 100)
        #expect(lifted.r <= lifted.a && lifted.g <= lifted.a && lifted.b <= lifted.a)
    }

    @Test("Contrast pivots around mid-grey and keeps white and black clamped without wrap-around")
    func contrastPivotAndClamping() {
        #expect(ImageTransform.contrast(2.0)(.white) == .white)
        #expect(ImageTransform.contrast(2.0)(.black) == .black)

        // Increasing contrast moves darks darker and lights lighter
        let dark = RGBA8(r: 80, g: 80, b: 80, a: 255)
        let light = RGBA8(r: 180, g: 180, b: 180, a: 255)
        #expect(ImageTransform.contrast(1.5)(dark).r < dark.r)
        #expect(ImageTransform.contrast(1.5)(light).r > light.r)

        // Zero contrast collapses opaque colours to mid-grey
        let collapsed = ImageTransform.contrast(0.0)(RGBA8(r: 20, g: 200, b: 90, a: 255))
        #expect(collapsed.r == collapsed.g && collapsed.g == collapsed.b)
        #expect(abs(Int(collapsed.r) - 128) <= 1)
    }

    @Test("Saturation at zero produces equal RGB channels")
    func saturationZeroIsGreyscale() {
        let vivid = RGBA8(r: 220, g: 60, b: 30, a: 255)
        let grey = ImageTransform.saturation(0.0)(vivid)
        #expect(grey.r == grey.g && grey.g == grey.b)
        #expect(grey.a == 255)

        // Identity at 1.0
        #expect(ImageTransform.saturation(1.0)(vivid) == vivid)
    }

    @Test("Bitmap.map applies adjustments only inside selection")
    func bitmapMapWithSelection() throws {
        var bmp = Bitmap(width: 4, height: 4, fill: RGBA8(r: 200, g: 50, b: 50, a: 255))
        let sel = Selection(bounds: PixelRect(x: 1, y: 1, width: 2, height: 2))
        bmp.map(sel, ImageTransform.saturation(0.0))

        let inside = try #require(bmp.pixel(at: PixelPoint(x: 1, y: 1)))
        let outside = bmp.pixel(at: PixelPoint(x: 0, y: 0))
        #expect(inside.r == inside.g)
        #expect(inside.g == inside.b)
        #expect(outside == RGBA8(r: 200, g: 50, b: 50, a: 255))
    }
}
