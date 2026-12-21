import AppKit
import PaintKit

/// The drawing surface.
///
/// AppKit rather than a SwiftUI `Canvas`: this view needs precise mouse-down /
/// dragged / up sequencing, separate right-button tracking, modifier flags
/// mid-drag, pressure, and rect-scoped invalidation. SwiftUI's gesture system
/// abstracts exactly the details a paint tool depends on.
final class CanvasNSView: NSView {

    var model: EditorModel? {
        didSet {
            guard model !== oldValue else { return }
            paintedRevision = -1
            cachedRevision = -1
            opaqueRevision = -1
            updateViewOptions()
            model?.onTextStyleChanged = { [weak self] change in self?.applyTextStyle(change) }
            model?.onFinishTextEditing = { [weak self] in _ = self?.commitText() }
            model?.onSaveTextEditing = { [weak self] in self?.checkpointText() ?? true }
            model?.onCancelTextEditing = { [weak self] in self?.cancelText() }
            invalidateCanvasSize()
        }
    }

    /// Cached snapshot of the canvas. Rebuilt only when the pixels change, not
    /// on every scroll or window resize.
    ///
    /// It shares the canvas's buffer, so while it is held the engine's next
    /// write copies the whole canvas away from it. The drag paths drop it with
    /// `releaseCanvasSnapshot()` before they write, which keeps every frame after
    /// the first proportional to the brush. The first write copies once anyway,
    /// because the engine keeps the pre-stroke canvas for undo.
    private var cachedImage: CGImage?
    private var cachedRevision: Int = -1

    /// Floating content is cached separately: dragging a pasted image changes
    /// its position every frame but never its pixels, so re-encoding it on each
    /// mouse-moved event would be pure waste.
    private var cachedFloatingImage: CGImage?
    private var cachedFloatingBitmap: Bitmap?

    /// Instant Alpha can expose thousands of pixel edges. Cache its path so the
    /// marching-ant timer only changes the dash phase, not the geometry.
    ///
    /// Traced once per selection in pixel units, and scaled per zoom, because
    /// the trace walks the whole mask and a pinch changes the zoom every event.
    private var cachedSelectionOutline: CGPath?
    private var cachedOutlineSelection: Selection?
    private var cachedScaledOutline: CGPath?
    private var cachedOutlineZoom: Double = -1

    /// Set while a pinch or ⌘-scroll is changing the scale. Below 100%, `.high`
    /// resamples the whole visible image for every new scale, which is tens of
    /// milliseconds a frame on a large canvas; the gesture draws at `.low` and
    /// one sharp frame follows when it settles.
    private var isZoomSettling = false
    private var zoomSettleTimer: Timer?

    private var activeButton: PointerButton?
    private var isShiftHeld: Bool = false
    private var marchingAntsPhase: CGFloat = 0
    private var antsTimer: Timer?
    private var isSpaceHeld = false
    private var panOrigin: NSPoint?
    private var panScroll: NSPoint?

    // MARK: - Geometry

    /// Canvas row 0 is the top row, so the view matches image coordinates and
    /// nothing downstream has to flip.
    override var isFlipped: Bool { true }

    /// A soft drop shadow and a hairline, so the artwork reads as a sheet
    /// resting on the window rather than a rectangle butted against it.
    ///
    /// Drawn by the layer rather than inside `draw(_:)` because a view cannot
    /// paint outside its own bounds — and the whole point is the falloff
    /// *around* the canvas edge.
    private func installSheetShadow() {
        wantsLayer = true
        guard let layer else { return }
        layer.masksToBounds = false
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 22
        layer.shadowOffset = CGSize(width: 0, height: -6)
        layer.borderWidth = 0.5
        layer.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        updateShadowPath()
    }

    /// Tell Core Animation the silhouette instead of making it find one.
    ///
    /// Without a path, a shadow on a non-masking layer is computed by rendering
    /// the layer offscreen and blurring its alpha — over the whole canvas, every
    /// time it is dirtied. The canvas is a rectangle and always has been, so the
    /// search is pure waste. Re-set whenever the frame changes, because a stale
    /// path would draw the shadow of the previous canvas size.
    private func updateShadowPath() {
        guard let layer else { return }
        layer.shadowPath = CGPath(rect: bounds, transform: nil)
    }

    override var acceptsFirstResponder: Bool { true }

    var zoom: Double = 1 {
        didSet {
            guard zoom != oldValue else { return }
            if let editor = textEditor, let box = textBox {
                let runs = TextContent.runs(editor.attributedString(), zoom: oldValue)
                editor.contentZoom = zoom
                let selection = editor.selectedRange()
                editor.textStorage?.setAttributedString(TextContent.attributed(runs, zoom: zoom))
                editor.typingAttributes = TextContent.attributes(model?.engine.settings.textStyle ?? .init(), zoom: zoom)
                editor.setSelectedRange(selection)
                setEditorFrame(editor, box: box)
            }
            invalidateCanvasSize()
        }
    }

    func invalidateCanvasSize() {
        guard let model else { return }
        let size = NSSize(
            width: Double(model.engine.canvas.width) * zoom,
            height: Double(model.engine.canvas.height) * zoom
        )
        guard frame.size != size else { return }
        setFrameSize(size)
        updateShadowPath()
        // Re-run the clip view's centring. Without this the scroll view
        // keeps the origin it computed when the document view was still
        // zero-sized, and the artwork sits off to one side.
        if let scrollView = enclosingScrollView {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        needsDisplay = true
    }

    /// Scroll newly floating content into view.
    ///
    /// Paste and drop place content at the engine's own origin, which on a
    /// zoomed or scrolled canvas is routinely nowhere near what the user is
    /// looking at — and a paste you cannot see is indistinguishable from a
    /// paste that did not happen. Only the *arrival* of floating content
    /// scrolls; dragging it changes the origin every frame, and chasing that
    /// would take the canvas away from under the pointer mid-gesture.
    func revealFloatingIfNeeded() {
        let floating = model?.floating
        defer { wasFloating = floating != nil }
        guard !wasFloating, let floating else { return }

        let frame = floating.frame
        scrollToVisible(NSRect(
            x: Double(frame.minX) * zoom,
            y: Double(frame.minY) * zoom,
            width: Double(frame.width) * zoom,
            height: Double(frame.height) * zoom
        ).insetBy(dx: -Self.revealMargin, dy: -Self.revealMargin))
    }

    private var wasFloating = false
    /// Enough room around revealed content for its resize handles.
    private static let revealMargin: CGFloat = 24

    /// Repaint for a change that did not come through this view — a menu
    /// command, an undo, a document revert.
    ///
    /// SwiftUI re-runs the representable on *every* observed change, including
    /// the pointer moving, so an unconditional repaint here would undo the
    /// rect-scoped invalidation the rest of this file is built around and cost
    /// a full-canvas redraw per mouse-moved event. Edits made through this view
    /// have already invalidated their own dirty rect and recorded the revision.
    @discardableResult
    func repaintIfChanged(revision: Int) -> Bool {
        guard revision != paintedRevision else { return false }
        paintedRevision = revision
        needsDisplay = true
        return true
    }

    /// Revision this view has already scheduled a repaint for.
    private var paintedRevision = -1

    /// Convert a view point to canvas pixel coordinates.
    private func pixelPoint(from viewPoint: NSPoint) -> PixelPoint {
        PixelPoint(
            x: Int((viewPoint.x / zoom).rounded(.down)),
            y: Int((viewPoint.y / zoom).rounded(.down))
        )
    }

    private func pixelPoint(for event: NSEvent) -> PixelPoint {
        pixelPoint(from: convert(event.locationInWindow, from: nil))
    }

    // MARK: - Drawing

    /// Nearest-neighbour when magnified. A paint app that blurs its own pixels
    /// at 800% is lying to the user about what they drew.
    private var interpolation: CGInterpolationQuality {
        if zoom >= 1 { return .none }
        // A live resize only rescales while the canvas is still fitting the
        // window; at a zoom the user picked, it redraws at the same scale.
        let refitting = inLiveResize && model?.hasUserZoomed == false
        return isZoomSettling || refitting ? .low : .high
    }

    /// Blit the canvas, cropped to `dirtyRect` where that is exact.
    ///
    /// A crop shares the snapshot's buffer, so it costs nothing to make, and
    /// Core Graphics then draws the pixels a stroke touched rather than the
    /// whole canvas on every frame. That is pixel-identical at `.none` and
    /// `.low`. At `.high` it is not: the downsampler's phase follows the
    /// image's own extent, so a cropped patch resamples differently from its
    /// surroundings, and that case keeps drawing the whole image under the clip.
    private func drawCanvas(_ image: CGImage, in dirtyRect: NSRect, context: CGContext, canvas: Bitmap) {
        guard canvas.width > 0, canvas.height > 0 else { return }
        // Scale from the frame, which is what the full-image blit stretched to.
        let sx = bounds.width / Double(canvas.width)
        let sy = bounds.height / Double(canvas.height)
        guard sx > 0, sy > 0 else { return }
        let quality = interpolation
        guard quality != .high else {
            context.saveGState()
            context.interpolationQuality = quality
            context.setShouldAntialias(false)
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: bounds.size))
            context.restoreGState()
            return
        }
        // Real neighbours for `.low` to sample at the crop's edge, however far
        // it is downscaling.
        let margin = Int((4 / min(sx, 1)).rounded(.up)) + 2
        let minX = Int((dirtyRect.minX / sx).rounded(.down)) - margin
        let minY = Int((dirtyRect.minY / sy).rounded(.down)) - margin
        let maxX = Int((dirtyRect.maxX / sx).rounded(.up)) + margin
        let maxY = Int((dirtyRect.maxY / sy).rounded(.up)) + margin
        let part = PixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .intersection(canvas.bounds)
        guard !part.isEmpty,
              let crop = image.cropping(to: CGRect(
                  x: part.minX, y: part.minY, width: part.width, height: part.height
              ))
        else { return }

        context.saveGState()
        context.interpolationQuality = quality
        context.setShouldAntialias(false)
        // The view is flipped; CGImage draws bottom-up, so flip back for the blit.
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(crop, in: CGRect(
            x: Double(part.minX) * sx,
            y: bounds.height - Double(part.maxY) * sy,
            width: Double(part.width) * sx,
            height: Double(part.height) * sy
        ))
        context.restoreGState()
    }

    /// Whole-canvas opacity for `opaqueRevision`, so the redraws that cover most
    /// of the canvas (a zoom step, a scroll, a window resize) scan it once per
    /// edit rather than once per frame.
    private var opaqueRevision = -1
    private var canvasIsOpaque = false

    /// Whether every canvas pixel under `dirtyRect` is opaque.
    ///
    /// A small rect is scanned directly, which is what a stroke frame repaints;
    /// a large one takes the cached whole-canvas answer. The margin is the one
    /// `drawCanvas` crops with, since a downscaled draw samples that far past
    /// the rect's edge and a transparent pixel there shows through.
    private func isCanvasOpaque(under dirtyRect: NSRect, model: EditorModel) -> Bool {
        // Text only ever adds paint, unless a run is set in a clear colour and
        // cuts a hole. Short of that the paint layer answers, without a render.
        guard !model.engine.textObjects.contains(where: { $0.runs.contains { $0.style.colour.alpha == 0 } })
        else { return false }
        let canvas = model.engine.canvas
        guard canvas.width > 0, canvas.height > 0 else { return false }
        let sx = bounds.width / Double(canvas.width)
        let sy = bounds.height / Double(canvas.height)
        guard sx > 0, sy > 0 else { return false }
        let margin = Int((4 / min(sx, 1)).rounded(.up)) + 2
        let minX = Int((dirtyRect.minX / sx).rounded(.down)) - margin
        let minY = Int((dirtyRect.minY / sy).rounded(.down)) - margin
        let maxX = Int((dirtyRect.maxX / sx).rounded(.up)) + margin
        let maxY = Int((dirtyRect.maxY / sy).rounded(.up)) + margin
        let region = PixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .intersection(canvas.bounds)
        guard region.area * 4 >= canvas.bounds.area else { return canvas.isOpaque(in: region) }
        if opaqueRevision != model.revision {
            canvasIsOpaque = canvas.isOpaque(in: canvas.bounds)
            opaqueRevision = model.revision
        }
        return canvasIsOpaque
    }

    /// Let go of the snapshot before the engine writes. See `cachedImage`.
    private func releaseCanvasSnapshot() {
        cachedImage = nil
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        // The resize drew at `.low`; this is the sharp frame.
        if zoom < 1 { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model,
              let context = NSGraphicsContext.current?.cgContext
        else { return }

        if cachedRevision != model.revision || cachedImage == nil {
            cachedImage = model.engine.renderedCanvas(excluding: textEditor == nil ? nil : editingTextID).makeCGImage()
            cachedRevision = model.revision
        }
        guard let image = cachedImage else { return }

        // The checkerboard only shows where the canvas lets it through. Under an
        // opaque screenshot, which is most of them, it was fill work on every
        // full redraw that nobody could see.
        if !isCanvasOpaque(under: dirtyRect, model: model) {
            drawTransparencyGrid(in: dirtyRect, context: context)
        }
        drawCanvas(image, in: dirtyRect, context: context, canvas: model.engine.canvas)

        drawFloatingContent(context: context, model: model)

        // Under the marquee, over the artwork: it is a guide, not a mark.
        if model.snapGrid > 1 {
            drawSnapGrid(in: dirtyRect, context: context, spacing: model.snapGrid)
        }

        if model.showsGrid && zoom >= 4 {
            drawPixelGrid(in: dirtyRect, context: context)
        }

        drawMarquee(context: context, model: model)
        if let textBox {
            let frame = CGRect(
                x: Double(textBox.minX) * zoom, y: Double(textBox.minY) * zoom,
                width: Double(textBox.width) * zoom, height: Double(textBox.height) * zoom
            )
            // Ants only while the box is being dragged out — once the editor is
            // up it draws its own caret and the ants would fight it. The
            // **handles stay**, because they are the only thing saying the box
            // can be resized, which is the whole reason it reads as an object
            // rather than a place where letters happen to appear.
            if textEditor == nil {
                drawAnts(around: frame, context: context)
            } else {
                // A quiet frame around the live box, so the draggable border is
                // visible rather than something you have to be told about. The
                // handles alone imply "resizable" but not "movable".
                context.saveGState()
                context.setShouldAntialias(false)
                context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor)
                context.setLineWidth(1)
                context.stroke(frame.insetBy(dx: -0.5, dy: -0.5))
                context.restoreGState()
                drawHandles(around: frame, context: context, always: true)
            }
        }
        drawBrushPreview(context: context, model: model)
        drawPixelCursor(context: context, model: model)
        drawLoupe(over: image, in: dirtyRect, context: context, model: model)
    }

    // MARK: - View overlays

    private var showsLoupe = false
    private var gridVisible = false
    private var gridSpacing = 0
    private var hoverPoint: NSPoint?
    private var hoverInWindow: NSPoint?
    private static let lensRadius: CGFloat = 60

    /// These toggles are view state. Changing one never advances the document
    /// revision or rebuilds the cached artwork.
    func updateViewOptions() {
        guard let model else { return }
        if showsLoupe != model.showsLoupe {
            showsLoupe = model.showsLoupe
            if let hoverPoint { invalidateLens(at: hoverPoint) }
        }
        if gridVisible != model.showsGrid || gridSpacing != model.snapGrid {
            gridVisible = model.showsGrid
            gridSpacing = model.snapGrid
            needsDisplay = true
        }
    }

    private func lens(at point: NSPoint) -> CGRect {
        let radius = Self.lensRadius
        return CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
    }

    private func invalidateLens(at point: NSPoint) {
        setNeedsDisplay(lens(at: point).insetBy(dx: -3, dy: -3))
    }

    private func moveLoupe(to point: NSPoint?) {
        guard point != hoverPoint else { return }
        if showsLoupe {
            if let hoverPoint { invalidateLens(at: hoverPoint) }
            if let point { invalidateLens(at: point) }
        }
        hoverPoint = point
        hoverInWindow = point.map { convert($0, to: nil) }
    }

    private func drawLoupe(over image: CGImage, in dirty: NSRect, context: CGContext, model: EditorModel) {
        guard showsLoupe, let centre = hoverPoint, bounds.contains(centre),
              activeButton == nil, panOrigin == nil, textOrigin == nil, textEditor == nil,
              !model.engine.isDrawing else { return }
        let circle = lens(at: centre)
        guard dirty.intersects(circle.insetBy(dx: -3, dy: -3)) else { return }

        // Centre the pixel the tool will hit, even at a fractional fit zoom.
        // Read a small crop from each cached image, without ants or handles.
        let pixel = pixelPoint(from: centre)
        let pitch = max(8, (zoom * 2).rounded(.up))
        let reach = Int(ceil(Self.lensRadius / pitch))
        let sample = PixelRect(x: pixel.x - reach, y: pixel.y - reach,
                               width: reach * 2 + 1, height: reach * 2 + 1)
            .intersection(model.engine.canvas.bounds)
        func drawSample(_ source: CGImage, at origin: PixelPoint) {
            let part = sample.intersection(PixelRect(
                x: origin.x, y: origin.y, width: source.width, height: source.height
            ))
            guard !part.isEmpty, let crop = source.cropping(to: CGRect(
                x: part.x - origin.x, y: part.y - origin.y, width: part.width, height: part.height
            )) else { return }
            context.draw(crop, in: CGRect(
                x: (CGFloat(part.minX - pixel.x) - 0.5) * pitch,
                y: (CGFloat(pixel.y - part.maxY) + 0.5) * pitch,
                width: CGFloat(part.width) * pitch, height: CGFloat(part.height) * pitch
            ))
        }

        context.saveGState()
        context.addEllipse(in: circle)
        context.clip()
        drawTransparencyGrid(in: circle, context: context)
        context.translateBy(x: centre.x, y: centre.y)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        drawSample(image, at: .zero)
        if let floating = model.floating, let overlay = cachedFloatingImage {
            drawSample(overlay, at: floating.origin)
        }
        context.restoreGState()

        // A double rim stays legible on both white documents and dark screenshots.
        let cell = CGRect(x: centre.x - pitch / 2, y: centre.y - pitch / 2, width: pitch, height: pitch)
        context.saveGState()
        for (colour, width) in [(NSColor.white, 3.0), (.black, 1.0)] {
            context.setStrokeColor(colour.cgColor)
            context.setLineWidth(width)
            context.strokeEllipse(in: circle)
            context.stroke(cell)
        }
        context.restoreGState()
    }

    /// A quiet semantic checkerboard under alpha, clipped to the dirty rect.
    ///
    /// Transparency that renders as plain white is invisible feedback. Using
    /// system colours keeps the grid legible in both appearances without adding
    /// another accent to the canvas.
    private func drawTransparencyGrid(in dirtyRect: NSRect, context: CGContext) {
        // Clipped to the view's own bounds, not painted across the whole dirty
        // rect. The layer deliberately does not mask — that is what lets the
        // sheet shadow fall outside the artwork — and AppKit pads the dirty
        // rect to cover that shadow, so filling it directly laid a band of
        // checkerboard along the top and bottom edges of every document,
        // outside the canvas, where there is no transparency to report.
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }

        let tile = Tokens.Size.transparencyTile
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(NSColor.controlBackgroundColor.cgColor)
        context.fill(rect)
        context.setFillColor(NSColor.separatorColor.withAlphaComponent(0.22).cgColor)

        let startColumn = Int(floor(rect.minX / tile))
        let endColumn = Int(ceil(rect.maxX / tile))
        let startRow = Int(floor(rect.minY / tile))
        let endRow = Int(ceil(rect.maxY / tile))
        for row in startRow..<endRow {
            for column in startColumn..<endColumn where (row + column).isMultiple(of: 2) {
                context.fill(CGRect(
                    x: CGFloat(column) * tile,
                    y: CGFloat(row) * tile,
                    width: tile,
                    height: tile
                ))
            }
        }
        context.restoreGState()
    }

    /// The exact footprint the next stroke will cover, followed under the
    /// pointer.
    ///
    /// This is the whole "raw pixel control" promise made visible: you can see
    /// which pixels you are about to change *before* you commit, at any zoom.
    /// Without it a 32px brush is a guess, and a 1px pencil at 800% is a guess
    /// about which cell the crosshair is really in.
    ///
    /// Drawn as a light casing under a dark ring for the same reason the
    /// marching ants are two-stroke: a single colour vanishes against whichever
    /// artwork it happens to cross.
    private func drawBrushPreview(context: CGContext, model: EditorModel) {
        guard !isSpaceHeld, panOrigin == nil,
              let point = model.pointerPosition,
              model.tool.showsBrushPreview
        else { return }

        // The nib, not the brush: this runs on every mouse-moved event and the
        // ring needs the footprint's outline, not its coverage mask.
        let nib = model.engine.settings.nib
        let extent = Brush.extent(size: nib.size)
        let rect = CGRect(
            x: Double(point.x + extent.minX) * zoom,
            y: Double(point.y + extent.minY) * zoom,
            width: Double(extent.width) * zoom,
            height: Double(extent.height) * zoom
        )
        // Below a couple of points on screen the ring is noise, not information;
        // the crosshair alone is more precise.
        guard rect.width >= 3 else { return }

        context.saveGState()
        context.setShouldAntialias(nib.shape != .square)

        let path: CGPath = nib.shape == .square
            ? CGPath(rect: rect.insetBy(dx: 0.5, dy: 0.5), transform: nil)
            : CGPath(ellipseIn: rect.insetBy(dx: 0.5, dy: 0.5), transform: nil)

        context.addPath(path)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(2.5)
        context.strokePath()

        context.addPath(path)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.restoreGState()
    }

    /// The single pixel under the pointer, once zoomed far enough that a pixel
    /// is a visible cell. Pixel art lives or dies on knowing exactly which cell
    /// you are on.
    private func drawPixelCursor(context: CGContext, model: EditorModel) {
        guard zoom >= 4, let point = model.pointerPosition else { return }
        let rect = CGRect(
            x: Double(point.x) * zoom, y: Double(point.y) * zoom,
            width: zoom, height: zoom
        ).insetBy(dx: 0.5, dy: 0.5)

        context.saveGState()
        context.setShouldAntialias(false)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        context.setLineWidth(2)
        context.stroke(rect)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(1)
        context.stroke(rect)
        context.restoreGState()
    }

    /// Floating content is composited at draw time rather than written into the
    /// canvas. That is what makes moving a pasted image free and cancelling it
    /// leave no trace.
    private func drawFloatingContent(context: CGContext, model: EditorModel) {
        guard let floating = model.floating else {
            cachedFloatingImage = nil
            cachedFloatingBitmap = nil
            return
        }

        // A resize renders the float's pixels only when the drag ends. Until
        // then the original is scaled into the frame here, which Core Graphics
        // does for the cost of the blit.
        let source = floating.isSettled ? floating.rendered : floating.original
        if cachedFloatingBitmap != source {
            cachedFloatingImage = source.makeCGImage()
            cachedFloatingBitmap = source
        }
        guard let image = cachedFloatingImage else { return }

        let frame = CGRect(
            x: Double(floating.origin.x) * zoom,
            y: Double(floating.origin.y) * zoom,
            width: Double(floating.frame.width) * zoom,
            height: Double(floating.frame.height) * zoom
        )

        context.saveGState()
        context.interpolationQuality = floating.isSettled
            ? interpolation
            : (floating.scaling == .nearest ? .none : .high)
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        let flipped = CGRect(
            x: frame.minX, y: bounds.height - frame.maxY,
            width: frame.width, height: frame.height
        )
        context.draw(image, in: flipped)
        context.restoreGState()

        drawAnts(around: frame, context: context)
        drawHandles(around: frame, context: context)
    }

    /// Resize handles: white squares with a dark outline, drawn at a constant
    /// **screen** size so they stay grabbable at any zoom.
    ///
    /// Derived from the on-screen rect rather than from a selection, because
    /// the text box gets the same eight handles and the same look — a box you
    /// can drag by its corners should not be signalled two different ways
    /// depending on which tool made it.
    private func drawHandles(around frame: CGRect, context: CGContext, always: Bool = false) {
        // Below this the handles would cover the content they resize; the
        // engine's hit-testing caps its tolerance the same way.
        // A text box always shows them: it has a margin to hold them, and its
        // handles answer the pointer at every size.
        guard always || (frame.width > Self.handleScreenSize * 3
                         && frame.height > Self.handleScreenSize * 3) else { return }

        context.saveGState()
        context.setShouldAntialias(true)
        let size = Self.handleScreenSize
        let midX = frame.midX
        let midY = frame.midY
        let centres = [
            CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: midX, y: frame.minY),
            CGPoint(x: frame.maxX, y: frame.minY), CGPoint(x: frame.minX, y: midY),
            CGPoint(x: frame.maxX, y: midY), CGPoint(x: frame.minX, y: frame.maxY),
            CGPoint(x: midX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY),
        ]

        for centre in centres {
            let rect = CGRect(
                x: centre.x - size / 2, y: centre.y - size / 2,
                width: size, height: size
            )
            let path = CGPath(
                roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil
            )
            context.addPath(path)
            context.setFillColor(NSColor.white.cgColor)
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.setLineWidth(1)
            context.strokePath()
        }
        context.restoreGState()
    }

    private static let handleScreenSize: CGFloat = 8

    private func drawMarquee(context: CGContext, model: EditorModel) {
        guard model.floating == nil else { return }
        if let base = model.engine.selectionBase { drawSelectionOutline(base, context: context) }
        guard let selection = model.selection, !selection.isEmpty else { return }

        // An ellipse being dragged out draws as the ellipse it is. Tracing its
        // mask walks the whole box, and the mask is new on every move; the
        // traced outline takes over, once, at mouse-up.
        if !selection.isRectangular, model.selectionKind == .ellipse, let box = model.engine.marqueeBox {
            let rect = CGRect(
                x: Double(box.minX) * zoom, y: Double(box.minY) * zoom,
                width: Double(box.width) * zoom, height: Double(box.height) * zoom
            )
            drawAnts(along: CGPath(ellipseIn: rect, transform: nil), context: context)
            return
        }

        // A lasso's ants follow the outline the user actually traced. Drawing
        // its bounding box would tell them the selection is a rectangle, which
        // is exactly the lie the freeform tool exists to avoid.
        if !selection.isRectangular, model.lassoPath.count > 2 {
            let path = CGMutablePath()
            let points = model.lassoPath
            path.move(to: CGPoint(x: Double(points[0].x) * zoom, y: Double(points[0].y) * zoom))
            for point in points.dropFirst() {
                path.addLine(to: CGPoint(x: Double(point.x) * zoom, y: Double(point.y) * zoom))
            }
            path.closeSubpath()
            drawAnts(along: path, context: context)
            return
        }
        drawSelectionOutline(selection, context: context)
    }

    private func drawSelectionOutline(_ selection: Selection, context: CGContext) {
        if !selection.isRectangular, let path = maskedOutline(for: selection) {
            drawAnts(along: path, context: context)
            return
        }

        let bounds = selection.bounds
        drawAnts(
            around: CGRect(
                x: Double(bounds.minX) * zoom,
                y: Double(bounds.minY) * zoom,
                width: Double(bounds.width) * zoom,
                height: Double(bounds.height) * zoom
            ),
            context: context
        )
    }

    /// Every exposed edge of a masked selection, in view coordinates.
    ///
    /// A bounding box would lie about what Instant Alpha selected. Horizontal
    /// and vertical runs are joined before drawing, which keeps the path compact
    /// on large flat backgrounds while still tracing holes and isolated detail.
    private func maskedOutline(for selection: Selection) -> CGPath? {
        guard selection.mask != nil else { return nil }
        if cachedOutlineSelection != selection {
            cachedSelectionOutline = traceOutline(of: selection)
            cachedOutlineSelection = selection
            cachedScaledOutline = nil
        }
        if cachedScaledOutline == nil || cachedOutlineZoom != zoom {
            var scale = CGAffineTransform(scaleX: zoom, y: zoom)
            cachedScaledOutline = cachedSelectionOutline?.copy(using: &scale)
            cachedOutlineZoom = zoom
        }
        return cachedScaledOutline
    }

    /// The outline in canvas pixels. Walks the whole selection bounds.
    private func traceOutline(of selection: Selection) -> CGPath {
        let path = CGMutablePath()
        let bounds = selection.bounds

        @inline(__always)
        func selected(_ x: Int, _ y: Int) -> Bool {
            selection.coverage(at: PixelPoint(x: x, y: y)) > 0
        }

        func appendHorizontalRuns(y: Int, selectedSide: Int) {
            var runStart: Int?
            for x in bounds.minX...bounds.maxX {
                let hasEdge = x < bounds.maxX
                    && selected(x, y + selectedSide)
                    && !selected(x, y + selectedSide - (selectedSide == 0 ? 1 : -1))
                if hasEdge, runStart == nil { runStart = x }
                if !hasEdge, let start = runStart {
                    path.move(to: CGPoint(x: start, y: y))
                    path.addLine(to: CGPoint(x: x, y: y))
                    runStart = nil
                }
            }
        }

        func appendVerticalRuns(x: Int, selectedSide: Int) {
            var runStart: Int?
            for y in bounds.minY...bounds.maxY {
                let hasEdge = y < bounds.maxY
                    && selected(x + selectedSide, y)
                    && !selected(x + selectedSide - (selectedSide == 0 ? 1 : -1), y)
                if hasEdge, runStart == nil { runStart = y }
                if !hasEdge, let start = runStart {
                    path.move(to: CGPoint(x: x, y: start))
                    path.addLine(to: CGPoint(x: x, y: y))
                    runStart = nil
                }
            }
        }

        // Top and bottom edges of selected pixels.
        for y in bounds.minY...bounds.maxY {
            appendHorizontalRuns(y: y, selectedSide: 0)
            appendHorizontalRuns(y: y, selectedSide: -1)
        }
        // Left and right edges of selected pixels.
        for x in bounds.minX...bounds.maxX {
            appendVerticalRuns(x: x, selectedSide: 0)
            appendVerticalRuns(x: x, selectedSide: -1)
        }

        return path
    }

    /// Marching ants: a white base line under a dashed black line.
    ///
    /// Two passes rather than one, because a single-colour marquee disappears
    /// against whichever tone it happens to cross — and a selection you cannot
    /// see is a selection you will accidentally act on.
    private func drawAnts(around rect: CGRect, context: CGContext) {
        drawAnts(
            along: CGPath(rect: rect.insetBy(dx: -0.5, dy: -0.5), transform: nil),
            context: context,
            antialiased: false
        )
    }

    /// Ants along an arbitrary path, so rectangular and freeform selections
    /// share one treatment instead of drifting apart.
    private func drawAnts(along path: CGPath, context: CGContext, antialiased: Bool = true) {
        context.saveGState()
        context.setShouldAntialias(antialiased)

        context.addPath(path)
        context.setLineWidth(1.6)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineDash(phase: 0, lengths: [])
        context.strokePath()

        context.addPath(path)
        context.setLineWidth(1)
        context.setStrokeColor(NSColor.black.cgColor)
        context.setLineDash(phase: marchingAntsPhase, lengths: [4, 4])
        context.strokePath()
        context.restoreGState()
    }

    /// Animate the ants only while there is something to animate.
    ///
    /// Advances by a fraction of a dash on each tick at display cadence rather
    /// than a whole dash a few times a second. A coarse step reads as a strobe;
    /// this reads as motion. The timer is also scoped to the selection's own
    /// rect, so an idle canvas is never repainted for a marquee in one corner.
    ///
    /// Called from the representable's update as well as from gestures, so a
    /// selection or paste made from the menu bar marches too, and a deselect
    /// from the menu stops the timer.
    func updateAntsAnimation() {
        let needsAnts = model?.selection != nil || model?.floating != nil
        if needsAnts, antsTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let model = self.model else { return }
                    self.marchingAntsPhase =
                        (self.marchingAntsPhase + 0.8).truncatingRemainder(dividingBy: 8)

                    let region = model.floating?.frame ?? model.selectionBounds
                    guard let region else { return }
                    let padded = region.insetBy(-Int(Self.handleScreenSize))
                    self.setNeedsDisplay(
                        NSRect(
                            x: Double(padded.minX) * self.zoom,
                            y: Double(padded.minY) * self.zoom,
                            width: Double(padded.width) * self.zoom,
                            height: Double(padded.height) * self.zoom
                        )
                    )
                }
            }
            // Common mode keeps the ants moving during a scroll or a resize,
            // where a default-mode timer would freeze.
            RunLoop.main.add(timer, forMode: .common)
            antsTimer = timer
        } else if !needsAnts, antsTimer != nil {
            antsTimer?.invalidate()
            antsTimer = nil
        }
    }

    // MARK: - Drag and drop

    /// Accept images dropped from Finder, a browser, or any app that offers a
    /// bitmap. Dropping an image is the fastest possible way into the app's
    /// main job, so it lands as movable floating content rather than being
    /// flattened straight into the canvas.
    private static let droppedTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .png, .tiff,
    ]

    func enableDropping() {
        registerForDraggedTypes(Self.droppedTypes)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        canAccept(sender) ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        canAccept(sender) ? .copy : []
    }

    private func canAccept(_ sender: any NSDraggingInfo) -> Bool {
        Bitmap.canDecode(pasteboard: sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let model else { return false }
        let bitmap: Bitmap
        do {
            bitmap = try Bitmap(pasteboard: sender.draggingPasteboard)
        } catch {
            model.presentImageImportError(error)
            return false
        }

        // Drop where the pointer is, centred on it, so the image lands where
        // the user aimed rather than in the middle of the canvas.
        let drop = pixelPoint(from: convert(sender.draggingLocation, from: nil))
        model.dropImage(bitmap, centredOn: drop)
        window?.makeFirstResponder(self)
        needsDisplay = true
        return true
    }

    /// Stop the ants when the view leaves the window.
    ///
    /// The teardown lives here rather than in `deinit` because a nonisolated
    /// `deinit` cannot touch a main-actor, non-Sendable `Timer` under Swift 6 —
    /// and a repeating timer holding the view would keep it alive anyway, so
    /// the deinit would never run to release it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        grabWatch.forEach(NotificationCenter.default.removeObserver)
        grabWatch = []
        if window == nil {
            antsTimer?.invalidate()
            antsTimer = nil
        } else {
            installSheetShadow()
            updateAntsAnimation()
            // A trackpad scroll moves the document under a stationary pointer.
            if let clip = enclosingScrollView?.contentView {
                grabWatch.append(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let position = self.hoverInWindow else { return }
                        let point = self.convert(position, from: nil)
                        self.moveLoupe(to: self.visibleRect.contains(point) ? point : nil)
                    }
                })
            }
            // Command-Tab, a notification stealing focus, or a sheet opening can
            // take the key-up and the mouse-up to another window, so what was held
            // down is let go here rather than waited for.
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                grabWatch.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.letGoOfEverything() }
                })
            }
        }
    }

    /// Observers that end a held gesture when the window stops being the one it
    /// belongs to.
    private var grabWatch: [any NSObjectProtocol] = []

    /// A hairline grid, only once a pixel is comfortably larger than the line.
    /// The alignment grid, drawn wherever snapping is on.
    ///
    /// **At any zoom, unlike the pixel grid.** A 16px grid is still four points
    /// apart at 25%, which is coarse enough to see and to aim at, and fitting the
    /// whole picture on screen is where markup usually happens. The pixel grid
    /// hides below 4x because at 1x it would be a solid wash.
    ///
    /// Every fourth line is stronger. An even field of identical lines is hard
    /// to count across, and counting is the thing a grid is for — it is how you
    /// see that two boxes are three cells apart without measuring.
    private func drawSnapGrid(in dirtyRect: NSRect, context: CGContext, spacing: Int) {
        guard let model, Double(spacing) * zoom >= 3 else { return }
        context.saveGState()
        context.setShouldAntialias(false)
        context.setLineWidth(1 / (window?.backingScaleFactor ?? 2))

        func strokeLines(every step: Int, alpha: Double) {
            context.setStrokeColor(NSColor.separatorColor.withAlphaComponent(alpha).cgColor)
            context.beginPath()
            var column = max(0, Int(dirtyRect.minX / zoom) / step * step)
            while column <= min(model.engine.canvas.width, Int(dirtyRect.maxX / zoom) + step) {
                let x = Double(column) * zoom
                context.move(to: CGPoint(x: x, y: dirtyRect.minY))
                context.addLine(to: CGPoint(x: x, y: dirtyRect.maxY))
                column += step
            }
            var row = max(0, Int(dirtyRect.minY / zoom) / step * step)
            while row <= min(model.engine.canvas.height, Int(dirtyRect.maxY / zoom) + step) {
                let y = Double(row) * zoom
                context.move(to: CGPoint(x: dirtyRect.minX, y: y))
                context.addLine(to: CGPoint(x: dirtyRect.maxX, y: y))
                row += step
            }
            context.strokePath()
        }

        // Quiet on purpose. The first attempt used 0.5 and 0.9 and the grid read
        // as the subject — bright rules across the artwork you are trying to
        // look at. A guide has to be findable when you look for it and ignorable
        // when you are not, so the minor lines sit near the edge of visibility
        // and only the every-fourth line is meant to be countable at a glance.
        strokeLines(every: spacing, alpha: 0.16)
        strokeLines(every: spacing * 4, alpha: 0.38)
        context.restoreGState()
    }

    private func drawPixelGrid(in dirtyRect: NSRect, context: CGContext) {
        guard let model else { return }
        context.saveGState()
        context.setShouldAntialias(false)
        context.setLineWidth(1 / (window?.backingScaleFactor ?? 2))
        context.setStrokeColor(NSColor.separatorColor.cgColor)

        let firstColumn = max(0, Int(dirtyRect.minX / zoom))
        let lastColumn = min(model.engine.canvas.width, Int(dirtyRect.maxX / zoom) + 1)
        let firstRow = max(0, Int(dirtyRect.minY / zoom))
        let lastRow = min(model.engine.canvas.height, Int(dirtyRect.maxY / zoom) + 1)

        context.beginPath()
        for column in firstColumn...max(firstColumn, lastColumn) {
            let x = Double(column) * zoom
            context.move(to: CGPoint(x: x, y: dirtyRect.minY))
            context.addLine(to: CGPoint(x: x, y: dirtyRect.maxY))
        }
        for row in firstRow...max(firstRow, lastRow) {
            let y = Double(row) * zoom
            context.move(to: CGPoint(x: dirtyRect.minX, y: y))
            context.addLine(to: CGPoint(x: dirtyRect.maxX, y: y))
        }
        context.strokePath()
        context.restoreGState()
    }

    /// Invalidate only the region that changed, expanded by one pixel so an
    /// antialiased edge is never left half-drawn.
    private func invalidate(_ rect: PixelRect) {
        guard !rect.isEmpty else { return }
        let padded = rect.insetBy(-1)
        setNeedsDisplay(
            NSRect(
                x: Double(padded.minX) * zoom,
                y: Double(padded.minY) * zoom,
                width: Double(padded.width) * zoom,
                height: Double(padded.height) * zoom
            )
        )
    }

    // MARK: - Pointer

    override func mouseDown(with event: NSEvent) { begin(event, button: .primary) }
    override func mouseDragged(with event: NSEvent) { extend(event) }
    override func mouseUp(with event: NSEvent) { finish(event) }

    // The right button does two jobs, told apart by whether it moves.
    //
    // A drag paints the background colour — the two-button binding this app is
    // built on. A click with no drag opens the context menu, which is what
    // every other Mac app does and what people reach for to copy or crop. The
    // stroke starts from the original press point, so nothing is lost by
    // waiting to see which one it was.
    override func rightMouseDown(with event: NSEvent) {
        moveLoupe(to: nil)
        rightPress = convert(event.locationInWindow, from: nil)
        isRightDragging = false
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let press = rightPress else { return extend(event) }
        if !isRightDragging {
            let here = convert(event.locationInWindow, from: nil)
            guard hypot(here.x - press.x, here.y - press.y) > 2 else { return }
            isRightDragging = true
            begin(at: press, button: .secondary, modifiers: event.modifierFlags)
        }
        extend(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        defer { rightPress = nil }
        guard isRightDragging else {
            guard let menu = contextMenu(for: event) else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        isRightDragging = false
        finish(event)
    }

    private var rightPress: NSPoint?
    private var isRightDragging = false

    /// The canvas's own menu, for a right-click that did not drag.
    ///
    /// Returns it rather than popping it so the click-versus-drag rule can be
    /// tested without a window server: a menu here means "this gesture was a
    /// click", and `nil` means "this was a stroke".
    func contextMenu(for event: NSEvent) -> NSMenu? {
        guard let model, !isRightDragging else { return nil }
        window?.makeFirstResponder(self)
        model.pointerPosition = pixelPoint(for: event)
        return MainMenuBuilder.canvasMenu()
    }

    /// Control-click, and the trackpad's two-finger tap when it is configured
    /// to send one: both arrive here rather than as a right-click.
    override func menu(for event: NSEvent) -> NSMenu? {
        event.modifierFlags.contains(.control) ? MainMenuBuilder.canvasMenu() : nil
    }

    private func begin(_ event: NSEvent, button: PointerButton) {
        begin(at: convert(event.locationInWindow, from: nil), button: button,
              modifiers: event.modifierFlags, clicks: event.clickCount)
    }

    private func begin(at viewPoint: NSPoint, button: PointerButton, modifiers: NSEvent.ModifierFlags,
                       clicks: Int = 1) {
        guard let model else { return }
        moveLoupe(to: nil)
        // Text formatting remains visible while the box is being edited.
        model.isOptionsExpanded = model.tool == .text
        // A click anywhere lands an open text box before doing anything else.
        let wasEditingText = textEditor != nil
        guard commitText() else { return }
        window?.makeFirstResponder(self)

        if isSpaceHeld {
            beginPan(at: viewPoint)
            return
        }

        let point = pixelPoint(from: viewPoint)

        // Only an existing marquee claims these drag modifiers. On a blank
        // canvas Shift still constrains the first box and Option samples ink.
        let canCombine = model.tool == .select && (model.selection != nil || model.selectionKind.isPointSelect)
        let selectionOperation: PaintEngine.SelectionOperation = if !canCombine {
            .replace
        } else if modifiers.contains([.shift, .option]) {
            .intersect
        } else if modifiers.contains(.shift) {
            .add
        } else if modifiers.contains(.option) {
            .subtract
        } else {
            .replace
        }
        if modifiers.contains(.option), !model.tool.isReadOnly, !canCombine {
            if let pixel = model.canvas.pixel(at: point) {
                model.applySwatch(PaintColour(pixel), to: button == .primary ? .foreground : .background)
            }
            return
        }

        // Floating content takes the press whatever the tool, which is what the
        // pointer has been saying while it was over it.
        let isOverFloating = model.floating.map {
            $0.handle(at: point, tolerance: canvasHandleTolerance) != nil || $0.contains(point)
        } ?? false

        // Left button only: right-drag means "paint the background colour",
        // and a text box on the right button would be a second, secret binding.
        if !isOverFloating, button == .primary,
           model.tool == .text || (model.tool == .select && clicks > 1 && selectionOperation == .replace),
           let object = model.engine.textObjects.last(where: { $0.frame.contains(point) }) {
            model.tool = .text
            model.isOptionsExpanded = true
            openTextEditor(in: object.frame, object: object)
            if let editor = textEditor {
                let index = editor.characterIndex(at: convert(viewPoint, to: nil))
                editor.setSelectedRange(NSRange(location: index, length: 0))
                textSelectionAnchor = index
            }
            return
        }
        if !isOverFloating, model.tool == .text, button == .primary {
            textOrigin = point
            textBox = nil
            textPressLanded = wasEditingText
            cursorForCurrentTool().set()
            return
        }
        activeButton = button
        isShiftHeld = modifiers.contains(.shift)
        model.pointerPosition = point
        // Keep the engine's handle radius in step with the current zoom.
        model.engine.handleTolerance = canvasHandleTolerance
        let dirty = model.engine.beginStroke(
            at: point,
            button: button,
            selectionOperation: selectionOperation
        )
        commit(dirty)
        if model.engine.isMovingContent { cursorForCurrentTool().set() }
        // A double-click closes a polygon where it stands, which is the other
        // half of the gesture people already know from every vector tool.
        if model.tool == .shape, model.shapeKind == .polygon, clicks > 1 {
            commit(model.engine.closePolygon())
        }
        startSprayingIfNeeded(at: point, button: button)
    }

    // MARK: - Airbrush

    /// The airbrush keeps working while the button is held still.
    ///
    /// Coverage that only builds when the pointer *moves* is a brush with a
    /// noisy edge; the whole feel of an airbrush is that lingering darkens.
    private var sprayTimer: Timer?

    private func startSprayingIfNeeded(at point: PixelPoint, button: PointerButton) {
        guard let model, model.isSpraying else { return }
        sprayTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let model = self.model, let point = model.pointerPosition else { return }
                self.releaseCanvasSnapshot()
                self.commit(model.engine.continueStroke(to: point))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sprayTimer = timer
    }

    private func stopSpraying() {
        sprayTimer?.invalidate()
        sprayTimer = nil
    }

    private func extend(_ event: NSEvent) {
        if let anchor = textSelectionAnchor, let editor = textEditor {
            let index = editor.characterIndex(at: event.locationInWindow)
            editor.setSelectedRange(NSRange(location: min(anchor, index), length: abs(index - anchor)))
            return
        }
        if panOrigin != nil {
            continuePan(to: convert(event.locationInWindow, from: nil))
            return
        }
        if let origin = textOrigin {
            let previous = textBox
            textBox = PixelRect(corners: origin, pixelPoint(for: event))
            cursorForCurrentTool().set()
            if let previous { invalidate(previous.insetBy(-2)) }
            if let textBox { invalidate(textBox.insetBy(-2)) }
            return
        }
        guard let model, activeButton != nil else { return }
        isShiftHeld = event.modifierFlags.contains(.shift)

        let point = pixelPoint(for: event)
        model.pointerPosition = point
        releaseCanvasSnapshot()
        commit(model.engine.continueStroke(to: point, constrained: isShiftHeld))
        if model.engine.isMovingContent { cursorForCurrentTool().set() }
    }

    private func finish(_ event: NSEvent) {
        defer {
            let point = convert(event.locationInWindow, from: nil)
            moveLoupe(to: visibleRect.contains(point) && textEditor == nil ? point : nil)
        }
        if textSelectionAnchor != nil { textSelectionAnchor = nil; return }
        stopSpraying()
        if panOrigin != nil { return endPan() }
        let release = convert(event.locationInWindow, from: nil)
        if let origin = textOrigin {
            textOrigin = nil
            let box = textBox
            // A click that landed a box was for that box. A drag still means a new one.
            if textPressLanded, box.map({ $0.width < 8 || $0.height < 8 }) ?? true {
                textBox = nil
                if let box { invalidate(box.insetBy(-2)) }
            } else {
                openTextEditor(in: box ?? PixelRect(corners: origin, origin))
            }
            showCursor(at: release)
            return
        }
        guard let model, activeButton != nil else { return }
        let point = pixelPoint(for: event)
        releaseCanvasSnapshot()
        let wasCarrying = model.engine.isMovingContent
        let dirty = model.engine.endStroke(at: point, constrained: isShiftHeld)
        activeButton = nil
        commit(dirty)
        model.syncFromEngine()
        updateAntsAnimation()
        needsDisplay = true
        if wasCarrying {
            model.pointerPosition = point
            showCursor(at: release)
        }
    }

    private func commit(_ dirty: PixelRect) {
        updateAntsAnimation()
        // Ahead of the guard: an empty rect still syncs the model's mirrors, so a
        // press that dirties nothing dims the chrome like any other gesture.
        if let model, model.tool == .select {
            model.noteSelectionChange(dirty)
        } else {
            model?.noteChange(dirty)
        }
        guard !dirty.isEmpty else { return }
        invalidate(dirty)
        // This view has painted the change; claim the revision so the SwiftUI
        // update it triggers does not repaint the whole canvas on top of it.
        paintedRevision = model?.revision ?? paintedRevision
    }

    // MARK: - Text

    /// Anchor of the box being dragged out, the box itself, and the live editor.
    private var textOrigin: PixelPoint?
    /// Whether the press behind `textOrigin` landed an open box.
    private var textPressLanded = false
    private var textBox: PixelRect?
    /// The height the person gave the box. Text can grow it past this and never
    /// below, because the box is theirs and only the overflow is the text's.
    private var textBoxFloor = 0
    /// The box as a move or resize found it. A drag is measured from here so that
    /// rounding and the canvas edge cost nothing: the box is wherever the pointer's
    /// total travel says, however many events it took to get there.
    private var textDragStart: PixelRect?
    private var textDragFloor = 0
    private var textEditor: TextEntryView?
    private var editingTextID: UUID?
    private var textSelectionAnchor: Int?
    private var textBaseline: [TextObject] = []
    private var textSessionChanged = false
    private var isApplyingTextStyle = false

    /// Put a real editor in the box so what you type is what lands — same font,
    /// same size, same colour, positioned on the same pixels. Typing into a
    /// panel and hoping is how the classic tool got text wrong.
    private func openTextEditor(in box: PixelRect, object: TextObject? = nil) {
        guard let model else { return }
        var style = model.engine.settings.textStyle
        style.colour = model.foreground

        // A click rather than a drag still gets a usable box: one line tall and
        // a few words wide.
        //
        // Pulled back inside the canvas if the click was near an edge — a box
        // shorter than the line it holds renders nothing at all, so clicking
        // near the bottom would look like the tool was broken.
        //
        // A box being reopened is left exactly as it was: cropping one that hangs
        // off the picture would rewrap its text.
        var rect = box
        if object == nil, rect.width < 8 || rect.height < 8 {
            let lineHeight = TextRenderer.lineHeight(for: style)
            let canvasWidth = model.engine.canvas.width
            let minWidth = min(canvasWidth, Int((style.pointSize * 4).rounded()))
            let x = min(box.minX, max(0, canvasWidth - minWidth))
            let y = min(box.minY, max(0, model.engine.canvas.height - lineHeight))
            // Not to the right edge: the box outlives the session now, and a box
            // running off to the edge would claim every later click along its row.
            rect = PixelRect(x: x, y: y, width: min(canvasWidth - x, max(minWidth, 240)), height: lineHeight)
        }
        if object == nil { rect = rect.intersection(model.engine.canvas.bounds) }
        guard rect.width > 1, rect.height > 1 else { textBox = nil; return }
        textBox = rect
        textBoxFloor = rect.height

        let editor = TextEntryView(frame: .zero)
        editor.contentZoom = zoom
        editor.drawsBackground = false
        editor.isRichText = true
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.typingAttributes = TextContent.attributes(style, zoom: zoom)
        if let object {
            editor.textStorage?.setAttributedString(TextContent.attributed(object.runs, zoom: zoom))
        }
        setEditorFrame(editor, box: rect)
        textBaseline = model.engine.textObjects
        editingTextID = object?.id ?? UUID()
        textSessionChanged = false
        model.isEditingText = true
        model.isOptionsExpanded = true
        editor.delegate = self
        editor.onCancel = { [weak self] in self?.cancelText() }
        editor.onCommit = { [weak self] in _ = self?.commitText() }
        editor.onDragBegan = { [weak self] in
            self?.textDragStart = self?.textBox
            self?.textDragFloor = self?.textBoxFloor ?? 0
        }
        editor.onMove = { [weak self] travel in self?.moveTextBox(by: travel) }
        editor.onResize = { [weak self] handle, travel in self?.resizeTextBox(handle, by: travel) }

        addSubview(editor)
        textEditor = editor
        // A box that exactly fits its text was sized by the text, so it follows the
        // text. Only spare height is somebody's choice.
        if object != nil, neededTextHeight(width: rect.width) == rect.height { textBoxFloor = 0 }
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        syncSelectedTextStyle()
        cachedRevision = -1
        invalidate(rect.insetBy(-handleInset))
    }

    /// Grow the box to hold what has been typed.
    ///
    /// The width is the user's — they dragged it out, or resized it by a
    /// handle — so only the height follows the text, and only past the height
    /// they gave it. Growing the width too would fight the wrap they asked for.
    private func growTextBoxToFit() {
        guard let editor = textEditor, let box = textBox else { return }
        let height = max(textBoxFloor, neededTextHeight(width: box.width))
        guard height != box.height else { return }

        let grown = PixelRect(x: box.minX, y: box.minY, width: box.width, height: height)
        textBox = grown
        setEditorFrame(editor, box: grown)
        invalidate(box.union(grown).insetBy(-handleInset))
    }

    /// How tall the text is at a width, by the renderer's own measure, so the box
    /// is the height the text will be drawn at, mixed sizes and all.
    private func neededTextHeight(width: Int) -> Int {
        guard let editor = textEditor, let model else { return 0 }
        let runs = TextContent.runs(editor.attributedString(), zoom: zoom)
        let needed = runs.isEmpty ? 0 : TextRenderer.measure(runs, maxWidth: width).height
        let lineHeight = TextRenderer.lineHeight(for: model.engine.settings.textStyle)

        // CoreText drops exactly one trailing empty line, so pressing Return at the
        // end of the text measured the same height it did before the keystroke: the
        // box stayed put while the caret dropped below it, and it only caught up once
        // a character was typed. One line back, because the editor has to hold a caret
        // the renderer has nothing to draw for.
        //
        // Exactly one, not one per trailing newline. Interior blank lines *are*
        // measured, so counting them all made a box three times too tall after three
        // Returns — which a test caught, having been written to the wrong rule first.
        let endsOnEmptyLine = editor.string.last?.isNewline == true
        return max(lineHeight, needed + (endsOnEmptyLine ? lineHeight : 0))
    }

    /// Drag one of the box's own handles, `travel` points from the press.
    ///
    /// Only the edges the handle owns move, and only as far as the pointer took them.
    /// An edge stops at the canvas and at the height of the text, and the opposite
    /// edge stays put. Text that needs more room than the drag gave it, because a
    /// narrower box wraps, grows the bottom, as it does for typing. Sideways travel
    /// says nothing about height, so it leaves the height the person chose alone.
    private func resizeTextBox(_ handle: PixelRect.Handle, by travel: NSPoint) {
        guard let editor = textEditor, let box = textBox, let start = textDragStart, let model else { return }
        let canvas = model.engine.canvas
        let smallest = 8
        var (left, right, top, bottom) = (start.minX, start.maxX, start.minY, start.maxY)

        if handle.movesLeft { left = max(0, min(left + pixels(travel.x), right - smallest)) }
        if handle.movesRight {
            right = min(max(canvas.width, right), max(right + pixels(travel.x), left + smallest))
        }
        // The width settles first, because it decides how tall the text is.
        let needed = max(smallest, neededTextHeight(width: right - left))
        let down = pixels(travel.y)
        textBoxFloor = textDragFloor
        if handle.movesTop, down != 0 {
            let wanted = max(0, min(top + down, bottom - smallest))
            textBoxFloor = bottom - wanted
            top = wanted <= bottom - needed ? wanted : max(bottom - needed, min(top, wanted))
        }
        if handle.movesBottom, down != 0 {
            bottom = min(max(canvas.height, bottom), max(bottom + down, top + smallest))
            textBoxFloor = bottom - top
        }

        let resized = PixelRect(x: left, y: top, width: right - left, height: max(textBoxFloor, needed))
        textBox = resized
        setEditorFrame(editor, box: resized)
        invalidate(box.union(resized).insetBy(-handleInset))
        updateLiveText()
    }

    private func pixels(_ points: CGFloat) -> Int { Int((points / zoom).rounded()) }

    /// Room around the box for its handles, in canvas pixels.
    private var handleInset: Int { max(2, Int((Self.handleScreenSize / max(zoom, 0.01)).rounded())) }

    /// Finish a session as one document undo step; the box remains editable.
    @discardableResult
    func commitText() -> Bool {
        guard let editor = textEditor, let model, let box = textBox, editingTextID != nil else { return true }
        guard checkpointText() else { return false }
        textEditor = nil
        textBox = nil
        editingTextID = nil
        model.isEditingText = false
        editor.delegate = nil
        editor.removeFromSuperview()
        if window?.firstResponder === editor { window?.makeFirstResponder(self) }
        textBaseline = []
        cachedRevision = -1
        invalidate(box.insetBy(-handleInset))
        return true
    }

    /// Save/autosave checkpoints the current text without interrupting typing.
    /// Rebase cancellation at the saved state and record one document undo step.
    @discardableResult
    func checkpointText() -> Bool {
        guard textEditor != nil, let model else { return true }
        guard updateLiveText(markChanged: false) else {
            model.present(message: "This text box can't be saved yet",
                          recovery: "Reduce its length, size, or formatting, or split it into smaller boxes. Your text is still open for editing.")
            return false
        }
        if textSessionChanged { model.onTextDraftChanged?(false); textSessionChanged = false }
        let dirty = model.engine.recordTextEdit(from: textBaseline)
        textBaseline = model.engine.textObjects
        commit(dirty)
        return true
    }

    private func setEditorFrame(_ editor: TextEntryView, box: PixelRect) {
        editor.setBoxFrame(NSRect(x: Double(box.minX) * zoom, y: Double(box.minY) * zoom,
                                 width: Double(box.width) * zoom, height: Double(box.height) * zoom))
    }

    @discardableResult
    private func updateLiveText(markChanged: Bool = true) -> Bool {
        guard let editor = textEditor, let model, let box = textBox, let id = editingTextID else { return true }
        let runs = TextContent.runs(editor.attributedString(), zoom: zoom)
        let object = TextObject(id: id, frame: box, runs: runs)
        guard editor.string.isEmpty || object.isValid else {
            if markChanged, !textSessionChanged {
                textSessionChanged = true
                model.onTextDraftChanged?(true)
            }
            return false
        }
        let dirty: PixelRect
        if editor.string.isEmpty {
            dirty = model.engine.removeTextObject(id: id, registerUndo: false)
        } else {
            dirty = model.engine.upsertTextObject(object, registerUndo: false)
        }
        model.noteVisualChange(dirty)
        if markChanged, !textSessionChanged, !dirty.isEmpty {
            textSessionChanged = true
            model.onTextDraftChanged?(true)
        }
        cachedRevision = -1
        invalidate(dirty.insetBy(-handleInset))
        return true
    }

    private func syncSelectedTextStyle() {
        guard !isApplyingTextStyle, let editor = textEditor, let model else { return }
        let range = editor.selectedRange()
        let attributes = range.length > 0 && range.location < editor.attributedString().length
            ? editor.attributedString().attributes(at: range.location, effectiveRange: nil)
            : editor.typingAttributes
        model.syncTextStyle(TextContent.style(attributes, zoom: zoom))
    }

    private func applyTextStyle(_ change: EditorModel.TextStyleChange) {
        guard let editor = textEditor, let model, !isApplyingTextStyle else { return }
        isApplyingTextStyle = true
        defer { isApplyingTextStyle = false }
        editor.applyStyle(model.engine.settings.textStyle, change: change, zoom: zoom)
        growTextBoxToFit()
        updateLiveText()
        // Formatting buttons may own focus briefly, but the selection survives.
        // Return it after their event so the next keystroke reaches the editor.
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let self, let editor, self.textEditor === editor else { return }
            self.window?.makeFirstResponder(editor)
        }
    }

    /// Drag the box around while it is still being typed into.
    ///
    /// Text you have to delete and retype because it landed four pixels left is
    /// the reason every other markup tool lets you move it.
    ///
    /// Stops at the top and left, where a document cannot store a box, and with
    /// eight pixels showing at the bottom and right, so it can always be reached.
    private func moveTextBox(by travel: NSPoint) {
        guard let editor = textEditor, let box = textBox, let start = textDragStart, let model else { return }
        let target = model.engine.snapped(PixelPoint(x: start.minX + pixels(travel.x),
                                                     y: start.minY + pixels(travel.y)))
        let moved = PixelRect(
            x: max(0, min(model.engine.canvas.width - 8, target.x)),
            y: max(0, min(model.engine.canvas.height - 8, target.y)),
            width: box.width, height: box.height
        )
        textBox = moved
        setEditorFrame(editor, box: moved)
        // **Redraw the frame.** Without this only the editor moved: the border
        // and the handles are drawn by the canvas and stayed where they were, so
        // dragging the box looked like dragging the text and caret out of it.
        invalidate(box.union(moved).insetBy(-handleInset))
        updateLiveText()
    }

    /// Escape: throw the box away without marking the canvas.
    private func cancelText() {
        guard let editor = textEditor else { return }
        let box = textBox
        textEditor = nil
        textBox = nil
        editingTextID = nil
        editor.delegate = nil
        editor.removeFromSuperview()
        if let model {
            if textSessionChanged { model.onTextDraftChanged?(false); textSessionChanged = false }
            let dirty = model.engine.restoreTextObjects(textBaseline)
            model.noteVisualChange(dirty)
            model.isEditingText = false
        }
        textBaseline = []
        cachedRevision = -1
        window?.makeFirstResponder(self)
        if let box { invalidate(box.insetBy(-handleInset)) }
    }

    /// Switching tools lands an open box rather than dropping it.
    func commitText(unless tool: ToolKind) {
        if tool != .text, !commitText() { model?.tool = .text }
    }

    // MARK: - Hover read-out

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            )
        )
    }

    override func mouseEntered(with event: NSEvent) {
        moveLoupe(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        moveLoupe(to: convert(event.locationInWindow, from: nil))
        guard let model else { return }
        let previous = model.pointerPosition
        let point = pixelPoint(for: event)
        model.pointerPosition = point

        // A polygon in progress rubber-bands to the pointer between clicks.
        if model.engine.hasPendingShape, model.tool == .shape, model.shapeKind == .polygon {
            releaseCanvasSnapshot()
            commit(model.engine.previewPolygon(to: point))
        }

        // Repaint the old and new footprint rects only — following the pointer
        // must not cost a full-canvas redraw on every mouse-moved event.
        if model.tool.showsBrushPreview || zoom >= 4 {
            let radius = max(model.engine.settings.nib.size, Int(4 / max(zoom, 0.01))) + 2
            for spot in [previous, point].compactMap({ $0 }) {
                invalidate(PixelRect(
                    x: spot.x - radius, y: spot.y - radius,
                    width: radius * 2 + 1, height: radius * 2 + 1
                ))
            }
        }

        // Refresh the cursor only when the pointer moves onto a different handle,
        // or in or out of the floating content, not on every mouse-moved event.
        if let floating = model.floating {
            let tolerance = canvasHandleTolerance
            let now = (floating.handle(at: point, tolerance: tolerance), floating.contains(point))
            let was = previous.map { (floating.handle(at: $0, tolerance: tolerance), floating.contains($0)) }
            if was.map({ $0 != now }) ?? true {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        moveLoupe(to: nil)
        model?.pointerPosition = nil
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        guard let model else { return super.keyDown(with: event) }

        if event.keyCode == 49 {  // Space
            isSpaceHeld = true
            showCursor()
            return
        }

        switch event.keyCode {
        case 53:  // Escape — the one key that gets you out of anything.
            cancelText()
            if let box = textBox { textOrigin = nil; textBox = nil; invalidate(box.insetBy(-2)) }
            stopSpraying()
            let wasCombining = model.engine.selectionBase != nil
            var dirty = model.engine.cancelStroke()
            dirty = dirty.union(model.engine.discardFloating())
            if !wasCombining { dirty = dirty.union(model.engine.deselect()) }
            activeButton = nil
            model.isOptionsExpanded = false
            commit(dirty)
            model.syncFromEngine()
            needsDisplay = true
            showCursor()
            return

        case 36, 76:  // Return / Enter — finish whatever is in flight.
            commit(model.engine.closePolygon())
            commit(model.engine.commitPendingShape())
            commit(model.engine.commitFloating())
            needsDisplay = true
            return

        case 51, 117:  // Delete / Forward delete
            if model.hasSelection {
                model.deleteSelection()
                needsDisplay = true
                return
            }

        default:
            break
        }

        guard let characters = event.charactersIgnoringModifiers?.lowercased(),
              let key = characters.first,
              !event.modifierFlags.contains(.command)
        else { return super.keyDown(with: event) }

        // Shape kind: ⌥1–5, matching the order in the options pill.
        if event.modifierFlags.contains(.option),
           let digit = Int(String(key)), (1...ShapeKind.allCases.count).contains(digit) {
            model.shapeKind = ShapeKind.allCases[digit - 1]
            model.selectTool(.shape)
            return
        }

        switch key {
        case "c", "f":
            // Before the ToolKind.shortcut scan below, and never through
            // `selectTool`: that toggles the options panel when the tool is already
            // armed, so a second `C` would collapse the panel and leave you in
            // Soften with nothing on screen saying which mode you are in.
            model.selectCloneMode(key == "c" ? .clone : .soften)
            needsDisplay = true
            return
        case "a":
            // Arrow is the annotation primitive people reach for, and reaching it
            // meant arming Shape and finding one cell in a gallery of fifteen. Bound
            // here as well as on the menu item, because the canvas resolves its own
            // keys: a menu-only equivalent would work from the menu bar and do
            // nothing under the pointer, which is where the drag starts.
            model.selectShape(.arrow)
            needsDisplay = true
            return
        case "x":
            // Older than every paint app we are competing with.
            model.swapColours()
            return
        case "[":
            model.stepBrushSize(up: false)
            return
        case "]":
            model.stepBrushSize(up: true)
            return
        default:
            break
        }

        if let match = ToolKind.allCases.first(where: { $0.shortcut == key }) {
            model.selectTool(match)
            needsDisplay = true
            return
        }
        // Nudge floating content with the arrow keys — pixel-exact placement is
        // impossible with a mouse and essential for annotation.
        let nudge: (dx: Int, dy: Int)?
        switch event.keyCode {
        case 123: nudge = (-1, 0)
        case 124: nudge = (1, 0)
        case 125: nudge = (0, 1)
        case 126: nudge = (0, -1)
        default: nudge = nil
        }
        if let nudge, model.floating != nil {
            commit(model.engine.nudgeFloating(by: nudge))
            needsDisplay = true
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Zoom

    /// Pinch to zoom, anchored where the fingers are.
    ///
    /// The scroll view forwards these too: AppKit delivers a magnify to
    /// whichever view is under the pointer, and with overlay scrollers and a
    /// centring clip view that is not reliably this one.
    override func magnify(with event: NSEvent) {
        guard let model else { return }
        zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil), model: model)
    }

    /// ⌘-scroll, the other zoom gesture every Mac app supports.
    override func scrollWheel(with event: NSEvent) {
        guard let model, event.modifierFlags.contains(.command) else {
            return super.scrollWheel(with: event)
        }
        // Trackpad deltas are fine-grained; a wheel's are coarse. Scaling by a
        // small factor makes both feel like the same gesture.
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.006 : event.scrollingDeltaY * 0.04
        zoom(by: 1 + step, at: convert(event.locationInWindow, from: nil), model: model)
    }

    /// Scale continuously, keeping the canvas pixel under the pointer under the
    /// pointer.
    ///
    /// Continuous rather than snapped: the discrete ramp is right for ⌘+ and ⌘−,
    /// where every step should be an honest power of two, and wrong for a
    /// gesture, where jumping 100% → 200% mid-pinch feels broken.
    private func zoom(by factor: Double, at viewPoint: NSPoint, model: EditorModel) {
        let before = zoom
        guard factor.isFinite, factor > 0 else { return }

        // Both anchors are measured *before* the zoom changes: which canvas
        // pixel is under the pointer, and where the pointer sits in the clip
        // view. Measuring either afterwards mixes two different geometries and
        // throws the canvas into a corner.
        let anchor = pixelPoint(from: viewPoint)
        let clip = enclosingScrollView?.contentView
        let pointerInClip = clip.map { $0.convert(viewPoint, from: self) }

        model.hasUserZoomed = true
        model.setZoomExact(before * factor)
        guard model.zoom != before else { return }
        zoom = model.zoom
        settleZoomSoon()
        invalidateCanvasSize()

        guard let clip, let pointerInClip else { return }
        // Only chase the anchor on axes where the artwork is actually bigger
        // than the viewport. On the others the clip view centres the canvas,
        // and forcing an origin there is what pinned it to the corner.
        var origin = clip.bounds.origin
        if frame.width > clip.bounds.width {
            origin.x = Double(anchor.x) * zoom - pointerInClip.x
        }
        if frame.height > clip.bounds.height {
            origin.y = Double(anchor.y) * zoom - pointerInClip.y
        }
        clip.scroll(to: origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// Draw at `.low` until the gesture has been still for a moment, then once
    /// at full quality.
    private func settleZoomSoon() {
        isZoomSettling = true
        zoomSettleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isZoomSettling = false
                self.zoomSettleTimer = nil
                if self.zoom < 1 { self.needsDisplay = true }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        zoomSettleTimer = timer
    }

    /// Pinch and ⌘-scroll both land here, wherever AppKit delivered them.
    func zoomFromGesture(by factor: Double, atWindowPoint point: NSPoint) {
        guard let model else { return }
        zoom(by: factor, at: convert(point, from: nil), model: model)
    }

    // MARK: - Space to pan

    /// Hold Space to drag the canvas with any tool.
    ///
    /// The alternative — a dedicated hand tool — costs a permanent cell in a
    /// cluster whose whole premise is that it stays small, and forces a mode
    /// switch in the middle of a stroke.
    private func beginPan(at point: NSPoint) {
        panOrigin = point
        panScroll = enclosingScrollView?.contentView.bounds.origin
        showCursor()
    }

    private func endPan() {
        guard panOrigin != nil else { return }
        panOrigin = nil
        panScroll = nil
        showCursor()
    }

    private func continuePan(to point: NSPoint) {
        guard let origin = panOrigin, let start = panScroll,
              let clip = enclosingScrollView?.contentView else { return }
        let delta = CGPoint(x: origin.x - point.x, y: origin.y - point.y)
        clip.scroll(to: NSPoint(x: start.x + delta.x, y: start.y + delta.y))
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceHeld = false
            endPan()
            window?.invalidateCursorRects(for: self)
            return
        }
        super.keyUp(with: event)
    }

    // MARK: - Cursor

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: cursorForCurrentTool())
    }

    /// Rebuild the cursor when the thing it depends on has changed.
    ///
    /// Cursor rects are deliberately *not* rebuilt on every mouse-moved event —
    /// that is layout work proportional to input rate. But nothing rebuilt them
    /// on a **tool change** either, so picking a tool left the pointer showing
    /// the previous tool's cursor until something unrelated happened to
    /// invalidate it. Every tool was affected; the pencil was simply the one
    /// whose cursor is most obviously wrong when it does not appear.
    ///
    /// Keyed on what `cursorForCurrentTool` reads at rest. A gesture in progress is
    /// not in the key, because it sets the cursor itself: see `showCursor`.
    func refreshCursorIfNeeded() {
        guard let model else { return }
        let key = CursorKey(
            tool: model.tool,
            nib: model.engine.settings.nib.size,
            zoomStep: Int(max(zoom, 1)),
            hasFloating: model.floating != nil,
            hasPendingShape: model.engine.hasPendingShape,
            isSpaceHeld: isSpaceHeld,
            // Crossing the edge of a marquee changes what a drag will do, so it has
            // to change the pointer. Keyed on the boolean rather than the position,
            // so this still costs one rebuild per crossing and not one per move.
            isOverSelection: model.pointerPosition.map {
                model.engine.selection?.contains($0) == true
            } ?? false
        )
        guard key != cursorKey else { return }
        cursorKey = key
        window?.invalidateCursorRects(for: self)
    }

    private struct CursorKey: Equatable {
        var tool: ToolKind
        var nib: Int
        var zoomStep: Int
        var hasFloating: Bool
        var hasPendingShape: Bool
        var isSpaceHeld: Bool
        var isOverSelection: Bool
    }

    private var cursorKey: CursorKey?

    /// Put the pointer right now, and rebuild the rects that keep it right.
    ///
    /// Cursor rects are not consulted while a button is down, so a gesture has to
    /// say what it is holding and say it again when it lets go. Always `set`, and
    /// never the `push`/`pop` stack: the stack is global, so any way of ending a
    /// drag that missed its `pop` left the wrong pointer over every window.
    private func showCursor(at point: NSPoint? = nil) {
        window?.invalidateCursorRects(for: self)
        let pointer = point ?? window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
        if pointer.map({ bounds.contains($0) }) ?? false { cursorForCurrentTool().set() }
    }

    /// The window stopped being key, so nothing is held down here any more.
    private func letGoOfEverything() {
        moveLoupe(to: nil)
        isSpaceHeld = false
        endPan()
        stopSpraying()
        textSelectionAnchor = nil
        if textOrigin != nil {
            textOrigin = nil
            if let box = textBox { textBox = nil; invalidate(box.insetBy(-2)) }
        }
        if let model, activeButton != nil {
            activeButton = nil
            commit(model.engine.endStroke(at: model.pointerPosition))
            model.syncFromEngine()
        }
        window?.invalidateCursorRects(for: self)
    }

    private func cursorForCurrentTool() -> NSCursor {
        guard let model else { return .arrow }

        // A gesture in progress says what it holds, wherever the pointer has got to.
        // The hand closes on a carry because a hover already showed it open: that is
        // the difference between "you can pick this up" and "you have it". A resize
        // keeps the arrows it was picked up by.
        if panOrigin != nil { return .closedHand }
        if textOrigin != nil { return .crosshair }
        if let handle = model.engine.resizingHandle { return Self.cursor(for: handle) }
        if model.engine.isMovingContent { return .closedHand }

        if model.engine.hasPendingShape { return .crosshair }

        // Over floating content the pointer means "resize" or "move", so it
        // must not keep claiming it is about to draw.
        if let floating = model.floating, let point = model.pointerPosition {
            if let handle = floating.handle(at: point, tolerance: canvasHandleTolerance) {
                return Self.cursor(for: handle)
            }
            if floating.contains(point) { return .openHand }
        }

        if isSpaceHeld { return .openHand }

        // Inside an existing marquee, a drag lifts the pixels and moves them. That is
        // the app's answer to "why does my selection do nothing", and until now the
        // pointer kept claiming it was about to draw a new one. An affordance nobody
        // can see is a feature nobody finds.
        if model.tool == .select,
           !model.engine.settings.selectionKind.isPointSelect,
           let point = model.pointerPosition,
           model.engine.selection?.contains(point) == true
        {
            return .openHand
        }

        switch model.tool {
        case .text: return .iBeam
        case .select: return .crosshair
        case .eyedropper: return Self.toolCursor(.eyedropper)
        case .fill, .badge: return Self.toolCursor(model.tool)
        default:
            // Once the footprint ring is big enough to aim with, the cursor
            // only covers the pixels it is pointing at — so it gets out of the
            // way. Below that, the tool draws itself as the pointer.
            if model.engine.settings.nib.size * Int(max(zoom, 1)) >= 12 {
                return Self.emptyCursor
            }
            return model.tool.isFreehand || model.tool == .shape
                ? Self.toolCursor(model.tool)
                : .crosshair
        }
    }

    /// A cursor drawn from the tool's own glyph, hot-spotted where the tool
    /// actually marks.
    ///
    /// A pencil that points with a generic crosshair is the sort of detail that
    /// makes an app feel like a demo; the tip of the pencil *is* the pointer.
    private static func toolCursor(_ tool: ToolKind) -> NSCursor {
        if let cached = cursorCache[tool] { return cached }

        let side: CGFloat = 22
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return true }
            // White under black: the same two-tone treatment the marching ants
            // use, and for the same reason — one colour vanishes over artwork.
            context.setShadow(offset: .zero, blur: 2.5, color: NSColor.white.withAlphaComponent(0.95).cgColor)

            // The fill tool's pointer is a bucket, drawn here because SF
            // Symbols has none — the droplet the system offers reads as the
            // eyedropper's cousin, which is the one tool it must not be
            // confused with.
            if tool == .fill {
                NSColor.black.setFill()
                bucketPath(side: side).fill()
                return true
            }

            let glyph = NSImage(
                systemSymbolName: tool.symbolName, accessibilityDescription: tool.displayName
            )?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            glyph?.draw(
                in: NSRect(x: 2, y: 2, width: side - 4, height: side - 4),
                from: .zero, operation: .sourceOver, fraction: 1
            )
            return true
        }
        image.isTemplate = false

        // Freehand tools mark at their tip, which is drawn bottom-left; the
        // bucket pours from its lip.
        let hotSpot: NSPoint = switch tool {
        case .fill: NSPoint(x: 3, y: side - 5)
        case _ where tool.isFreehand || tool == .shape: NSPoint(x: 3, y: side - 3)
        default: NSPoint(x: side / 2, y: side / 2)
        }
        let cursor = NSCursor(image: image, hotSpot: hotSpot)
        cursorCache[tool] = cursor
        return cursor
    }

    private static var cursorCache: [ToolKind: NSCursor] = [:]

    /// A tipped pail with a drip — the same outline the rail draws.
    private static func bucketPath(side: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: side * 0.10, y: side * 0.70))
        path.line(to: NSPoint(x: side * 0.62, y: side * 0.94))
        path.line(to: NSPoint(x: side * 0.88, y: side * 0.38))
        path.line(to: NSPoint(x: side * 0.46, y: side * 0.14))
        path.close()
        path.appendOval(in: NSRect(x: side * 0.10, y: side * 0.14, width: side * 0.16, height: side * 0.24))
        return path
    }

    /// A fully transparent cursor. Used where the drawn footprint ring is a
    /// more precise pointer than any system cursor.
    private static let emptyCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.clear.set()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: .zero)
    }()

    /// The double-headed arrow for a resize handle, at that handle's own angle.
    ///
    /// AppKit publishes no diagonal resize cursor, and the private
    /// `_windowResizeNorthWestSouthEastCursor` is not something a sandboxed app
    /// heading for the App Store should depend on. So all four are drawn here
    /// from one generator: corners genuinely point at the corner they resize,
    /// and the axis pair matches them rather than being system art next to
    /// hand-drawn art.
    static func cursor(for handle: PixelRect.Handle) -> NSCursor {
        switch handle {
        case .left, .right: resizeCursor(degrees: 0)
        case .top, .bottom: resizeCursor(degrees: 90)
        // The cursor image is drawn unflipped, so its space is y-**up**. A
        // positive rotation of the horizontal arrow therefore points up and to
        // the right — the top-right / bottom-left diagonal — and the top-left
        // corner is the negative one. Getting this backwards is invisible in
        // code review and obvious the first time you grab a corner.
        case .topRight, .bottomLeft: resizeCursor(degrees: 45)
        case .topLeft, .bottomRight: resizeCursor(degrees: -45)
        }
    }

    /// A white double-headed arrow with a black outline — the macOS resize
    /// cursor's own construction, so it reads correctly on any artwork.
    private static func resizeCursor(degrees: CGFloat) -> NSCursor {
        if let cached = resizeCursorCache[degrees] { return cached }

        let side: CGFloat = 24
        let centre = side / 2
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.translateBy(x: centre, y: centre)
            context.rotate(by: degrees * .pi / 180)

            // One horizontal shaft with an arrowhead at each end, built as a
            // single path so the outline traces the whole silhouette rather
            // than seaming where the pieces meet.
            let reach: CGFloat = 9
            let head: CGFloat = 4.5
            let shaft: CGFloat = 1.6
            let path = CGMutablePath()
            path.move(to: CGPoint(x: -reach, y: 0))
            path.addLine(to: CGPoint(x: -reach + head, y: head))
            path.addLine(to: CGPoint(x: -reach + head, y: shaft))
            path.addLine(to: CGPoint(x: reach - head, y: shaft))
            path.addLine(to: CGPoint(x: reach - head, y: head))
            path.addLine(to: CGPoint(x: reach, y: 0))
            path.addLine(to: CGPoint(x: reach - head, y: -head))
            path.addLine(to: CGPoint(x: reach - head, y: -shaft))
            path.addLine(to: CGPoint(x: -reach + head, y: -shaft))
            path.addLine(to: CGPoint(x: -reach + head, y: -head))
            path.closeSubpath()

            context.setShouldAntialias(true)
            context.addPath(path)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(2.5)
            context.setLineJoin(.round)
            context.strokePath()

            context.addPath(path)
            context.setFillColor(NSColor.white.cgColor)
            context.fillPath()
            return true
        }

        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: centre, y: centre))
        resizeCursorCache[degrees] = cursor
        return cursor
    }

    private static var resizeCursorCache: [CGFloat: NSCursor] = [:]

    /// Handle grab radius expressed in canvas pixels, derived from zoom so the
    /// target stays a constant on-screen size.
    private var canvasHandleTolerance: Int {
        max(2, Int((Self.handleScreenSize / max(zoom, 0.01)).rounded()))
    }
}

extension CanvasNSView: NSTextViewDelegate {
    /// Formatting controls may take focus without ending the text session.
    func textDidEndEditing(_ notification: Notification) {}

    /// Every keystroke can change how many lines the text needs.
    func textDidChange(_ notification: Notification) {
        growTextBoxToFit()
        updateLiveText()
        syncSelectedTextStyle()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        syncSelectedTextStyle()
    }
}

/// The in-canvas text box.
///
/// A subclass only because `NSTextView` swallows both keys that need to mean
/// something here: Escape (throw the box away) and ⌘↩ (land it). Everything
/// else — selection, editing, dictation, the emoji palette — comes for free by
/// using the real text view rather than drawing a fake caret.
final class TextEntryView: NSTextView {
    // Own the TextKit 1 graph explicitly. Layout uses NSLayoutManager, and a
    // delayed TextKit migration can outlive a removed in-canvas editor.
    private let ownedTextStorage = NSTextStorage()

    override init(frame frameRect: NSRect) {
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: frameRect.size)
        ownedTextStorage.addLayoutManager(manager)
        manager.addTextContainer(container)
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    private let textUndoManager = UndoManager()
    override var undoManager: UndoManager? { textUndoManager }
    var contentZoom: Double = 1

    // Explicit responder actions keep the Edit menu's undo/redo in this native
    // typing session instead of reaching the document's canvas undo commands.
    @objc func undo(_ sender: Any?) { textUndoManager.undo() }
    @objc func redo(_ sender: Any?) { textUndoManager.redo() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): textUndoManager.canUndo
        case #selector(redo(_:)): textUndoManager.canRedo
        default: super.validateMenuItem(menuItem)
        }
    }

    private enum BoxDrag {
        case resize(PixelRect.Handle)
        case move

        @MainActor var cursor: NSCursor {
            switch self {
            case .resize(let handle): CanvasNSView.cursor(for: handle)
            case .move: .closedHand
            }
        }
    }
    private var boxDrag: BoxDrag?
    private var boxDragPress: NSPoint = .zero
    private var didDragBox = false

    var onCancel: (() -> Void)?
    var onCommit: (() -> Void)?
    var onDragBegan: (() -> Void)?
    /// Move and resize report the pointer's total travel since the press, in
    /// points, down and right being positive.
    var onMove: ((NSPoint) -> Void)?
    var onResize: ((PixelRect.Handle, NSPoint) -> Void)?

    func applyStyle(_ style: TextRenderer.Style, change: EditorModel.TextStyleChange, zoom: Double) {
        breakUndoCoalescing()
        let selection = selectedRange()
        let before = NSAttributedString(attributedString: attributedString())
        let oldTyping = typingAttributes
        var range = selection
        if change == .alignment, let storage = textStorage, storage.length > 0 {
            range = (storage.string as NSString).paragraphRange(for: selection)
        }
        if range.length > 0 {
            textUndoManager.beginUndoGrouping()
            textUndoManager.registerUndo(withTarget: self) { view in
                MainActor.assumeIsolated { view.restoreFormatting(before, typing: oldTyping, selection: selection) }
            }
            textUndoManager.setActionName("Text format")
            textUndoManager.endUndoGrouping()
            textStorage?.beginEditing()
            before.enumerateAttributes(in: range) { attributes, span, _ in
                let updated = changedAttributes(attributes, style: style, change: change, zoom: zoom)
                textStorage?.setAttributes(updated, range: span)
            }
            textStorage?.endEditing()
            setSelectedRange(selection)
        }
        typingAttributes = changedAttributes(typingAttributes, style: style, change: change, zoom: zoom)
        didChangeText()
    }

    private func changedAttributes(_ attributes: [NSAttributedString.Key: Any], style: TextRenderer.Style,
                                   change: EditorModel.TextStyleChange, zoom: Double) -> [NSAttributedString.Key: Any] {
        var current = TextContent.style(attributes, zoom: zoom)
        switch change {
        case .font: current.fontName = style.fontName
        case .size: current.pointSize = style.pointSize
        case .bold: current.isBold = style.isBold
        case .italic: current.isItalic = style.isItalic
        case .underline: current.isUnderlined = style.isUnderlined
        case .alignment: current.alignment = style.alignment
        case .colour: current.colour = style.colour
        }
        var updated = attributes
        updated.merge(TextContent.attributes(current, zoom: zoom)) { _, new in new }
        return updated
    }

    private func restoreFormatting(_ text: NSAttributedString, typing: [NSAttributedString.Key: Any], selection: NSRange) {
        let inverse = NSAttributedString(attributedString: attributedString())
        let inverseTyping = typingAttributes
        let inverseSelection = selectedRange()
        textUndoManager.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated { view.restoreFormatting(inverse, typing: inverseTyping, selection: inverseSelection) }
        }
        textStorage?.setAttributedString(text)
        setSelectedRange(selection)
        typingAttributes = typing
        didChangeText()
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let replaced = selectedRange()
        let previousLength = attributedString().length
        guard super.readSelection(from: pasteboard, type: type) else { return false }
        let inserted = NSRange(location: replaced.location,
                               length: attributedString().length - previousLength + replaced.length)
        let rich = [NSPasteboard.PasteboardType.rtf, .rtfd, .html].contains(type)
        normalizeImportedText(in: inserted, sourceZoom: rich ? 1 : contentZoom)
        return true
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let format: NSAttributedString.DocumentType
        switch type {
        case .rtf: format = .rtf
        case .rtfd: format = .rtfd
        case .html: format = .html
        default: return super.writeSelection(to: pasteboard, type: type)
        }
        let selected = attributedString().attributedSubstring(from: selectedRange())
        let runs = TextContent.runs(selected, zoom: contentZoom)
        let unscaled = TextContent.attributed(runs, zoom: 1)
        guard let data = try? unscaled.data(from: NSRange(location: 0, length: unscaled.length),
                                            documentAttributes: [.documentType: format]) else { return false }
        return pasteboard.setData(data, forType: type)
    }

    override func changeFont(_ sender: Any?) {
        guard let manager = sender as? NSFontManager else { super.changeFont(sender); return }
        breakUndoCoalescing()
        let selection = selectedRange()
        let before = NSAttributedString(attributedString: attributedString())
        let oldTyping = typingAttributes
        func converted(_ attributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
            let documentStyle = TextContent.style(attributes, zoom: contentZoom)
            var documentAttributes = attributes
            documentAttributes[.font] = manager.convert(documentStyle.makeFont() as NSFont)
            var updated = attributes
            updated.merge(TextContent.attributes(TextContent.style(documentAttributes, zoom: 1), zoom: contentZoom)) { _, new in new }
            return updated
        }
        if selection.length > 0 {
            textUndoManager.beginUndoGrouping()
            textUndoManager.registerUndo(withTarget: self) { view in
                MainActor.assumeIsolated { view.restoreFormatting(before, typing: oldTyping, selection: selection) }
            }
            textUndoManager.setActionName("Text font")
            textUndoManager.endUndoGrouping()
            textStorage?.beginEditing()
            before.enumerateAttributes(in: selection) { attributes, range, _ in
                textStorage?.setAttributes(converted(attributes), range: range)
            }
            textStorage?.endEditing()
            setSelectedRange(selection)
        }
        typingAttributes = converted(typingAttributes)
        didChangeText()
    }

    /// AppKit-created NSFonts can use different line metrics from their
    /// equivalent Core Text fonts. Canonicalize at import/Font-panel boundaries
    /// so the native preview, saved text, and export agree; leave typing/IME alone.
    private func normalizeImportedText(in range: NSRange, sourceZoom: Double) {
        let selection = selectedRange()
        let typing = TextContent.style(typingAttributes, zoom: sourceZoom)
        let imported = attributedString().attributedSubstring(from: range)
        let runs = TextContent.runs(imported, zoom: sourceZoom)
        textStorage?.replaceCharacters(in: range, with: TextContent.attributed(runs, zoom: contentZoom))
        setSelectedRange(selection)
        typingAttributes = TextContent.attributes(typing, zoom: contentZoom)
        didChangeText()
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// Room around the editable box for its resize handles.
    ///
    /// **The view is deliberately larger than the text box.** Handles are
    /// centred on the box's edges, so half of each one fell outside the view and
    /// could not be clicked — worst at the bottom-right, the corner people reach
    /// for first. Worse, some of those misses landed on the canvas underneath,
    /// which begins a *move*: that is why a resize sometimes dragged the whole
    /// box instead.
    ///
    /// `textContainerInset` pushes the text back into place, so the margin costs
    /// nothing visually.
    var handleMargin: CGFloat = 9

    /// The text box itself, inside the margin.
    var boxBounds: NSRect { bounds.insetBy(dx: handleMargin, dy: handleMargin) }

    /// Place the box, outsetting the frame so the margin is real grab area.
    func setBoxFrame(_ rect: NSRect) {
        frame = rect.insetBy(dx: -handleMargin, dy: -handleMargin)
        applyUnboundedVerticalLayout()
        window?.invalidateCursorRects(for: self)
    }

    /// Let the text lay out to any height, and wrap to the current width.
    ///
    /// **`isVerticallyResizable` is not enough on its own.** With no enclosing
    /// scroll view the text container keeps whatever height it was created
    /// with, so a second line is laid out and then *clipped* — which looks
    /// exactly like the box failing to grow, and was mistaken for that. The
    /// container has to be told it is unbounded, and told again whenever the
    /// view's width changes or it keeps wrapping at the old one.
    func applyUnboundedVerticalLayout() {
        isVerticallyResizable = true
        // Inset by the handle margin, so the text sits where the box is rather
        // than where the enlarged view is.
        textContainerInset = NSSize(width: handleMargin, height: handleMargin)
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        textContainer?.containerSize = NSSize(
            width: max(1, boxBounds.width), height: .greatestFiniteMagnitude
        )
        minSize = NSSize(width: 0, height: frame.height)
        maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
    }

    /// Height the current text actually needs, for tests and for growth.
    var laidOutTextHeight: CGFloat {
        guard let layoutManager, let textContainer else { return 0 }
        layoutManager.ensureLayout(for: textContainer)
        return layoutManager.usedRect(for: textContainer).height
    }

    func characterIndex(at windowPoint: NSPoint) -> Int {
        guard let layoutManager, let textContainer else { return string.utf16.count }
        let local = convert(windowPoint, from: nil)
        let point = NSPoint(x: local.x - textContainerInset.width, y: local.y - textContainerInset.height)
        return min(string.utf16.count, layoutManager.characterIndex(for: point, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil))
    }

    /// A handle drag, a ⌘-drag to move, or ordinary text selection.
    ///
    /// The handles are hit-tested **here** rather than on the canvas because
    /// the text view sits on top of the box and would otherwise eat every
    /// click on it. Testing in one place also means the text box and the
    /// floating selection resolve a grab through the same
    /// `PixelRect.handle(at:tolerance:)` — one tolerance, one tie-break, one
    /// set of edge-crossing rules.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // NSTextView excludes the inset outside its text container. That inset
        // carries our handles, so explicitly keep those clicks in the editor.
        if !isHidden, isOnBorder(convert(point, from: superview)) { return self }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        didDragBox = false

        if let handle = handle(at: local) {
            beginBoxDrag(.resize(handle), at: event)
            return
        }

        // **Dragging the border moves the box**, with no modifier.
        //
        // ⌘-drag still works and is still documented, but a modifier is a thing
        // you have to be told about, and a text box you cannot reposition by
        // dragging is the single most common complaint about this tool. The
        // border is the only region that can carry it: the interior has to keep
        // meaning "select text", or the box stops being a text field.
        if isOnBorder(local) || event.modifierFlags.contains(.command) {
            beginBoxDrag(.move, at: event)
            return
        }

        super.mouseDown(with: event)
    }

    private func beginBoxDrag(_ drag: BoxDrag, at event: NSEvent) {
        boxDrag = drag
        boxDragPress = event.locationInWindow
        onDragBegan?()
        drag.cursor.set()
    }

    /// Whether a point is in the draggable frame around the editable area.
    func isOnBorder(_ point: NSPoint) -> Bool {
        // Only the outer margin moves the box. Letters near an edge still
        // receive caret and selection gestures.
        return bounds.contains(point) && !boxBounds.contains(point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag = boxDrag else { return super.mouseDragged(with: event) }
        didDragBox = true
        let point = event.locationInWindow
        let travel = NSPoint(x: point.x - boxDragPress.x, y: boxDragPress.y - point.y)
        switch drag {
        case .resize(let handle): onResize?(handle, travel)
        case .move: onMove?(travel)
        }
        drag.cursor.set()
    }

    override func mouseUp(with event: NSEvent) {
        guard boxDrag != nil else { super.mouseUp(with: event); return }
        if didDragBox { mouseDragged(with: event) }
        boxDrag = nil
        window?.invalidateCursorRects(for: self)
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        if let handle = handle(at: local) {
            CanvasNSView.cursor(for: handle).set()
        } else {
            (isOnBorder(local) ? NSCursor.openHand : .iBeam).set()
        }
    }

    /// The handle under a point in this view's coordinates.
    ///
    /// The box's own geometry is its bounds, so the shared rectangle model is
    /// asked in points and the answer is in the same handle vocabulary the
    /// canvas already draws and picks cursors for.
    func handle(at point: NSPoint) -> PixelRect.Handle? {
        guard isOnBorder(point) else { return nil }
        let box = boxBounds
        let rect = PixelRect(
            x: 0, y: 0,
            width: max(1, Int(box.width.rounded())),
            height: max(1, Int(box.height.rounded()))
        )
        // Measured from the box rather than the view, so the margin is grab area
        // on all four sides instead of dead space on two of them.
        let local = PixelPoint(
            x: Int((point.x - box.minX).rounded()),
            y: Int((point.y - box.minY).rounded())
        )
        return rect.handle(at: local, tolerance: Int(handleMargin.rounded()))
    }

    /// I-beam in the middle, an open hand on the draggable border, resize arrows
    /// on the handles — the same cursors the canvas shows for a floating
    /// selection, so the two objects behave alike under the pointer.
    ///
    /// Ordered innermost-last because later rects win: the border sits over the
    /// I-beam, and the handles sit over the border.
    override func resetCursorRects() {
        discardCursorRects()
        let box = boxBounds

        // I-beam only where you can actually type.
        let typing = box
        if typing.width > 4, typing.height > 4 {
            addCursorRect(typing, cursor: .iBeam)
        }

        // The draggable frame: everything from the view's edge in to the typing
        // area, as four strips because a cursor rect cannot have a hole.
        let frameStrips = [
            NSRect(x: 0, y: 0, width: bounds.width, height: box.minY),
            NSRect(
                x: 0, y: box.maxY,
                width: bounds.width, height: bounds.maxY - box.maxY
            ),
            NSRect(x: 0, y: 0, width: box.minX, height: bounds.height),
            NSRect(
                x: box.maxX, y: 0,
                width: bounds.maxX - box.maxX, height: bounds.height
            ),
        ]
        for strip in frameStrips {
            let clipped = strip.intersection(bounds)
            if !clipped.isEmpty { addCursorRect(clipped, cursor: .openHand) }
        }

        // Handles last, so they win over the frame they sit on.
        for (handle, spot) in handleSpots {
            for strip in frameStrips {
                let outside = spot.intersection(strip)
                if !outside.isEmpty { addCursorRect(outside, cursor: CanvasNSView.cursor(for: handle)) }
            }
        }
    }

    /// Where the arrows show, sized the way `PixelRect.handle(at:tolerance:)` sizes
    /// a grab, cap and all, so the pointer never promises a resize a press won't do.
    var handleSpots: [(handle: PixelRect.Handle, spot: NSRect)] {
        let box = boxBounds
        let rect = PixelRect(
            x: 0, y: 0,
            width: max(1, Int(box.width.rounded())),
            height: max(1, Int(box.height.rounded()))
        )
        let reach = CGFloat(min(Int(handleMargin.rounded()), max(1, min(rect.width, rect.height) / 3)))
        return rect.handleCentres().map { handle, centre in
            (handle, NSRect(x: box.minX + CGFloat(centre.x) - reach, y: box.minY + CGFloat(centre.y) - reach,
                            width: reach * 2 + 1, height: reach * 2 + 1).intersection(bounds))
        }
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if let replacementString {
            let current = string as NSString
            guard affectedCharRange.location <= current.length,
                  affectedCharRange.length <= current.length - affectedCharRange.location else { return false }
            let result = current.replacingCharacters(in: affectedCharRange, with: replacementString)
            guard result.utf8.count <= 64 * 1024 else { NSSound.beep(); return false }
        }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    override func keyDown(with event: NSEvent) {
        // 36 = Return. ⌘↩ lands the box; a bare Return is a new line, which
        // needs the box to grow — see `growTextBoxToFit`.
        if event.keyCode == 36, event.modifierFlags.contains(.command) {
            onCommit?()
            return
        }
        super.keyDown(with: event)
    }

    /// The frame changing means the handle rects moved with it.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }
}
