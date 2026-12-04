import Testing
@testable import PaintKit

@Suite("Selection growth and shrink")
struct SelectionMorphologyTests {
    private let canvas = PixelRect(x: 0, y: 0, width: 8, height: 8)

    @Test("Rectangular growth stays rectangular and clips to the canvas")
    func rectangularGrowthClips() {
        let selection = Selection(bounds: PixelRect(x: 1, y: 2, width: 2, height: 2))

        let grown = selection.grown(by: 2, clippedTo: canvas)

        #expect(grown?.bounds == PixelRect(x: 0, y: 0, width: 5, height: 6))
        #expect(grown?.isRectangular == true)
    }

    @Test("Rectangular shrink insets the bounds")
    func rectangularShrinkInsets() {
        let selection = Selection(bounds: PixelRect(x: 1, y: 1, width: 5, height: 5))

        let shrunk = selection.shrunk(by: 1)

        #expect(shrunk?.bounds == PixelRect(x: 2, y: 2, width: 3, height: 3))
        #expect(shrunk?.isRectangular == true)
    }

    @Test("Shrinking too far clears a rectangle instead of creating an empty rect")
    func rectangularShrinkCanEmpty() {
        let selection = Selection(bounds: PixelRect(x: 1, y: 1, width: 2, height: 2))
        #expect(selection.shrunk(by: 2) == nil)
    }

    @Test("Growing a partial-coverage pixel preserves its coverage")
    func maskedGrowthUsesMaximumCoverage() {
        let selection = Selection(
            bounds: PixelRect(x: 2, y: 2, width: 1, height: 1),
            mask: [128]
        )

        let grown = selection.grown(by: 1, clippedTo: canvas)

        #expect(grown?.bounds == PixelRect(x: 1, y: 1, width: 3, height: 3))
        #expect(grown?.isRectangular == false)
        for y in 1..<4 {
            for x in 1..<4 {
                #expect(grown?.coverage(at: PixelPoint(x: x, y: y)) == 128)
            }
        }
    }

    @Test("Shrinking a solid mask produces its solid inner rectangle")
    func maskedShrinkKeepsInterior() {
        let bounds = PixelRect(x: 1, y: 1, width: 5, height: 5)
        let selection = Selection(bounds: bounds, mask: [UInt8](repeating: 255, count: bounds.area))

        let shrunk = selection.shrunk(by: 1)

        #expect(shrunk?.bounds == PixelRect(x: 2, y: 2, width: 3, height: 3))
        #expect(shrunk?.isRectangular == true)
    }

    @Test("Eroding a thin mask can remove the whole selection")
    func maskedShrinkCanEmpty() {
        let mask: [UInt8] = [
            0, 255, 0,
            255, 255, 255,
            0, 255, 0,
        ]
        let selection = Selection(
            bounds: PixelRect(x: 2, y: 2, width: 3, height: 3),
            mask: mask
        )

        #expect(selection.shrunk(by: 1) == nil)
    }
}
