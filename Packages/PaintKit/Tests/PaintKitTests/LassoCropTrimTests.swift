import Foundation
import Testing
@testable import PaintKit

@Suite("Selection from alpha")
struct AlphaSelectionTests {
    @Test("An opaque bitmap selects the whole canvas")
    func opaqueBitmap() {
        let bitmap = Bitmap(width: 7, height: 5, fill: .black)
        #expect(Selection(alphaOf: bitmap) == Selection(bounds: bitmap.bounds))
    }

    @Test("A transparent bitmap clears an existing marquee")
    func transparentBitmap() {
        let bitmap = Bitmap(width: 7, height: 5, fill: .clear)
        #expect(Selection(alphaOf: bitmap) == nil)

        let engine = PaintEngine(canvas: bitmap)
        engine.selectAll()
        let dirty = engine.selectFromAlpha()

        #expect(engine.selection == nil, "the old marquee was kept")
        #expect(dirty == bitmap.bounds.insetBy(-2), "the old ants need repainting")
        #expect(engine.canvas == bitmap)
        #expect(!engine.canUndo, "selecting alone should create no edit")
    }

    @Test("Alpha becomes coverage inside tight bounds, including holes and faint edges")
    func mixedAlpha() throws {
        var bitmap = Bitmap(width: 7, height: 5, fill: .clear)
        bitmap.setPixel(.black, at: PixelPoint(x: 2, y: 1))
        bitmap.setPixel(RGBA8(r: 0, g: 0, b: 0, a: 128), at: PixelPoint(x: 3, y: 2))
        bitmap.setPixel(RGBA8(r: 0, g: 0, b: 0, a: 1), at: PixelPoint(x: 4, y: 2))

        let selection = try #require(Selection(alphaOf: bitmap))
        #expect(selection.bounds == PixelRect(x: 2, y: 1, width: 3, height: 2))
        #expect(selection.mask == [255, 0, 0, 0, 128, 1], "coverage should preserve each alpha byte")
    }
}

/// Lasso, crop and trim — the three that were previously stubbed or partial.
@Suite("Lasso — freeform selection")
struct LassoTests {

    /// A canvas with a red block covering exactly x/y 20...79.
    private func markedEngine() -> PaintEngine {
        let engine = PaintEngine(width: 100, height: 100)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.settings.brushSize = 1
        engine.colours.foreground = PaintColour(hex: "FF0000")!
        engine.beginStroke(at: PixelPoint(x: 19, y: 19))
        engine.endStroke(at: PixelPoint(x: 80, y: 80))
        engine.colours.foreground = .black
        return engine
    }

    /// Trace a triangle with the lasso: apex (50,20), base from (80,80) to
    /// (20,80). At y=30 it spans only x 45...55, so (25,30) is comfortably
    /// outside it while sitting well inside its bounding box.
    private func traceTriangle(_ engine: PaintEngine) {
        engine.settings.tool = .select
        engine.settings.selectionKind = .lasso
        engine.beginStroke(at: PixelPoint(x: 50, y: 20))
        for step in 1...30 {
            engine.continueStroke(to: PixelPoint(x: 50 + step, y: 20 + step * 2))
        }
        for step in 1...60 {
            engine.continueStroke(to: PixelPoint(x: 80 - step, y: 80))
        }
        engine.endStroke(at: PixelPoint(x: 50, y: 20))
    }

    @Test("A traced outline produces a mask, not a bounding box")
    func lassoProducesMask() throws {
        let engine = markedEngine()
        traceTriangle(engine)

        let selection = try #require(engine.selection)
        #expect(!selection.isRectangular, "lasso fell back to a rectangle")

        // Inside the triangle is selected; a bounding-box corner outside it is not.
        #expect(selection.coverage(at: PixelPoint(x: 55, y: 70)) > 0)
        #expect(selection.coverage(at: PixelPoint(x: 25, y: 30)) == 0)
    }

    @Test("A click with no drag selects nothing")
    func lassoNeedsAPath() {
        let engine = markedEngine()
        engine.settings.tool = .select
        engine.settings.selectionKind = .lasso
        engine.beginStroke(at: PixelPoint(x: 40, y: 40))
        engine.endStroke()
        #expect(engine.selection == nil)
    }

    @Test("The traced path is exposed so the ants can follow the real shape")
    func lassoPathIsAvailable() {
        let engine = markedEngine()
        traceTriangle(engine)
        #expect(engine.lassoPath.count > 10)
    }

    @Test("Copying a lasso yields the traced shape, not its bounding box")
    func copyRespectsMask() throws {
        // The whole point of a freeform tool. A bounding-box copy would paste a
        // rectangle of background around the shape.
        let engine = markedEngine()
        traceTriangle(engine)

        let content = try #require(engine.selectedContent())
        // A corner of the bounding box that the triangle does not cover must be
        // transparent, not background-coloured.
        // Bitmap (1,1) is canvas (21,21) — inside the bounding box, outside
        // the triangle.
        let corner = try #require(content.pixel(at: PixelPoint(x: 1, y: 1)))
        #expect(corner.a == 0, "outside the traced shape should be transparent")
        // And somewhere inside it is opaque.
        #expect(content.pixels.contains { $0.a == 255 })
    }

    @Test("Cutting a lasso clears only the traced shape")
    func cutRespectsMask() {
        let red = PaintColour(hex: "FF0000")!.rgba8
        let engine = markedEngine()
        traceTriangle(engine)
        engine.cutSelection()

        // Inside the triangle is vacated…
        #expect(engine.canvas.pixel(at: PixelPoint(x: 55, y: 70)) != red)
        // …but a bounding-box corner outside it still holds the original block.
        #expect(engine.canvas.pixel(at: PixelPoint(x: 25, y: 30)) == red)
    }

    @Test("Deleting a lasso clears only the traced shape")
    func deleteRespectsMask() {
        let red = PaintColour(hex: "FF0000")!.rgba8
        let engine = markedEngine()
        traceTriangle(engine)
        engine.colours.background = PaintColour(hex: "0000FF")!
        engine.deleteSelection()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 55, y: 70)) == PaintColour(hex: "0000FF")!.rgba8)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 25, y: 30)) == red)
    }

    @Test("Inverting colours inside a lasso leaves the rest alone")
    func invertRespectsMask() {
        let engine = markedEngine()
        let before = engine.canvas
        traceTriangle(engine)
        engine.invertColours()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 55, y: 70)) != before.pixel(at: PixelPoint(x: 55, y: 70)))
        #expect(engine.canvas.pixel(at: PixelPoint(x: 25, y: 30)) == before.pixel(at: PixelPoint(x: 25, y: 30)))
    }

    @Test("Dragging inside a lasso lifts the traced shape")
    func autoLiftRespectsMask() throws {
        let engine = markedEngine()
        traceTriangle(engine)

        engine.beginStroke(at: PixelPoint(x: 55, y: 70))
        engine.continueStroke(to: PixelPoint(x: 60, y: 72))
        engine.endStroke()

        let floating = try #require(engine.floating)
        // The lifted content is the shape, so its corners are transparent.
        let corner = try #require(floating.bitmap.pixel(at: PixelPoint(x: 1, y: 1)))
        #expect(corner.a == 0)
    }

    @Test("A lasso cut is undoable")
    func lassoCutUndoes() {
        let engine = markedEngine()
        let before = engine.canvas
        traceTriangle(engine)
        engine.cutSelection()
        engine.undo()
        #expect(engine.canvas == before)
    }
}

@Suite("Crop")
struct CropTests {

    private func engineWithBlock() -> PaintEngine {
        let engine = PaintEngine(width: 100, height: 100)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.settings.brushSize = 1
        engine.colours.foreground = PaintColour(hex: "FF0000")!
        engine.beginStroke(at: PixelPoint(x: 19, y: 19))
        engine.endStroke(at: PixelPoint(x: 60, y: 60))
        engine.colours.foreground = .black
        return engine
    }

    @Test("Crop trims the canvas to a rectangular marquee")
    func cropToRectangle() {
        let engine = engineWithBlock()
        engine.settings.tool = .select
        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        engine.endStroke(at: PixelPoint(x: 49, y: 39))

        #expect(engine.cropToSelection())
        #expect(engine.canvas.width == 30 && engine.canvas.height == 20)
        #expect(engine.canvas.pixels.allSatisfy { $0 == PaintColour(hex: "FF0000")!.rgba8 })
        #expect(engine.selection == nil)
    }

    @Test("Cropping a lasso clears everything outside the traced shape")
    func cropToLasso() throws {
        // Cropping to a freeform shape has to mean the shape, not the box
        // around it, or the tool is a rectangle wearing a costume.
        let engine = engineWithBlock()
        engine.settings.tool = .select
        engine.settings.selectionKind = .lasso
        engine.beginStroke(at: PixelPoint(x: 25, y: 25))
        engine.continueStroke(to: PixelPoint(x: 55, y: 25))
        engine.continueStroke(to: PixelPoint(x: 55, y: 55))
        engine.endStroke(at: PixelPoint(x: 25, y: 25))

        #expect(engine.cropToSelection())
        // The lower-left of the new canvas is outside the triangle → transparent.
        let outside = try #require(engine.canvas.pixel(at: PixelPoint(x: 2, y: engine.canvas.height - 3)))
        #expect(outside.a == 0)
        // And inside it survives.
        #expect(engine.canvas.pixels.contains { $0.a == 255 })
    }

    @Test("Crop with no selection is refused rather than clearing the canvas")
    func cropNeedsSelection() {
        let engine = engineWithBlock()
        let before = engine.canvas
        #expect(!engine.cropToSelection())
        #expect(engine.canvas == before)
    }

    @Test("Cropping to the whole canvas is a no-op")
    func cropToEverything() {
        let engine = engineWithBlock()
        engine.selectAll()
        #expect(!engine.cropToSelection())
        #expect(engine.canvas.width == 100)
    }
}

@Suite("Trim borders")
struct TrimTests {

    /// Content inset inside a solid border, the screenshot case.
    private func borderedEngine(border: PaintColour, jitter: Bool = false) -> PaintEngine {
        let engine = PaintEngine(canvas: Bitmap(width: 100, height: 80, fill: border.rgba8))
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.settings.brushSize = 1
        engine.colours.foreground = PaintColour(hex: "3366CC")!
        engine.beginStroke(at: PixelPoint(x: 19, y: 14))
        engine.endStroke(at: PixelPoint(x: 80, y: 65))
        return engine
    }

    @Test("Trim removes a solid border and keeps the content")
    func trimsSolidBorder() {
        let engine = borderedEngine(border: .white)
        #expect(engine.trimBorders())
        #expect(engine.canvas.width < 100 && engine.canvas.height < 80)
        // Every remaining pixel is content, not border.
        #expect(engine.canvas.pixels.allSatisfy { $0 == PaintColour(hex: "3366CC")!.rgba8 })
    }

    @Test("Trim tolerates a near-uniform border")
    func trimsNearUniformBorder() {
        // A screenshot's "solid" border is rarely one exact colour after a lossy
        // round trip. Zero tolerance silently does nothing on exactly the images
        // people most want to trim.
        var canvas = Bitmap(width: 80, height: 60, fill: RGBA8(r: 250, g: 250, b: 250))
        canvas.setPixel(RGBA8(r: 247, g: 251, b: 249), at: PixelPoint(x: 3, y: 2))
        canvas.setPixel(RGBA8(r: 253, g: 248, b: 250), at: PixelPoint(x: 70, y: 5))
        let engine = PaintEngine(canvas: canvas)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.settings.brushSize = 1
        engine.colours.foreground = .black
        engine.beginStroke(at: PixelPoint(x: 19, y: 14))
        engine.endStroke(at: PixelPoint(x: 60, y: 45))

        #expect(engine.trimBorders(tolerance: 8))
        #expect(engine.canvas.width < 80)
    }

    @Test("Trim lands on the exact content box, however lopsided the border")
    func trimsToExactBounds() {
        // The column scan only walks the rows the row scan left alive, so a
        // thick top border and a thin bottom one have to produce the same box
        // as a symmetric one.
        var canvas = Bitmap(width: 40, height: 30, fill: .white)
        canvas.fill(PixelRect(x: 5, y: 21, width: 4, height: 8), with: .black)
        let engine = PaintEngine(canvas: canvas)

        #expect(engine.trimBorders())
        #expect(engine.canvas.width == 4)
        #expect(engine.canvas.height == 8)
        #expect(engine.canvas.pixels.allSatisfy { $0 == .black })
    }

    @Test("Trim is refused on an image with no border")
    func refusesWhenNothingToTrim() {
        var canvas = Bitmap(width: 40, height: 40, fill: .white)
        canvas.setPixel(.black, at: PixelPoint(x: 0, y: 0))
        canvas.setPixel(.black, at: PixelPoint(x: 39, y: 39))
        let engine = PaintEngine(canvas: canvas)
        let before = engine.canvas
        #expect(!engine.trimBorders())
        #expect(engine.canvas == before)
    }

    @Test("Trim is refused on a blank canvas rather than erasing it")
    func refusesOnBlankCanvas() {
        // Trimming everything away would leave nothing, which is never what the
        // user meant.
        let engine = PaintEngine(canvas: Bitmap(width: 50, height: 50, fill: .white))
        #expect(!engine.trimBorders())
        #expect(engine.canvas.width == 50)
    }

    @Test("Trim is undoable and restores the untrimmed canvas")
    func trimIsUndoable() {
        // Trim changes the canvas size, which used to clear the history. A size
        // change now stores both canvases whole, so an over-eager trim is one
        // ⌘Z away rather than permanent.
        let engine = borderedEngine(border: .white)
        #expect(engine.canUndo)
        let before = engine.canvas

        _ = engine.trimBorders()
        #expect(engine.canvas.width < before.width)
        #expect(engine.canUndo)

        engine.undo()
        #expect(engine.canvas == before, "undo did not restore the untrimmed canvas")
    }
}

@Suite("Text tool")
struct TextToolTests {

    private func engine() -> PaintEngine {
        let engine = PaintEngine(canvas: Bitmap(width: 200, height: 80, fill: .white))
        engine.settings.tool = .text
        return engine
    }

    @Test("Text marks pixels inside its box and nothing outside it")
    func textLands() {
        let engine = engine()
        let box = PixelRect(x: 10, y: 10, width: 160, height: 50)
        let dirty = engine.drawText("Hello", in: box, style: .init(pointSize: 36, colour: .black))

        #expect(!dirty.isEmpty)
        #expect(engine.canvas.pixels.contains { $0 != RGBA8.white })
        // Outside the box the canvas is untouched.
        for point in [PixelPoint(x: 2, y: 2), PixelPoint(x: 195, y: 75)] {
            #expect(engine.canvas.pixel(at: point) == .white)
        }
    }

    @Test("Text is one undoable edit, named for the Edit menu")
    func textUndoes() {
        let engine = engine()
        let before = engine.canvas
        engine.drawText("Hello", in: PixelRect(x: 4, y: 4, width: 180, height: 60), style: .init())

        #expect(engine.undoStack.undoActionName == "Text")
        engine.undo()
        #expect(engine.canvas == before)
    }

    @Test("An empty string draws nothing rather than an empty undo step")
    func emptyTextIsNotAnEdit() {
        let engine = engine()
        let dirty = engine.drawText("", in: PixelRect(x: 4, y: 4, width: 40, height: 20), style: .init())
        #expect(dirty.isEmpty)
        #expect(!engine.canUndo)
    }

    @Test("The text tool never draws the current shape")
    func textDoesNotDrawShapes() {
        // It used to fall through to the shape gesture, so selecting T and
        // dragging quietly drew a rectangle.
        let engine = engine()
        let before = engine.canvas
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.continueStroke(to: PixelPoint(x: 90, y: 60))
        engine.endStroke(at: PixelPoint(x: 90, y: 60))

        #expect(engine.canvas == before)
        #expect(!engine.canUndo)
    }
}

@Suite("Masked extraction")
struct MaskedExtractionTests {

    @Test("A masked selection hanging off the canvas extracts the right rows")
    func maskedExtractHonoursClipping() throws {
        // The extract is clipped to the canvas while the mask is addressed in
        // the selection's own space; without the offset every row after the
        // first reads from the wrong place.
        var canvas = Bitmap(width: 20, height: 20, fill: .white)
        canvas.fill(PixelRect(x: 0, y: 0, width: 20, height: 10), with: RGBA8(r: 255, g: 0, b: 0))

        // A 10×10 selection whose left half is off-canvas, masked to its own
        // right half — the pixels that actually exist.
        let bounds = PixelRect(x: -5, y: 0, width: 10, height: 10)
        var mask = [UInt8](repeating: 0, count: bounds.width * bounds.height)
        for row in 0..<bounds.height {
            for column in 5..<bounds.width {
                mask[row * bounds.width + column] = 255
            }
        }
        let selection = Selection(bounds: bounds, mask: mask)
        let extracted = try #require(canvas.extract(selection))

        // Every pixel that survived must be the red the canvas actually holds.
        #expect(extracted.pixels.contains { $0.a > 0 })
        #expect(extracted.pixels.allSatisfy { $0.a == 0 || $0 == RGBA8(r: 255, g: 0, b: 0) })
    }
}

@Suite("Selection kinds")
struct SelectionKindTests {

    private func engine() -> PaintEngine {
        let engine = PaintEngine(canvas: Bitmap(width: 100, height: 100, fill: .white))
        engine.settings.tool = .select
        return engine
    }

    @Test("An elliptical marquee selects an ellipse, not its box")
    func ellipseSelectsAnEllipse() throws {
        let engine = engine()
        engine.settings.selectionKind = .ellipse
        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        engine.endStroke(at: PixelPoint(x: 79, y: 79))

        let selection = try #require(engine.selection)
        #expect(!selection.isRectangular, "an ellipse came back as a plain rectangle")
        // Centre in, corners out — the difference between an ellipse and its box.
        #expect(selection.contains(PixelPoint(x: 50, y: 50)))
        #expect(!selection.contains(PixelPoint(x: 21, y: 21)))
        #expect(!selection.contains(PixelPoint(x: 78, y: 78)))
    }

    /// The view draws an ellipse being dragged out from this box rather than
    /// tracing its mask on every move, so it has to be the box the mask came
    /// from, unclipped, and gone once the drag ends.
    @Test("The marquee box is the one being dragged, and only while it is")
    func marqueeBoxFollowsTheDrag() throws {
        let engine = engine()
        engine.settings.selectionKind = .ellipse
        #expect(engine.marqueeBox == nil)
        engine.beginStroke(at: PixelPoint(x: 60, y: 70))
        engine.continueStroke(to: PixelPoint(x: 130, y: 20))
        let box = try #require(engine.marqueeBox)
        #expect(box == PixelRect(corners: PixelPoint(x: 60, y: 70), PixelPoint(x: 130, y: 20)))
        #expect(box.maxX > 100, "the box was clipped to the canvas")
        engine.endStroke(at: PixelPoint(x: 130, y: 20))
        #expect(engine.marqueeBox == nil)
    }

    @Test("The rectangular marquee stays a plain rectangle")
    func rectangleHasNoMask() throws {
        let engine = engine()
        engine.settings.selectionKind = .rectangle
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.endStroke(at: PixelPoint(x: 60, y: 40))

        let selection = try #require(engine.selection)
        #expect(selection.isRectangular)
        #expect(selection.bounds.width == 51 && selection.bounds.height == 31)
    }

    @Test("The lasso is a kind of selection, not a tool of its own")
    func lassoIsASelectionKind() throws {
        let engine = engine()
        engine.settings.selectionKind = .lasso
        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        engine.continueStroke(to: PixelPoint(x: 70, y: 20))
        engine.continueStroke(to: PixelPoint(x: 70, y: 70))
        engine.endStroke(at: PixelPoint(x: 20, y: 20))

        let selection = try #require(engine.selection)
        #expect(!selection.isRectangular)
        #expect(engine.lassoPath.count > 2)
        // And the tool set no longer carries a separate lasso button.
        #expect(!ToolKind.allCases.map(\.rawValue).contains("lasso"))
    }
}

@Suite("Stroke styles")
struct StrokeDashTests {

    @Test("A dashed line leaves gaps a solid one does not")
    func dashedLeavesGaps() {
        func drawn(_ dash: Raster.Dash) -> Int {
            var canvas = Bitmap(width: 120, height: 20, fill: .white)
            Raster.strokeLine(
                from: PixelPoint(x: 2, y: 10), to: PixelPoint(x: 117, y: 10),
                brush: Brush(shape: .square, size: 2), colour: .black,
                into: &canvas, dash: dash
            )
            return canvas.pixels.filter { $0 == RGBA8.black }.count
        }

        let solid = drawn(.solid)
        #expect(drawn(.dashed) < solid, "dashed marked as many pixels as solid")
        #expect(drawn(.dotted) < drawn(.dashed), "dotted is not sparser than dashed")
        #expect(drawn(.dotted) > 0, "dotted drew nothing at all")
    }

    @Test("A dashed line lands on the same pixels a solid one uses")
    func dashedIsASubsetOfSolid() {
        var solid = Bitmap(width: 80, height: 40, fill: .white)
        var dashed = solid
        let brush = Brush(shape: .square, size: 1)
        let a = PixelPoint(x: 4, y: 4), b = PixelPoint(x: 74, y: 34)
        Raster.strokeLine(from: a, to: b, brush: brush, colour: .black, into: &solid)
        Raster.strokeLine(from: a, to: b, brush: brush, colour: .black, into: &dashed, dash: .dashed)

        for index in 0..<solid.pixels.count where dashed.pixels[index] == RGBA8.black {
            #expect(solid.pixels[index] == RGBA8.black, "a dash landed off the line at \(index)")
        }
    }
}

@Suite("Freeform selection solver")
struct FreeformSolverTests {

    /// `Selection(freeform:clippedTo:)` as it was before its edges were bucketed
    /// by row: every row tests every edge. Kept as the reference the bucketed
    /// solver has to match exactly.
    private func everyEdgeReference(_ points: [PixelPoint], clippedTo canvas: PixelRect) -> Selection? {
        guard points.count >= 3 else { return nil }
        let minX = max(canvas.minX, points.map(\.x).min() ?? 0)
        let maxX = min(canvas.maxX - 1, points.map(\.x).max() ?? 0)
        let minY = max(canvas.minY, points.map(\.y).min() ?? 0)
        let maxY = min(canvas.maxY - 1, points.map(\.y).max() ?? 0)
        guard maxX >= minX, maxY >= minY else { return nil }
        let box = PixelRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        var coverage = [UInt8](repeating: 0, count: box.area)
        for y in box.minY..<box.maxY {
            let scan = Double(y) + 0.5
            var crossings: [Double] = []
            for i in 0..<points.count {
                let a = points[i]
                let b = points[(i + 1) % points.count]
                let ay = Double(a.y), by = Double(b.y)
                guard (ay <= scan && by > scan) || (by <= scan && ay > scan) else { continue }
                let t = (scan - ay) / (by - ay)
                crossings.append(Double(a.x) + t * Double(b.x - a.x))
            }
            crossings.sort()
            var i = 0
            while i + 1 < crossings.count {
                let from = max(box.minX, Int(crossings[i].rounded()))
                let to = min(box.maxX, Int(crossings[i + 1].rounded()))
                if to > from {
                    let row = (y - box.minY) * box.width
                    for x in from..<to { coverage[row + (x - box.minX)] = 255 }
                }
                i += 2
            }
        }
        guard coverage.contains(255) else { return nil }
        return Selection(bounds: box, mask: coverage)
    }

    @Test("Bucketing edges by row selects exactly what testing every edge did")
    func bucketedMatchesEveryEdge() {
        var generator = SprayRandom(seed: 0x1A55_0F)
        let canvas = PixelRect(x: 0, y: 0, width: 120, height: 90)
        for index in 0..<400 {
            let count = 3 + Int(generator.next() % 60)
            // Coarse grids make horizontal edges and repeated points common;
            // the margin puts corners off the canvas on every side.
            let grid = [1, 1, 5, 20][index % 4]
            let points = (0..<count).map { _ in
                PixelPoint(
                    x: (Int(generator.next() % 180) - 30) / grid * grid,
                    y: (Int(generator.next() % 150) - 30) / grid * grid
                )
            }
            #expect(Selection(freeform: points, clippedTo: canvas)
                    == everyEdgeReference(points, clippedTo: canvas),
                    "outline \(index): \(points)")
        }
    }

    @Test("A long traced loop on a large canvas matches the reference")
    func longLoopMatches() {
        let canvas = PixelRect(x: 0, y: 0, width: 800, height: 600)
        // A wobbling loop that runs past the canvas edge on both sides.
        let points = (0..<600).map { i -> PixelPoint in
            let angle = Double(i) / 600 * 2 * .pi
            let wobble = 1 + 0.2 * sin(angle * 17)
            return PixelPoint(x: 400 + Int(460 * wobble * cos(angle)), y: 300 + Int(250 * wobble * sin(angle)))
        }
        #expect(Selection(freeform: points, clippedTo: canvas) == everyEdgeReference(points, clippedTo: canvas))
    }

    @Test("Outlines at the limits of Int solve without overflowing")
    func extremeOutlines() {
        let canvas = PixelRect(x: 0, y: 0, width: 20, height: 20)
        let outlines = [
            [PixelPoint(x: 0, y: .min), PixelPoint(x: 10, y: .min), PixelPoint(x: 5, y: 10)],
            [PixelPoint(x: 2, y: .max), PixelPoint(x: 18, y: .max), PixelPoint(x: 10, y: 3)],
            [PixelPoint(x: -1_000_000_000, y: 2), PixelPoint(x: 1_000_000_000, y: 4), PixelPoint(x: 9, y: 19)],
        ]
        for points in outlines {
            #expect(Selection(freeform: points, clippedTo: canvas) == everyEdgeReference(points, clippedTo: canvas),
                    "\(points)")
        }
    }
}

@Suite("Exact transforms of selected pixels")
struct SelectionTransformTests {
    private func select(_ box: PixelRect, in engine: PaintEngine) {
        engine.settings.tool = .select
        engine.beginStroke(at: PixelPoint(x: box.minX, y: box.minY))
        engine.endStroke(at: PixelPoint(x: box.maxX - 1, y: box.maxY - 1))
    }

    @Test("Flips preserve every alpha byte and leave the rest of the page alone")
    func flip() throws {
        var page = Bitmap(width: 12, height: 9, fill: .white)
        let box = PixelRect(x: 2, y: 3, width: 3, height: 2)
        let ink = RGBA8(r: 120, g: 32, b: 8, a: 128)
        page.restore([.clear, ink, .black, ink, .white, .clear], to: box)
        let engine = PaintEngine(canvas: page)
        select(box, in: engine)
        #expect(engine.transform(.flipHorizontal) == box)
        var expected = page
        expected.restore([.black, ink, .clear, .clear, .white, ink], to: box)
        #expect(engine.canvas == expected)
        #expect(engine.undoStack.byteCount == 2 * box.area * 4, "the edit captured the whole page")
        engine.transform(.flipHorizontal)
        #expect(engine.canvas == page)
        engine.transform(.flipVertical)
        #expect(engine.selectedContent()?.pixels == [ink, .white, .clear, .clear, ink, .black])
        engine.transform(.rotate(.half))
        #expect(engine.canvas == expected)
    }

    @Test("A quarter turn moves the mask and Undo and Redo follow it")
    func turnMask() throws {
        var page = Bitmap(width: 14, height: 12, fill: .white)
        let box = PixelRect(x: 4, y: 4, width: 4, height: 2)
        page.restore([.black, .black, .black, .black, .black, .white, .white, .white], to: box)
        let engine = PaintEngine(canvas: page)
        engine.selectInstantAlpha(at: PixelPoint(x: 4, y: 4))
        let before = try #require(engine.selection)
        let target = PixelRect(x: 5, y: 3, width: 2, height: 4)
        #expect(engine.transform(.rotate(.clockwise90)) == box.union(target))
        let after = try #require(engine.selection)
        #expect(after.bounds == target)
        #expect(after.mask == [255, 255, 0, 255, 0, 255, 0, 255])
        var expected = page
        expected.fill(before, with: .clear)
        expected.fill(after, with: .black)
        #expect(engine.canvas == expected, "a ghost of the source or a damaged mask hole")
        #expect(engine.undoStack.undoCount == 1)
        #expect(engine.undoStack.undoActionName == "Rotate 90° right")
        engine.undo()
        #expect(engine.canvas == page && engine.selection == before)
        engine.redo()
        #expect(engine.canvas == expected && engine.selection == after)
    }

    @Test("Odd by even turns do not drift, and edge turns preserve the entire region")
    func quarterTurns() {
        let box = PixelRect(x: 4, y: 3, width: 5, height: 2)
        var page = Bitmap(width: 15, height: 10, fill: .clear)
        page.fill(box, with: .black)
        let engine = PaintEngine(canvas: page)
        select(box, in: engine)
        for _ in 0..<4 { engine.transform(.rotate(.counterClockwise90)) }
        #expect(engine.selectionBounds == box && engine.canvas == page)
        engine.deselect()
        let edge = PixelRect(x: 0, y: 0, width: 6, height: 2)
        select(edge, in: engine)
        engine.transform(.rotate(.clockwise90))
        #expect(engine.selectionBounds == PixelRect(x: 2, y: 0, width: 2, height: 6))
        #expect(engine.canvas.bounds == page.bounds)
        engine.deselect()
        engine.selectAll()
        let count = engine.undoStack.undoCount
        #expect(engine.transform(.rotate(.clockwise90)) == nil)
        #expect(engine.undoStack.undoCount == count && engine.selectionBounds == page.bounds)
    }

    @Test("A lasso redraws the transformed outline instead of the old trace")
    func turnLasso() throws {
        let engine = PaintEngine(width: 40, height: 40)
        engine.settings.tool = .select
        engine.settings.selectionKind = .lasso
        engine.beginStroke(at: PixelPoint(x: 3, y: 3))
        engine.continueStroke(to: PixelPoint(x: 22, y: 3))
        engine.endStroke(at: PixelPoint(x: 3, y: 22))
        let before = try #require(engine.selection)
        #expect(!engine.lassoPath.isEmpty)
        engine.transform(.flipHorizontal)
        let after = try #require(engine.selection)
        #expect(engine.lassoPath.isEmpty)
        #expect(after.contains(PixelPoint(x: 20, y: 14)))
        #expect(!after.contains(PixelPoint(x: 4, y: 14)))
        #expect(engine.canvas.pixel(at: PixelPoint(x: 4, y: 14)) == .clear)
        engine.undo()
        #expect(engine.selection == before)
    }

    @Test("A flipped paste stays above text on placement, even when the canvas grows",
          arguments: [0, -10])
    func pasteOverText(x: Int) throws {
        let engine = PaintEngine(width: 240, height: 80)
        let runs = [TextRun(text: "Title", style: .init(pointSize: 16, colour: .black))]
        let label = TextObject(frame: PixelRect(x: 5, y: 5, width: 80, height: 38), runs: runs)
        let other = TextObject(frame: PixelRect(x: 140, y: 5, width: 80, height: 38), runs: runs)
        engine.reset(to: engine.canvas, textObjects: [label, other])
        let original = engine.renderedCanvas()
        // The clear half overlaps the second label after flipping.
        var paste = Bitmap(width: 240, height: 50, fill: .clear)
        Raster.fillRect(PixelRect(x: 120, y: 0, width: 120, height: 50), colour: .white, into: &paste)
        engine.paste(paste)
        engine.moveFloating(to: PixelPoint(x: x, y: 0))
        engine.transform(.flipHorizontal)
        let result = engine.renderedCanvas()
        #expect(result.width == 240 - x)
        #expect(result.extract(PixelRect(x: 0, y: 0, width: 120, height: 50)).pixels.allSatisfy { $0 == .white })
        #expect(engine.textObjects.map(\.id) == [other.id])
        engine.undo()
        #expect(engine.textObjects == [label, other] && engine.renderedCanvas() == original)
        engine.redo()
        #expect(engine.textObjects.map(\.id) == [other.id] && engine.renderedCanvas() == result)
    }

    @Test("Text in the gap between selected islands stays editable")
    func gapText() {
        let engine = PaintEngine(width: 220, height: 80)
        let label = TextObject(frame: PixelRect(x: 65, y: 10, width: 90, height: 40),
                               runs: [TextRun(text: "Title", style: .init(pointSize: 16, colour: .black))])
        engine.reset(to: engine.canvas, textObjects: [label])
        select(PixelRect(x: 5, y: 5, width: 40, height: 50), in: engine)
        engine.beginStroke(at: PixelPoint(x: 175, y: 5), selectionOperation: .add)
        engine.endStroke(at: PixelPoint(x: 214, y: 54))
        engine.transform(.flipHorizontal)
        #expect(engine.textObjects == [label])
        #expect(engine.canvas.pixels.allSatisfy { $0 == .white })
    }

    @Test("A local transform bakes only the text it touches and Undo restores it")
    func text() {
        let engine = PaintEngine(width: 240, height: 80)
        let runs = [TextRun(text: "Test", style: .init(pointSize: 16, colour: .black))]
        let label = TextObject(frame: PixelRect(x: 5, y: 5, width: 80, height: 38), runs: runs)
        let other = TextObject(frame: PixelRect(x: 140, y: 5, width: 80, height: 38), runs: runs)
        engine.reset(to: engine.canvas, textObjects: [label, other])
        select(label.frame, in: engine)
        let original = engine.renderedCanvas()
        engine.transform(.flipVertical)
        #expect(engine.textObjects == [other])
        #expect(engine.renderedCanvas() != original)
        engine.undo()
        #expect(engine.textObjects == [label, other] && engine.renderedCanvas() == original)
    }
}
