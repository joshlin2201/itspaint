import Foundation
import Testing
@testable import PaintKit

@Suite("Colour model")
struct PaintColourTests {

    @Test("Hex round-trips through the raster format for opaque colours")
    func hexRoundTrip() throws {
        let colour = try #require(PaintColour(hex: "#3A7BD5"))
        #expect(colour.hexString == "3A7BD5")
        #expect(PaintColour(colour.rgba8).hexString == "3A7BD5")
    }

    @Test("Shorthand hex expands correctly")
    func shorthandHex() throws {
        let short = try #require(PaintColour(hex: "F0A"))
        let long = try #require(PaintColour(hex: "FF00AA"))
        #expect(short == long)
    }

    @Test("Invalid hex is rejected rather than silently becoming black")
    func invalidHex() {
        #expect(PaintColour(hex: "nothex") == nil)
        #expect(PaintColour(hex: "12345") == nil)
        #expect(PaintColour(hex: "") == nil)
    }

    @Test("A transparent colour premultiplies to clear")
    func transparentPremultiplies() {
        #expect(PaintColour(red: 1, green: 0, blue: 0, alpha: 0).rgba8 == .clear)
    }

    @Test("Half-alpha red premultiplies its channels")
    func halfAlphaPremultiplies() {
        let raster = PaintColour(red: 1, green: 0, blue: 0, alpha: 0.5).rgba8
        #expect(raster.a == 128)
        #expect(raster.r < 140 && raster.r > 120)
    }

    @Test("HSB round-trips")
    func hsbRoundTrip() throws {
        let original = try #require(PaintColour(hex: "2E9BFF"))
        let (h, s, b) = original.hsb
        let rebuilt = PaintColour(hue: h, saturation: s, brightness: b)
        #expect(abs(rebuilt.red - original.red) < 0.01)
        #expect(abs(rebuilt.green - original.green) < 0.01)
        #expect(abs(rebuilt.blue - original.blue) < 0.01)
    }

    @Test("A negative hue wraps instead of collapsing to red")
    func negativeHueWraps() {
        // -30° is 330°: rose. Left unwrapped it falls through to the last
        // sector and comes back pure red, which is silent and wrong.
        let wrapped = PaintColour(hue: -30, saturation: 1, brightness: 1)
        #expect(wrapped == PaintColour(hue: 330, saturation: 1, brightness: 1))
        #expect(wrapped != PaintColour(hue: 0, saturation: 1, brightness: 1))
    }

    @Test("Luminance drives swatch contrast the right way round")
    func contrastDirection() {
        #expect(PaintColour.white.prefersDarkContrast)
        #expect(!PaintColour.black.prefersDarkContrast)
    }

    @Test("Components are clamped, never wrapped")
    func clamping() {
        let c = PaintColour(red: 5, green: -3, blue: 0.5, alpha: 99)
        #expect(c.red == 1 && c.green == 0 && c.alpha == 1)
    }
}

@Suite("Palette and colour pair")
struct PaletteTests {

    @Test("The standard palette is the full 28-swatch grid")
    func standardShape() {
        #expect(Palette.standard.swatches.count == 28)
        #expect(Palette.standard.rows == 2)
    }

    @Test("Palette construction preserves the fixed two-row ceiling")
    func constructionIsBounded() {
        let palette = Palette(
            swatches: Array(repeating: .black, count: Palette.maximumSwatchCount + 1)
        )
        #expect(palette.swatches.count == Palette.maximumSwatchCount)
        #expect(palette.rows == 2)
    }

    @Test("Palette coding keeps the legacy keyed wire shape")
    func codingWireShape() throws {
        let palette = Palette(swatches: [.black, .white])
        let data = try JSONEncoder().encode(palette)
        let object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        #expect(Set(object.keys) == ["swatches"])
        #expect(try JSONDecoder().decode(Palette.self, from: data) == palette)
    }

    @Test("Palette decoding accepts 28 swatches and rejects the twenty-ninth")
    func decodingBoundary() throws {
        let colourData = try JSONEncoder().encode(PaintColour.black)
        let colour = String(decoding: colourData, as: UTF8.self)

        func encodedPalette(count: Int) -> Data {
            let swatches = Array(repeating: colour, count: count).joined(separator: ",")
            return Data("{\"swatches\":[\(swatches)]}".utf8)
        }

        let accepted = try JSONDecoder().decode(
            Palette.self,
            from: encodedPalette(count: Palette.maximumSwatchCount)
        )
        #expect(accepted.swatches.count == Palette.maximumSwatchCount)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(
                Palette.self,
                from: encodedPalette(count: Palette.maximumSwatchCount + 1)
            )
        }
    }

    @Test("Swapping exchanges foreground and background")
    func swapColours() {
        var pair = ColourPair(foreground: .black, background: .white)
        pair.swap()
        #expect(pair.foreground == .white && pair.background == .black)
    }

    @Test("The secondary button paints the background colour")
    func buttonMapping() {
        let pair = ColourPair(foreground: .black, background: .white)
        #expect(pair.colour(for: .primary) == .black)
        #expect(pair.colour(for: .secondary) == .white)
    }

    @Test("The eraser mapping is the inverse of the paint mapping")
    func erasureMapping() {
        let pair = ColourPair(foreground: .black, background: .white)
        #expect(pair.erasureColour(for: .primary) == .white)
        #expect(pair.erasureColour(for: .secondary) == .black)
    }
}

@Suite("Tool set")
struct ToolSetTests {

    @Test("Every tool is reachable by a unique keyboard shortcut")
    func shortcutsAreUnique() {
        let shortcuts = ToolKind.allCases.map(\.shortcut)
        #expect(Set(shortcuts).count == ToolKind.allCases.count)
    }

    @Test("No tool claims a key reserved for something else")
    func shortcutsAvoidReservedKeys() {
        // X swaps the colour pair — a binding older than every paint app we are
        // competing with, and the most surprising thing we could override.
        let reserved: Set<Character> = ["x"]
        let claimed = Set(ToolKind.allCases.map(\.shortcut))
        #expect(claimed.isDisjoint(with: reserved))
    }

    @Test("Every tool appears exactly once in the rail groups")
    func railCoversEveryTool() {
        let grouped = ToolKind.groups.flatMap { $0 }
        #expect(Set(grouped) == Set(ToolKind.allCases))
        #expect(grouped.count == ToolKind.allCases.count)
    }

    @Test("Shapes are one tool, not one tool per shape")
    func shapesAreConsolidated() {
        // The rail must not regrow a button per shape. Fifteen shapes exist;
        // exactly one tool emits them, and they are chosen inside that tool's
        // own options — which is the whole reason the rail stays scannable.
        #expect(ShapeKind.allCases.count > 8)
        #expect(ToolKind.allCases.filter(\.usesShapeKind) == [.shape])
    }

    @Test("The rail stays small enough to scan")
    func toolSetStaysSmall() {
        // The ceiling is the point, not the exact number: past this the rail
        // stops being a row you read at a glance and becomes a palette you
        // search. New capability belongs inside a tool's options.
        #expect(ToolKind.allCases.count <= 14, "tool set grew to \(ToolKind.allCases.count)")
    }

    @Test("Shapes that only differ by their outline are not tools")
    func shapesAreNotTools() {
        let names = Set(ToolKind.allCases.map(\.rawValue))
        for retired in ["magnifier", "rectangle", "ellipse", "line", "curve", "polygon", "star"] {
            #expect(!names.contains(retired), "\(retired) should be a shape, not a tool")
        }
    }

    @Test("Open shapes report no interior")
    func openShapes() {
        #expect(!ShapeKind.line.isClosed)
        #expect(!ShapeKind.arrow.isClosed)
        #expect(ShapeKind.ellipse.isClosed)
    }
}

@Suite("Undo stack")
struct UndoStackTests {

    @Test("A stroke can be undone and redone exactly")
    func undoRedoRoundTrip() {
        let engine = PaintEngine(width: 32, height: 32)
        let pristine = engine.canvas

        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 4, y: 4))
        engine.continueStroke(to: PixelPoint(x: 20, y: 20))
        engine.endStroke()

        let painted = engine.canvas
        #expect(painted != pristine)

        engine.undo()
        #expect(engine.canvas == pristine)

        engine.redo()
        #expect(engine.canvas == painted)
    }

    @Test("Undo names the tool so the Edit menu can read 'Undo Pencil'")
    func undoIsNamed() {
        let engine = PaintEngine(width: 16, height: 16)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 2, y: 2))
        engine.endStroke()
        #expect(engine.undoStack.undoActionName == "Pencil")
    }

    @Test("A new edit discards the redo branch")
    func newEditClearsRedo() {
        let engine = PaintEngine(width: 16, height: 16)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 1, y: 1)); engine.endStroke()
        engine.undo()
        #expect(engine.canRedo)
        engine.beginStroke(at: PixelPoint(x: 8, y: 8)); engine.endStroke()
        #expect(!engine.canRedo)
    }

    @Test("Ten strokes undo back to a pristine canvas")
    func deepUndo() {
        let engine = PaintEngine(width: 40, height: 40)
        let pristine = engine.canvas
        engine.settings.tool = .pencil
        for i in 0..<10 {
            engine.beginStroke(at: PixelPoint(x: i, y: i))
            engine.continueStroke(to: PixelPoint(x: i + 5, y: i + 5))
            engine.endStroke()
        }
        #expect(engine.undoStack.undoCount == 10)
        for _ in 0..<10 { engine.undo() }
        #expect(engine.canvas == pristine)
        #expect(!engine.canUndo)
    }

    @Test("Undo history is bounded by bytes, and always keeps one step")
    func budgetIsEnforced() {
        let engine = PaintEngine(canvas: Bitmap(width: 64, height: 64), undoByteBudget: 1_024)
        engine.settings.tool = .fill
        for i in 0..<5 {
            engine.colours.foreground = PaintColour(red: Double(i) / 5, green: 0.2, blue: 0.4)
            engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        }
        #expect(engine.undoStack.undoCount >= 1)
        #expect(engine.undoStack.undoCount < 5)
        // The entry count went flat once trimming started; the recorded count,
        // which the app mirrors into NSUndoManager, did not.
        #expect(engine.undoStack.recordedCount == 5)
        engine.undo()
        engine.redo()
        engine.reset(to: engine.canvas)
        #expect(engine.undoStack.recordedCount == 5, "only a new edit may move it")
    }

    @Test("The history budget follows the canvas instead of a fixed ceiling")
    func budgetTracksCanvasSize() {
        // A budget that ignores the canvas is wrong in both directions: it
        // starves a sketch and it lets one screenshot retain half a gigabyte.
        let sketch = UndoStack.budget(forCanvasBytes: 1200 * 800 * 4)
        let screenshot = UndoStack.budget(forCanvasBytes: Bitmap.maximumPixelCount * 4)
        #expect(sketch == 1200 * 800 * 4 * 12)
        #expect(UndoStack.budget(forCanvasBytes: 64 * 64 * 4) == UndoStack.minimumByteBudget)
        #expect(screenshot == UndoStack.maximumByteBudget)
        #expect(screenshot < 512 * 1024 * 1024)

        // A trim of a large canvas keeps *one* whole-canvas pair, not a stack
        // of them.
        let engine = PaintEngine(canvas: Bitmap(width: 1400, height: 1000, fill: .white))
        for _ in 0..<8 {
            engine.replaceCanvas(
                with: Bitmap(width: 1400, height: 1000, fill: .white),
                actionName: "Resize"
            )
            engine.replaceCanvas(
                with: Bitmap(width: 1000, height: 700, fill: .white),
                actionName: "Resize"
            )
        }
        #expect(engine.undoStack.byteCount <= engine.undoStack.byteBudget)
        #expect(engine.undoStack.byteBudget <= UndoStack.maximumByteBudget)
    }

    @Test("Read-only tools never enter undo history")
    func eyedropperIsNotAnEdit() {
        let engine = PaintEngine(width: 16, height: 16)
        engine.settings.tool = .eyedropper
        engine.beginStroke(at: PixelPoint(x: 2, y: 2))
        engine.endStroke()
        #expect(!engine.canUndo)
    }
}

@Suite("Engine gestures")
struct EngineGestureTests {

    @Test("A freehand stroke paints a connected path")
    func freehandIsConnected() {
        let engine = PaintEngine(width: 32, height: 32)
        engine.settings.tool = .pencil
        engine.colours.foreground = .black
        engine.beginStroke(at: PixelPoint(x: 2, y: 2))
        engine.continueStroke(to: PixelPoint(x: 10, y: 2))
        engine.endStroke()

        for x in 2...10 {
            #expect(engine.canvas.pixel(at: PixelPoint(x: x, y: 2)) == .black)
        }
    }

    @Test("The secondary button paints the background colour")
    func rightDragPaintsBackground() {
        let engine = PaintEngine(width: 16, height: 16)
        engine.settings.tool = .pencil
        engine.colours = ColourPair(foreground: .black, background: PaintColour(hex: "FF0000")!)
        engine.beginStroke(at: PixelPoint(x: 5, y: 5), button: .secondary)
        engine.endStroke()
        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 5)) == PaintColour(hex: "FF0000")!.rgba8)
    }

    @Test("The eraser lays down the background colour")
    func eraserPaintsBackground() {
        let engine = PaintEngine(width: 16, height: 16)
        engine.colours = ColourPair(foreground: .black, background: .white)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 5, y: 5)); engine.endStroke()
        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 5)) == RGBA8.black)

        engine.settings.tool = .eraser
        engine.settings.brushSize = 1
        engine.beginStroke(at: PixelPoint(x: 5, y: 5)); engine.endStroke()
        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 5)) == RGBA8.white)
    }

    @Test("A dragged shape previews without accumulating ghosts")
    func shapePreviewDoesNotAccumulate() {
        let engine = PaintEngine(width: 40, height: 40)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .outline
        engine.settings.brushSize = 1
        engine.colours.foreground = .black

        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        engine.continueStroke(to: PixelPoint(x: 35, y: 35))
        engine.continueStroke(to: PixelPoint(x: 15, y: 15))
        engine.endStroke()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 15, y: 15)) == .black)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 35, y: 35)) == .white)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 35, y: 20)) == .white)
    }

    @Test("Cancelling a shape restores the canvas exactly")
    func cancelRestores() {
        let engine = PaintEngine(width: 32, height: 32)
        let pristine = engine.canvas
        engine.settings.tool = .shape
        engine.settings.shapeKind = .ellipse
        engine.beginStroke(at: PixelPoint(x: 4, y: 4))
        engine.continueStroke(to: PixelPoint(x: 28, y: 28))
        #expect(engine.canvas != pristine)

        engine.cancelStroke()
        #expect(engine.canvas == pristine)
        #expect(!engine.canUndo)
    }

    @Test("Shift constrains a rectangle to a square")
    func constrainedSquare() {
        let engine = PaintEngine(width: 60, height: 60)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .outline
        engine.settings.brushSize = 1
        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        engine.endStroke(at: PixelPoint(x: 45, y: 20), constrained: true)

        #expect(engine.canvas.pixel(at: PixelPoint(x: 45, y: 45)) == .black)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 45)) == .black)
    }

    @Test("Shift snaps a line to the horizontal")
    func constrainedLine() {
        let engine = PaintEngine(width: 60, height: 60)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .line
        engine.settings.brushSize = 1
        engine.beginStroke(at: PixelPoint(x: 5, y: 30))
        engine.endStroke(at: PixelPoint(x: 50, y: 33), constrained: true)

        for x in 5...50 {
            #expect(engine.canvas.pixel(at: PixelPoint(x: x, y: 30)) == .black)
        }
        #expect(engine.canvas.pixel(at: PixelPoint(x: 50, y: 33)) == .white)
    }

    @Test("A rounded rectangle rounds its corners and leaves no stray arcs")
    func roundedRectangleCorners() {
        let engine = PaintEngine(width: 80, height: 80)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .roundedRectangle
        engine.settings.shapeStyle = .outline
        engine.settings.brushSize = 1
        engine.settings.cornerRadius = 12
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.endStroke(at: PixelPoint(x: 69, y: 69))

        #expect(engine.canvas.pixel(at: PixelPoint(x: 10, y: 10)) == .white)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 69, y: 69)) == .white)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 40, y: 10)) == .black)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 10, y: 40)) == .black)
        for y in 26...53 {
            for x in 26...53 {
                #expect(engine.canvas.pixel(at: PixelPoint(x: x, y: y)) == .white)
            }
        }
    }

    @Test("Outline and fill uses both colours")
    func outlineAndFill() {
        let engine = PaintEngine(width: 40, height: 40)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .outlineAndFill
        engine.settings.brushSize = 1
        engine.colours = ColourPair(
            foreground: PaintColour(hex: "000000")!, background: PaintColour(hex: "FF0000")!
        )
        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        engine.endStroke(at: PixelPoint(x: 34, y: 34))

        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 5)) == RGBA8.black)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 20, y: 20)) == PaintColour(hex: "FF0000")!.rgba8)
    }

    @Test("A filled shape uses the colour loaded by the button")
    func filledShapeUsesButtonColour() {
        let engine = PaintEngine(width: 40, height: 40)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.settings.brushSize = 1
        engine.colours = ColourPair(foreground: .black, background: .white)
        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        engine.endStroke(at: PixelPoint(x: 34, y: 34))

        #expect(engine.canvas.pixel(at: PixelPoint(x: 20, y: 20)) == RGBA8.black)
    }

    @Test("The eyedropper loads the sampled colour as foreground")
    func eyedropperSamples() {
        let engine = PaintEngine(width: 16, height: 16)
        let red = PaintColour(hex: "FF0000")!
        engine.settings.tool = .pencil
        engine.colours.foreground = red
        engine.beginStroke(at: PixelPoint(x: 8, y: 8)); engine.endStroke()

        engine.colours.foreground = .black
        engine.settings.tool = .eyedropper
        engine.beginStroke(at: PixelPoint(x: 8, y: 8))

        #expect(engine.colours.foreground == red)
        #expect(engine.lastSampledColour == red)
    }

    @Test("Fill commits in one gesture and is undoable as one step")
    func fillIsOneStep() {
        let engine = PaintEngine(width: 32, height: 32)
        let pristine = engine.canvas
        engine.settings.tool = .fill
        engine.colours.foreground = PaintColour(hex: "00FF00")!
        engine.beginStroke(at: PixelPoint(x: 16, y: 16))
        engine.endStroke()

        #expect(engine.undoStack.undoCount == 1)
        engine.undo()
        #expect(engine.canvas == pristine)
    }

    @Test("A dropped mouse-up commits rather than losing the stroke")
    func interruptedGestureCommits() {
        let engine = PaintEngine(width: 32, height: 32)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 2, y: 2))
        engine.continueStroke(to: PixelPoint(x: 10, y: 2))
        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        engine.endStroke()

        #expect(engine.undoStack.undoCount == 2)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 2)) == .black)
    }

    @Test("Invert twice returns the original image")
    func invertIsInvolutive() {
        let engine = PaintEngine(width: 24, height: 24)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 4, y: 4))
        engine.continueStroke(to: PixelPoint(x: 18, y: 18))
        engine.endStroke()
        let original = engine.canvas

        engine.invertColours()
        #expect(engine.canvas != original)
        engine.invertColours()
        #expect(engine.canvas == original)
    }

    @Test("Invert honours the marquee instead of hitting the whole canvas")
    func invertRespectsSelection() {
        let engine = PaintEngine(width: 40, height: 40)
        engine.settings.tool = .select
        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        engine.endStroke(at: PixelPoint(x: 20, y: 20))
        engine.invertColours()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 10, y: 10)) == .black)   // inverted white
        #expect(engine.canvas.pixel(at: PixelPoint(x: 30, y: 30)) == .white)   // untouched
    }

    @Test("Clear fills with the background colour and is undoable")
    func clearUsesBackground() {
        let engine = PaintEngine(width: 20, height: 20)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 5, y: 5)); engine.endStroke()
        let drawn = engine.canvas

        engine.colours.background = PaintColour(hex: "0000FF")!
        engine.clearCanvas()
        #expect(engine.canvas.pixels.allSatisfy { $0 == PaintColour(hex: "0000FF")!.rgba8 })

        engine.undo()
        #expect(engine.canvas == drawn)
    }

    @Test("Resizing the canvas is undoable, and the work before it survives")
    func resizeIsUndoable() {
        // This used to clear the history: a rect patch is addressed in canvas
        // coordinates, so replaying one into a differently-sized canvas put
        // pixels in the wrong places, and wiping the stack was the safe way out.
        // A size change now records both canvases whole, so the resize *and*
        // everything before it stay reversible.
        let engine = PaintEngine(width: 20, height: 20)
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 5, y: 5)); engine.endStroke()
        #expect(engine.canUndo)
        let drawn = engine.canvas

        engine.replaceCanvas(with: Bitmap(width: 40, height: 40), actionName: "Resize")
        #expect(engine.canvas.width == 40)
        #expect(engine.canUndo)

        engine.undo()
        #expect(engine.canvas.width == 20, "undo did not restore the original size")
        #expect(engine.canvas == drawn, "undo did not restore the pixels drawn before the resize")

        // And the stroke underneath is still reachable.
        #expect(engine.canUndo)
        engine.undo()
        #expect(engine.canvas != drawn)
    }
}

@Suite("Highlighter")
struct HighlighterTests {

    private func highlighterEngine() -> PaintEngine {
        let engine = PaintEngine(width: 120, height: 60)
        engine.settings.tool = .highlighter
        engine.settings.brushSize = 12
        engine.settings.highlighterOpacity = 0.4
        engine.colours.foreground = PaintColour(hex: "FFD400")!
        return engine
    }

    @Test("Overlapping passes within one stroke do not darken")
    func noOverlapDarkening() {
        // THE defining property of a highlighter. Compositing each stamp
        // directly would muddy every place a slow drag overlaps itself.
        let engine = highlighterEngine()
        engine.beginStroke(at: PixelPoint(x: 20, y: 30))
        engine.continueStroke(to: PixelPoint(x: 100, y: 30))
        engine.continueStroke(to: PixelPoint(x: 20, y: 30))   // back over the same run
        engine.continueStroke(to: PixelPoint(x: 100, y: 30))  // and again
        engine.endStroke()

        let single = engine.canvas.pixel(at: PixelPoint(x: 25, y: 30))
        let quadruple = engine.canvas.pixel(at: PixelPoint(x: 60, y: 30))
        #expect(single == quadruple)
    }

    @Test("Highlighter is translucent — the content underneath survives")
    func staysTranslucent() {
        let engine = highlighterEngine()
        engine.settings.tool = .pencil
        engine.colours.foreground = .black
        engine.beginStroke(at: PixelPoint(x: 20, y: 30))
        engine.endStroke(at: PixelPoint(x: 100, y: 30))

        engine.settings.tool = .highlighter
        engine.colours.foreground = PaintColour(hex: "FFD400")!
        engine.beginStroke(at: PixelPoint(x: 20, y: 30))
        engine.endStroke(at: PixelPoint(x: 100, y: 30))

        // The black line is tinted, not erased.
        let overLine = engine.canvas.pixel(at: PixelPoint(x: 60, y: 30))!
        let overPaper = engine.canvas.pixel(at: PixelPoint(x: 60, y: 26))!
        #expect(overLine != overPaper)
        #expect(overLine.r < overPaper.r)
    }

    @Test("A separate stroke does layer on top of the first")
    func separateStrokesAccumulate() {
        // Within a stroke: no darkening. Across strokes: darkening, because the
        // user asked for a second pass.
        let engine = highlighterEngine()
        engine.beginStroke(at: PixelPoint(x: 20, y: 30))
        engine.endStroke(at: PixelPoint(x: 100, y: 30))
        let afterFirst = engine.canvas.pixel(at: PixelPoint(x: 60, y: 30))

        engine.beginStroke(at: PixelPoint(x: 20, y: 30))
        engine.endStroke(at: PixelPoint(x: 100, y: 30))
        let afterSecond = engine.canvas.pixel(at: PixelPoint(x: 60, y: 30))

        #expect(afterFirst != afterSecond)
    }

    @Test("A highlighter stroke undoes as one step")
    func undoesAsOneStep() {
        let engine = highlighterEngine()
        let pristine = engine.canvas
        engine.beginStroke(at: PixelPoint(x: 20, y: 30))
        engine.continueStroke(to: PixelPoint(x: 100, y: 30))
        engine.endStroke()

        #expect(engine.undoStack.undoCount == 1)
        engine.undo()
        #expect(engine.canvas == pristine)
    }
}

@Suite("Selection, clipboard and crop")
struct SelectionTests {

    /// A canvas carrying a solid red block covering exactly x/y 5...20.
    ///
    /// The drag runs 4→21 because `.filled` insets by the brush width so the
    /// interior does not bleed under its own outline.
    private func markedEngine() -> PaintEngine {
        let engine = PaintEngine(width: 60, height: 60)
        engine.settings.tool = .shape
        engine.settings.shapeKind = .rectangle
        engine.settings.shapeStyle = .filled
        engine.settings.brushSize = 1
        engine.colours.foreground = PaintColour(hex: "FF0000")!
        engine.beginStroke(at: PixelPoint(x: 4, y: 4))
        engine.endStroke(at: PixelPoint(x: 21, y: 21))
        engine.colours.foreground = .black
        return engine
    }

    private func select(_ engine: PaintEngine, _ a: PixelPoint, _ b: PixelPoint) {
        engine.settings.tool = .select
        engine.beginStroke(at: a)
        engine.endStroke(at: b)
    }

    @Test("Dragging the select tool produces a marquee")
    func marqueeIsCreated() {
        let engine = markedEngine()
        select(engine, PixelPoint(x: 4, y: 4), PixelPoint(x: 21, y: 21))
        #expect(engine.selectionBounds == PixelRect(x: 4, y: 4, width: 18, height: 18))
        #expect(engine.hasSelection)
    }

    @Test("A click without a drag clears the marquee")
    func clickClearsMarquee() {
        let engine = markedEngine()
        select(engine, PixelPoint(x: 4, y: 4), PixelPoint(x: 21, y: 21))
        select(engine, PixelPoint(x: 40, y: 40), PixelPoint(x: 40, y: 40))
        #expect(engine.selection == nil)
    }

    @Test("Instant Alpha selects a connected colour without editing")
    func instantAlphaIsNonDestructive() throws {
        let engine = markedEngine()
        let before = engine.canvas
        let undoCount = engine.undoStack.undoCount
        engine.settings.tool = .select
        engine.settings.selectionKind = .instantAlpha

        engine.beginStroke(at: PixelPoint(x: 0, y: 0))

        let selection = try #require(engine.selection)
        #expect(selection.contains(PixelPoint(x: 0, y: 0)))
        #expect(!selection.contains(PixelPoint(x: 10, y: 10)))
        #expect(engine.canvas == before)
        #expect(engine.undoStack.undoCount == undoCount)
    }

    @Test("Instant Alpha adds and subtracts disconnected colour regions")
    func instantAlphaCombinesRegions() throws {
        var canvas = Bitmap(width: 30, height: 10, fill: .white)
        let red = RGBA8(r: 255, g: 0, b: 0)
        let blue = RGBA8(r: 0, g: 0, b: 255)
        Raster.fillRect(PixelRect(x: 0, y: 0, width: 10, height: 10), colour: red, into: &canvas)
        Raster.fillRect(PixelRect(x: 20, y: 0, width: 10, height: 10), colour: blue, into: &canvas)
        let engine = PaintEngine(canvas: canvas)

        engine.selectInstantAlpha(at: PixelPoint(x: 2, y: 2))
        engine.selectInstantAlpha(at: PixelPoint(x: 22, y: 2), operation: .add)
        #expect(engine.selection?.contains(PixelPoint(x: 2, y: 2)) == true)
        #expect(engine.selection?.contains(PixelPoint(x: 22, y: 2)) == true)
        #expect(engine.selection?.contains(PixelPoint(x: 15, y: 2)) == false)

        engine.selectInstantAlpha(at: PixelPoint(x: 2, y: 2), operation: .subtract)
        let remaining = try #require(engine.selection)
        #expect(!remaining.contains(PixelPoint(x: 2, y: 2)))
        #expect(remaining.contains(PixelPoint(x: 22, y: 2)))
    }

    @Test("Instant Alpha tolerance includes connected near colours")
    func instantAlphaUsesItsOwnTolerance() {
        var canvas = Bitmap(width: 8, height: 8, fill: .white)
        canvas.setPixel(RGBA8(r: 248, g: 248, b: 248), at: PixelPoint(x: 4, y: 4))
        let engine = PaintEngine(canvas: canvas)
        engine.settings.selectionTolerance = 0
        engine.selectInstantAlpha(at: PixelPoint(x: 0, y: 0))
        #expect(engine.selection?.contains(PixelPoint(x: 4, y: 4)) == false)

        engine.settings.selectionTolerance = 8
        engine.selectInstantAlpha(at: PixelPoint(x: 0, y: 0))
        #expect(engine.selection?.contains(PixelPoint(x: 4, y: 4)) == true)
    }

    @Test("Make transparent clears only Instant Alpha's mask and undoes")
    func instantAlphaRemovalIsUndoable() {
        let engine = markedEngine()
        let before = engine.canvas
        engine.settings.selectionTolerance = 0
        engine.selectInstantAlpha(at: PixelPoint(x: 0, y: 0))

        engine.makeSelectionTransparent()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 0, y: 0)) == .clear)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 10, y: 10))?.a == 255)
        #expect(engine.undoStack.undoActionName == "Make transparent")
        engine.undo()
        #expect(engine.canvas == before)
    }

    @Test("Remove Background keys the page and keeps a subject that touches an edge")
    func removeBackgroundClearsCornersNotSubject() {
        // A subject running off the right edge, which is what splits the page
        // into two regions and is the reason all four corners are seeded.
        var canvas = Bitmap(width: 40, height: 20, fill: .white)
        Raster.fillRect(
            PixelRect(x: 20, y: 6, width: 20, height: 8),
            colour: RGBA8(r: 200, g: 30, b: 30), into: &canvas
        )
        let engine = PaintEngine(canvas: canvas)
        let before = engine.canvas

        #expect(engine.removeBackground())

        #expect(engine.canvas.pixel(at: PixelPoint(x: 0, y: 0)) == .clear)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 39, y: 19)) == .clear)
        // The subject survives, including the part sitting on the right edge.
        #expect(engine.canvas.pixel(at: PixelPoint(x: 30, y: 10))?.a == 255)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 39, y: 10))?.a == 255)
        #expect(engine.undoStack.undoActionName == "Remove background")
        engine.undo()
        #expect(engine.canvas == before)
    }

    @Test("Remove Background declines rather than erasing a flat image")
    func removeBackgroundRefusesWithNoSubject() {
        let engine = PaintEngine(canvas: Bitmap(width: 20, height: 20, fill: .white))
        let before = engine.canvas

        #expect(!engine.removeBackground())

        #expect(engine.canvas == before, "it erased an image that was all background")
        #expect(engine.selection == nil, "a refusal left a selection behind")
    }

    /// The case the command exists for, and the one it used to refuse.
    ///
    /// The guard compared coverage against 0.92, so anything more than 92%
    /// background was declined — which is a logo, an icon, or a product shot on
    /// a white sweep, i.e. the whole point. The old fixture (40×20 canvas, 20×8
    /// subject) sat at 80% page and passed, so nothing caught it. These are
    /// sized like images a person actually opens.
    @Test(
        "A small subject on a large page is still a background",
        arguments: [8, 16, 40, 60, 120, 200]
    )
    func removeBackgroundKeepsSmallSubjects(subject: Int) {
        var canvas = Bitmap(width: 400, height: 400, fill: .white)
        let origin = (400 - subject) / 2
        Raster.fillRect(
            PixelRect(x: origin, y: origin, width: subject, height: subject),
            colour: RGBA8(r: 200, g: 30, b: 30), into: &canvas
        )
        let engine = PaintEngine(canvas: canvas)
        let page = 100 - Double(subject * subject) / 1600

        #expect(engine.removeBackground(), "declined a subject on a \(Int(page))% page")
        #expect(engine.canvas.pixel(at: PixelPoint(x: 0, y: 0)) == .clear)
        #expect(
            engine.canvas.pixel(at: PixelPoint(x: 200, y: 200))?.a == 255,
            "the subject did not survive"
        )
        // Two pixels are two pixels. Count the page, because "cleared the corner and
        // kept the middle" is also true of a command that cleared only the corner.
        // 400×400 minus the subject, exactly — the 60px row is the 156,400 the README
        // quotes, and every other row is the same arithmetic.
        var cleared = 0
        for y in 0..<400 {
            for x in 0..<400 where engine.canvas.pixel(at: PixelPoint(x: x, y: y))?.a == 0 {
                cleared += 1
            }
        }
        #expect(cleared == 160_000 - subject * subject, "cleared \(cleared) pixels")
    }

    /// A page that is already transparent is not a background to remove.
    ///
    /// The remainder guard asks whether this would erase the picture. It does not
    /// ask whether it would change anything, and on an already-keyed PNG those come
    /// apart: the flood selects the transparent page, the subject survives so the
    /// remainder is healthy, and clearing already-clear pixels succeeds at doing
    /// nothing. The command returned `true`, pushed an undo step and dirtied the
    /// document with no visible change and no explanation.
    ///
    /// Found by running the four-line README snippet over real files and counting
    /// transparent pixels, instead of checking that it exited zero and wrote a file.
    @Test("Remove Background declines a page that is already transparent")
    func removeBackgroundDeclinesAnAlreadyKeyedPage() {
        var canvas = Bitmap(width: 200, height: 200, fill: .clear)
        Raster.fillRect(
            PixelRect(x: 70, y: 70, width: 60, height: 60),
            colour: RGBA8(r: 200, g: 30, b: 30), into: &canvas
        )
        let engine = PaintEngine(canvas: canvas)
        let before = engine.canvas

        #expect(!engine.removeBackground(), "claimed to remove a background that was already gone")
        #expect(engine.canvas == before, "a decline still changed pixels")
        #expect(engine.selection == nil, "a refusal left a selection behind")
        #expect(!engine.canUndo, "a no-op became an undo step")
    }

    /// The partially-keyed case still works, so the new guard is not "refuse
    /// anything with transparency in it".
    @Test("A page with some transparency in it is still removable")
    func removeBackgroundStillWorksWithSomeTransparency() {
        var canvas = Bitmap(width: 200, height: 200, fill: .white)
        Raster.fillRect(
            PixelRect(x: 0, y: 0, width: 200, height: 40),
            colour: .clear, into: &canvas
        )
        Raster.fillRect(
            PixelRect(x: 70, y: 90, width: 60, height: 60),
            colour: RGBA8(r: 200, g: 30, b: 30), into: &canvas
        )
        let engine = PaintEngine(canvas: canvas)

        #expect(engine.removeBackground(), "declined a page that was mostly opaque white")
        #expect(engine.canvas.pixel(at: PixelPoint(x: 100, y: 199)) == .clear)
        #expect(engine.canvas.pixel(at: PixelPoint(x: 100, y: 120))?.a == 255)
    }

    @Test("Selecting does not modify a single pixel")
    func selectingIsNonDestructive() {
        let engine = markedEngine()
        let before = engine.canvas
        let stepsBefore = engine.undoStack.undoCount

        select(engine, PixelPoint(x: 4, y: 4), PixelPoint(x: 21, y: 21))

        #expect(engine.canvas == before)
        // Selecting is not an edit, so it must not add an undo step either.
        #expect(engine.undoStack.undoCount == stepsBefore)
    }

    @Test("Copy returns the selected pixels without changing the canvas")
    func copyIsNonDestructive() throws {
        let engine = markedEngine()
        let before = engine.canvas
        select(engine, PixelPoint(x: 5, y: 5), PixelPoint(x: 14, y: 14))

        let content = try #require(engine.selectedContent())
        #expect(content.width == 10 && content.height == 10)
        #expect(content.pixels.allSatisfy { $0 == PaintColour(hex: "FF0000")!.rgba8 })
        #expect(engine.canvas == before)
    }

    @Test("Cut lifts the pixels and backfills with the background colour")
    func cutLiftsAndBackfills() throws {
        let engine = markedEngine()
        select(engine, PixelPoint(x: 5, y: 5), PixelPoint(x: 14, y: 14))
        engine.cutSelection()

        let floating = try #require(engine.floating)
        #expect(floating.bitmap.pixels.allSatisfy { $0 == PaintColour(hex: "FF0000")!.rgba8 })
        // The hole left behind is background, and the canvas itself does not
        // contain the floating content.
        #expect(engine.canvas.pixel(at: PixelPoint(x: 8, y: 8)) == .white)
    }

    @Test("Moving floating content and committing lands it in the new place")
    func moveAndCommit() {
        let engine = markedEngine()
        let red = PaintColour(hex: "FF0000")!.rgba8
        select(engine, PixelPoint(x: 5, y: 5), PixelPoint(x: 14, y: 14))
        engine.cutSelection()

        // Grab inside the floating content and drag it.
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.continueStroke(to: PixelPoint(x: 40, y: 40))
        engine.endStroke()
        engine.commitFloating()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 8, y: 8)) == .white)   // vacated
        #expect(engine.canvas.pixel(at: PixelPoint(x: 38, y: 38)) == red)    // arrived
    }

    @Test("Floating content is not written until it is committed")
    func floatingIsNotOnCanvas() {
        let engine = PaintEngine(width: 40, height: 40)
        var stamp = Bitmap(width: 8, height: 8, fill: PaintColour(hex: "00FF00")!.rgba8)
        stamp.setPixel(.black, at: PixelPoint(x: 0, y: 0))

        engine.paste(stamp)
        #expect(engine.floating != nil)
        // Nothing on the canvas yet — that is what makes moving it free.
        #expect(engine.canvas.pixels.allSatisfy { $0 == .white })

        engine.commitFloating()
        #expect(engine.canvas.pixels.contains(PaintColour(hex: "00FF00")!.rgba8))
    }

    @Test("Paste centres the content on the canvas")
    func pasteIsCentred() throws {
        let engine = PaintEngine(width: 100, height: 100)
        engine.paste(Bitmap(width: 20, height: 20, fill: .black))
        let floating = try #require(engine.floating)
        #expect(floating.origin == PixelPoint(x: 40, y: 40))
    }

    @Test("Paste switches to the select tool so the content can be moved")
    func pasteSelectsMoveTool() {
        // Pasting and then being unable to move it because you are still on the
        // pencil is the single most annoying paste bug there is.
        let engine = PaintEngine(width: 40, height: 40)
        engine.settings.tool = .pencil
        engine.paste(Bitmap(width: 8, height: 8, fill: .black))
        #expect(engine.settings.tool == .select)
    }

    @Test("Committing a paste is one undoable step that fully reverts")
    func pasteUndoes() {
        let engine = PaintEngine(width: 40, height: 40)
        let pristine = engine.canvas
        engine.paste(Bitmap(width: 10, height: 10, fill: .black))
        engine.commitFloating()
        #expect(engine.canvas != pristine)

        engine.undo()
        #expect(engine.canvas == pristine)
    }

    @Test("Discarding floating content leaves no trace")
    func discardFloating() {
        let engine = PaintEngine(width: 40, height: 40)
        let pristine = engine.canvas
        engine.paste(Bitmap(width: 10, height: 10, fill: .black))
        engine.discardFloating()
        #expect(engine.floating == nil)
        #expect(engine.canvas == pristine)
    }

    @Test("Content pasted partly off-canvas clips instead of crashing")
    func pasteClips() {
        let engine = PaintEngine(width: 20, height: 20)
        engine.paste(Bitmap(width: 40, height: 40, fill: .black))
        engine.commitFloating()
        #expect(engine.canvas.pixels.allSatisfy { $0 == .black })
    }

    @Test("Starting to draw commits floating content rather than dropping it")
    func drawingCommitsFloating() {
        let engine = PaintEngine(width: 40, height: 40)
        engine.paste(Bitmap(width: 10, height: 10, fill: PaintColour(hex: "00FF00")!.rgba8))
        engine.settings.tool = .pencil
        engine.beginStroke(at: PixelPoint(x: 35, y: 35))
        engine.endStroke()

        #expect(engine.floating == nil)
        #expect(engine.canvas.pixels.contains(PaintColour(hex: "00FF00")!.rgba8))
    }

    @Test("Delete clears the selected region to the background colour")
    func deleteSelection() {
        let engine = markedEngine()
        select(engine, PixelPoint(x: 5, y: 5), PixelPoint(x: 14, y: 14))
        engine.colours.background = PaintColour(hex: "0000FF")!
        engine.deleteSelection()

        #expect(engine.canvas.pixel(at: PixelPoint(x: 8, y: 8)) == PaintColour(hex: "0000FF")!.rgba8)
        #expect(engine.selection == nil)
    }
}

@Suite("Pixelate redaction")
struct PixelateTests {

    /// Fine detail that must not survive redaction.
    private func detailedEngine() -> PaintEngine {
        let engine = PaintEngine(width: 60, height: 60)
        engine.settings.tool = .pencil
        engine.colours.foreground = .black
        for y in stride(from: 0, to: 60, by: 2) {
            engine.beginStroke(at: PixelPoint(x: 0, y: y))
            engine.endStroke(at: PixelPoint(x: 59, y: y))
        }
        return engine
    }

    @Test("Pixelating destroys the detail in its region")
    func detailIsDestroyed() {
        let engine = detailedEngine()
        engine.settings.tool = .pixelate
        engine.settings.pixelateBlockSize = 10
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.endStroke(at: PixelPoint(x: 39, y: 39))

        // Inside a block every pixel is now identical — the stripes are gone.
        let sample = engine.canvas.pixel(at: PixelPoint(x: 12, y: 12))
        let block = (10..<20).flatMap { y in
            (10..<20).map { x in engine.canvas.pixel(at: PixelPoint(x: x, y: y)) }
        }
        #expect(block.allSatisfy { $0 == sample }, "the block still carries detail")
    }

    @Test("Pixelating leaves everything outside the region untouched")
    func outsideIsUntouched() {
        let engine = detailedEngine()
        let before = engine.canvas
        engine.settings.tool = .pixelate
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.endStroke(at: PixelPoint(x: 39, y: 39))

        #expect(engine.canvas.pixel(at: PixelPoint(x: 50, y: 50)) == before.pixel(at: PixelPoint(x: 50, y: 50)))
        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 5)) == before.pixel(at: PixelPoint(x: 5, y: 5)))
    }

    @Test("Pixelate previews live without accumulating")
    func previewDoesNotAccumulate() {
        let engine = detailedEngine()
        engine.settings.tool = .pixelate
        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        engine.continueStroke(to: PixelPoint(x: 55, y: 55))
        engine.continueStroke(to: PixelPoint(x: 20, y: 20))
        engine.endStroke()

        // The abandoned large preview must leave nothing behind.
        let reference = detailedEngine().canvas
        #expect(engine.canvas.pixel(at: PixelPoint(x: 40, y: 40)) == reference.pixel(at: PixelPoint(x: 40, y: 40)))
    }

    @Test("Pixelate undoes as one step")
    func undoesAsOneStep() {
        let engine = detailedEngine()
        let before = engine.canvas
        engine.settings.tool = .pixelate
        engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        engine.endStroke(at: PixelPoint(x: 39, y: 39))

        engine.undo()
        #expect(engine.canvas == before)
    }
}

/// The airbrush, which is now the brush's spray tip rather than its own tool.
@Suite("Spray tip")
struct AirbrushTests {

    private func sprayed(density: Double = 0.5, size: Int = 20) -> PaintEngine {
        let engine = PaintEngine(canvas: Bitmap(width: 80, height: 80, fill: .white))
        engine.settings.tool = .brush
        engine.settings.brushShape = .spray
        engine.settings.brushSize = size
        engine.settings.sprayDensity = density
        engine.colours.foreground = .black
        return engine
    }

    @Test("Spray lands inside the nib and nowhere else")
    func sprayStaysInsideItsFootprint() {
        let engine = sprayed()
        engine.beginStroke(at: PixelPoint(x: 40, y: 40))
        engine.endStroke()

        var marked = 0
        for y in 0..<80 {
            for x in 0..<80 where engine.canvas.pixel(at: PixelPoint(x: x, y: y)) != .white {
                marked += 1
                // 20px nib centred at (40,40): nothing may land beyond its radius.
                #expect(abs(x - 40) <= 11 && abs(y - 40) <= 11, "stray dot at \(x), \(y)")
            }
        }
        #expect(marked > 0, "the spray tip laid down nothing at all")
    }

    @Test("Holding still keeps building coverage")
    func lingeringBuildsDensity() {
        // This is the whole feel of the tool: a stamp that lands the same every
        // time is a brush, not an airbrush.
        let engine = sprayed(density: 0.15)
        engine.beginStroke(at: PixelPoint(x: 40, y: 40))
        let afterFirst = engine.canvas.pixels.filter { $0 != RGBA8.white }.count

        for _ in 0..<12 { engine.continueStroke(to: PixelPoint(x: 40, y: 40)) }
        let afterLingering = engine.canvas.pixels.filter { $0 != RGBA8.white }.count
        engine.endStroke()

        #expect(afterLingering > afterFirst)
    }

    @Test("A spray is one undoable stroke")
    func sprayUndoesAsOneStroke() {
        let engine = sprayed()
        let before = engine.canvas
        engine.beginStroke(at: PixelPoint(x: 30, y: 30))
        engine.continueStroke(to: PixelPoint(x: 50, y: 50))
        engine.endStroke()

        // Named for the tip, not the tool, the way a rectangle undoes as
        // "Rectangle" rather than "Shape".
        #expect(engine.undoStack.undoActionName == "Spray")
        engine.undo()
        #expect(engine.canvas == before)
    }

    @Test("The rail no longer carries a separate airbrush button")
    func airbrushIsNotATool() {
        #expect(!ToolKind.allCases.map(\.rawValue).contains("airbrush"))
        // Still reachable, as a tip.
        #expect(Brush.Shape.allCases.contains(.spray))
    }

    @Test("Only the brush sprays, however the tip is set")
    func onlyTheBrushSprays() {
        // The eraser, highlighter and shape tools all borrow `brushShape` for
        // their diameter. None of them may inherit its spray behaviour, and none
        // may end up with a spray-masked nib either.
        for tool in ToolKind.allCases {
            var settings = ToolSettings(tool: tool, brushShape: .spray)
            settings.brushSize = 12
            #expect(settings.isSpraying == (tool == .brush), "\(tool) disagreed")
            if tool != .brush {
                #expect(settings.nib.shape != .spray, "\(tool) kept a spray nib")
            }
        }
    }

    @Test("The same seed sprays the same dots")
    func sprayIsReproducible() {
        // Randomness that cannot be reproduced cannot be tested, and a tool
        // nobody can test is a tool that silently rots.
        func run() -> Bitmap {
            let engine = sprayed()
            engine.beginStroke(at: PixelPoint(x: 40, y: 40))
            engine.endStroke()
            return engine.canvas
        }
        #expect(run() == run())
    }
}

@Suite("Curve, polygon and badges")
struct MultiStepShapeTests {

    private func shapeEngine(_ kind: ShapeKind) -> PaintEngine {
        let engine = PaintEngine(canvas: Bitmap(width: 100, height: 100, fill: .white))
        engine.settings.tool = .shape
        engine.settings.shapeKind = kind
        engine.settings.brushSize = 2
        engine.colours.foreground = .black
        return engine
    }

    @Test("A curve is a chord first, then a bend, then one undo step")
    func curveIsTwoSteps() {
        let engine = shapeEngine(.curve)
        let pristine = engine.canvas

        engine.beginStroke(at: PixelPoint(x: 10, y: 50))
        engine.endStroke(at: PixelPoint(x: 90, y: 50))
        // The chord is drawn but not yet committed — it is still a preview.
        #expect(engine.hasPendingShape)
        #expect(!engine.canUndo)
        let chord = engine.canvas

        engine.beginStroke(at: PixelPoint(x: 50, y: 20))
        engine.continueStroke(to: PixelPoint(x: 50, y: 20))
        engine.endStroke(at: PixelPoint(x: 50, y: 20))

        #expect(!engine.hasPendingShape)
        #expect(engine.undoStack.undoActionName == "Curve")
        #expect(engine.canvas != chord, "the bend changed nothing")
        // The curve now passes near the point it was dragged to.
        #expect(engine.canvas.pixel(at: PixelPoint(x: 50, y: 20))?.a == 255)

        engine.undo()
        #expect(engine.canvas == pristine, "undo left part of the curve behind")
    }

    @Test("Escape throws away a half-built curve")
    func curveCancels() {
        let engine = shapeEngine(.curve)
        let pristine = engine.canvas
        engine.beginStroke(at: PixelPoint(x: 10, y: 50))
        engine.endStroke(at: PixelPoint(x: 90, y: 50))

        engine.cancelStroke()
        #expect(engine.canvas == pristine)
        #expect(!engine.hasPendingShape)
        #expect(!engine.canUndo)
    }

    @Test("A polygon closes when the first corner is clicked again")
    func polygonClosesOnItsFirstCorner() {
        let engine = shapeEngine(.polygon)
        engine.settings.shapeStyle = .filled
        engine.colours.background = PaintColour(hex: "FF0000")!

        for corner in [PixelPoint(x: 20, y: 20), PixelPoint(x: 80, y: 20), PixelPoint(x: 50, y: 80)] {
            engine.beginStroke(at: corner)
            engine.endStroke(at: corner)
        }
        #expect(engine.pendingPolygonCorners == 3)

        engine.beginStroke(at: PixelPoint(x: 21, y: 21))
        engine.endStroke(at: PixelPoint(x: 21, y: 21))

        #expect(!engine.hasPendingShape)
        #expect(engine.undoStack.undoActionName == "Polygon")
        // With no outline, the loaded primary colour is the whole shape.
        #expect(engine.canvas.pixel(at: PixelPoint(x: 50, y: 40)) == RGBA8.black)
    }

    @Test("A stray click or two leaves no polygon behind")
    func polygonNeedsThreeCorners() {
        let engine = shapeEngine(.polygon)
        let pristine = engine.canvas
        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        engine.endStroke(at: PixelPoint(x: 20, y: 20))
        engine.closePolygon()

        #expect(engine.canvas == pristine)
        #expect(!engine.canUndo)
    }

    @Test("A small polygon on a large canvas is recorded and repainted at its own size")
    func smallPolygonCostsItsRect() {
        let engine = PaintEngine(canvas: Bitmap(width: 3000, height: 2000, fill: .white))
        engine.settings.tool = .shape
        engine.settings.shapeKind = .polygon
        engine.settings.brushSize = 2
        let pristine = engine.canvas

        for corner in [PixelPoint(x: 1000, y: 1000), PixelPoint(x: 1040, y: 1000), PixelPoint(x: 1020, y: 1040)] {
            engine.beginStroke(at: corner)
            engine.endStroke(at: corner)
        }
        let preview = engine.previewPolygon(to: PixelPoint(x: 1010, y: 1050))
        #expect(!preview.isEmpty && preview.area < 10_000, "a rubber-band move repainted \(preview)")
        engine.closePolygon()

        // Before and after patches of a ~50px box, not two 24 MB canvases.
        #expect(engine.undoStack.byteCount < 64 * 1024,
                "one small polygon retained \(engine.undoStack.byteCount) bytes of history")
        engine.undo()
        #expect(engine.canvas == pristine, "undo left part of the polygon behind")
    }

    @Test("Rubber-banding a polygon leaves nothing behind once it is closed")
    func polygonPreviewRollsBackCompletely() {
        let corners = [PixelPoint(x: 20, y: 20), PixelPoint(x: 80, y: 25), PixelPoint(x: 55, y: 85)]
        func draw(wandering: Bool) -> Bitmap {
            let engine = shapeEngine(.polygon)
            engine.settings.shapeStyle = .outlineAndFill
            engine.settings.brushSize = 4
            for (index, corner) in corners.enumerated() {
                engine.beginStroke(at: corner)
                engine.endStroke(at: corner)
                // Swing the loose edge right across the canvas and back.
                if wandering, index > 0 {
                    for step in 0..<40 {
                        engine.previewPolygon(to: PixelPoint(x: (step * 37) % 130 - 15, y: (step * 53) % 130 - 15))
                    }
                    engine.previewPolygon(to: corner)
                }
            }
            engine.closePolygon()
            return engine.canvas
        }
        #expect(draw(wandering: true) == draw(wandering: false))
    }

    /// The commands that write the canvas outside a gesture, each run while a
    /// shape is pending. Returns the rect the command reported, when it has one.
    private func runCommand(_ command: String, on engine: PaintEngine) -> PixelRect? {
        switch command {
        case "invert":
            return engine.invertColours()
        case "paste":
            let pasted = engine.paste(Bitmap(width: 16, height: 12, fill: PaintColour(hex: "3366FF")!.rgba8))
            return pasted.union(engine.commitFloating())
        case "trim":
            #expect(engine.trimBorders())
            return nil
        case "resize":
            engine.replaceCanvas(
                with: ImageTransform.resizedCanvas(engine.canvas, to: (140, 110)), actionName: "Resize"
            )
            return nil
        case "text":
            return engine.drawText("Hi", in: PixelRect(x: 4, y: 70, width: 30, height: 26),
                                   style: TextRenderer.Style(pointSize: 16))
        default:
            engine.settings.tool = .badge
            return engine.beginStroke(at: PixelPoint(x: 104, y: 14))
        }
    }

    @Test("A pending polygon or curve lands as its own undo step before a command writes the canvas",
          arguments: ["polygon", "curve"], ["invert", "paste", "trim", "resize", "text", "badge"])
    func pendingShapeLandsBeforeCommands(shape: String, command: String) {
        // A dark block off to one side, so a trim has a border to take away.
        var pristine = Bitmap(width: 120, height: 100, fill: .white)
        pristine.fill(PixelRect(x: 96, y: 60, width: 10, height: 10), with: .black)

        func pendingEngine() -> PaintEngine {
            let engine = PaintEngine(canvas: pristine)
            engine.settings.tool = .shape
            engine.settings.brushSize = 2
            if shape == "polygon" {
                engine.settings.shapeKind = .polygon
                for corner in [PixelPoint(x: 20, y: 20), PixelPoint(x: 70, y: 24), PixelPoint(x: 44, y: 66)] {
                    engine.beginStroke(at: corner)
                    engine.endStroke(at: corner)
                }
                engine.previewPolygon(to: PixelPoint(x: 30, y: 60))
            } else {
                engine.settings.shapeKind = .curve
                engine.beginStroke(at: PixelPoint(x: 15, y: 40))
                engine.endStroke(at: PixelPoint(x: 80, y: 45))
            }
            #expect(engine.hasPendingShape)
            return engine
        }

        // What landing the shape on its own records and reports.
        let alone = pendingEngine()
        let shapeRect = alone.commitPendingShape()
        let withShape = alone.canvas
        #expect(!shapeRect.isEmpty)

        let engine = pendingEngine()
        let reported = runCommand(command, on: engine)
        #expect(!engine.hasPendingShape, "\(command) left the \(shape) pending")
        if let reported {
            #expect(reported.union(shapeRect) == reported,
                    "\(command) reported \(reported), not the landed \(shape) at \(shapeRect)")
        }
        #expect(engine.undoStack.undoCount == 2, "\(command) recorded \(engine.undoStack.undoCount) steps")

        // Rubber-banding afterwards has nothing left to roll back.
        let afterCommand = engine.canvas
        engine.previewPolygon(to: PixelPoint(x: 5, y: 5))
        #expect(engine.canvas == afterCommand, "a preview after \(command) changed the canvas")

        engine.undo()
        #expect(engine.undoStack.undoActionName == (shape == "polygon" ? "Polygon" : "Curve"))
        #expect(engine.canvas == withShape, "undoing \(command) did not leave just the \(shape)")
        engine.undo()
        #expect(engine.canvas == pristine, "undoing the \(shape) after \(command) missed pixels")
    }

    /// One or two corners are a stray click, which landing drops rather than
    /// records. A command that reads the canvas has to land first, or it reads
    /// the stray's rubber band as artwork and keeps it.
    @Test("A stray polygon's rubber band never reaches a command that reads the canvas",
          arguments: ["trim", "crop", "background", "cut"])
    func strayPolygonIsDroppedBeforeReading(command: String) {
        var pristine = Bitmap(width: 120, height: 100, fill: .white)
        pristine.fill(PixelRect(x: 96, y: 60, width: 10, height: 10), with: .black)

        func prepared(stray: Bool) -> PaintEngine {
            let engine = PaintEngine(canvas: pristine)
            engine.settings.brushSize = 2
            // The marquee first: a select stroke would land a pending polygon.
            engine.settings.tool = .select
            engine.beginStroke(at: PixelPoint(x: 10, y: 10))
            engine.continueStroke(to: PixelPoint(x: 90, y: 90))
            engine.endStroke(at: PixelPoint(x: 90, y: 90))
            engine.settings.tool = .shape
            engine.settings.shapeKind = .polygon
            if stray {
                for corner in [PixelPoint(x: 20, y: 20), PixelPoint(x: 70, y: 24)] {
                    engine.beginStroke(at: corner)
                    engine.endStroke(at: corner)
                }
                engine.previewPolygon(to: PixelPoint(x: 44, y: 66))
                #expect(engine.hasPendingShape)
                #expect(engine.canvas != pristine, "the stray drew no rubber band to leak")
            }
            return engine
        }
        func run(_ engine: PaintEngine) {
            switch command {
            case "trim": _ = engine.trimBorders()
            case "crop": _ = engine.cropToSelection()
            case "background": _ = engine.removeBackground()
            default:
                _ = engine.cutSelection()
                _ = engine.commitFloating()
            }
        }

        let clean = prepared(stray: false)
        run(clean)
        let strayed = prepared(stray: true)
        run(strayed)
        #expect(!strayed.hasPendingShape)
        #expect(strayed.canvas == clean.canvas, "\(command) kept the stray's rubber band")
        #expect(strayed.undoStack.undoCount == clean.undoStack.undoCount)
    }

    @Test("A reset drops a pending shape instead of painting it over the new canvas",
          arguments: ["polygon", "curve"])
    func resetDropsPendingShape(shape: String) {
        let engine = shapeEngine(shape == "polygon" ? .polygon : .curve)
        if shape == "polygon" {
            for corner in [PixelPoint(x: 20, y: 20), PixelPoint(x: 80, y: 25), PixelPoint(x: 50, y: 80)] {
                engine.beginStroke(at: corner)
                engine.endStroke(at: corner)
            }
        } else {
            engine.beginStroke(at: PixelPoint(x: 10, y: 50))
            engine.endStroke(at: PixelPoint(x: 90, y: 50))
        }
        #expect(engine.hasPendingShape)

        let reverted = Bitmap(width: 100, height: 100, fill: PaintColour(hex: "FFE24D")!.rgba8)
        engine.reset(to: reverted)
        #expect(!engine.hasPendingShape)
        #expect(engine.previewPolygon(to: PixelPoint(x: 40, y: 40)).isEmpty)
        #expect(engine.commitPendingShape().isEmpty)
        #expect(engine.canvas == reverted)
        #expect(!engine.canUndo)
    }

    @Test("Badges number themselves, and keep counting")
    func badgesCountUp() {
        let engine = PaintEngine(canvas: Bitmap(width: 200, height: 100, fill: .white))
        engine.settings.tool = .badge
        engine.settings.brushSize = 10
        engine.colours.foreground = PaintColour(hex: "FF3B30")!

        #expect(engine.nextBadgeNumber == 1)
        engine.beginStroke(at: PixelPoint(x: 40, y: 50))
        #expect(engine.nextBadgeNumber == 2)
        engine.beginStroke(at: PixelPoint(x: 120, y: 50))
        #expect(engine.nextBadgeNumber == 3)

        // Each badge is its own undo step, named for what it dropped.
        #expect(engine.undoStack.undoActionName == "Badge 2")

        // A disc in the loaded colour, with a numeral in the contrasting one
        // painted inside it.
        let disc = PaintColour(hex: "FF3B30")!.rgba8
        let inside = (35..<45).flatMap { y in
            (35..<45).map { x in engine.canvas.pixel(at: PixelPoint(x: x, y: y)) }
        }
        #expect(inside.contains(disc), "no badge disc was drawn")
        #expect(inside.contains { $0 != disc && $0 != .white }, "the number never landed")

        engine.resetBadgeNumbering()
        #expect(engine.nextBadgeNumber == 1)
    }

    /// Undoing a badge has to hand its number back.
    ///
    /// The counter used to live outside the undo record, so `⌘Z` put the pixels
    /// back and left the sequence advanced: the badge vanished from the canvas
    /// and the next stamp came out as 4 anyway. What you could see and what the
    /// tool was about to continue no longer matched.
    @Test("Undo and redo carry the badge counter with them")
    func badgeCounterFollowsUndo() {
        let engine = PaintEngine(canvas: Bitmap(width: 300, height: 100, fill: .white))
        engine.settings.tool = .badge
        engine.settings.brushSize = 10
        engine.colours.foreground = PaintColour(hex: "FF3B30")!

        for x in [40, 120, 200] { engine.beginStroke(at: PixelPoint(x: x, y: 50)) }
        #expect(engine.nextBadgeNumber == 4)

        engine.undo()
        #expect(engine.nextBadgeNumber == 3, "undo did not hand back the number it used")
        engine.undo()
        #expect(engine.nextBadgeNumber == 2)

        engine.redo()
        #expect(engine.nextBadgeNumber == 3, "redo did not re-consume the number")

        // And a badge dropped after undoing reuses the freed number rather than
        // skipping to 4.
        engine.undo()
        engine.beginStroke(at: PixelPoint(x: 260, y: 50))
        #expect(engine.undoStack.undoActionName == "Badge 2")
        #expect(engine.nextBadgeNumber == 3)
    }

    @Test("Undoing a non-badge edit leaves the counter alone")
    func unrelatedUndoDoesNotDisturbTheCounter() {
        let engine = PaintEngine(canvas: Bitmap(width: 200, height: 100, fill: .white))
        engine.settings.tool = .badge
        engine.settings.brushSize = 10
        engine.beginStroke(at: PixelPoint(x: 40, y: 50))
        #expect(engine.nextBadgeNumber == 2)

        engine.settings.tool = .brush
        engine.beginStroke(at: PixelPoint(x: 150, y: 20))
        engine.continueStroke(to: PixelPoint(x: 180, y: 40))
        engine.endStroke()
        engine.undo()

        #expect(engine.nextBadgeNumber == 2, "a brush undo moved the badge counter")
    }

    @Test("Every drawn shape marks its own box and no more")
    func shapesStayInsideTheirBox() throws {
        for kind in ShapeKind.allCases where !kind.isMultiStep {
            let engine = shapeEngine(kind)
            engine.settings.shapeStyle = .outlineAndFill
            engine.beginStroke(at: PixelPoint(x: 20, y: 20))
            engine.endStroke(at: PixelPoint(x: 80, y: 80))

            let marked = (0..<100).flatMap { y in
                (0..<100).compactMap { x in
                    engine.canvas.pixel(at: PixelPoint(x: x, y: y)) == .white
                        ? nil : PixelPoint(x: x, y: y)
                }
            }
            #expect(!marked.isEmpty, "\(kind.displayName) drew nothing")
            // A couple of pixels of slack for the stroke's own width.
            for point in marked {
                #expect(
                    point.x >= 16 && point.x <= 84 && point.y >= 16 && point.y <= 84,
                    "\(kind.displayName) painted outside its box at \(point.x), \(point.y)"
                )
            }
        }
    }
}

@Suite("Highlighter colour")
struct HighlighterColourTests {

    /// The tool used to take the colour pair, which meant a fresh document's
    /// highlighter was translucent black. This is the check that it no longer
    /// follows the pen.
    @Test("The highlighter keeps its own colour when the pen changes")
    func highlighterDoesNotFollowTheForeground() {
        let engine = PaintEngine(width: 40, height: 20)
        engine.colours.foreground = .black
        engine.settings.tool = .highlighter
        engine.settings.brushSize = 12

        engine.beginStroke(at: PixelPoint(x: 5, y: 10))
        engine.endStroke(at: PixelPoint(x: 35, y: 10))

        let marked = try! #require(engine.canvas.pixel(at: PixelPoint(x: 20, y: 10)))
        // Yellow over white: red and green stay high, blue is pulled down. A
        // highlighter that had followed the black pen would darken all three
        // about equally.
        #expect(marked.r > 200, "expected a yellow wash, got r=\(marked.r) g=\(marked.g) b=\(marked.b)")
        #expect(marked.g > 200)
        #expect(marked.b < marked.r - 30, "no yellow cast — the highlighter followed the pen")
    }

    @Test("Clearing the tool colour restores following the pair")
    func nilColourFollowsThePair() {
        let engine = PaintEngine(width: 40, height: 20)
        engine.settings.tool = .highlighter
        engine.settings.brushSize = 12
        engine.settings.highlighterColour = nil
        engine.colours.foreground = PaintColour(hex: "FF0000")!

        engine.beginStroke(at: PixelPoint(x: 5, y: 10))
        engine.endStroke(at: PixelPoint(x: 35, y: 10))

        let marked = try! #require(engine.canvas.pixel(at: PixelPoint(x: 20, y: 10)))
        #expect(marked.r > marked.g + 30 && marked.r > marked.b + 30,
                "expected a red wash from the pair, got r=\(marked.r) g=\(marked.g) b=\(marked.b)")
    }
}

@Suite("Instant Alpha selections can be moved")
struct InstantAlphaDragTests {

    /// Sets up a red square on white and selects it with Instant Alpha.
    private func engineWithSelection() -> PaintEngine {
        var canvas = Bitmap(width: 60, height: 60, fill: .white)
        canvas.fill(PixelRect(x: 10, y: 10, width: 20, height: 20), with: RGBA8(r: 255, g: 0, b: 0))
        let engine = PaintEngine(canvas: canvas)
        engine.settings.tool = .select
        engine.settings.selectionKind = .instantAlpha
        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        _ = engine.endStroke(at: PixelPoint(x: 20, y: 20))
        return engine
    }

    /// The reported bug: after Instant Alpha you could not move what you had
    /// just selected, because a press inside the marquee made a *new* selection
    /// instead of lifting it.
    @Test("Dragging inside the marquee lifts it and moves it")
    func dragMovesTheSelection() {
        let engine = engineWithSelection()
        #expect(engine.selection != nil, "Instant Alpha produced no selection")

        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        _ = engine.continueStroke(to: PixelPoint(x: 40, y: 35))
        _ = engine.endStroke(at: PixelPoint(x: 40, y: 35))

        // The region is now floating content that has moved, not a fresh
        // selection sitting where the old one was.
        #expect(engine.canvas.pixel(at: PixelPoint(x: 20, y: 20)) == .white,
                "the region was never lifted from where it started")
    }

    /// The behaviour the old exclusion existed to protect: Instant Alpha's
    /// marquee is usually a background covering most of the canvas, so a click
    /// inside it still has to be able to select something else.
    @Test("Clicking without moving still re-selects at that point")
    func clickStillReselects() {
        let engine = engineWithSelection()
        let before = engine.canvas

        engine.beginStroke(at: PixelPoint(x: 22, y: 22))
        _ = engine.endStroke(at: PixelPoint(x: 22, y: 22))

        #expect(engine.canvas.pixels == before.pixels,
                "a click lifted the selection instead of re-selecting")
        #expect(engine.selection != nil)
    }

    @Test("A press inside the marquee that never moves leaves the canvas alone")
    func pendingPressIsInert() {
        let engine = engineWithSelection()
        let before = engine.canvas

        engine.beginStroke(at: PixelPoint(x: 20, y: 20))
        // Inside the slop — not a drag.
        _ = engine.continueStroke(to: PixelPoint(x: 21, y: 21))

        #expect(engine.canvas.pixels == before.pixels, "a jitter lifted the selection")
    }
}

@Suite("Snap to grid")
struct SnapGridTests {

    @Test("A marquee starts and ends on the grid")
    func marqueeSnaps() {
        let engine = PaintEngine(width: 200, height: 200)
        engine.settings.snapGrid = 16
        engine.settings.tool = .select

        engine.beginStroke(at: PixelPoint(x: 21, y: 27))   // -> 16, 32
        _ = engine.endStroke(at: PixelPoint(x: 105, y: 89)) // -> 112, 96

        let bounds = engine.selection?.bounds
        #expect(bounds?.minX == 16 && bounds?.minY == 32, "origin did not snap: \(String(describing: bounds))")
        #expect(bounds?.width == 96 && bounds?.height == 64, "size did not snap: \(String(describing: bounds))")
    }

    /// The whole reason snapping exists: two shapes drawn a minute apart line
    /// up without anyone measuring.
    @Test("Two rectangles drawn by hand share an edge")
    func twoShapesAlign() {
        let engine = PaintEngine(width: 300, height: 300)
        engine.settings.snapGrid = 32
        engine.settings.tool = .select

        engine.beginStroke(at: PixelPoint(x: 30, y: 30))
        _ = engine.endStroke(at: PixelPoint(x: 130, y: 130))
        let first = engine.selection?.bounds

        engine.beginStroke(at: PixelPoint(x: 35, y: 132))   // a hand-drag, off by a few
        _ = engine.endStroke(at: PixelPoint(x: 126, y: 220))
        let second = engine.selection?.bounds

        #expect(first?.minX == second?.minX, "left edges drifted apart")
        #expect(first?.maxY == second?.minY, "the second box did not start where the first ended")
    }

    /// Snapping a brush stroke would not be freehand. This is the guard that
    /// says the grid never reaches the drawing tools.
    @Test("Freehand ignores the grid entirely")
    func freehandNeverSnaps() {
        let engine = PaintEngine(width: 100, height: 100)
        engine.settings.snapGrid = 32
        engine.settings.tool = .pencil
        engine.colours.foreground = .black

        engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        _ = engine.endStroke(at: PixelPoint(x: 5, y: 5))

        #expect(engine.canvas.pixel(at: PixelPoint(x: 5, y: 5)) == .black,
                "the pencil mark moved to the grid")
    }

    @Test("Off by default, and zero means off")
    func offByDefault() {
        let engine = PaintEngine(width: 100, height: 100)
        #expect(engine.settings.snapGrid == 0)

        engine.settings.tool = .select
        engine.beginStroke(at: PixelPoint(x: 7, y: 9))
        _ = engine.endStroke(at: PixelPoint(x: 53, y: 61))
        #expect(engine.selection?.bounds.minX == 7, "a zero grid still moved the marquee")
    }

    @Test("Snapping near an edge stays on the canvas")
    func clampsToCanvas() {
        let engine = PaintEngine(width: 100, height: 100)
        engine.settings.snapGrid = 64
        engine.settings.tool = .select

        engine.beginStroke(at: PixelPoint(x: 95, y: 95))    // nearest 64-multiple is 128
        _ = engine.endStroke(at: PixelPoint(x: 99, y: 99))

        let bounds = engine.selection?.bounds
        #expect((bounds?.maxX ?? 0) <= 100 && (bounds?.maxY ?? 0) <= 100,
                "snapped off the canvas: \(String(describing: bounds))")
    }
}

@Suite("Spotlight")
struct SpotlightTests {
    /// A flat canvas so any change is the spotlight and nothing else.
    private func canvas(_ size: Int = 200) -> Bitmap {
        Bitmap(width: size, height: size, fill: RGBA8(r: 200, g: 200, b: 200))
    }

    @Test("The lit region keeps its colour and everything else darkens")
    func spotlightDimsOnlyTheOutside() {
        var image = canvas()
        let before = image.pixel(at: PixelPoint(x: 100, y: 100))
        Raster.spotlight(PixelRect(x: 60, y: 60, width: 80, height: 80), into: &image)

        #expect(image.pixel(at: PixelPoint(x: 100, y: 100)) == before, "the middle of the lit region changed")
        let outside = image.pixel(at: PixelPoint(x: 10, y: 10))!
        #expect(outside.r < before!.r, "the outside did not darken")
        #expect(outside.r > 0, "the outside went black rather than dim")
    }

    @Test("Dimming leaves transparency alone")
    func spotlightKeepsTransparency() {
        // Compositing black over the outside would fill the checkerboard on anything
        // whose background had already been removed.
        var image = Bitmap(width: 100, height: 100, fill: .clear)
        Raster.fillRect(PixelRect(x: 40, y: 40, width: 20, height: 20),
                        colour: RGBA8(r: 200, g: 30, b: 30), into: &image)
        Raster.spotlight(PixelRect(x: 45, y: 45, width: 10, height: 10), into: &image)

        #expect(image.pixel(at: PixelPoint(x: 5, y: 5))?.a == 0, "a transparent pixel gained alpha")
        let dimmed = image.pixel(at: PixelPoint(x: 41, y: 41))!
        #expect(dimmed.a == 255, "an opaque pixel lost alpha")
        #expect(dimmed.r < 200, "the opaque outside did not darken")
    }

    @Test("A click, which is what the engine actually produces, changes nothing")
    func spotlightDeclinesAClick() {
        // `PixelRect(corners:)` is inclusive, so a click without a drag is 1x1 and not
        // empty. The first version of this test passed `width: 0`, an input the engine
        // cannot make, so it passed while a real click dimmed the whole image and left
        // one pixel lit.
        var image = canvas()
        let before = image
        let click = PixelRect(corners: PixelPoint(x: 10, y: 10), PixelPoint(x: 10, y: 10))
        #expect(click.width == 1 && click.height == 1, "a click is 1x1, not empty")

        let dirty = Raster.spotlight(click, into: &image)
        #expect(dirty.isEmpty)
        #expect(image == before, "a click dimmed the image")

        // A drag too small to be a spotlight is the same case.
        var tiny = canvas()
        _ = Raster.spotlight(PixelRect(x: 10, y: 10, width: 5, height: 40), into: &tiny)
        #expect(tiny == canvas(), "a 5px-wide drag dimmed the image")
    }

    @Test("The middle of every edge stays lit, even at the largest radius")
    func spotlightKeepsItsEdgesLit() {
        // With the radius at exactly half the shorter side the two corner zones meet,
        // every pixel counts as a corner, and each edge midpoint falls outside the arc.
        // The rounded rectangle becomes a lens. Only the centre pixel survived, which
        // is the one pixel the original clamp test happened to sample.
        var image = canvas()
        let lit = PixelRect(x: 90, y: 90, width: 20, height: 20)
        Raster.spotlight(lit, radius: 500, into: &image)

        #expect(image.pixel(at: PixelPoint(x: 99, y: 90))!.r == 200, "the top edge midpoint went dark")
        #expect(image.pixel(at: PixelPoint(x: 99, y: 109))!.r == 200, "the bottom edge midpoint went dark")
        #expect(image.pixel(at: PixelPoint(x: 90, y: 99))!.r == 200, "the left edge midpoint went dark")
        #expect(image.pixel(at: PixelPoint(x: 109, y: 99))!.r == 200, "the right edge midpoint went dark")
    }

    @Test("Rounding is symmetric, so opposite corners are cut the same")
    func spotlightRoundsSymmetrically() {
        var image = canvas()
        let lit = PixelRect(x: 50, y: 50, width: 100, height: 100)
        Raster.spotlight(lit, radius: 20, into: &image)
        let topLeft = image.pixel(at: PixelPoint(x: 50, y: 50))!.r
        let topRight = image.pixel(at: PixelPoint(x: 149, y: 50))!.r
        let bottomLeft = image.pixel(at: PixelPoint(x: 50, y: 149))!.r
        let bottomRight = image.pixel(at: PixelPoint(x: 149, y: 149))!.r
        #expect(topLeft == topRight, "left and right corners differ")
        #expect(topLeft == bottomLeft, "top and bottom corners differ")
        #expect(topLeft == bottomRight, "opposite corners differ")
        #expect(topLeft < 200, "the corners were not cut at all")
    }

    @Test("Corners are rounded, so it reads as a spotlight and not a cut-out")
    func spotlightRoundsItsCorners() {
        var image = canvas()
        let lit = PixelRect(x: 50, y: 50, width: 100, height: 100)
        Raster.spotlight(lit, radius: 20, into: &image)
        // The very corner of the lit rectangle falls outside a 20px radius.
        #expect(image.pixel(at: PixelPoint(x: 51, y: 51))!.r < 200, "the corner was left lit")
        // A point the same distance in along one edge is inside it.
        #expect(image.pixel(at: PixelPoint(x: 100, y: 51))!.r == 200, "the top edge was dimmed")
    }

    @Test("Dragging it is one undoable step named after the tool")
    func spotlightIsOneUndoableStep() {
        var settings = ToolSettings()
        settings.tool = .spotlight
        let engine = PaintEngine(canvas: canvas(), settings: settings)
        let before = engine.canvas

        engine.beginStroke(at: PixelPoint(x: 40, y: 40), button: .primary)
        _ = engine.continueStroke(to: PixelPoint(x: 160, y: 160))
        _ = engine.endStroke(at: PixelPoint(x: 160, y: 160))

        #expect(engine.canvas != before, "the drag did nothing")
        #expect(engine.canUndo)
        _ = engine.undo()
        #expect(engine.canvas == before, "undo did not restore the image")
    }
}

@Suite("Combining selections")
struct SelectionCombineTests {

    @Test("Disjoint areas preserve the gap, and a solid remainder drops the mask")
    func regionArithmetic() throws {
        let a = Selection(bounds: PixelRect(x: 2, y: 2, width: 5, height: 4))
        let b = Selection(bounds: PixelRect(x: 10, y: 3, width: 4, height: 3))
        let both = try #require(a.union(b))
        #expect(both.bounds == a.bounds.union(b.bounds) && !both.isRectangular)
        #expect(!both.contains(PixelPoint(x: 9, y: 4)))
        #expect(a.intersection(b) == nil && a.subtracting(a) == nil)
        #expect(a.subtracting(b) == a && both.subtracting(b) == a)
        #expect(both.intersection(b) == b)
        let corner = Selection(bounds: PixelRect(x: 1, y: 1, width: 3, height: 3))
        let result = try #require(a.subtracting(corner))
        #expect(result.bounds == a.bounds && !result.isRectangular)
        #expect(!result.contains(PixelPoint(x: 2, y: 2)))
    }

    @Test("Combining masks respects partial coverage and offset rows")
    func partialCoverage() {
        let a = Selection(bounds: PixelRect(x: 4, y: 7, width: 2, height: 2), mask: [110, 100, 200, 70])
        let b = Selection(bounds: PixelRect(x: 5, y: 7, width: 2, height: 2), mask: [40, 60, 120, 50])
        #expect(a.union(b)?.mask == [110, 100, 60, 200, 120, 50])
        #expect(a.intersection(b)?.mask == [40, 70])
        #expect(a.subtracting(b)?.mask == [110, 60, 200, 0])
    }

    @Test("A lasso or ellipse can start inside the marquee without lifting its pixels",
          arguments: [SelectionKind.ellipse, .lasso])
    func subtractInside(kind: SelectionKind) throws {
        let engine = PaintEngine(width: 80, height: 60)
        engine.settings.tool = .select
        engine.settings.selectionKind = kind
        engine.selectAll()
        let original = engine.selection
        for cancel in [true, false] {
            engine.beginStroke(at: PixelPoint(x: 20, y: 20), selectionOperation: .subtract)
            engine.continueStroke(to: PixelPoint(x: 40, y: 20))
            engine.continueStroke(to: PixelPoint(x: 40, y: 40))
            #expect(engine.selectionBase == original)
            if cancel {
                engine.cancelStroke()
                #expect(engine.selection == original)
            } else {
                engine.endStroke(at: PixelPoint(x: 40, y: 40))
            }
        }
        let result = try #require(engine.selection)
        #expect(result.contains(.zero) && !result.contains(PixelPoint(x: 34, y: 26)))
        #expect(result.contains(PixelPoint(x: 20, y: 39)))
        #expect(engine.floating == nil && !engine.canUndo && engine.lassoPath.isEmpty)
        #expect(engine.selectionBase == nil)
    }

    /// The combiner as it was before it went row-wise: asks `contains` of both
    /// selections at every pixel of the result's bounds. Kept as the reference
    /// the row-wise version has to match exactly.
    private func perPixelCombine(_ current: Selection?, _ incoming: Selection?, add: Bool) -> Selection? {
        guard let current else { return add ? incoming : nil }
        let bounds = add ? (incoming.map { current.bounds.union($0.bounds) } ?? current.bounds) : current.bounds
        var mask = [UInt8](repeating: 0, count: bounds.area)
        for y in bounds.minY..<bounds.maxY {
            for x in bounds.minX..<bounds.maxX {
                let point = PixelPoint(x: x, y: y)
                let wasSelected = current.contains(point)
                let isIncoming = incoming?.contains(point) == true
                if add ? (wasSelected || isIncoming) : (wasSelected && !isIncoming) {
                    mask[(y - bounds.minY) * bounds.width + (x - bounds.minX)] = 255
                }
            }
        }
        guard mask.contains(255) else { return nil }
        return Selection(bounds: bounds, mask: mask).tightened()
    }

    /// Remove Background with every corner flooded and combined per pixel.
    private func referenceRemoveBackground(_ canvas: Bitmap, tolerance: Int = 24) -> Bitmap? {
        let corners = [
            PixelPoint(x: 0, y: 0), PixelPoint(x: canvas.width - 1, y: 0),
            PixelPoint(x: 0, y: canvas.height - 1), PixelPoint(x: canvas.width - 1, y: canvas.height - 1),
        ]
        var page: Selection?
        for corner in corners {
            page = perPixelCombine(
                page, Raster.floodSelection(from: corner, tolerance: tolerance, in: canvas), add: true
            )
        }
        guard let page, !page.isEmpty else { return nil }
        let covered = page.mask?.count { $0 > 0 } ?? page.bounds.area
        guard canvas.count - covered >= max(64, canvas.count / 4000) else { return nil }
        var clearsSomething = false
        for y in page.bounds.minY..<page.bounds.maxY {
            for x in page.bounds.minX..<page.bounds.maxX {
                let point = PixelPoint(x: x, y: y)
                if page.contains(point), (canvas.pixel(at: point)?.a ?? 0) > 0 { clearsSomething = true }
            }
        }
        guard clearsSomething else { return nil }
        var out = canvas
        out.fill(page, with: .clear)
        return out
    }

    private static let palette = [
        RGBA8.white, RGBA8(r: 240, g: 240, b: 240), RGBA8(r: 222, g: 222, b: 222),
        RGBA8(r: 200, g: 40, b: 40), RGBA8(r: 180, g: 60, b: 50), .black, .clear,
    ]

    private func randomCanvas(_ generator: inout SprayRandom, width: Int, height: Int) -> Bitmap {
        let palette = Self.palette
        var canvas = Bitmap(width: width, height: height, fill: palette[Int(generator.next() % 3)])
        for _ in 0..<8 {
            canvas.fill(
                PixelRect(
                    x: Int(generator.next() % UInt64(width)) - 4, y: Int(generator.next() % UInt64(height)) - 4,
                    width: Int(generator.next() % 20) + 1, height: Int(generator.next() % 16) + 1
                ),
                with: palette[Int(generator.next() % UInt64(palette.count))]
            )
        }
        return canvas
    }

    @Test("Shift- and Option-clicking Instant Alpha combine exactly as the per-pixel combiner did")
    func rowWiseCombineMatchesPerPixel() {
        var generator = SprayRandom(seed: 0xC0_4B1E)
        func point(_ canvas: Bitmap) -> PixelPoint {
            PixelPoint(x: Int(generator.next() % UInt64(canvas.width)), y: Int(generator.next() % UInt64(canvas.height)))
        }
        for index in 0..<240 {
            let canvas = randomCanvas(&generator, width: 48, height: 36)
            let engine = PaintEngine(canvas: canvas)
            engine.settings.tool = .select

            // Start from each kind of selection the combiner can be handed.
            switch index % 4 {
            case 0:
                engine.settings.selectionTolerance = 12
                engine.selectInstantAlpha(at: point(canvas))
            case 1:
                engine.settings.selectionKind = .ellipse
                let a = point(canvas), b = point(canvas)
                engine.beginStroke(at: a)
                engine.endStroke(at: b)
            case 2:
                engine.selectAll()
            default:
                engine.settings.selectionKind = .lasso
                engine.beginStroke(at: point(canvas))
                for _ in 0..<6 { engine.continueStroke(to: point(canvas)) }
                engine.endStroke(at: point(canvas))
            }

            let tolerance = [0, 12, 40][index % 3]
            let add = index % 2 == 0
            let seed = point(canvas)
            engine.settings.selectionTolerance = tolerance
            let expected = perPixelCombine(
                engine.selection, Raster.floodSelection(from: seed, tolerance: tolerance, in: canvas), add: add
            )
            engine.selectInstantAlpha(at: seed, operation: add ? .add : .subtract)
            #expect(engine.selection == expected, "case \(index), \(add ? "add" : "subtract") at \(seed)")
        }
    }

    @Test("Remove Background floods a repeated corner once and keys exactly the same page")
    func removeBackgroundMatchesEveryCornerFlooded() {
        var generator = SprayRandom(seed: 0xBAC6_40)
        var canvases: [Bitmap] = []

        // A flat page: all four corners are one colour in one region.
        var flat = Bitmap(width: 60, height: 40, fill: .white)
        flat.fill(PixelRect(x: 20, y: 12, width: 18, height: 14), with: RGBA8(r: 200, g: 30, b: 30))
        canvases.append(flat)

        // A corner inside the white corner's region, but of a nearby grey whose
        // own tolerance reaches a darker strip white's does not. It has to be
        // flooded in its own right.
        var graded = Bitmap(width: 60, height: 40, fill: .white)
        graded.fill(PixelRect(x: 30, y: 0, width: 30, height: 40), with: RGBA8(r: 235, g: 235, b: 235))
        graded.fill(PixelRect(x: 50, y: 10, width: 10, height: 20), with: RGBA8(r: 215, g: 215, b: 215))
        graded.fill(PixelRect(x: 10, y: 15, width: 10, height: 10), with: .black)
        canvases.append(graded)

        for _ in 0..<60 { canvases.append(randomCanvas(&generator, width: 40, height: 30)) }

        for (index, canvas) in canvases.enumerated() {
            let expected = referenceRemoveBackground(canvas)
            let engine = PaintEngine(canvas: canvas)
            #expect(engine.removeBackground() == (expected != nil), "canvas \(index)")
            if let expected {
                #expect(engine.canvas == expected, "canvas \(index) keyed different pixels")
            }
        }
        #expect(referenceRemoveBackground(graded)?.pixel(at: PixelPoint(x: 55, y: 20)) == .clear)
    }
}
