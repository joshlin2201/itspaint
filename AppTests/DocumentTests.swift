import AppKit
import PaintKit
import Foundation
import Testing
@testable import ItsPaint

/// App-layer tests. The heavy pixel coverage lives in PaintKit; these cover the
/// seams the package cannot see — the document, and the model that bridges the
/// engine to SwiftUI.

@Suite("Editor model", .serialized)
@MainActor
struct EditorModelTests {

    /// The drag handle and `⌘C` must never disagree about what "this image" is.
    /// The handle is the only way out of the app that writes no file, so a
    /// payload that is empty, or that quietly ships the whole canvas when a
    /// selection is up, is a wrong file in someone's Slack message.
    @Test("Dragging out carries the selection when there is one, the canvas otherwise")
    func dragPayloadFollowsTheSelection() throws {
        let model = EditorModel(canvas: Bitmap(width: 40, height: 24, fill: .white))

        let whole = try #require(model.draggableImage())
        #expect(whole.name == "Untitled.png")
        // Decoded through the app's own codec — the bytes have to be a real PNG
        // another app can open, not merely non-empty.
        let wholeImage = try #require(ImageCodec.decode(data: whole.data))
        #expect(wholeImage.width == 40 && wholeImage.height == 24)

        // Drag a real marquee rather than assigning `selection`, which is
        // deliberately not settable from outside the engine.
        model.engine.settings.tool = .select
        model.engine.beginStroke(at: PixelPoint(x: 4, y: 4))
        model.engine.endStroke(at: PixelPoint(x: 14, y: 10))

        let marquee = try #require(model.engine.selection?.bounds)
        let cropped = try #require(model.draggableImage())
        let croppedImage = try #require(ImageCodec.decode(data: cropped.data))

        // Compared against the engine's own bounds rather than a literal, so the
        // test asserts the invariant that matters — the drag is exactly what is
        // selected — and does not encode whether a marquee is inclusive of its
        // far edge.
        #expect(croppedImage.width == marquee.width && croppedImage.height == marquee.height,
                "dragged \(croppedImage.width)x\(croppedImage.height) for a \(marquee.width)x\(marquee.height) selection")
        #expect(croppedImage.width < 40, "the drag shipped the whole canvas while a selection was up")

        // The suggested filename is what Finder and Mail put on disk, so it
        // follows the document rather than being a constant.
        model.documentName = "Receipt"
        #expect(try #require(model.draggableImage()).name == "Receipt.png")
    }

    @Test("Changing a tool reaches the engine")
    func toolPropagates() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16))
        model.selectTool(.highlighter)
        #expect(model.engine.settings.tool == .highlighter)
    }

    @Test("Swapping colours updates both the engine and the published pair")
    func swapPropagates() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16))
        model.foreground = PaintColour(hex: "FF0000")!
        model.background = PaintColour(hex: "0000FF")!
        model.swapColours()

        #expect(model.foreground == PaintColour(hex: "0000FF")!)
        #expect(model.engine.colours.foreground == PaintColour(hex: "0000FF")!)
    }

    @Test("A new edit fires the commit hook exactly once")
    func editHookFiresOnce() {
        let model = EditorModel(canvas: Bitmap(width: 32, height: 32))
        var commits: [String] = []
        model.onEditCommitted = { commits.append($0) }

        model.selectTool(.pencil)
        model.noteChange(model.engine.beginStroke(at: PixelPoint(x: 4, y: 4)))
        model.noteChange(model.engine.continueStroke(to: PixelPoint(x: 10, y: 10)))
        model.noteChange(model.engine.endStroke())

        #expect(commits == ["Pencil"])
    }

    @Test("Undo does not register another undo")
    func undoDoesNotRecurse() {
        // If replaying an undo counted as a new edit, Cmd-Z would push a fresh
        // action every time and never reach the start of the history.
        let model = EditorModel(canvas: Bitmap(width: 32, height: 32))
        model.selectTool(.pencil)
        model.noteChange(model.engine.beginStroke(at: PixelPoint(x: 4, y: 4)))
        model.noteChange(model.engine.endStroke())

        var commitsAfterUndo = 0
        model.onEditCommitted = { _ in commitsAfterUndo += 1 }
        model.undo()

        #expect(commitsAfterUndo == 0)
    }

    @Test("The eyedropper's sampled colour reaches the published foreground")
    func eyedropperSyncs() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16, fill: .white))
        model.foreground = PaintColour(hex: "FF0000")!
        model.selectTool(.eyedropper)
        _ = model.engine.beginStroke(at: PixelPoint(x: 8, y: 8))
        model.syncFromEngine()

        #expect(model.foreground == PaintColour.white)
    }

    @Test("Zoom snaps to a defined step rather than an arbitrary scale")
    func zoomSnaps() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16))
        model.zoom = 3.3
        #expect(EditorModel.zoomSteps.contains(model.zoom))
    }

    @Test("Zoom in and out stay inside the ramp")
    func zoomClamps() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16))
        for _ in 0..<20 { model.zoomIn() }
        #expect(model.zoom == EditorModel.zoomSteps.last)
        for _ in 0..<40 { model.zoomOut() }
        #expect(model.zoom == EditorModel.zoomSteps.first)
    }

    @Test("Rotating swaps the reported canvas size")
    func rotateUpdatesSize() {
        let model = EditorModel(canvas: Bitmap(width: 40, height: 20))
        model.rotate(.clockwise90)
        #expect(model.canvasSize.width == 20)
        #expect(model.canvasSize.height == 40)
    }

    @Test("A visual-only selection does not mark the document changed")
    func visualSelectionDoesNotDirtyDocument() {
        let model = EditorModel(canvas: Bitmap(width: 12, height: 8, fill: .white))
        var documentChanges = 0
        model.onCanvasChanged = { _ in documentChanges += 1 }

        model.noteVisualChange(PixelRect(x: 0, y: 0, width: 12, height: 8))

        #expect(model.revision == 1)
        #expect(documentChanges == 0)
    }
}

@Suite("Document", .serialized)
@MainActor
struct DrawingDocumentTests {

    @Test("A new document opens a usable white canvas at the preferred size")
    func newDocumentDefaults() {
        // Asserted against the *preference*, not the constant. A new document
        // honours Settings now, so comparing to `defaultCanvasSize` passed only
        // on a machine that had never changed it — this test failed the moment
        // a preferred size was actually set, which is the wrong reason for a
        // test to fail.
        let document = DrawingDocument()
        let preferred = Settings.shared.newCanvasSize
        #expect(document.model.canvas.width == preferred.width)
        #expect(document.model.canvas.height == preferred.height)
        #expect(document.model.canvas.pixels.allSatisfy { $0 == .white })
    }

    @Test("The preferred canvas size is clamped to what the engine can allocate")
    func preferredSizeIsClamped() {
        // A hand-edited or corrupt preference must not produce a document that
        // cannot be created.
        let settings = Settings.shared
        let originalWidth = settings.newCanvasWidth
        let originalHeight = settings.newCanvasHeight
        defer {
            settings.newCanvasWidth = originalWidth
            settings.newCanvasHeight = originalHeight
        }

        settings.newCanvasWidth = -5
        settings.newCanvasHeight = 10_000_000
        let clamped = settings.newCanvasSize
        #expect(clamped.width >= 1)
        #expect(clamped.height <= Bitmap.maximumDimension)
        #expect(Bitmap.isSizeSupported(width: clamped.width, height: clamped.height))

        // Both sides inside `maximumDimension`, area three times the budget.
        // This one stopped the app at launch, because the untitled window
        // builds its canvas from this size.
        settings.newCanvasWidth = 10_000
        settings.newCanvasHeight = 10_000
        let tooLarge = settings.newCanvasSize
        #expect(Bitmap.isSizeSupported(width: tooLarge.width, height: tooLarge.height))
        #expect(DrawingDocument().model.canvas.width == tooLarge.width)
    }

    /// The engine's history budget drops old edits that `NSUndoManager` still
    /// has actions for. Those actions must replay nothing and leave redo alone,
    /// or the next redo replays the wrong edit.
    @Test("An undo action for an edit the history dropped leaves redo alone")
    func droppedHistoryLeavesRedoAlone() throws {
        let document = DrawingDocument()
        let undo = try #require(document.undoManager)
        undo.groupsByEvent = false
        func invert() {
            undo.beginUndoGrouping()
            document.model.invertColours()
            undo.endUndoGrouping()
        }

        invert()
        invert()
        // Both engine entries gone while their actions remain, which is what a
        // trimming budget does to the oldest ones.
        document.model.engine.reset(to: document.model.canvas)
        let beforeLast = document.model.canvas
        invert()
        let afterLast = document.model.canvas

        undo.undo()
        #expect(document.model.canvas == beforeLast)
        undo.undo()  // an action whose edit is gone
        #expect(document.model.canvas == beforeLast)
        #expect(undo.redoActionName == "Invert colours", "a dropped edit put a redo on top")

        undo.redo()
        #expect(document.model.canvas == afterLast)
        #expect(!undo.canRedo, "a dropped edit left a redo behind")
    }

    /// `model.canvas` is what gets written, and a paste still floating is not in
    /// it. Every save, duplicate and close lands it first, in a closed undo
    /// group, so it is one undoable step and nothing is left open.
    @Test("Writing the document lands a floating paste as its own closed undo step")
    func writingLandsFloatingPaste() throws {
        let document = DrawingDocument()
        let undo = try #require(document.undoManager)
        document.model.noteChange(document.model.engine.paste(Bitmap(width: 10, height: 10, fill: .black)))
        #expect(document.model.floating != nil)
        #expect(!document.model.canvas.pixels.contains(.black))
        // A test has no run-loop turn to close the automatic group a paste may
        // open; close it the way the end of the paste's event would.
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }

        document.landPendingWorkBeforeWriting()

        #expect(document.model.floating == nil)
        #expect(document.model.canvas.pixels.contains(.black), "the paste did not reach the canvas")
        // Closed now, not at the end of the event, so a save that follows
        // counts it before taking its token.
        #expect(undo.groupingLevel == 0, "the landing left an undo group open")
        #expect(undo.canUndo)
        #expect(undo.groupsByEvent, "automatic grouping was not restored")
    }

    @Test("The app and native document use one stable public identity")
    func publicIdentityIsConsistent() throws {
        #expect(Bundle.main.bundleIdentifier == "com.joshlin.itspaint")
        #expect(DrawingDocument.packageType == "com.joshlin.itspaint-drawing")

        let exportedTypes = try #require(
            Bundle.main.object(forInfoDictionaryKey: "UTExportedTypeDeclarations")
                as? [[String: Any]]
        )
        let exportedIdentifiers = exportedTypes.compactMap {
            $0["UTTypeIdentifier"] as? String
        }
        #expect(exportedIdentifiers.contains(DrawingDocument.packageType))

        let documentTypes = try #require(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes")
                as? [[String: Any]]
        )
        let advertisedTypes = documentTypes.flatMap {
            $0["LSItemContentTypes"] as? [String] ?? []
        }
        #expect(advertisedTypes.contains(DrawingDocument.packageType))
    }

    @Test("Drawing marks the document dirty")
    func editingMarksDirty() {
        let document = DrawingDocument()
        #expect(!document.isDocumentEdited)

        document.model.selectTool(.pencil)
        document.model.noteChange(document.model.engine.beginStroke(at: PixelPoint(x: 5, y: 5)))
        document.model.noteChange(document.model.engine.endStroke())

        #expect(document.isDocumentEdited)
    }

    @Test("The title's edited state follows native asynchronous save completion")
    func savedChangeTokenUpdatesTitle() {
        let document = DrawingDocument()
        document.updateChangeCount(.changeDone)
        #expect(document.model.isEdited)
        let token = document.changeCountToken(for: .saveOperation)
        document.updateChangeCount(withToken: token, for: .saveOperation)
        #expect(!document.isDocumentEdited)
        #expect(!document.model.isEdited)
    }

    @Test("A .itspaint package round-trips its pixels and colours")
    func packageRoundTrip() throws {
        let document = DrawingDocument()
        document.model.selectTool(.pencil)
        document.model.foreground = PaintColour(hex: "FF00AA")!
        _ = document.model.engine.beginStroke(at: PixelPoint(x: 10, y: 10))
        _ = document.model.engine.endStroke()
        let expected = document.model.canvas

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-doc-\(UUID().uuidString).itspaint")
        defer { try? FileManager.default.removeItem(at: url) }

        try document.write(to: url, ofType: DrawingDocument.packageType)
        #expect(FileManager.default.fileExists(atPath: url.path))

        let reopened = DrawingDocument()
        try reopened.read(from: url, ofType: DrawingDocument.packageType)
        #expect(reopened.model.canvas == expected)
    }

    @Test("Reopening a package restores the colours it was saved with")
    func packageRestoresEditingState() throws {
        // The metadata was being written and then never read, so every reopened
        // document came back with the default black-on-white pair.
        let document = DrawingDocument()
        document.model.foreground = PaintColour(hex: "FF00AA")!
        document.model.background = PaintColour(hex: "112233")!

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-doc-\(UUID().uuidString).itspaint")
        defer { try? FileManager.default.removeItem(at: url) }
        try document.write(to: url, ofType: DrawingDocument.packageType)

        let reopened = DrawingDocument()
        try reopened.read(from: url, ofType: DrawingDocument.packageType)
        #expect(reopened.model.foreground == PaintColour(hex: "FF00AA")!)
        #expect(reopened.model.background == PaintColour(hex: "112233")!)
        #expect(reopened.model.engine.colours.foreground == PaintColour(hex: "FF00AA")!)
    }

    @Test("A package without metadata still opens its artwork")
    func packageMissingMetadataFallsBack() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        try FileManager.default.removeItem(
            at: package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        )

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == .black)
        #expect(reopened.model.background == .white)
        #expect(reopened.model.palette == .standard)
    }

    @Test("Corrupt package metadata falls back without hiding the artwork")
    func packageCorruptMetadataFallsBack() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        try Data("{".utf8).write(
            to: package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        )

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == .black)
    }

    @Test("Metadata at the byte limit remains compatible")
    func packageMetadataBoundaryIsAccepted() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        let metadataURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        var metadata = try Data(contentsOf: metadataURL)
        #expect(metadata.count < DrawingDocument.PackagePolicy.maximumMetadataBytes)
        metadata.append(
            Data(
                repeating: 0x20,
                count: DrawingDocument.PackagePolicy.maximumMetadataBytes - metadata.count
            )
        )
        try metadata.write(to: metadataURL)

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == package.foreground)
    }

    @Test("Oversized package metadata is ignored without a large allocation")
    func packageOversizedMetadataFallsBack() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        let metadataURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        let handle = try FileHandle(forWritingTo: metadataURL)
        try handle.truncate(
            atOffset: UInt64(DrawingDocument.PackagePolicy.maximumMetadataBytes + 1)
        )
        try handle.close()

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == .black)
    }

    @Test("An oversized encoded palette invalidates only optional metadata")
    func packageOversizedPaletteFallsBack() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        let metadataURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        let original = try Data(contentsOf: metadataURL)
        var object = try #require(
            JSONSerialization.jsonObject(with: original) as? [String: Any]
        )
        var palette = try #require(object["palette"] as? [String: Any])
        let swatches = try #require(palette["swatches"] as? [[String: Any]])
        let first = try #require(swatches.first)
        palette["swatches"] = Array(
            repeating: first,
            count: Palette.maximumSwatchCount + 1
        )
        object["palette"] = palette
        let oversizedPalette = try JSONSerialization.data(withJSONObject: object)
        #expect(oversizedPalette.count < DrawingDocument.PackagePolicy.maximumMetadataBytes)
        try oversizedPalette.write(to: metadataURL)

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == .black)
        #expect(reopened.model.palette == .standard)
    }

    @Test("A symlinked metadata entry is not followed")
    func packageMetadataSymlinkFallsBack() throws {
        let package = try makePackageWithDistinctState()
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-metadata-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: package.url)
            try? FileManager.default.removeItem(at: external)
        }
        let metadataURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        try FileManager.default.moveItem(at: metadataURL, to: external)
        try FileManager.default.createSymbolicLink(at: metadataURL, withDestinationURL: external)

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == .black)
    }

    @Test("A non-regular metadata entry is not read")
    func packageMetadataDirectoryFallsBack() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        let metadataURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.metadata)
        try FileManager.default.removeItem(at: metadataURL)
        try FileManager.default.createDirectory(at: metadataURL, withIntermediateDirectories: false)

        let reopened = DrawingDocument()
        try reopened.read(from: package.url, ofType: DrawingDocument.packageType)

        #expect(reopened.model.canvas == package.canvas)
        #expect(reopened.model.foreground == .black)
    }

    @Test("A symlinked canvas is rejected without mutating the document")
    func packageCanvasSymlinkIsRejected() throws {
        let package = try makePackageWithDistinctState()
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-canvas-\(UUID().uuidString).png")
        defer {
            try? FileManager.default.removeItem(at: package.url)
            try? FileManager.default.removeItem(at: external)
        }
        let canvasURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.image)
        try FileManager.default.moveItem(at: canvasURL, to: external)
        try FileManager.default.createSymbolicLink(at: canvasURL, withDestinationURL: external)

        let reopened = DrawingDocument()
        let original = reopened.model.canvas
        #expect(throws: (any Error).self) {
            try reopened.read(from: package.url, ofType: DrawingDocument.packageType)
        }
        #expect(reopened.model.canvas == original)
    }

    @Test("A non-regular canvas is rejected without mutating the document")
    func packageCanvasDirectoryIsRejected() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        let canvasURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.image)
        try FileManager.default.removeItem(at: canvasURL)
        try FileManager.default.createDirectory(at: canvasURL, withIntermediateDirectories: false)

        let reopened = DrawingDocument()
        let original = reopened.model.canvas
        #expect(throws: (any Error).self) {
            try reopened.read(from: package.url, ofType: DrawingDocument.packageType)
        }
        #expect(reopened.model.canvas == original)
    }

    @Test("An oversized encoded canvas is rejected using a sparse file")
    func packageEncodedCanvasLimitIsEnforced() throws {
        let package = try makePackageWithDistinctState()
        defer { try? FileManager.default.removeItem(at: package.url) }
        let canvasURL = package.url.appendingPathComponent(DrawingDocument.PackageEntry.image)
        let handle = try FileHandle(forWritingTo: canvasURL)
        try handle.truncate(
            atOffset: UInt64(DrawingDocument.PackagePolicy.maximumCanvasBytes + 1)
        )
        try handle.close()

        let reopened = DrawingDocument()
        let original = reopened.model.canvas
        #expect(throws: (any Error).self) {
            try reopened.read(from: package.url, ofType: DrawingDocument.packageType)
        }
        #expect(reopened.model.canvas == original)
    }

    @Test("Reading keeps the model the window is already showing")
    func revertReusesTheModel() throws {
        // Revert to Saved reads into the open document: swapping in a fresh
        // model would leave the window bound to the old one and showing the
        // pre-revert pixels.
        let document = DrawingDocument()
        let original = document.model
        document.model.selectTool(.fill)
        document.model.foreground = PaintColour(hex: "00FF00")!
        _ = document.model.engine.beginStroke(at: PixelPoint(x: 4, y: 4))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-doc-\(UUID().uuidString).itspaint")
        defer { try? FileManager.default.removeItem(at: url) }
        try document.write(to: url, ofType: DrawingDocument.packageType)

        document.model.clearImage()
        let revisionBeforeRevert = document.model.revision
        try document.read(from: url, ofType: DrawingDocument.packageType)

        #expect(document.model === original)
        #expect(document.model.canvas.pixel(at: PixelPoint(x: 4, y: 4)) == PaintColour(hex: "00FF00")!.rgba8)
        // And the view is told to repaint.
        #expect(document.model.revision > revisionBeforeRevert)
        // A read is not an edit: nothing to undo, nothing to save back.
        #expect(!document.model.canUndo)
    }

    @Test("Saving to a plain image writes the flattened artwork")
    func imageExport() throws {
        let document = DrawingDocument()
        document.model.selectTool(.fill)
        document.model.foreground = PaintColour(hex: "112233")!
        _ = document.model.engine.beginStroke(at: PixelPoint(x: 4, y: 4))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-doc-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try document.write(to: url, ofType: "public.png")
        let restored = try ImageCodec.decode(contentsOf: url)
        #expect(restored == document.model.canvas)
    }

    @Test("Sharing writes the current canvas to a safely named PNG")
    func shareImageWritesNamedPNG() throws {
        var canvas = Bitmap(width: 3, height: 2, fill: .white)
        canvas.setPixel(.black, at: PixelPoint(x: 2, y: 1))

        let url: URL = try ShareImageWriter.write(
            canvas,
            displayName: "Sketch/Final"
        )
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        #expect(url.lastPathComponent == "Sketch-Final.png")
        #expect(try ImageCodec.decode(contentsOf: url) == canvas)
    }

    @Test("Opening an image adopts its dimensions")
    func openImage() throws {
        var source = Bitmap(width: 37, height: 21, fill: .white)
        source.setPixel(.black, at: PixelPoint(x: 3, y: 3))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-open-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageCodec.write(source, to: url)

        let document = DrawingDocument()
        try document.read(from: url, ofType: "public.png")
        #expect(document.model.canvas == source)
    }

    @Test("Opening a PNG and writing it straight back is byte-identical")
    func openWriteIsLossless() throws {
        // Guards against the worst failure a document app can have: opening
        // someone's file and quietly degrading it. PNG is lossless both ways,
        // so anything other than identical bytes means the pipeline is lying.
        var source = Bitmap(width: 64, height: 48, fill: .white)
        Raster.fillRect(PixelRect(x: 8, y: 8, width: 20, height: 16),
                        colour: RGBA8(r: 200, g: 30, b: 60), into: &source)
        source.setPixel(.black, at: PixelPoint(x: 63, y: 47))

        let original = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-lossless-\(UUID().uuidString).png")
        let rewritten = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-lossless-out-\(UUID().uuidString).png")
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: rewritten)
        }
        try ImageCodec.write(source, to: original)

        let document = DrawingDocument()
        try document.read(from: original, ofType: "public.png")
        try document.write(to: rewritten, ofType: "public.png")

        let a = try Data(contentsOf: original)
        let b = try Data(contentsOf: rewritten)
        #expect(a == b)
    }

    @Test("Opening a file does not mark it edited")
    func openingIsNotAnEdit() throws {
        // If merely opening dirtied the document, autosave would rewrite files
        // the user only looked at.
        var source = Bitmap(width: 32, height: 32, fill: .white)
        source.setPixel(.black, at: PixelPoint(x: 1, y: 1))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-clean-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageCodec.write(source, to: url)

        let document = DrawingDocument()
        try document.read(from: url, ofType: "public.png")
        #expect(!document.isDocumentEdited)
    }

    @Test("Every document autosaves as the type it was opened as")
    func autosaveCoversImportedDocuments() throws {
        // A nil autosaving type is not "leave the user's file alone" — with
        // `autosavesInPlace`, AppKit stops asking to save on close because it
        // believes the document already wrote itself. Trimming a PNG and
        // quitting threw the edit away in silence.
        let imported = DrawingDocument()
        imported.fileType = "public.png"
        #expect(imported.autosavingFileType == "public.png")

        let native = DrawingDocument()
        native.fileType = DrawingDocument.packageType
        #expect(native.autosavingFileType == DrawingDocument.packageType)
    }

    @Test("Every writable type maps to a file extension")
    func extensionsResolve() {
        // A type we advertise but can't name a file for would produce a save
        // panel that writes an extensionless file.
        let document = DrawingDocument()
        for type in DrawingDocument.writableTypes {
            let ext = document.fileNameExtension(forType: type, saveOperation: .saveOperation)
            #expect(ext?.isEmpty == false, "no extension for \(type)")
        }
    }

    @Test("Export scaling rejects an unsupported target instead of writing the original size")
    func exportScalingFailsClosed() {
        let options = ExportOptions()
        options.scale = 2
        let tall = Bitmap(width: 1, height: Bitmap.maximumDimension)

        #expect(throws: ImageCodec.CodecError.self) {
            try options.scaled(tall)
        }
    }

    @Test("Export writes the canvas snapshot captured when the panel closes")
    func exportUsesCapturedSnapshot() throws {
        var liveCanvas = Bitmap(width: 2, height: 2, fill: .white)
        liveCanvas.setPixel(.black, at: PixelPoint(x: 0, y: 0))
        let job = ExportJob(
            canvas: liveCanvas,
            format: .png,
            scale: 1,
            quality: 0.9,
            matte: .white
        )

        liveCanvas.setPixel(.white, at: PixelPoint(x: 0, y: 0))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-export-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try job.write(to: url)
        let exported = try ImageCodec.decode(contentsOf: url)
        #expect(exported.pixel(at: PixelPoint(x: 0, y: 0)) == .black)
    }

    private func makePackageWithDistinctState() throws -> (
        url: URL,
        canvas: Bitmap,
        foreground: PaintColour
    ) {
        let foreground = PaintColour(hex: "FF00AA")!
        let document = DrawingDocument()
        document.model.foreground = foreground
        document.model.background = PaintColour(hex: "112233")!
        document.model.selectTool(.pencil)
        _ = document.model.engine.beginStroke(at: PixelPoint(x: 7, y: 9))
        _ = document.model.engine.endStroke()

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-secure-\(UUID().uuidString).itspaint")
        try document.write(to: url, ofType: DrawingDocument.packageType)
        return (url, document.model.canvas, foreground)
    }
}

@Suite("Menu commands", .serialized)
@MainActor
struct MenuCommandTests {

    /// The Tools menu carries its tool in `representedObject` — the item and the
    /// action have to agree about that or all eleven items do nothing.
    @Test("A Tools menu item selects its tool")
    func toolsMenuSelectsTools() throws {
        let document = DrawingDocument()
        let item = NSMenuItem(
            title: ToolKind.eraser.displayName,
            action: #selector(DrawingDocument.selectToolFromMenu(_:)),
            keyEquivalent: ""
        )
        item.representedObject = ToolKind.eraser.rawValue

        document.selectToolFromMenu(item)
        #expect(document.model.tool == .eraser)
        // And the menu reflects what is armed.
        #expect(document.validateMenuItem(item))
        #expect(item.state == .on)
    }

    @Test("Every Tools menu item is wired to something that answers")
    func everyToolsItemIsLive() throws {
        // A menu of eleven permanently-disabled items is worse than no menu.
        let document = DrawingDocument()
        let tools = try #require(
            MainMenuBuilder.build().items
                .first { $0.submenu?.title == "Tools" }?
                .submenu?.items
                .filter { $0.representedObject != nil }
        )
        #expect(tools.count == ToolKind.allCases.count)
        for item in tools {
            #expect(
                document.responds(to: try #require(item.action)),
                "\(item.title) is wired to a selector nothing implements"
            )
        }
    }

    @Test("Edit menu selects the subject after Remove Background")
    func selectFromAlphaMenu() throws {
        let document = DrawingDocument()
        let model = document.model
        var canvas = Bitmap(width: 40, height: 30, fill: .white)
        let subject = PixelRect(x: 10, y: 8, width: 15, height: 12)
        canvas.fill(subject, with: .black)
        model.engine.reset(to: canvas)
        document.removeBackground(nil)
        let keyed = model.canvas
        let edits = model.engine.undoStack.recordedCount
        #expect(keyed.pixel(at: PixelPoint(x: 0, y: 0)) == .clear)
        #expect(!model.hasSelection, "Remove Background already left a selection")
        document.updateChangeCount(.changeCleared)

        let edit = try #require(
            MainMenuBuilder.build().items.first { $0.submenu?.title == "Edit" }?.submenu
        )
        let item = try #require(edit.item(withTitle: "Select From Alpha"))
        #expect(item.target == nil, "the menu item should use the responder chain")
        #expect(document.validateMenuItem(item), "the command should work without a selection")
        #expect(NSApp.sendAction(try #require(item.action), to: document, from: item))

        #expect(model.hasSelection, "selection state did not reach the editor")
        #expect(model.selection == Selection(bounds: subject))
        #expect(model.tool == .select)
        #expect(model.canvas == keyed)
        #expect(model.engine.undoStack.recordedCount == edits, "selecting recorded a document edit")
        #expect(!document.isDocumentEdited, "selecting marked the document as changed")
    }

    @Test("The running app has a real menu bar")
    func liveMenuBarIsInstalled() throws {
        // The tests run inside the app host, so this is the actual launch path:
        // a menu bar missing File and Edit is not a degraded experience, it is
        // a broken app, and it is invisible to every other test here.
        let menu = try #require(NSApp.mainMenu)
        let titles = menu.items.compactMap(\.submenu?.title)
        #expect(titles.contains("File"))
        #expect(titles.contains("Edit"))
        #expect(titles.contains("Tools"))
    }

    @Test("The canvas menu is wired to commands that exist")
    func canvasContextMenuIsLive() throws {
        // The right-click menu is built from the same selectors as the menu
        // bar, so this catches the failure mode that matters: an item that
        // opens, reads well, and does nothing.
        let document = DrawingDocument()
        let menu = MainMenuBuilder.canvasMenu()
        let titles = menu.items.map(\.title)
        for expected in ["Cut", "Copy", "Paste", "Crop to Selection", "Copy Whole Image"] {
            #expect(titles.contains(expected), "the canvas menu is missing \(expected)")
        }
        for item in menu.items where !item.isSeparatorItem {
            let action = try #require(item.action, "\(item.title) has no action")
            // Undo and Redo are the responder chain's own, not the document's.
            guard !["undo:", "redo:"].contains(NSStringFromSelector(action)) else { continue }
            #expect(
                document.responds(to: action) || NSApp.responds(to: action),
                "\(item.title) is wired to a selector nothing implements"
            )
        }
    }

    @Test("Picking a tool opens its options; picking it again puts them away")
    func optionsPanelToggles() {
        // The panel is a step in choosing how to draw, not an inspector: the
        // canvas dismisses it on the first click, and the armed tool brings it
        // back.
        let model = EditorModel(canvas: Bitmap(width: 32, height: 32))
        // Deliberately *not* a hardcoded tool: the point is "a tool you are not
        // already holding", and naming one couples the test to whichever tool
        // happens to be the default.
        let other = ToolKind.allCases.first { $0 != model.tool }!

        model.selectTool(other)
        #expect(model.isOptionsExpanded)

        model.selectTool(other)
        #expect(!model.isOptionsExpanded)

        model.selectTool(.eraser)
        #expect(model.isOptionsExpanded)

        // A shape picked from the gallery arms the shape tool and shows it.
        model.isOptionsExpanded = false
        model.selectShape(.star5)
        #expect(model.tool == .shape)
        #expect(model.shapeKind == .star5)
        #expect(model.isOptionsExpanded)
    }

    @Test("The toolbar remembers which edge it was moved to")
    func toolbarEdgePersists() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16))
        let original = model.chromeEdge
        model.chromeEdge = original.toggled
        #expect(EditorModel.ChromeEdge.remembered == original.toggled)
        model.chromeEdge = original
        #expect(EditorModel.ChromeEdge.remembered == original)
    }

    @Test("The toolbar is equally thin on either edge")
    func toolbarGeometryFitsItsOrientation() {
        // One thickness, both orientations: the side rail is the bottom bar
        // stood on its end, so it has to be as thin as that bar is short.
        #expect(Tokens.Rail.thickness < 60)

        let window = CGSize(width: 1_000, height: 700)
        let besideLeftRail = Tokens.Chrome.canvasArea(in: window, rail: .left)
        let aboveBottomRail = Tokens.Chrome.canvasArea(in: window, rail: .bottom)

        // The rail takes its thickness off whichever axis it sits on, and
        // nothing off the other one.
        #expect(besideLeftRail.width < aboveBottomRail.width)
        #expect(aboveBottomRail.height < besideLeftRail.height)
        #expect(aboveBottomRail.width - besideLeftRail.width
            == besideLeftRail.height - aboveBottomRail.height)
    }

    @Test("The top header uses one centred control line")
    func topHeaderGeometryIsAligned() {
        #expect(Tokens.Size.headerControl == 32)
        #expect(Tokens.Chrome.titleReserve - Tokens.Size.headerControl == 12)
        #expect(Tokens.Chrome.trafficLightClearance == 68)
    }

    @Test("Brush size steps proportionally and stays in range")
    func brushStepsAndClamps() {
        let model = EditorModel(canvas: Bitmap(width: 16, height: 16))
        model.brushSize = 4
        model.stepBrushSize(up: true)
        #expect(model.brushSize == 5)

        model.brushSize = 40
        model.stepBrushSize(up: true)
        #expect(model.brushSize == 44)

        model.brushSize = ToolSettings.sizeRange.upperBound
        model.stepBrushSize(up: true)
        #expect(model.brushSize == ToolSettings.sizeRange.upperBound)

        model.brushSize = ToolSettings.sizeRange.lowerBound
        model.stepBrushSize(up: false)
        #expect(model.brushSize == ToolSettings.sizeRange.lowerBound)
    }

    @Test("Brush size commands are offered only to tools that have a size")
    func brushItemsValidate() {
        let document = DrawingDocument()
        let item = NSMenuItem(
            title: "Larger Brush",
            action: #selector(DrawingDocument.increaseBrush(_:)),
            keyEquivalent: ""
        )
        document.model.selectTool(.brush)
        #expect(document.validateMenuItem(item))
        document.model.selectTool(.eyedropper)
        #expect(!document.validateMenuItem(item))
    }
}


/// The rating prompt's arithmetic, which decides whether the App Store listing ever
/// accumulates the ratings it is ranked on. The prompt itself is the system's to draw;
/// what is testable here is when the app decides to ask, and that it never asks twice
/// for the same piece of work.
@Suite("Rating request")
struct RatingRequestTests {

    @Test("It asks only at the two chosen export counts")
    func asksAtThreeAndTwentyFive() {
        #expect(RatingRequest.shouldAsk(afterExportCount: 3))
        #expect(RatingRequest.shouldAsk(afterExportCount: 25))
        // The ones on either side matter more than the hits: an off-by-one here is an
        // interruption on somebody's first export, which is the review this is trying
        // not to earn.
        for n in [0, 1, 2, 4, 5, 24, 26, 100] {
            #expect(!RatingRequest.shouldAsk(afterExportCount: n), "asked at \(n)")
        }
    }

    @Test("A count reached under the windowless ask does not carry over")
    func countStartsAfreshForTheWindowedAsk() {
        // Under the old key a user past 3 would wait for save 25 before the ask that
        // can actually show. Going back to it puts them back there.
        #expect(RatingRequest.exportsKey != "com.joshlin.itspaint.successfulExports")
    }

    @MainActor
    @Test("Every successful export advances the count by exactly one")
    func countAdvancesOncePerExport() throws {
        let suite = "com.joshlin.itspaint.tests.rating"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Seeded past both prompt points, so the counter is exercised without the
        // system prompt being asked for inside a test run.
        defaults.set(40, forKey: RatingRequest.exportsKey)
        RatingRequest.recordSuccessfulExport(defaults: defaults)
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 41)
        RatingRequest.recordSuccessfulExport(defaults: defaults)
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 42)
    }

    @Test("A user's save counts as finished work; an autosave does not")
    func savesCountAndAutosavesDoNot() {
        // The prompt sat on File ▸ Export alone for sixteen days and nobody was
        // asked: the job the listing sells ends at ⌘S. The other half matters as
        // much — autosave also runs on quit and on an edit left open, so the
        // close that follows an edit is counted in `close()`, not here.
        for op in [NSDocument.SaveOperationType.saveOperation, .saveAsOperation, .saveToOperation] {
            #expect(RatingRequest.counts(op), "\(op) did not count")
        }
        for op in [NSDocument.SaveOperationType.autosaveInPlaceOperation,
                   .autosaveElsewhereOperation, .autosaveAsOperation] {
            #expect(!RatingRequest.counts(op), "\(op) counted")
        }
    }

    @MainActor
    @Test("Saving a document through AppKit's safe-save path advances the count")
    func documentSaveReachesTheCounter() throws {
        // Through `writeSafely`, which is what ⌘S actually calls — not `write`, so a
        // future move of the counter back onto the export panel fails here.
        let defaults = UserDefaults.standard
        let before = defaults.object(forKey: RatingRequest.exportsKey)
        defer {
            if let before { defaults.set(before, forKey: RatingRequest.exportsKey) }
            else { defaults.removeObject(forKey: RatingRequest.exportsKey) }
        }
        // Seeded past both prompt points so no system prompt is requested from a test.
        defaults.set(40, forKey: RatingRequest.exportsKey)

        let document = DrawingDocument()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-rating-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try document.writeSafely(to: url, ofType: "public.png", for: .autosaveInPlaceOperation)
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 40, "autosave counted")

        try document.writeSafely(to: url, ofType: "public.png", for: .saveOperation)
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 41, "save did not count")
    }

    @MainActor
    @Test("Closing an edited document after AppKit's autosave counts; closing a clean one does not")
    func closingAnEditedDocumentCounts() async throws {
        // Open, mark up, close never presses ⌘S: with `autosavesInPlace` AppKit writes
        // the edit and closes. The only counter used to be `writeSafely`, which skips
        // that autosave, so Preview's flow could never reach the prompt.
        let defaults = UserDefaults.standard
        let before = defaults.object(forKey: RatingRequest.exportsKey)
        defer {
            if let before { defaults.set(before, forKey: RatingRequest.exportsKey) }
            else { defaults.removeObject(forKey: RatingRequest.exportsKey) }
        }
        // Seeded past both prompt points so no system prompt is requested from a test.
        defaults.set(40, forKey: RatingRequest.exportsKey)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-rating-close-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        let edited = DrawingDocument()
        try await edited.save(to: url, ofType: "public.png", for: .saveAsOperation)
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 41, "save as did not count")
        edited.updateChangeCount(.changeDone)
        try await edited.autosave(withImplicitCancellability: false)
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 41, "the autosave itself counted")
        // With a window attached, AppKit runs `close()` a second time as it closes the
        // window controllers, so this also checks the close is counted once, not twice.
        edited.makeWindowControllers()
        edited.close()
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 42, "closing after the autosave did not count exactly once")

        let clean = DrawingDocument()
        try await clean.save(to: url, ofType: "public.png", for: .saveAsOperation)
        clean.close()
        #expect(defaults.integer(forKey: RatingRequest.exportsKey) == 43, "closing a clean document counted")
    }

    @MainActor
    @Test("Reaching a prompt point leaves the ask pending until a window can take it")
    func reachingAPromptPointLeavesTheAskPending() {
        // A count reached on close has no window to ask over one second later. Without
        // the flag that chance was spent silently; with it, the next key window asks.
        let defaults = UserDefaults.standard
        let count = defaults.object(forKey: RatingRequest.exportsKey)
        // Cleared before the delayed ask runs, so it finds nothing pending and asks nobody.
        defer {
            if let count { defaults.set(count, forKey: RatingRequest.exportsKey) }
            else { defaults.removeObject(forKey: RatingRequest.exportsKey) }
            defaults.removeObject(forKey: RatingRequest.pendingKey)
        }
        defaults.set(1, forKey: RatingRequest.exportsKey)
        defaults.removeObject(forKey: RatingRequest.pendingKey)
        RatingRequest.recordSuccessfulExport()
        #expect(!defaults.bool(forKey: RatingRequest.pendingKey), "count 2 left an ask pending")
        RatingRequest.recordSuccessfulExport()
        #expect(defaults.bool(forKey: RatingRequest.pendingKey), "count 3 left no ask pending")
    }
}

@Suite("Editable text documents", .serialized)
@MainActor
struct EditableTextDocumentTests {
    @Test("The native writer enforces the reader's text-box limit")
    func excessiveBoxesCannotSaveUneditableText() {
        let document = DrawingDocument()
        let objects = (0...DrawingDocument.PackagePolicy.maximumTextObjects).map { _ in
            TextObject(frame: PixelRect(x: 1, y: 1, width: 20, height: 30), runs: [TextRun(text: "x", style: .init(pointSize: 12))])
        }
        _ = document.model.engine.restoreTextObjects(objects)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("excessive-text-\(UUID().uuidString).itspaint")
        #expect(throws: NSError.self) { try document.write(to: url, ofType: DrawingDocument.packageType) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Native save reopens mixed fonts and a clean base; PNG contains the visible text")
    func textRoundTrip() throws {
        let document = DrawingDocument()
        let object = TextObject(frame: PixelRect(x: 20, y: 20, width: 400, height: 100), runs: [
            TextRun(text: "Hello ", style: .init(fontName: "Helvetica", pointSize: 24)),
            TextRun(text: "world", style: .init(fontName: "Georgia", pointSize: 36, isBold: true)),
        ])
        document.model.noteChange(document.model.engine.upsertTextObject(object))
        let visible = document.model.canvas
        let base = document.model.engine.canvas
        #expect(visible != base)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editable-\(UUID().uuidString).itspaint")
        defer { try? FileManager.default.removeItem(at: url) }
        try document.write(to: url, ofType: DrawingDocument.packageType)
        let reopened = DrawingDocument()
        try reopened.read(from: url, ofType: DrawingDocument.packageType)
        #expect(reopened.model.engine.textObjects == [object])
        #expect(reopened.model.engine.canvas == base)
        #expect(reopened.model.canvas == visible, "native reopen drew text twice")
        let recovery = try ImageCodec.decode(contentsOf: url.appendingPathComponent("canvas.png"))
        #expect(recovery == visible)
        try FileManager.default.removeItem(at: url.appendingPathComponent("base.png"))
        let recovered = DrawingDocument()
        try recovered.read(from: url, ofType: DrawingDocument.packageType)
        #expect(recovered.model.canvas == visible, "missing text base lost the artwork")
        #expect(recovered.model.engine.textObjects.isEmpty)
    }

    @Test("Unmodified tool shortcuts are disabled during native text editing")
    func toolShortcutsDoNotEatTyping() {
        let document = DrawingDocument()
        document.model.isEditingText = true
        let menu = NSMenuItem(title: "Text", action: #selector(AppCommands.selectToolFromMenu(_:)), keyEquivalent: "t")
        menu.representedObject = ToolKind.text.rawValue
        #expect(!document.validateMenuItem(menu))
        document.model.isEditingText = false
        #expect(document.validateMenuItem(menu))
    }

}

/// ⌘P ends in a panel no test may open, so these run the job behind it and write
/// the page to a PDF: `print(withSettings:)` is where ⌘P goes after the menu, and
/// a job with no printer is how a test gets to read the page back.
@Suite("Printing", .serialized)
@MainActor
struct PrintingTests {
    private final class Flag: @unchecked Sendable { var value = false }

    /// Asked without waiting: a queue left jammed is the bug being guarded, and
    /// waiting on it would hang the run instead of failing it.
    private func queueIsFree(_ document: DrawingDocument) async throws -> Bool {
        let ran = Flag()
        document.performActivity(withSynchronousWaiting: false) { done in
            ran.value = true
            done()
        }
        for _ in 0..<150 where !ran.value { try await Task.sleep(for: .milliseconds(20)) }
        return ran.value
    }

    /// `NSDocument`'s own raises, and a raise out of Swift abandons a test instead of
    /// failing it, which leaves the whole run waiting. So this goes first.
    private var hasItsOwnPrintOperation: Bool {
        let selector = #selector(NSDocument.printOperation(withSettings:))
        return DrawingDocument.instanceMethod(for: selector) != NSDocument.instanceMethod(for: selector)
    }

    private func printed(_ document: DrawingDocument) async throws -> (page: Bitmap, pageCount: Int) {
        try #require(hasItsOwnPrintOperation, "the document would raise instead of printing")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("itspaint-print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [NSPrintInfo.AttributeKey: Any] = [
            .jobDisposition: NSPrintInfo.JobDisposition.save, .jobSavingURL: url
        ]
        // Settings that fell on the floor would send this to a real printer.
        let operation = try document.printOperation(withSettings: settings)
        try #require(operation.printInfo.jobDisposition == .save)

        document.print(withSettings: settings, showPrintPanel: false, delegate: nil,
                       didPrint: nil, contextInfo: nil)

        // The job ends the activity it runs in, so a free queue is a finished file.
        try #require(try await queueIsFree(document), "printing left the document's queue jammed")
        let opened = try PDFCodec.open(contentsOf: url)
        return (opened.bitmap, opened.source.pageCount)
    }

    /// By fraction of the page, because the paper size is the machine's own. Asserted
    /// through a `let`: a failed `#expect` around this call describes its arguments,
    /// and describing a whole page of pixels takes over a minute.
    private func isInked(_ page: Bitmap, x: Double, y: Double) -> Bool {
        let point = PixelPoint(x: Int(Double(page.width) * x), y: Int(Double(page.height) * y))
        return page.pixel(at: point).map { $0.r < 60 && $0.g < 60 && $0.b < 60 } ?? false
    }

    @Test("A print job is the canvas, centred on one page")
    func printsTheCanvas() async throws {
        let document = DrawingDocument()
        document.model.load(canvas: Bitmap(width: 200, height: 100, fill: .black), metadata: nil)

        let printed = try await printed(document)

        let centre = isInked(printed.page, x: 0.5, y: 0.5)
        let margin = isInked(printed.page, x: 0.03, y: 0.03)
        #expect(printed.pageCount == 1)
        #expect(centre, "the canvas is not on the page")
        #expect(!margin, "the canvas ran into the margin")
    }

    @Test("A canvas wider than the paper shrinks onto one page, end to end")
    func wideCanvasFitsThePage() async throws {
        let document = DrawingDocument()
        // Black at both ends and white between. Cut off instead of shrunk, the left
        // end alone would run across the page.
        var canvas = Bitmap(width: 4000, height: 300, fill: .white)
        let end = Bitmap(width: 400, height: 300, fill: .black)
        canvas.composite(end, at: PixelPoint(x: 0, y: 0))
        canvas.composite(end, at: PixelPoint(x: 3600, y: 0))
        document.model.load(canvas: canvas, metadata: nil)

        let printed = try await printed(document)

        #expect(printed.pageCount == 1, "the canvas was cut across pages")
        let inked = stride(from: 0.0, to: 1.0, by: 0.01).filter { isInked(printed.page, x: $0, y: 0.5) }
        let centre = isInked(printed.page, x: 0.5, y: 0.5)
        #expect((inked.first ?? 1) < 0.3, "the left end is not on the page")
        #expect((inked.last ?? 0) > 0.7, "the right end is not on the page")
        #expect(!centre, "the canvas was cut off, not shrunk")
    }

    @Test("A paste still floating is on the page, and printing leaves it floating")
    func printsAFloatingPaste() async throws {
        let document = DrawingDocument()
        let undo = try #require(document.undoManager)
        document.model.load(canvas: Bitmap(width: 100, height: 100, fill: .white), metadata: nil)
        document.model.noteChange(document.model.engine.paste(Bitmap(width: 100, height: 100, fill: .black)))
        #expect(document.model.floating != nil)
        // A test has no run-loop turn to close the automatic group a paste may
        // open; close it the way the end of the paste's event would.
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        try await Task.sleep(for: .milliseconds(50))
        let stepsBefore = document.model.engine.canUndo

        let printed = try await printed(document)

        let pasted = isInked(printed.page, x: 0.5, y: 0.5)
        #expect(pasted, "what was on screen is not what printed")
        #expect(document.model.floating != nil, "printing is not an edit")
        #expect(document.model.engine.canUndo == stepsBefore)
    }

    /// Text lives over the paint layer, so `engine.canvas` would print a blank page.
    @Test("Text still being typed is on the page")
    func printsAnOpenTextBox() async throws {
        let document = DrawingDocument()
        document.model.load(canvas: Bitmap(width: 300, height: 200, fill: .white), metadata: nil)
        // What the editor does on every keystroke: in the picture, with no undo step yet.
        let object = TextObject(frame: PixelRect(x: 20, y: 20, width: 260, height: 160), runs: [
            TextRun(text: "HH", style: .init(fontName: "Helvetica", pointSize: 96))
        ])
        document.model.noteVisualChange(document.model.engine.upsertTextObject(object, registerUndo: false))

        let printed = try await printed(document)

        let lettered = printed.page.pixels.contains { $0.r < 60 && $0.g < 60 && $0.b < 60 }
        #expect(lettered, "the text is not on the page")
    }
}
