import AppKit
import Foundation
import PaintKit
import Testing
@testable import ItsPaint

/// The commands every Mac user expects to work on day one.
///
/// These are boring on purpose. Cut / copy / paste / undo / redo are the first
/// things anyone tries, and the first things they notice broken — so they get
/// real round-trip coverage through the actual pasteboard rather than an
/// assumption that the plumbing is fine.
@Suite("Essentials — clipboard and history", .serialized)
@MainActor
struct EssentialsTests {

    private func markedModel() -> EditorModel {
        let model = EditorModel(canvas: Bitmap(width: 120, height: 120, fill: .white))
        model.selectTool(.shape)
        model.shapeKind = .rectangle
        model.shapeStyle = .filled
        model.brushSize = 1
        model.foreground = PaintColour(hex: "FF0000")!
        _ = model.engine.beginStroke(at: PixelPoint(x: 19, y: 19))
        model.noteChange(model.engine.endStroke(at: PixelPoint(x: 61, y: 61)))
        model.foreground = .black
        return model
    }

    private func select(_ model: EditorModel, _ a: PixelPoint, _ b: PixelPoint) {
        model.selectTool(.select)
        _ = model.engine.beginStroke(at: a)
        _ = model.engine.endStroke(at: b)
    }

    @Test("Copy then paste round-trips through the real pasteboard")
    func copyPasteRoundTrip() throws {
        let red = PaintColour(hex: "FF0000")!.rgba8
        let model = markedModel()
        select(model, PixelPoint(x: 20, y: 20), PixelPoint(x: 50, y: 50))
        model.copySelection()

        // A different document must receive it — that is the point of a
        // clipboard, and an in-process shortcut would not prove it.
        let other = EditorModel(canvas: Bitmap(width: 200, height: 200, fill: .white))
        #expect(other.canPaste)
        other.paste()

        let floating = try #require(other.floating)
        #expect(floating.bitmap.pixels.contains(red))
        other.engine.commitFloating()
        #expect(other.canvas.pixels.contains(red))
    }

    @Test("Cut removes the pixels and puts them on the pasteboard")
    func cutRemovesAndCopies() throws {
        let red = PaintColour(hex: "FF0000")!.rgba8
        let model = markedModel()
        select(model, PixelPoint(x: 20, y: 20), PixelPoint(x: 50, y: 50))
        model.cutSelection()

        // Gone from the canvas...
        #expect(model.canvas.pixel(at: PixelPoint(x: 35, y: 35)) != red)
        // ...and available to paste.
        let other = EditorModel(canvas: Bitmap(width: 200, height: 200, fill: .white))
        other.paste()
        #expect(try #require(other.floating).bitmap.pixels.contains(red))
    }

    @Test("Cut is undoable")
    func cutUndoes() {
        let model = markedModel()
        let before = model.canvas
        select(model, PixelPoint(x: 20, y: 20), PixelPoint(x: 50, y: 50))
        model.cutSelection()
        #expect(model.canvas != before)

        model.undo()
        #expect(model.canvas == before)
    }

    /// The document mirrors engine edits into `NSUndoManager` through
    /// `onEditCommitted`, and each registered action replays one engine undo. So
    /// every recorded edit has to register exactly one action, including when
    /// the history budget is dropping the oldest entry per new one and the entry
    /// count stays flat.
    @Test("Every recorded edit registers one undo action while history trims")
    func everyEditRegistersOneAction() {
        let engine = PaintEngine(
            canvas: Bitmap(width: 64, height: 64, fill: .white), undoByteBudget: 1
        )
        let model = EditorModel(engine: engine)
        var registered = 0
        model.onEditCommitted = { _ in registered += 1 }

        for _ in 0..<3 { model.invertColours() }

        #expect(model.engine.undoStack.undoCount == 1, "the budget stopped trimming")
        #expect(registered == 3)
    }

    /// A command run with a polygon still open lands the polygon as its own
    /// edit first, so one call records two edits and must register two actions.
    /// Both fall in the same event's undo group, so one ⌘Z replays both engine
    /// steps and the two histories stay in step.
    @Test("A command that lands a pending polygon registers both edits")
    func landedShapeRegistersItsOwnAction() {
        let model = EditorModel(canvas: Bitmap(width: 120, height: 90, fill: .white))
        model.selectShape(.polygon)
        for corner in [PixelPoint(x: 10, y: 10), PixelPoint(x: 100, y: 15), PixelPoint(x: 60, y: 80)] {
            model.noteChange(model.engine.beginStroke(at: corner))
            model.noteChange(model.engine.endStroke(at: corner))
        }
        #expect(model.engine.hasPendingShape)

        var names: [String] = []
        model.onEditCommitted = { names.append($0) }
        model.invertColours()

        #expect(!model.engine.hasPendingShape)
        #expect(names.count == 2, "registered \(names)")
    }

    /// These commands compute the new bitmap in the model from `canvas`, so a
    /// stray one- or two-corner polygon has to be dropped before they read it.
    @Test("Flip does not keep a stray polygon's rubber band")
    func flipDropsStrayPolygon() {
        let model = EditorModel(canvas: Bitmap(width: 120, height: 90, fill: .white))
        let pristine = model.canvas
        model.selectShape(.polygon)
        for corner in [PixelPoint(x: 10, y: 10), PixelPoint(x: 100, y: 15)] {
            model.noteChange(model.engine.beginStroke(at: corner))
            model.noteChange(model.engine.endStroke(at: corner))
        }
        model.noteChange(model.engine.previewPolygon(to: PixelPoint(x: 60, y: 80)))
        #expect(model.canvas != pristine, "the stray drew no rubber band to leak")

        model.flipHorizontally()
        #expect(model.canvas == ImageTransform.flippedHorizontally(pristine))
    }

    /// Trim can decline after the shape has been landed, and a declined command
    /// reaches no `noteChange`, so the landing has to be reported before it.
    @Test("A declined trim still registers the polygon it landed")
    func declinedTrimRegistersLandedShape() throws {
        // No uniform border anywhere, so the trim declines.
        let pixels: [RGBA8] = (0..<(120 * 90)).map { (i: Int) -> RGBA8 in
            let r = UInt8(i % 251), g = UInt8(i % 241), b = UInt8(i % 239)
            return RGBA8(r: r, g: g, b: b)
        }
        let canvas = try #require(Bitmap(width: 120, height: 90, pixels: pixels))
        let model = EditorModel(canvas: canvas)
        model.selectShape(.polygon)
        for corner in [PixelPoint(x: 10, y: 10), PixelPoint(x: 100, y: 15), PixelPoint(x: 60, y: 80)] {
            model.noteChange(model.engine.beginStroke(at: corner))
            model.noteChange(model.engine.endStroke(at: corner))
        }
        var names: [String] = []
        model.onEditCommitted = { names.append($0) }

        model.trimBorders()

        #expect(!model.engine.hasPendingShape)
        #expect(names == ["Polygon"], "registered \(names)")
    }

    /// Every recorded edit gets an action, whichever route recorded it: a
    /// declined trim after a paste, and an Instant Alpha click that places a
    /// float while reporting only a selection change.
    @Test("A float placed by a declined trim or an Instant Alpha click is registered",
          arguments: ["trim", "instant alpha"])
    func placedFloatIsRegistered(route: String) throws {
        let pixels: [RGBA8] = (0..<(120 * 90)).map { (i: Int) -> RGBA8 in
            let r = UInt8(i % 251), g = UInt8(i % 241), b = UInt8(i % 239)
            return RGBA8(r: r, g: g, b: b)
        }
        let canvas = try #require(Bitmap(width: 120, height: 90, pixels: pixels))
        let model = EditorModel(canvas: canvas)
        model.noteChange(model.engine.paste(Bitmap(width: 20, height: 20, fill: .black)))
        #expect(model.floating != nil)
        let recordedBefore = model.engine.undoStack.recordedCount
        var names: [String] = []
        model.onEditCommitted = { names.append($0) }

        if route == "trim" {
            model.trimBorders()
        } else {
            model.selectionKind = .instantAlpha
            model.noteVisualChange(model.engine.beginStroke(at: PixelPoint(x: 100, y: 70)))
        }

        #expect(model.floating == nil, "the float was not placed")
        let recorded = model.engine.undoStack.recordedCount - recordedBefore
        #expect(recorded > 0)
        #expect(names.count == recorded, "\(recorded) edits, \(names.count) actions")
    }

    /// A transform still places the paste, but the page behind it stays put.
    @Test("Rotate keeps a paste that was still floating")
    func rotateKeepsFloatingPaste() {
        let model = EditorModel(canvas: Bitmap(width: 60, height: 40, fill: .white))
        model.noteChange(model.engine.paste(Bitmap(width: 10, height: 10, fill: .black)))
        #expect(model.floating != nil)

        model.rotate(.clockwise90)

        #expect(model.floating == nil)
        #expect(model.canvas.pixels.contains(.black), "the paste was dropped")
    }

    @Test("Rotate places just the paste in one named step")
    func rotatePasteOnly() {
        var page = Bitmap(width: 60, height: 40)
        page.setPixel(.black, at: .zero)
        let model = EditorModel(canvas: page)
        let paste = Bitmap(width: 10, height: 6, fill: .black)
        model.noteChange(model.engine.paste(paste))
        var names: [String] = []
        model.onEditCommitted = { names.append($0) }
        model.rotate(.clockwise90)
        var expected = page
        expected.fill(PixelRect(x: 27, y: 15, width: 6, height: 10), with: .black)
        #expect(model.canvas == expected)
        #expect(names == ["Rotate 90° right"])
        model.undo()
        #expect(model.canvas == page)
    }

    @Test("A selection too tall to turn stays selected and the page is unchanged")
    func oversizedTurn() {
        let model = EditorModel(canvas: Bitmap(width: 20, height: 60))
        select(model, .zero, PixelPoint(x: 2, y: 40))
        let original = model.selection
        model.rotate(.counterClockwise90)
        #expect(model.presentedError != nil && !model.canUndo)
        #expect(model.selection == original && model.canvasSize.height == 60)
    }

    @Test("Undo and redo walk the full history in both directions")
    func historyWalks() {
        let model = EditorModel(canvas: Bitmap(width: 80, height: 80, fill: .white))
        let pristine = model.canvas
        model.selectTool(.pencil)

        var snapshots: [Bitmap] = []
        for i in 0..<6 {
            _ = model.engine.beginStroke(at: PixelPoint(x: 5 + i * 10, y: 10))
            model.noteChange(model.engine.endStroke(at: PixelPoint(x: 5 + i * 10, y: 70)))
            snapshots.append(model.canvas)
        }

        for _ in 0..<6 { model.undo() }
        #expect(model.canvas == pristine)
        #expect(!model.canUndo)

        for index in 0..<6 {
            model.redo()
            #expect(model.canvas == snapshots[index], "redo \(index) diverged")
        }
        #expect(!model.canRedo)
    }

    @Test("Undo names the operation, so the Edit menu reads 'Undo Pencil'")
    func undoIsNamed() {
        let model = EditorModel(canvas: Bitmap(width: 40, height: 40))
        model.selectTool(.pencil)
        _ = model.engine.beginStroke(at: PixelPoint(x: 5, y: 5))
        model.noteChange(model.engine.endStroke())
        #expect(model.engine.undoStack.undoActionName == "Pencil")
    }

    @Test("Select all covers the canvas and deselect clears it")
    func selectAllAndDeselect() {
        let model = markedModel()
        model.selectAll()
        #expect(model.selectionBounds == model.canvas.bounds)

        model.deselect()
        #expect(model.selection == nil)
    }

    @Test("Copy and cut work from a lasso, through the pasteboard")
    func lassoClipboard() throws {
        // The freeform tools have to reach the clipboard like any other
        // selection — with the traced shape, not its bounding box.
        let model = markedModel()
        model.selectTool(.select)
        model.selectionKind = .lasso
        _ = model.engine.beginStroke(at: PixelPoint(x: 25, y: 25))
        _ = model.engine.continueStroke(to: PixelPoint(x: 58, y: 25))
        _ = model.engine.continueStroke(to: PixelPoint(x: 58, y: 58))
        model.noteChange(model.engine.endStroke(at: PixelPoint(x: 25, y: 25)))
        #expect(model.selection?.isRectangular == false)

        model.copySelection()
        let other = EditorModel(canvas: Bitmap(width: 200, height: 200, fill: .white))
        other.paste()
        let floating = try #require(other.floating)
        // Outside the traced triangle stays transparent through the round trip.
        #expect(try #require(floating.bitmap.pixel(at: PixelPoint(x: 2, y: 30))).a == 0)
    }

    @Test("Escape clears a lasso selection")
    func escapeClearsLasso() throws {
        let model = markedModel()
        model.selectTool(.select)
        model.selectionKind = .lasso
        _ = model.engine.beginStroke(at: PixelPoint(x: 25, y: 25))
        _ = model.engine.continueStroke(to: PixelPoint(x: 58, y: 25))
        _ = model.engine.continueStroke(to: PixelPoint(x: 58, y: 58))
        // Reported, the way `CanvasNSView` reports it. `hasSelection` is a
        // mirror of the engine rather than a passthrough — the engine is
        // deliberately not observable — so a stroke nobody reports leaves the
        // flag, and the selection bar with it, exactly where they were.
        model.noteVisualChange(model.engine.endStroke(at: PixelPoint(x: 25, y: 25)))
        #expect(model.hasSelection)

        // Through the real key handler, not `deselect()` — the binding is the
        // thing under test, and a test that skips it passes with Escape unbound.
        let view = CanvasNSView()
        view.model = model
        view.keyDown(with: try #require(escapeKey()))
        #expect(!model.hasSelection)
    }

    /// A synthetic Escape, for driving the canvas's own key handling.
    private func escapeKey() -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        )
    }

    @Test("Delete clears the selection without touching the rest")
    func deleteSelection() {
        let red = PaintColour(hex: "FF0000")!.rgba8
        let model = markedModel()
        select(model, PixelPoint(x: 20, y: 20), PixelPoint(x: 40, y: 40))
        model.deleteSelection()

        #expect(model.canvas.pixel(at: PixelPoint(x: 30, y: 30)) != red)
        // Outside the marquee the block survives.
        #expect(model.canvas.pixel(at: PixelPoint(x: 55, y: 55)) == red)
    }

    /// The actions bar reads `hasFloatingContent`, and the engine it asks is not
    /// observable — so this checks the mirror, not the engine. Placing and then
    /// undoing past the placement is the case that used to leave the bar up with
    /// nothing to place.
    @Test("The floating flag follows the content through place, undo and redo")
    func floatingFlagFollowsHistory() {
        let model = markedModel()
        select(model, PixelPoint(x: 20, y: 20), PixelPoint(x: 50, y: 50))
        #expect(!model.hasFloatingContent)

        model.copySelection()
        model.paste()
        #expect(model.hasFloatingContent)

        // The value going false is not enough — the bar only goes away if
        // SwiftUI is *told*. A computed passthrough to the engine registers no
        // dependency here, which is the whole bug: correct answer, never asked
        // for again.
        // `onChange` is `@Sendable`, and it fires synchronously on whichever
        // thread mutated — here, this one.
        nonisolated(unsafe) var notified = false
        withObservationTracking { _ = model.hasFloatingContent } onChange: { notified = true }

        model.placeFloating()
        #expect(!model.hasFloatingContent)
        #expect(notified, "nothing invalidates the bar, so it stays up over nothing")

        // Undoing the placement, then the edit under it. Neither leaves anything
        // floating, so neither should leave the bar up.
        model.undo()
        #expect(!model.hasFloatingContent)
        model.undo()
        #expect(!model.hasFloatingContent)

        model.redo()
        #expect(!model.hasFloatingContent)
    }
}

@Suite("Essentials — shortcuts and tools")
struct ShortcutTests {

    @Test("Every tool shortcut is unique")
    func uniqueShortcuts() {
        let shortcuts = ToolKind.allCases.map(\.shortcut)
        #expect(Set(shortcuts).count == ToolKind.allCases.count)
    }

    @Test("No tool claims X — that belongs to swapping colours")
    func xIsReserved() {
        #expect(!ToolKind.allCases.map(\.shortcut).contains("x"))
    }

    @Test("Only marking tools show a brush footprint")
    func footprintScope() {
        // A ring around the fill bucket or the eyedropper would imply an area
        // those tools do not have.
        #expect(ToolKind.pencil.showsBrushPreview)
        #expect(ToolKind.brush.showsBrushPreview)
        #expect(!ToolKind.fill.showsBrushPreview)
        #expect(!ToolKind.eyedropper.showsBrushPreview)
        #expect(!ToolKind.select.showsBrushPreview)
    }

    @Test("The rail stays small enough to learn in minutes")
    func toolSetStaysSmall() {
        // The original's whole advantage was that you could master it in
        // minutes. The guard against feature creep undoing that is not "few
        // features" — it is few *rail buttons*: variations belong inside the
        // tool that owns them, the way fifteen shapes live inside one tool.
        #expect(ToolKind.allCases.count <= 14)
        #expect(ToolKind.groups.count == 3)
        #expect(ToolKind.groups.allSatisfy { $0.count <= 5 }, "a run got too long to scan")
    }
}

@Suite("Menu bar", .serialized)
@MainActor
struct MenuBarTests {

    /// The menu bar is the one part of a Mac app you cannot ship broken, and it
    /// is invisible to every other test — so it gets asserted structurally
    /// rather than eyeballed in a screenshot.
    @Test("Every top-level menu is present")
    func topLevelMenus() {
        let menu = MainMenuBuilder.build()
        let titles = menu.items.compactMap(\.submenu?.title)
        for expected in ["File", "Edit", "View", "Image", "Tools", "Window", "Help"] {
            #expect(titles.contains(expected), "missing \(expected) menu")
        }
        // App menu plus the seven above.
        #expect(menu.items.count >= 8)
    }

    private func items(in menuTitle: String) -> [String] {
        MainMenuBuilder.build().items
            .first { $0.submenu?.title == menuTitle }?
            .submenu?.items.map(\.title) ?? []
    }

    @Test("File carries the commands people notice are missing")
    func fileCommands() {
        let titles = items(in: "File")
        for expected in ["New", "Open…", "Close", "Save…", "Duplicate", "Rename…", "Move To…", "Export…", "Print…"] {
            #expect(titles.contains(expected), "File is missing \(expected)")
        }
    }

    @Test("Edit carries the full clipboard and selection set")
    func editCommands() {
        let titles = items(in: "Edit")
        for expected in ["Undo", "Redo", "Cut", "Copy", "Paste",
                         "Select All", "Deselect", "Invert Selection",
                         "Crop to Selection", "Trim Borders"] {
            #expect(titles.contains(expected), "Edit is missing \(expected)")
        }
    }

    @Test("Every tool has a named menu item carrying its key")
    func toolsMenuNamesEveryTool() {
        let tools = MainMenuBuilder.build().items
            .first { $0.submenu?.title == "Tools" }?.submenu
        let titles = tools?.items.map(\.title) ?? []

        for kind in ToolKind.allCases {
            let title = kind.displayName.localizedCapitalized
            #expect(titles.contains(title), "Tools is missing \(title)")
        }
        // And each carries the plain letter the canvas listens for, so the menu
        // documents reality instead of inventing a second set of bindings.
        for item in tools?.items ?? [] {
            guard let raw = item.representedObject as? String,
                  let kind = ToolKind(rawValue: raw) else { continue }
            #expect(item.keyEquivalent == String(kind.shortcut))
            #expect(item.keyEquivalentModifierMask.isEmpty)
        }
    }

    @Test("Check for Updates is offered to the direct download and withheld from the store copy")
    func checkForUpdatesOnlyOutsideTheStore() {
        func appMenu(installedFromStore: Bool) -> [String] {
            MainMenuBuilder.build(installedFromStore: installedFromStore).items
                .first { $0.submenu?.title == "ItsPaint" }?
                .submenu?.items.map(\.title) ?? []
        }
        #expect(appMenu(installedFromStore: false).contains("Check for Updates…"))
        #expect(!appMenu(installedFromStore: true).contains("Check for Updates…"))
    }

    @Test("The Image menu distinguishes selection turns from whole-image rotation")
    func transformScope() throws {
        let menu = MainMenuBuilder.build().items.first { $0.submenu?.title == "Image" }?.submenu
        let right = try #require(menu?.item(withTitle: "Rotate 90° Right"))
        let free = try #require(menu?.item(withTitle: "Rotate…"))
        let document = DrawingDocument()
        defer { document.close() }
        document.selectAll(nil)
        #expect(document.validateMenuItem(right) && right.title == "Rotate Selection 90° Right")
        #expect(document.validateMenuItem(free) && free.title == "Rotate Entire Image…")
        document.deselect(nil)
        #expect(document.validateMenuItem(right) && right.title == "Rotate 90° Right")
        #expect(!document.isDocumentEdited)
    }

    @Test("Loupe is a per-window view setting with a live checkmark")
    func loupeCommand() throws {
        let menu = MainMenuBuilder.build().items.first { $0.submenu?.title == "View" }?.submenu
        let item = try #require(menu?.item(withTitle: "Loupe"))
        let document = DrawingDocument()
        defer { document.close() }
        #expect(item.action == #selector(DrawingDocument.toggleLoupe(_:)))
        #expect(item.keyEquivalent == "l" && item.keyEquivalentModifierMask == .command)
        #expect(document.validateMenuItem(item) && item.state == .off)
        document.toggleLoupe(item)
        #expect(document.validateMenuItem(item) && item.state == .on)
        #expect(!document.isDocumentEdited && !document.model.canUndo)
    }

    @Test("No two menu items share a shortcut")
    func shortcutsDoNotCollide() {
        // Two items with the same key means one of them silently never fires.
        // Nested menus count: Tools ▸ Text ▸ Italic shared ⌘I with Invert
        // Colours, and the Image menu, being first, always won. An uppercase
        // key implies Shift, so "S" with ⌘ is the same chord as "s" with ⇧⌘.
        var seen: [String: String] = [:]
        func walk(_ menu: NSMenu) {
            for item in menu.items {
                if let submenu = item.submenu { walk(submenu) }
                guard !item.keyEquivalent.isEmpty else { continue }
                var modifiers = item.keyEquivalentModifierMask
                let key = item.keyEquivalent.lowercased()
                if key != item.keyEquivalent { modifiers.insert(.shift) }
                let signature = "\(modifiers.rawValue):\(key)"
                if let existing = seen[signature] {
                    Issue.record("'\(item.title)' collides with '\(existing)' on \(signature)")
                }
                seen[signature] = item.title
            }
        }
        walk(MainMenuBuilder.build())
    }
}
