import AppKit
import PhotoApplication
import PhotoDomain

/// What the overlay draws and hit-tests: the crop tool's transient state and the mapping between
/// the canvas and the straightened frame T.
struct CropOverlayState {
    let crop: CropValues
    let mapping: CanvasSourceMapping
    let guide: CropGuide
    let guideFlipped: Bool
    /// The level tool is picked: a drag draws a reference line.
    let straightenArmed: Bool
}

@MainActor
protocol CropOverlayDelegate: AnyObject {
    var cropOverlayState: CropOverlayState? { get }
    /// A handle drag: `handle` is the T handle, `start` the rectangle when the drag began.
    func cropOverlayDrag(_ handle: CropHandle, from start: CropRect, to point: (x: Double, y: Double), symmetric: Bool, toggleLock: Bool,
                         timestamp: TimeInterval)
    /// A drag inside the rectangle: the frame moves by a T-fraction delta from `start`.
    func cropOverlayMove(from start: CropRect, byX dx: Double, y dy: Double, timestamp: TimeInterval)
    /// A drag outside the rectangle turns the photo about the crop's center.
    func cropOverlayRotate(toHundredths hundredths: Int, timestamp: TimeInterval)
    /// The level tool or ⌘-drag ended: a reference line in source pixels.
    func cropOverlayStraighten(from start: GeometryPoint, to end: GeometryPoint, timestamp: TimeInterval)
    func cropOverlayGestureEnded()
}

/// The crop overlay on the Develop canvas (S16 brief section 4; document 33: crop handles appear
/// on the canvas; the canvas and filmstrip never move).
///
/// It sits exactly over the canvas while the crop tool is open. The canvas below shows the whole
/// straightened frame with the turns and flip applied; this view dims everything outside the crop
/// rectangle to 50 %, draws the border, the eight handles and the guides, and turns mouse input
/// into crop edits:
/// - a handle drags that corner or edge (Option: about the center; Shift on a corner: the aspect
///   lock the other way round for this drag);
/// - a drag inside moves the frame over the still photo (ADR-054 item 3);
/// - a drag outside turns the photo about the crop's center (a fine grid shows while it turns);
/// - with the level tool picked, or with ⌘ held, a drag draws a reference line that is leveled
///   on release.
/// It never commits anything itself: the crop session does, on Done, Return or `R`.
///
/// Accessibility: the overlay is `develop.crop.overlay` (its value states the rectangle, angle,
/// aspect and guide); each handle is an element `develop.crop.handle.{tl,t,tr,r,br,b,bl,l}`
/// named by its place **on screen**, so UI automation can drag it.
@MainActor
final class CropOverlayView: NSView {
    weak var delegate: (any CropOverlayDelegate)?

    static let handleHitRadius: CGFloat = 12
    /// ADR-121 item 7 (Lightroom Classic): the margin (points) the fit keeps around the frame while
    /// the tool is open, so a handle's whole hit circle and its drawn mark are on the canvas.
    static let fitMargin: CGFloat = handleHitRadius + 8
    static let handleLength: CGFloat = 18
    static let handleThickness: CGFloat = 3

    private enum Drag {
        case handle(CropHandle, start: CropRect)
        case move(start: CropRect, origin: (x: Double, y: Double))
        case rotate(startAngle: Int, startPointer: Double, center: CGPoint, sign: Double)
        case line(start: CGPoint)
    }

    private var drag: Drag?
    private var linePoint: CGPoint?
    /// True while a rotate drag runs (the fine grid replaces the guide).
    private var rotating = false
    private var handleViews: [CropHandle: CropHandleView] = [:]

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        wantsLayer = true
        layer?.isOpaque = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("develop.crop.overlay")
        setAccessibilityLabel("Crop overlay")
        for handle in CropHandle.allCases {
            let view = CropHandleView(handle: handle)
            handleViews[handle] = view
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    /// Device pixels per point (the canvas's drawable scale).
    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// The state changed (a crop edit, a new mapping after a resize): redraw and move the handles.
    func refresh() {
        needsDisplay = true
        layoutHandles()
        updateAccessibilityValue()
    }

    override func layout() {
        super.layout()
        layoutHandles()
    }

    // MARK: Geometry (view points ↔ T fractions)

    /// The crop rectangle in view points, or nil without a state.
    private func cropRectInView(_ state: CropOverlayState) -> CGRect {
        let rect = state.mapping.canvasRect(state.crop.rect)
        return CGRect(x: rect.x / scale, y: rect.y / scale, width: rect.width / scale, height: rect.height / scale)
    }

    private func framePoint(_ point: CGPoint, _ state: CropOverlayState) -> (x: Double, y: Double) {
        state.mapping.framePoint(canvasX: Double(point.x * scale), canvasY: Double(point.y * scale))
    }

    /// Where a **screen** handle sits on a view rectangle.
    private static func position(of handle: CropHandle, in rect: CGRect) -> CGPoint {
        CGPoint(x: handle.horizontal < 0 ? rect.minX : (handle.horizontal > 0 ? rect.maxX : rect.midX),
                y: handle.vertical < 0 ? rect.minY : (handle.vertical > 0 ? rect.maxY : rect.midY))
    }

    private func layoutHandles() {
        guard let state = delegate?.cropOverlayState else {
            handleViews.values.forEach { $0.isHidden = true }
            return
        }
        let rect = cropRectInView(state)
        for (handle, view) in handleViews {
            let center = Self.position(of: handle, in: rect)
            view.isHidden = false
            view.frame = CGRect(x: center.x - Self.handleHitRadius, y: center.y - Self.handleHitRadius,
                                width: Self.handleHitRadius * 2, height: Self.handleHitRadius * 2)
        }
    }

    private func updateAccessibilityValue() {
        guard let crop = delegate?.cropOverlayState?.crop else { return setAccessibilityValue("inactive") }
        setAccessibilityValue(Self.accessibilityValue(crop, guide: delegate?.cropOverlayState?.guide ?? .thirds))
    }

    /// `rect=<l>,<t>,<r>,<b> angle=<hundredths> aspect=<…> constrain=<on|off> turns=<n> flip=<on|off> guide=<…>`
    /// (edges in millionths; the UI tests and the hook read it).
    static func accessibilityValue(_ crop: CropValues, guide: CropGuide) -> String {
        let aspect: String = switch crop.aspect {
        case .free: "free"
        case .original: "original"
        case .ratio(let width, let height): "\(width)x\(height)"
        }
        return [
            "rect=\(crop.left),\(crop.top),\(crop.right),\(crop.bottom)", "angle=\(crop.angleHundredths)", "aspect=\(aspect)",
            "constrain=\(crop.constrain ? "on" : "off")", "turns=\(crop.quarterTurns)", "flip=\(crop.flipH ? "on" : "off")",
            "guide=\(guide.rawValue)",
        ].joined(separator: " ")
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let state = delegate?.cropOverlayState, let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = cropRectInView(state)
        // Outside the crop: dimmed to 50 %.
        context.saveGState()
        context.addRect(bounds)
        context.addRect(rect)
        context.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        context.fillPath(using: .evenOdd)
        context.restoreGState()
        // Guides inside the crop.
        context.saveGState()
        context.clip(to: rect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(0.5)
        if rotating {
            Self.strokeGrid(context, in: rect, divisions: 12)
        } else if drag != nil || state.guide != .none {
            switch state.guide {
            case .thirds: Self.strokeGrid(context, in: rect, divisions: 3)
            case .grid: Self.strokeGrid(context, in: rect, divisions: 6)
            case .diagonal: Self.strokeDiagonals(context, in: rect, flipped: state.guideFlipped)
            case .none: if drag != nil { Self.strokeGrid(context, in: rect, divisions: 3) }
            }
        }
        context.restoreGState()
        // Border and handles.
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1)
        context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        context.setFillColor(NSColor.white.cgColor)
        for handle in CropHandle.allCases { Self.fillHandle(context, handle: handle, in: rect) }
        // The level tool's reference line.
        if case .line(let start) = drag, let end = linePoint {
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.setLineWidth(1.5)
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }
    }

    private static func strokeGrid(_ context: CGContext, in rect: CGRect, divisions: Int) {
        for index in 1..<max(divisions, 2) {
            let x = rect.minX + rect.width * CGFloat(index) / CGFloat(divisions)
            let y = rect.minY + rect.height * CGFloat(index) / CGFloat(divisions)
            context.move(to: CGPoint(x: x, y: rect.minY)); context.addLine(to: CGPoint(x: x, y: rect.maxY))
            context.move(to: CGPoint(x: rect.minX, y: y)); context.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        context.strokePath()
    }

    private static func strokeDiagonals(_ context: CGContext, in rect: CGRect, flipped: Bool) {
        // 45° lines from two opposite corners (the other two with ⇧O).
        let side = min(rect.width, rect.height)
        let corners: [(CGPoint, CGFloat, CGFloat)] = flipped
            ? [(CGPoint(x: rect.maxX, y: rect.minY), -1, 1), (CGPoint(x: rect.minX, y: rect.maxY), 1, -1)]
            : [(CGPoint(x: rect.minX, y: rect.minY), 1, 1), (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1)]
        for (corner, dx, dy) in corners {
            context.move(to: corner)
            context.addLine(to: CGPoint(x: corner.x + dx * side, y: corner.y + dy * side))
        }
        context.strokePath()
    }

    private static func fillHandle(_ context: CGContext, handle: CropHandle, in rect: CGRect) {
        let center = position(of: handle, in: rect)
        let length = handleLength, thickness = handleThickness
        if handle.isCorner {
            // An L along the two edges that meet at the corner.
            let hx: CGFloat = handle.horizontal < 0 ? 1 : -1, hy: CGFloat = handle.vertical < 0 ? 1 : -1
            context.fill(CGRect(x: min(center.x, center.x + hx * length), y: min(center.y, center.y + hy * thickness), width: length, height: thickness))
            context.fill(CGRect(x: min(center.x, center.x + hx * thickness), y: min(center.y, center.y + hy * length), width: thickness, height: length))
        } else if handle.horizontal == 0 {
            let hy: CGFloat = handle.vertical < 0 ? 1 : -1
            context.fill(CGRect(x: center.x - length / 2, y: min(center.y, center.y + hy * thickness), width: length, height: thickness))
        } else {
            let hx: CGFloat = handle.horizontal < 0 ? 1 : -1
            context.fill(CGRect(x: min(center.x, center.x + hx * thickness), y: center.y - length / 2, width: thickness, height: length))
        }
    }

    // MARK: Mouse

    /// The handle views are accessibility elements only: every click belongs to the overlay.
    /// ADR-121 item 7: the hit area is the overlay **and** every handle's hit circle, so a handle's
    /// outer half still belongs to the overlay where it reaches past the canvas (a narrow canvas,
    /// a crop at the frame's edge). `point` is in the superview's coordinates.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        if frame.contains(point) { return self }
        guard let state = delegate?.cropOverlayState else { return nil }
        return screenHandle(at: convert(point, from: superview), in: cropRectInView(state)) != nil ? self : nil
    }

    private func screenHandle(at point: CGPoint, in rect: CGRect) -> CropHandle? {
        var best: (CropHandle, CGFloat)?
        for handle in CropHandle.allCases {
            let center = Self.position(of: handle, in: rect)
            let distance = hypot(point.x - center.x, point.y - center.y)
            if distance <= Self.handleHitRadius, distance < (best?.1 ?? .infinity) { best = (handle, distance) }
        }
        return best?.0
    }

    override func mouseDown(with event: NSEvent) {
        guard let state = delegate?.cropOverlayState else { return }
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let rect = cropRectInView(state)
        if state.straightenArmed || event.modifierFlags.contains(.command) {
            drag = .line(start: point)
            linePoint = point
        } else if let handle = screenHandle(at: point, in: rect) {
            // The screen handle's T handle (the canvas shows T with the turns and flip).
            drag = .handle(handle.frameHandle(for: state.crop.dihedral), start: state.crop.rect)
        } else if rect.contains(point) {
            drag = .move(start: state.crop.rect, origin: framePoint(point, state))
        } else {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            rotating = true
            // A flip mirrors the screen, so a clockwise pointer turns the content the other way in T.
            drag = .rotate(startAngle: state.crop.angleHundredths, startPointer: Double(atan2(point.y - center.y, point.x - center.x)),
                           center: center, sign: state.crop.flipH ? -1 : 1)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let state = delegate?.cropOverlayState, let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags
        switch drag {
        case .handle(let handle, let start):
            delegate?.cropOverlayDrag(handle, from: start, to: framePoint(point, state), symmetric: flags.contains(.option),
                                      toggleLock: flags.contains(.shift), timestamp: event.timestamp)
        case .move(let start, let origin):
            let now = framePoint(point, state)
            delegate?.cropOverlayMove(from: start, byX: now.x - origin.x, y: now.y - origin.y, timestamp: event.timestamp)
        case .rotate(let startAngle, let startPointer, let center, let sign):
            var delta = Double(atan2(point.y - center.y, point.x - center.x)) - startPointer
            if delta > .pi { delta -= 2 * .pi }
            if delta < -.pi { delta += 2 * .pi }
            // The view is y-down: a growing pointer angle is clockwise on screen, and a positive
            // crop angle turns the content counterclockwise, so the content follows the pointer.
            let hundredths = startAngle - Int((sign * delta * 180 / .pi * 100).rounded())
            delegate?.cropOverlayRotate(toHundredths: hundredths, timestamp: event.timestamp)
        case .line:
            linePoint = point
        }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            drag = nil
            linePoint = nil
            rotating = false
            delegate?.cropOverlayGestureEnded()
            refresh()
        }
        guard case .line(let start) = drag, let state = delegate?.cropOverlayState else { return }
        let end = convert(event.locationInWindow, from: nil)
        // S16b: the level line is measured in S′ (before the perspective homography; S itself
        // without one), where the angle it sets acts.
        let a = state.mapping.levelPoint(canvasX: Double(start.x * scale), canvasY: Double(start.y * scale))
        let b = state.mapping.levelPoint(canvasX: Double(end.x * scale), canvasY: Double(end.y * scale))
        delegate?.cropOverlayStraighten(from: a, to: b, timestamp: event.timestamp)
    }
}

/// One crop handle as an accessibility element (it draws nothing and takes no clicks; the overlay
/// draws and hit-tests the handles). Its identifier names its place on screen.
@MainActor
final class CropHandleView: NSView {
    let handle: CropHandle

    init(handle: CropHandle) {
        self.handle = handle
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.handle)
        setAccessibilityIdentifier("develop.crop.handle.\(handle.rawValue)")
        setAccessibilityLabel(handle.label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
