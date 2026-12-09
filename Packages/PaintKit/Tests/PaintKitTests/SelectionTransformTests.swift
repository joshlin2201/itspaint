import Testing
@testable import PaintKit

@Suite("Selection flip and rotate")
struct SelectionTransformTests {
    private let red = RGBA8(r: 255, g: 0, b: 0, a: 255)
    private let green = RGBA8(r: 0, g: 255, b: 0, a: 255)
    private let blue = RGBA8(r: 0, g: 0, b: 255, a: 255)

    @Test("Horizontal and vertical selection flips are lossless and leave unselected pixels untouched")
    func flipRectSelection() {
        var bmp = Bitmap(width: 6, height: 6, fill: blue)
        bmp.setPixel(red, at: PixelPoint(x: 1, y: 1))
        bmp.setPixel(green, at: PixelPoint(x: 3, y: 2))
        let sel = Selection(bounds: PixelRect(x: 1, y: 1, width: 3, height: 2))

        let flippedH = ImageTransform.flippedHorizontally(bmp, selection: sel)
        #expect(flippedH.pixel(at: PixelPoint(x: 3, y: 1)) == red)
        #expect(flippedH.pixel(at: PixelPoint(x: 1, y: 2)) == green)
        #expect(flippedH.pixel(at: PixelPoint(x: 0, y: 0)) == blue)
        #expect(ImageTransform.flippedHorizontally(flippedH, selection: sel) == bmp)

        let flippedV = ImageTransform.flippedVertically(bmp, selection: sel)
        #expect(flippedV.pixel(at: PixelPoint(x: 1, y: 2)) == red)
        #expect(flippedV.pixel(at: PixelPoint(x: 3, y: 1)) == green)
        #expect(flippedV.pixel(at: PixelPoint(x: 5, y: 5)) == blue)
        #expect(ImageTransform.flippedVertically(flippedV, selection: sel) == bmp)
    }

    @Test("Irregular mask flip clears vacated pixels instead of overlaying on old pixels")
    func flipIrregularMaskClearsVacatedPixels() {
        var bmp = Bitmap(width: 6, height: 6, fill: .clear)
        // L-shaped mask inside (1,1)..(3,3)
        let selBounds = PixelRect(x: 1, y: 1, width: 3, height: 3)
        let mask: [UInt8] = [
            255,   0,   0,
            255,   0,   0,
            255, 255, 255,
        ]
        for y in 0..<3 {
            for x in 0..<3 where mask[y * 3 + x] > 0 {
                bmp.setPixel(red, at: PixelPoint(x: 1 + x, y: 1 + y))
            }
        }
        // Unselected pixel at (2,1) should stay blue
        bmp.setPixel(blue, at: PixelPoint(x: 2, y: 1))

        let sel = Selection(bounds: selBounds, mask: mask)
        let flippedH = ImageTransform.flippedHorizontally(bmp, selection: sel)

        // Old left column at (1,1) and (1,2) was vacated by the flip and must be clear
        #expect(flippedH.pixel(at: PixelPoint(x: 1, y: 1)) == .clear)
        #expect(flippedH.pixel(at: PixelPoint(x: 1, y: 2)) == .clear)
        // Moved to right column (3,1) and (3,2)
        #expect(flippedH.pixel(at: PixelPoint(x: 3, y: 1)) == red)
        #expect(flippedH.pixel(at: PixelPoint(x: 3, y: 2)) == red)
        // Unselected pixel at (2,1) was never part of the mask and remains blue
        #expect(flippedH.pixel(at: PixelPoint(x: 2, y: 1)) == blue)
    }

    @Test("Non-square 90-degree rotation centers on selection and clips at canvas edge without growing canvas")
    func rotateNonSquareSelection() {
        var bmp = Bitmap(width: 6, height: 6, fill: .clear)
        // 4x2 horizontal bar at (1, 2)..(4, 3)
        let sel = Selection(bounds: PixelRect(x: 1, y: 2, width: 4, height: 2))
        bmp.setPixel(red, at: PixelPoint(x: 1, y: 2))
        bmp.setPixel(green, at: PixelPoint(x: 4, y: 3))

        let rotated = ImageTransform.rotated(bmp, by: .clockwise90, selection: sel)
        // Canvas size never grows
        #expect(rotated.width == 6 && rotated.height == 6)
        // Original (1,2) and (4,3) cleared
        #expect(rotated.pixel(at: PixelPoint(x: 1, y: 2)) == .clear)
        #expect(rotated.pixel(at: PixelPoint(x: 4, y: 3)) == .clear)
        // Center is (3, 3); 2x4 rotated origin is (2, 1)
        // In 4x2 extract, (0,0)=red rotates CW90 to (1,0) -> canvas (3,1)
        #expect(rotated.pixel(at: PixelPoint(x: 3, y: 1)) == red)
        // (3,1)=green rotates CW90 to (0,3) -> canvas (2,4)
        #expect(rotated.pixel(at: PixelPoint(x: 2, y: 4)) == green)

        // Rotation near canvas edge clips cleanly without crashing
        let edgeSel = Selection(bounds: PixelRect(x: 0, y: 0, width: 4, height: 2))
        let edgeRotated = ImageTransform.rotated(bmp, by: .clockwise90, selection: edgeSel)
        #expect(edgeRotated.width == 6 && edgeRotated.height == 6)
    }
}
