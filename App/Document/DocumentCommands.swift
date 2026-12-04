import AppKit
import PaintKit

/// Writes one immutable canvas snapshot to the sandbox's temporary directory
/// for the system share sheet. Keeping this at the file boundary lets the
/// codec stream straight to disk instead of retaining encoded PNG data beside
/// the bitmap in memory.
enum ShareImageWriter {
    static func write(_ canvas: Bitmap, displayName: String) throws -> URL {
        let name = (displayName.isEmpty ? "Untitled" : displayName)
            .replacingOccurrences(of: "/", with: "-")
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("Share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let url = directory
            .appendingPathComponent(name)
            .appendingPathExtension("png")
        try ImageCodec.write(canvas, to: url, as: .png)
        return url
    }
}

/// Menu command implementations.
///
/// These live on the document because the document is in the responder chain
/// for its own windows. That is what makes each command act on the *frontmost*
/// drawing without any of them reaching for `NSApp.keyWindow` and guessing.
extension DrawingDocument {

    // MARK: - Tools

    /// One action for all eleven Tools items: the menu carries the tool in
    /// `representedObject`, so adding a tool never means adding a selector.
    @IBAction func selectToolFromMenu(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
              let kind = ToolKind(rawValue: raw)
        else { return }
        model.selectTool(kind)
    }

    /// Same trick for the fifteen shapes: the kind rides in `representedObject`.
    @IBAction func selectShapeFromMenu(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
              let kind = ShapeKind(rawValue: raw)
        else { return }
        model.selectShape(kind)
    }

    @IBAction func toggleToolbarEdge(_ sender: Any?) {
        model.chromeEdge = model.chromeEdge.toggled
    }

    @IBAction func increaseBrush(_ sender: Any?) { model.stepBrushSize(up: true) }
    @IBAction func decreaseBrush(_ sender: Any?) { model.stepBrushSize(up: false) }

    // MARK: - Text style

    /// ⌘B / ⌘I / ⌘U — arming the text tool as well as setting the trait, so
    /// they work from anywhere rather than only once you are already typing.
    @IBAction func toggleBold(_ sender: Any?) { model.toggleTextTrait(\.isTextBold) }
    @IBAction func toggleItalic(_ sender: Any?) { model.toggleTextTrait(\.isTextItalic) }
    @IBAction func toggleUnderline(_ sender: Any?) { model.toggleTextTrait(\.isTextUnderlined) }

    // MARK: - Colours

    @IBAction func swapColours(_ sender: Any?) { model.swapColours() }

    // MARK: - Clipboard and selection

    @IBAction func cut(_ sender: Any?) { model.cutSelection() }
    @IBAction func copy(_ sender: Any?) { model.copySelection() }
    @IBAction func paste(_ sender: Any?) { model.paste() }
    @IBAction func delete(_ sender: Any?) { model.deleteSelection() }
    @IBAction func selectAll(_ sender: Any?) { model.selectAll() }
    @IBAction func deselect(_ sender: Any?) { model.deselect() }
    @IBAction func invertSelection(_ sender: Any?) { model.invertSelection() }

    @IBAction func growSelection(_ sender: Any?) {
        guard let pixels = selectionAmount(
            title: "Grow Selection",
            message: "Expand the selection by this many pixels on every side."
        ) else { return }
        model.growSelection(by: pixels)
    }

    @IBAction func shrinkSelection(_ sender: Any?) {
        guard let pixels = selectionAmount(
            title: "Shrink Selection",
            message: "Contract the selection by this many pixels on every side."
        ) else { return }
        model.shrinkSelection(by: pixels)
    }

    private func selectionAmount(title: String, message: String) -> Int? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        input.stringValue = "1"
        input.isBezeled = true
        input.bezelStyle = .roundedBezel
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        guard alert.runModal() == .alertFirstButtonReturn,
              let amount = Int(input.stringValue), amount > 0
        else { return nil }
        return amount
    }

    // MARK: - View

    @IBAction func zoomIn(_ sender: Any?) { model.zoomIn() }
    @IBAction func zoomOut(_ sender: Any?) { model.zoomOut() }
    @IBAction func zoomActual(_ sender: Any?) { model.hasUserZoomed = true; model.zoom = 1 }

    @IBAction func zoomToFit(_ sender: Any?) {
        guard let size = windowControllers.first?.window?.contentView?.bounds.size else { return }
        // Subtract the docked chrome so "fit" fits the canvas area rather than
        // the window; fitting to the window would tuck the artwork under the
        // rail and inspector.
        model.zoomToFit(
            Tokens.Chrome.canvasArea(in: size, rail: model.chromeEdge)
        )
    }
    @IBAction func togglePixelGrid(_ sender: Any?) { model.showsGrid.toggle() }

    /// Off, or the last spacing used. The menu carries the sizes; this is the
    /// keystroke, and it should return you to the grid you were working on
    /// rather than to a default you did not pick.
    ///
    /// Remembered across documents and launches, because a grid is a property of
    /// the work someone is doing rather than of one file.
    @IBAction func toggleSnapToGrid(_ sender: Any?) {
        model.snapGrid = model.snapGrid == 0 ? Self.rememberedSnapGrid : 0
    }

    @IBAction func setSnapGrid(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        model.snapGrid = item.tag
        if item.tag > 0 { Self.rememberedSnapGrid = item.tag }
    }

    private static let snapGridDefaultsKey = "snapGrid"

    static var rememberedSnapGrid: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: snapGridDefaultsKey)
            return ToolSettings.snapGrids.contains(stored) ? stored : 16
        }
        set { UserDefaults.standard.set(newValue, forKey: snapGridDefaultsKey) }
    }

    /// ⇧⌘C opens the system colour panel. In canvas-first there is no permanent
    /// colour surface, so the keystroke is the guaranteed way in.
    @IBAction func showColours(_ sender: Any?) { model.presentSystemColourPicker(for: .foreground) }

    // MARK: - Image

    @IBAction func cropToSelection(_ sender: Any?) { model.cropToSelection() }
    @IBAction func trimBorders(_ sender: Any?) { model.trimBorders() }
    @IBAction func removeBackground(_ sender: Any?) { model.removeBackground() }
    @IBAction func showSizeSheet(_ sender: Any?) { model.isSizeSheetPresented = true }
    @IBAction func showRotateSheet(_ sender: Any?) { model.isRotateSheetPresented = true }

    @IBAction func showSignatureSheet(_ sender: Any?) { model.isSignatureSheetPresented = true }
    @IBAction func flipHorizontal(_ sender: Any?) { model.flipHorizontally() }
    @IBAction func flipVertical(_ sender: Any?) { model.flipVertically() }
    @IBAction func rotateRight(_ sender: Any?) { model.rotate(.clockwise90) }
    @IBAction func rotateLeft(_ sender: Any?) { model.rotate(.counterClockwise90) }
    @IBAction func rotateHalf(_ sender: Any?) { model.rotate(.half) }
    @IBAction func invertColours(_ sender: Any?) { model.invertColours() }
    @IBAction func clearImage(_ sender: Any?) { model.clearImage() }

    // MARK: - Sharing

    @IBAction func copyWholeImage(_ sender: Any?) { model.copyWholeImage() }

    /// The system share sheet, anchored to whatever asked for it.
    ///
    /// **Shares a file URL, not an `NSImage`.** The picker accepts both, but an
    /// in-memory image has no name — so AirDrop sends "Image", Mail attaches an
    /// untitled file, and Notes files it as an unnamed attachment. A real `.png`
    /// on disk named after the document gets the full service list *and* keeps
    /// the name at the other end, which is the whole point of sharing it.
    ///
    /// The file goes to a temporary directory the sandbox already grants, and
    /// the system copies it into whichever service the user picks.
    @IBAction func shareImage(_ sender: Any?) {
        guard model.finishTextEditing() else { return }
        guard let window = windowControllers.first?.window,
              let view = window.contentView
        else { return }

        let items: [Any]
        do {
            items = [try ShareImageWriter.write(model.canvas, displayName: displayName)]
        } catch {
            // Sharing is not worth failing over — fall back to the image
            // itself, which still reaches every service that takes one.
            guard let data = try? ImageCodec.encode(model.canvas, as: .png),
                  let image = NSImage(data: data)
            else { return }
            items = [image]
        }

        let picker = NSSharingServicePicker(items: items)
        // **Copy to Clipboard, at the top of the sheet.**
        //
        // macOS does not offer it: the share sheet lists AirDrop, Mail, Messages,
        // Photos and whatever extensions are installed, and the single most
        // common thing anyone does with a marked-up screenshot — paste it into
        // the chat window already open — is not in the list. It is the one
        // destination that needs no app at all, so it goes first.
        //
        // A delegate rather than a menu item because `NSSharingServicePicker`
        // owns its own list; `sharingServicePicker(_:sharingServicesForItems:proposedSharingServices:)`
        // is the supported way to add to it.
        shareDelegate = ClipboardSharing(canvas: model.canvas)
        picker.delegate = shareDelegate
        // Anchored to the control that invoked it where there is one, so the
        // popover points at the button rather than at the window's corner.
        if let button = sender as? NSView {
            picker.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else {
            let anchor = NSRect(
                x: view.bounds.maxX - Tokens.Space.safeInset,
                y: view.bounds.maxY - Tokens.Chrome.titleReserve,
                width: 1, height: 1
            )
            picker.show(relativeTo: anchor, of: view, preferredEdge: .minY)
        }
    }

    /// Reflect state in the menu: checkmarks for toggles, and disable the
    /// commands that genuinely cannot run right now. A menu that offers
    /// "Crop to Selection" with nothing selected teaches people to distrust it.
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(togglePixelGrid(_:)):
            menuItem.state = model.showsGrid ? .on : .off
            // The grid is meaningless until a pixel is comfortably bigger than
            // the line that would draw it.
            return model.zoom >= 4

        case #selector(toggleSnapToGrid(_:)):
            menuItem.state = model.snapGrid > 0 ? .on : .off
            // Available at any zoom, unlike the pixel grid: an alignment grid is
            // coarse enough to draw and to aim at when the whole picture is on
            // screen, which is where most markup happens.
            return true

        case #selector(setSnapGrid(_:)):
            menuItem.state = menuItem.tag == model.snapGrid ? .on : .off
            return true

        case #selector(zoomIn(_:)):
            return model.zoom < (EditorModel.zoomSteps.last ?? 1)
        case #selector(zoomOut(_:)):
            return model.zoom > (EditorModel.zoomSteps.first ?? 1)
        case #selector(zoomActual(_:)):
            return model.zoom != 1

        case #selector(cut(_:)), #selector(copy(_:)), #selector(delete(_:)),
             #selector(cropToSelection(_:)), #selector(deselect(_:)):
            return model.hasSelection

        case #selector(invertSelection(_:)):
            // Always available: with nothing selected it means "select all".
            return true

        case #selector(growSelection(_:)), #selector(shrinkSelection(_:)):
            return model.selection != nil

        case #selector(paste(_:)):
            // Menu validation runs as the menu opens, which is a fine moment to
            // look: change-count guarded, so this costs nothing when nobody has
            // copied anything.
            model.refreshClipboardState()
            return model.canPaste

        case #selector(selectShapeFromMenu(_:)):
            if model.isEditingText { return false }
            menuItem.state = (menuItem.representedObject as? String) == model.shapeKind.rawValue ? .on : .off
            return true

        case #selector(toggleToolbarEdge(_:)):
            menuItem.title = "Move Toolbar to the \(model.chromeEdge.toggled.displayName)"
            return true

        case #selector(selectToolFromMenu(_:)):
            // Unmodified tool letters must reach the native text editor.
            if model.isEditingText { return false }
            // Tick the active tool, so the menu is also where you check which
            // of thirteen unlabelled glyphs is currently armed.
            menuItem.state = (menuItem.representedObject as? String) == model.tool.rawValue ? .on : .off
            return true

        case #selector(swapColours(_:)):
            return !model.isEditingText

        case #selector(increaseBrush(_:)), #selector(decreaseBrush(_:)):
            return model.tool.usesBrushSize && !model.isEditingText

        // Ticked when armed, whichever tool is in hand — pressing ⌘B with the
        // brush selected arms bold text, so the menu has to say so.
        case #selector(toggleBold(_:)):
            menuItem.state = model.isTextBold ? .on : .off
            return true
        case #selector(toggleItalic(_:)):
            menuItem.state = model.isTextItalic ? .on : .off
            return true
        case #selector(toggleUnderline(_:)):
            menuItem.state = model.isTextUnderlined ? .on : .off
            return true


        default:
            return super.validateMenuItem(menuItem)
        }
    }
}

/// The Copy to Clipboard entry in the share sheet, and the thing that performs it.
///
/// **Held by the document, not created inline.** `NSSharingServicePicker` keeps
/// only a weak reference to its delegate, so a delegate that lives for the length
/// of the `show(...)` call is deallocated before the sheet has finished asking it
/// anything — the item simply never appears, with no error and nothing to debug.
final class ClipboardSharing: NSObject, NSSharingServicePickerDelegate {
    private let canvas: Bitmap

    init(canvas: Bitmap) {
        self.canvas = canvas
    }

    func sharingServicePicker(
        _ picker: NSSharingServicePicker,
        sharingServicesForItems items: [Any],
        proposedSharingServices proposed: [NSSharingService]
    ) -> [NSSharingService] {
        let copy = NSSharingService(
            title: "Copy to Clipboard",
            // `doc.on.clipboard` is the glyph the header's own Paste button uses,
            // so the two ends of the same round trip look like each other.
            image: NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
                ?? NSImage(),
            alternateImage: nil
        ) { [canvas] in
            guard let data = try? ImageCodec.encode(canvas, as: .png),
                  let image = NSImage(data: data)
            else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            // Both, deliberately: `NSImage` is what a text field or a chat window
            // pastes, and the raw PNG is what an app that wants the file format
            // reads. Writing only the image loses the alpha channel in some
            // receivers.
            pasteboard.writeObjects([image])
            pasteboard.setData(data, forType: .png)
        }
        return [copy] + proposed
    }
}
