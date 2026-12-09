import Testing
@testable import PaintKit

@Suite("Selection combination")
struct SelectionCombinationTests {
    @Test("Union of two disjoint rectangles preserves the gap")
    func unionDisjointRectangles() {
        let a = Selection(bounds: PixelRect(x: 0, y: 0, width: 4, height: 4))
        let b = Selection(bounds: PixelRect(x: 10, y: 0, width: 4, height: 4))

        let combined = a.union(b)
        #expect(combined.bounds == PixelRect(x: 0, y: 0, width: 14, height: 4))
        #expect(!combined.isRectangular)
        #expect(combined.contains(PixelPoint(x: 2, y: 2)))
        #expect(combined.contains(PixelPoint(x: 12, y: 2)))
        #expect(!combined.contains(PixelPoint(x: 6, y: 2)))
    }

    @Test("Union of overlapping rectangles forming a rectangle stays rectangular")
    func unionSolidRectangleOptimization() {
        let a = Selection(bounds: PixelRect(x: 0, y: 0, width: 6, height: 4))
        let b = Selection(bounds: PixelRect(x: 4, y: 0, width: 6, height: 4))

        let combined = a.union(b)
        #expect(combined.bounds == PixelRect(x: 0, y: 0, width: 10, height: 4))
        #expect(combined.isRectangular)
        #expect(combined.mask == nil)
    }

    @Test("Intersection of overlapping and disjoint selections")
    func intersectionCases() {
        let a = Selection(bounds: PixelRect(x: 0, y: 0, width: 10, height: 10))
        let b = Selection(bounds: PixelRect(x: 5, y: 5, width: 10, height: 10))
        let c = Selection(bounds: PixelRect(x: 20, y: 20, width: 5, height: 5))

        let hit = a.intersection(b)
        #expect(hit?.bounds == PixelRect(x: 5, y: 5, width: 5, height: 5))
        #expect(hit?.isRectangular == true)
        #expect(a.intersection(c) == nil)
    }

    @Test("Intersection with irregular mask tightens bounds and handles empty overlap")
    func intersectionIrregularMask() {
        let canvas = PixelRect(x: 0, y: 0, width: 20, height: 20)
        let ellipse = Selection(ellipseIn: PixelRect(x: 2, y: 2, width: 10, height: 10), clippedTo: canvas)!
        let cornerOnly = Selection(bounds: PixelRect(x: 2, y: 2, width: 2, height: 2))
        // Corner (2,2)..(3,3) is outside an inscribed ellipse of diameter 10 centered at (7,7).
        #expect(ellipse.intersection(cornerOnly) == nil)

        let center = Selection(bounds: PixelRect(x: 5, y: 5, width: 4, height: 4))
        let hit = ellipse.intersection(center)
        #expect(hit?.bounds == PixelRect(x: 5, y: 5, width: 4, height: 4))
        #expect(hit?.isRectangular == true)
    }

    @Test("Subtraction handles miss, corner bite, full removal, and rectangular slice")
    func subtractionCases() {
        let rect = Selection(bounds: PixelRect(x: 0, y: 0, width: 10, height: 10))

        // Misses completely -> unchanged rectangular selection
        let missed = rect.subtracting(Selection(bounds: PixelRect(x: 20, y: 20, width: 5, height: 5)))
        #expect(missed == rect)
        #expect(missed?.isRectangular == true)

        // Corner bite -> non-rectangular masked selection
        let bitten = rect.subtracting(Selection(bounds: PixelRect(x: 0, y: 0, width: 4, height: 4)))
        #expect(bitten != nil)
        #expect(bitten?.isRectangular == false)
        #expect(bitten?.contains(PixelPoint(x: 1, y: 1)) == false)
        #expect(bitten?.contains(PixelPoint(x: 5, y: 5)) == true)

        // Horizontal slice off the top -> tightens to remaining rectangle
        let sliced = rect.subtracting(Selection(bounds: PixelRect(x: 0, y: 0, width: 10, height: 4)))
        #expect(sliced?.bounds == PixelRect(x: 0, y: 4, width: 10, height: 6))
        #expect(sliced?.isRectangular == true)

        // Full removal -> nil
        let empty = rect.subtracting(Selection(bounds: PixelRect(x: 0, y: 0, width: 10, height: 10)))
        #expect(empty == nil)
    }

    @Test("Partial coverage values combine with max, min, and saturating subtraction")
    func partialCoverageCombination() {
        let bounds = PixelRect(x: 0, y: 0, width: 2, height: 1)
        let a = Selection(bounds: bounds, mask: [100, 200])
        let b = Selection(bounds: bounds, mask: [150, 50])

        let u = a.union(b)
        #expect(u.coverage(at: PixelPoint(x: 0, y: 0)) == 150)
        #expect(u.coverage(at: PixelPoint(x: 1, y: 0)) == 200)

        let i = a.intersection(b)
        #expect(i?.coverage(at: PixelPoint(x: 0, y: 0)) == 100)
        #expect(i?.coverage(at: PixelPoint(x: 1, y: 0)) == 50)

        let s = a.subtracting(b)
        #expect(s?.bounds == PixelRect(x: 1, y: 0, width: 1, height: 1))
        #expect(s?.coverage(at: PixelPoint(x: 0, y: 0)) == 0)
        #expect(s?.coverage(at: PixelPoint(x: 1, y: 0)) == 150)
    }
}
