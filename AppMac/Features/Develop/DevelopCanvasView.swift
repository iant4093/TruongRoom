import AppKit
import Metal
import MetalKit
import os
import PhotoContracts
import PhotoDomain

/// The Develop canvas (S04 brief 4.1/4.4): an MTKView that only blits the newest
/// presentable frame onto the drawable. Rendering happens elsewhere (PhotoImaging, on the
/// GPU); this view never touches Core Image or CIRAWFilter, never waits for the GPU and
/// never reads the catalog.
///
/// - `.rgba16Float` drawables, `framebufferOnly = false` (blit), the layer's color space is
///   the window screen's (SDR; EDR off); the surround is sRGB gray 0.12 (document 33).
/// - Draws on demand (`isPaused`, `enableSetNeedsDisplay`), on the single ordered command
///   queue shared with the renderer.
/// - Fit frames are centered; 100% frames are placed by their full-resolution region
///   relative to the viewport, so a pan within the frame's margin only shifts it.
/// - Mouse: a click in fit enters 100% at that point, a click (without drag) at 100% returns
///   to fit; a drag pans at 100% (also with Space held).
/// - S08: while the white balance selector is active (`pickerActive`) the cursor is a crosshair,
///   a 5×5-cell loupe of the displayed pixels follows the pointer, and a click is a pick (the
///   controller converts it through the view transform); it never zooms.
/// - S17d: while the fringe color selector is active (`fringeSelectorActive`) the cursor is a
///   crosshair and a click samples the fringe color (the controller's); it never zooms.
/// - S10: while a targeted adjustment mode is on, the pointer belongs to the tool (crosshair; a
///   vertical drag adjusts, a plain click does nothing, no zoom toggle and no pan).
/// - S20d: the same view is the canvas of every photo viewer ("one viewer, three hosts", S20 brief
///   section 6.1): Develop's canvas, the Library loupe's and Develop's Before pane. Zoom, pan,
///   resize and display-space changes go to its ``PhotoCanvasHost``; the S08/S10 tools only to
///   Develop's controller (the other hosts have none).
@MainActor
final class DevelopCanvasView: MTKView, MTKViewDelegate {
    /// S20d: the viewer this canvas reports to (Develop's controller, the loupe's or the Before pane's).
    weak var host: (any PhotoCanvasHost)?
    /// Develop's controller (the white balance selector and the targeted tools); nil for the other
    /// hosts. Setting it sets the host.
    var controller: DevelopController? {
        get { host as? DevelopController }
        set { host = newValue }
    }
    private let queue: any MTLCommandQueue
    private(set) var currentFrame: PresentationFrame?
    /// The canvas's top-left corner in oriented full-resolution pixels (100% only).
    var viewportOrigin: (x: Int, y: Int) = (0, 0) {
        didSet { needsDisplay = true }
    }
    private var dragStart: NSPoint?
    private var dragMoved = false
    /// S08: the white balance selector is waiting for a click (display state only).
    var pickerActive = false {
        didSet {
            guard pickerActive != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            if !pickerActive { loupe.hide() }
            setAccessibilityHelp(pickerActive ? "White balance selector active: click a neutral area" : nil)
        }
    }
    /// S17d: the fringe color selector is waiting for a click (display state only): a crosshair,
    /// and the controller samples the clicked point instead of zooming.
    var fringeSelectorActive = false {
        didSet {
            guard fringeSelectorActive != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            if !pickerActive { setAccessibilityHelp(fringeSelectorActive ? "Fringe color selector active: click a purple or green fringe" : nil) }
        }
    }
    private let loupe = WhiteBalanceLoupe()
    private var pointerTracking: NSTrackingArea?
    /// S10: the mouse-down belongs to the Targeted Adjustment Tool; the last pointer height (window
    /// points) for the next vertical delta.
    private var targetedDrag = false
    private var targetedLastY: CGFloat = 0
    /// Presented-time hook: (frame identity, input timestamp, presented time).
    var onPresented: (@Sendable (FrameIdentity, UUID, TimeInterval?, TimeInterval) -> Void)?
    /// S20d: Develop's Before pane in split mode (⇧Y) lies over the After canvas and shows only the part
    /// left of the divider (this fraction of its width); the rest is transparent to the pointer too.
    /// Nil (every other use) shows the whole canvas.
    var visibleWidthFraction: CGFloat? {
        didSet { updateVisibleMask() }
    }
    /// S07 E1 (adopted in phase 2): draw at once when a frame arrives instead of setting
    /// `needsDisplay` and waiting for the next AppKit display pass (one display interval sooner on
    /// glass: main-present → glass 42 → 25 ms p50 measured). Off only as the control in latency runs.
    private(set) var drawOnArrival = true

    /// S07 latency switches (`-TRLatencyExperiment`, UI-test guard only): E1 off as the control, E2
    /// (no gain measured) for comparison runs.
    func applyExperiments(drawOnArrival: Bool, twoDrawables: Bool) {
        self.drawOnArrival = drawOnArrival
        if twoDrawables { (layer as? CAMetalLayer)?.maximumDrawableCount = 2 }
    }

    init(device: any MTLDevice, queue: any MTLCommandQueue, identifier: String = "develop.canvasView", label: String = "Photo canvas") {
        self.queue = queue
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600), device: device)
        colorPixelFormat = .rgba16Float
        framebufferOnly = false
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        clearColor = MTLClearColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
        delegate = self
        layer?.isOpaque = true
        (layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = false
        layer?.addSublayer(loupe.layer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier(identifier)
        setAccessibilityLabel(label)
        setAccessibilityValue("state=empty")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("created in code")
    }

    override var acceptsFirstResponder: Bool { true }

    /// The layer must carry the screen's color space before the first frame, or the
    /// encoded values would be shown as if linear (observed in the first S04 UI run).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { host?.updateDisplaySpace() }
    }

    /// Sets the layer's color space (the screen's; SDR).
    func setDisplayColorSpace(_ space: CGColorSpace?) {
        (layer as? CAMetalLayer)?.colorspace = space
        needsDisplay = true
    }

    func show(_ frame: PresentationFrame?) {
        // A presented frame replaces the photo's grid thumbnail (DevelopCanvasView+Thumbnail.swift).
        if frame != nil, thumbnailVariant != nil { showThumbnail(nil, of: nil) }
        currentFrame = frame
        if drawOnArrival, frame != nil, window != nil {
            draw()
        } else {
            needsDisplay = true
        }
    }

    // MARK: S20d split mask

    override func layout() {
        super.layout()
        updateVisibleMask()
    }

    private func updateVisibleMask() {
        guard let fraction = visibleWidthFraction else {
            if layer?.mask != nil { layer?.mask = nil }
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let mask = layer?.mask ?? CALayer()
        mask.backgroundColor = NSColor.black.cgColor
        mask.frame = CGRect(x: 0, y: 0, width: bounds.width * max(0, min(1, fraction)), height: bounds.height)
        layer?.mask = mask
        CATransaction.commit()
    }

    /// In split mode a point right of the divider belongs to the After canvas underneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let fraction = visibleWidthFraction, let superview {
            let local = convert(point, from: superview)
            if local.x > bounds.width * fraction { return nil }
        }
        return super.hitTest(point)
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        host?.canvasDrawableSizeChanged(width: Int(size.width), height: Int(size.height))
    }

    func draw(in view: MTKView) {
        // S07 signposts (`develop`): the whole draw, and the wait for a drawable inside it (P3).
        let drawInterval = AppSignposts.develop.beginInterval("draw")
        defer { AppSignposts.develop.endInterval("draw", drawInterval) }
        let waitInterval = AppSignposts.develop.beginInterval("currentDrawable")
        let drawable = currentDrawable
        AppSignposts.develop.endInterval("currentDrawable", waitInterval)
        guard let drawable, let buffer = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clearColor
        buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        let frame = currentFrame
        if let frame, let blit = buffer.makeBlitCommandEncoder() {
            let target = drawable.texture
            let origin = destinationOrigin(for: frame, drawableWidth: target.width, drawableHeight: target.height)
            let sourceX = max(0, -origin.x)
            let sourceY = max(0, -origin.y)
            let destinationX = max(0, origin.x)
            let destinationY = max(0, origin.y)
            let width = min(frame.texture.width - sourceX, target.width - destinationX)
            let height = min(frame.texture.height - sourceY, target.height - destinationY)
            if width > 0, height > 0 {
                blit.copy(
                    from: frame.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: sourceX, y: sourceY, z: 0),
                    sourceSize: MTLSize(width: width, height: height, depth: 1), to: target, destinationSlice: 0,
                    destinationLevel: 0, destinationOrigin: MTLOrigin(x: destinationX, y: destinationY, z: 0)
                )
            }
            blit.endEncoding()
        }
        if let frame, let onPresented {
            let identity = frame.identity
            let requestID = frame.requestID
            let input = frame.inputTimestamp
            drawable.addPresentedHandler { presented in
                AppSignposts.develop.emitEvent("presented")
                onPresented(identity, requestID, input, presented.presentedTime)
            }
        }
        buffer.present(drawable)
        // The frame (and its texture) stays alive until the blit that reads it completes.
        buffer.addCompletedHandler { _ in _ = frame }
        buffer.commit()
    }

    /// Where the frame's pixel (0, 0) lands on the drawable.
    func destinationOrigin(for frame: PresentationFrame, drawableWidth: Int, drawableHeight: Int) -> (x: Int, y: Int) {
        switch frame.placement {
        case .centered:
            return ((drawableWidth - frame.texture.width) / 2, (drawableHeight - frame.texture.height) / 2)
        case .region(let region):
            return (region.x - viewportOrigin.x, region.y - viewportOrigin.y)
        }
    }

    // MARK: Mouse

    /// Device pixels from the canvas's top-left (the view itself is not flipped).
    func devicePoint(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        let scale = window?.backingScaleFactor ?? 2
        return CGPoint(x: point.x * scale, y: (bounds.height - point.y) * scale)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // S10: a targeted adjustment mode owns the pointer.
        if controller?.targetedPointerDown(atDevicePoint: devicePoint(event), timestamp: event.timestamp) == true {
            targetedDrag = true
            targetedLastY = event.locationInWindow.y
            dragStart = nil
            return
        }
        dragStart = devicePoint(event)
        dragMoved = false
    }

    override func mouseDragged(with event: NSEvent) {
        if targetedDrag {
            // Window points, y up: a move down is positive.
            let y = event.locationInWindow.y
            controller?.targetedPointerDragged(pointsDown: Double(targetedLastY - y), fine: event.modifierFlags.contains(.shift),
                                               timestamp: event.timestamp)
            targetedLastY = y
            return
        }
        guard let start = dragStart else { return }
        let point = devicePoint(event)
        let dx = point.x - start.x
        let dy = point.y - start.y
        if !dragMoved, abs(dx) + abs(dy) < 3 { return }
        dragMoved = true
        dragStart = point
        host?.canvasPanned(deviceDeltaX: dx, deltaY: dy, timestamp: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        if targetedDrag {
            targetedDrag = false
            controller?.targetedPointerUp()
            return
        }
        defer { dragStart = nil }
        if dragMoved {
            host?.canvasPanEnded()
        } else {
            host?.canvasClicked(atDevicePoint: devicePoint(event), timestamp: event.timestamp)
        }
    }

    override func resetCursorRects() {
        if pickerActive || fringeSelectorActive || controller?.targetedMode != nil {
            addCursorRect(bounds, cursor: .crosshair)
        } else {
            addCursorRect(bounds, cursor: host?.zoomIsActualPixels == true ? .openHand : .arrow)
        }
    }

    // MARK: The white balance selector's loupe (S08)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard pickerActive, let frame = currentFrame, let space = (layer as? CAMetalLayer)?.colorspace else { return loupe.hide() }
        let device = devicePoint(event)
        let size = drawableSize
        let origin = destinationOrigin(for: frame, drawableWidth: Int(size.width), drawableHeight: Int(size.height))
        loupe.show(frame: frame, devicePixel: (Int(device.x) - origin.x, Int(device.y) - origin.y),
                   viewPoint: convert(event.locationInWindow, from: nil), colorSpace: space)
    }

    override func mouseExited(with event: NSEvent) {
        loupe.hide()
    }
}
