import Testing
@testable import PaintKit

@Suite("Arrowheads line style")
struct ArrowEndsTests {
    @Test("Line with ArrowEnds.none renders identically to a plain line")
    func noneMatchesPlainLine() {
        let a = PaintEngine(width: 120, height: 60)
        a.settings.tool = .shape
        a.settings.shapeKind = .line
        a.settings.arrowEnds = .none
        a.beginStroke(at: PixelPoint(x: 10, y: 30))
        a.endStroke(at: PixelPoint(x: 100, y: 30))

        var expected = Bitmap(width: 120, height: 60, fill: .white)
        expected.fillAll(with: .clear)
        // Fresh PaintEngine has clear or white? Compare against another PaintEngine with default .none.
        let b = PaintEngine(width: 120, height: 60)
        b.settings.tool = .shape
        b.settings.shapeKind = .line
        b.beginStroke(at: PixelPoint(x: 10, y: 30))
        b.endStroke(at: PixelPoint(x: 100, y: 30))

        #expect(a.canvas == b.canvas)
    }

    @Test("Line draws arrowheads only at requested ends")
    func lineArrowEnds() {
        func draw(_ ends: ArrowEnds) -> PaintEngine {
            let e = PaintEngine(width: 140, height: 80)
            e.settings.tool = .shape
            e.settings.shapeKind = .line
            e.settings.brushSize = 2
            e.settings.arrowEnds = ends
            e.beginStroke(at: PixelPoint(x: 20, y: 40))
            e.endStroke(at: PixelPoint(x: 120, y: 40))
            return e
        }

        let none = draw(.none)
        let startOnly = draw(.start)
        let endOnly = draw(.end)
        let both = draw(.both)

        // Offset above the horizontal shaft near start (x=26, y=36) and near end (x=114, y=36)
        let nearStart = PixelPoint(x: 26, y: 36)
        let nearEnd = PixelPoint(x: 114, y: 36)

        #expect(none.canvas.pixel(at: nearStart) == .white)
        #expect(none.canvas.pixel(at: nearEnd) == .white)

        #expect(startOnly.canvas.pixel(at: nearStart) != .white)
        #expect(startOnly.canvas.pixel(at: nearEnd) == .white)

        #expect(endOnly.canvas.pixel(at: nearStart) == .white)
        #expect(endOnly.canvas.pixel(at: nearEnd) != .white)

        #expect(both.canvas.pixel(at: nearStart) != .white)
        #expect(both.canvas.pixel(at: nearEnd) != .white)
    }

    @Test("Curve supports arrowheads at both ends")
    func curveBothEnds() {
        let e = PaintEngine(width: 140, height: 100)
        e.settings.tool = .shape
        e.settings.shapeKind = .curve
        e.settings.brushSize = 2
        e.settings.arrowEnds = .both
        e.beginStroke(at: PixelPoint(x: 20, y: 50))
        e.endStroke(at: PixelPoint(x: 120, y: 50))
        // Second gesture bends the curve upward
        e.beginStroke(at: PixelPoint(x: 70, y: 50))
        e.continueStroke(to: PixelPoint(x: 70, y: 25))
        e.endStroke(at: PixelPoint(x: 70, y: 25))

        let plain = PaintEngine(width: 140, height: 100)
        plain.settings.tool = .shape
        plain.settings.shapeKind = .curve
        plain.settings.brushSize = 2
        plain.settings.arrowEnds = .none
        plain.beginStroke(at: PixelPoint(x: 20, y: 50))
        plain.endStroke(at: PixelPoint(x: 120, y: 50))
        plain.beginStroke(at: PixelPoint(x: 70, y: 50))
        plain.continueStroke(to: PixelPoint(x: 70, y: 25))
        plain.endStroke(at: PixelPoint(x: 70, y: 25))

        #expect(e.canvas != plain.canvas)
    }

    @Test("Legacy arrow shape continues to draw an end arrowhead")
    func legacyArrowShapeWorks() {
        let e = PaintEngine(width: 140, height: 80)
        e.settings.tool = .shape
        e.settings.shapeKind = .arrow
        e.settings.brushSize = 2
        e.beginStroke(at: PixelPoint(x: 20, y: 40))
        e.endStroke(at: PixelPoint(x: 120, y: 40))

        #expect(e.canvas.pixel(at: PixelPoint(x: 114, y: 36)) != .white)
        #expect(e.canvas.pixel(at: PixelPoint(x: 26, y: 36)) == .white)
    }
}
