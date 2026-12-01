import AppKit
import PhotoApplication
import PhotoDomain

/// How a curve interaction was started.
enum CurveEditorInteraction: Equatable {
    case pointer
    case keyboard
}

/// A change the editor makes at once (one history step each), outside a drag or a run of keys.
enum CurveEditorCommit: Equatable {
    /// A typed Input or Output value.
    case text
    /// Delete on the selected point.
    case delete
    /// Double-click on a point: back to the identity line.
    case reset
}

@MainActor
protocol CurveEditorDelegate: AnyObject {
    /// A pointer drag of a point (with its insertion, when the drag began on the curve) or a run
    /// of key steps is about to begin (one gesture). False refuses it: nothing changes.
    func curveEditor(_ editor: CurveEditorView, shouldBegin interaction: CurveEditorInteraction, timestamp: TimeInterval) -> Bool
    /// The transient knots changed (drag or key step).
    func curveEditor(_ editor: CurveEditorView, didChange knots: [CurveKnot], timestamp: TimeInterval)
    /// The interaction ended: mouse-up, 500 ms of key idle or focus loss (`commit`), or Escape
    /// (`commit == false`: restore the knots it started from).
    func curveEditor(_ editor: CurveEditorView, didEnd interaction: CurveEditorInteraction, commit: Bool)
    /// A typed value, a deletion or a reset (one gesture).
    func curveEditor(_ editor: CurveEditorView, didCommit knots: [CurveKnot], kind: CurveEditorCommit)
    func curveEditor(_ editor: CurveEditorView, focusDidChange focused: Bool)
}

/// The project-owned point curve editor (S11; S10–S15 brief section 7; document 33): an AppKit
/// NSView that handles mouse, keyboard and accessibility, hosted in SwiftUI like the slider row.
///
/// - Layout: a square plot of the curve on a 0…255 grid (256 pt when the panel is wide enough),
///   then "Input" and "Output" fields for the selected point.
/// - Pointer: a click on the curve adds a point there and drags it; a drag moves a point (x is
///   kept between its neighbors, so points never cross; the end points keep their x); dragging an
///   inner point out of the plot removes it (coming back in during the same drag restores it);
///   a double-click on a point puts it back on the identity line. One drag is one gesture.
/// - Keyboard (focused): Tab and Shift+Tab step through the points (past the last or first one
///   the focus moves on); ↑/↓ move the selected point by 1 (Shift: 5) in output (ADR-098 item 5:
///   Lightroom's nudge); ←/→ change the photo, never the input (type it in the Input field); Delete
///   removes an inner point; consecutive steps form one gesture that
///   ends 500 ms after the last key; Escape restores the knots the gesture started from.
/// - The curve drawn is the curve rendered: PhotoDomain's `PointCurve` (shape-preserving cubic
///   Hermite) for a version-1 operation, `NaturalPointCurve` (V5-PC's natural cubic spline, ADR-140)
///   for a version-2 one (``curveVersion``); a click adds a point on that same curve. For the RGB
///   channel the editor also draws, dashed, the curve with the parametric curve in front of it when
///   a region value is not 0, and the three splits as guides. (For version 2 that dashed line is a
///   display composition: the parametric curve runs in TR-C on Rec.2020 and the point curve in sRGB
///   on ProPhoto, two near-identical encodings of different primaries.)
/// - Accessibility: the editor is `develop.curve.editor` (value
///   `channel=<kind> points=<n> selected=<i|none> knots=<x:y …>`); every point is its own
///   element `develop.curve.point.<i>` ("Point 3 of 5", value "input 128, output 130") with
///   Delete and Reset actions; the fields are `develop.curve.input` and `develop.curve.output`.
///
/// It holds no recipe: the controller sets what it shows (`show`) and receives every change
/// through the delegate. No curve presets are offered (ADR-018).
@MainActor
final class CurveEditorView: NSView, NSTextFieldDelegate {
    static let plotSide: CGFloat = 256
    static let preferredHeight: CGFloat = 8 + plotSide + 8 + 22 + 6
    static let keyIdleInterval: TimeInterval = 0.5
    /// How near (points) the pointer must be to a point or to the curve.
    static let hitRadius: CGFloat = 8
    /// Beyond this distance (points) outside the plot a dragged inner point is removed.
    static let removeMargin: CGFloat = 24

    weak var delegate: CurveEditorDelegate?

    private(set) var knots = ToneCurveValues.identityKnots
    private(set) var channel = CurveKind.master
    private(set) var parametric = ParametricCurveValues.identity
    /// The tone curve operation's recorded version (1 or 2): which interpolation is drawn and used for a new point.
    private(set) var curveVersion = 1
    private(set) var selectedIndex: Int?
    private(set) var interaction: CurveEditorInteraction?
    /// Why the editor is disabled (tooltip and accessibility help), nil when enabled.
    private(set) var disabledReason: String?
    var enabledToolTip: String? {
        didSet { if disabledReason == nil { toolTip = enabledToolTip } }
    }

    private var dragBase: [CurveKnot] = []
    private var dragIndex = 0
    private var dragOffset = CGPoint.zero
    private var keyIdleTimer: Timer?
    private var pointViews: [CurvePointView] = []
    private let inputLabel = NSTextField(labelWithString: "Input")
    private let outputLabel = NSTextField(labelWithString: "Output")
    let inputField = NSTextField(string: "")
    let outputField = NSTextField(string: "")
    private var editingField: NSTextField?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.preferredHeight))
        for label in [inputLabel, outputLabel] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            addSubview(label)
        }
        for (field, name) in [(inputField, "input"), (outputField, "output")] {
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.alignment = .right
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.delegate = self
            field.target = self
            field.action = #selector(fieldCommitted(_:))
            field.setAccessibilityIdentifier("develop.curve.\(name)")
            field.setAccessibilityLabel("Selected point \(name)")
            (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
            addSubview(field)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Tone curve editor")
        setAccessibilityIdentifier("develop.curve.editor")
        focusRingType = .exterior
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.preferredHeight) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { disabledReason == nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    /// The square plot, centered; x runs right and the output runs up.
    var plotRect: NSRect {
        let side = max(64, min(Self.plotSide, bounds.width - 24))
        return NSRect(x: (bounds.width - side) / 2, y: 8, width: side, height: side)
    }

    /// The view point of a grid position (0…255 on both axes).
    func viewPoint(x: Double, y: Double) -> NSPoint {
        let plot = plotRect
        let scale = plot.width / CGFloat(CurveKnot.maximum)
        return NSPoint(x: plot.minX + CGFloat(x) * scale, y: plot.maxY - CGFloat(y) * scale)
    }

    /// The grid position (0…255 units, not clamped) of a view point.
    private func gridPoint(_ point: NSPoint) -> (x: Double, y: Double) {
        let plot = plotRect
        let scale = Double(CurveKnot.maximum) / Double(plot.width)
        return (Double(point.x - plot.minX) * scale, Double(plot.maxY - point.y) * scale)
    }

    private var hitRadiusUnits: Double {
        Double(Self.hitRadius) * Double(CurveKnot.maximum) / Double(plotRect.width)
    }

    private func pointFrame(_ knot: CurveKnot) -> NSRect {
        let center = viewPoint(x: Double(knot.x), y: Double(knot.y))
        return NSRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)
    }

    override func layout() {
        super.layout()
        placeSubviews()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeSubviews()
    }

    private func placeSubviews() {
        let plot = plotRect
        let y = plot.maxY + 8
        inputLabel.frame = NSRect(x: plot.minX, y: y + 2, width: 38, height: 16)
        inputField.frame = NSRect(x: plot.minX + 40, y: y, width: 40, height: 20)
        outputLabel.frame = NSRect(x: plot.maxX - 92, y: y + 2, width: 46, height: 16)
        outputField.frame = NSRect(x: plot.maxX - 42, y: y, width: 40, height: 20)
        for (index, view) in pointViews.enumerated() where index < knots.count {
            view.frame = pointFrame(knots[index])
        }
    }

    /// The fields edit; everything else belongs to the editor.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if disabledReason == nil, selectedIndex != nil {
            if inputField.frame.insetBy(dx: -2, dy: -3).contains(local) { return inputField }
            if outputField.frame.insetBy(dx: -2, dy: -3).contains(local) { return outputField }
        }
        return self
    }

    // MARK: Content

    /// The point curve the operation renders, on the [0, 1] axes: version 1's Hermite (`PointCurve`), version 2's
    /// natural spline (`NaturalPointCurve`, on 0…255). Nil when the list is not a point curve.
    static func curveFunction(_ knots: [CurveKnot], version: Int) -> ((Double) -> Double)? {
        let scale = Double(CurveKnot.maximum)
        if version >= 2 {
            guard let natural = NaturalPointCurve(knots) else { return nil }
            return { natural($0 * scale) / scale }
        }
        guard let hermite = PointCurve(knots) else { return nil }
        return { hermite($0) }
    }

    /// Shows a curve (from the controller; never emits a change). The selection is kept when it
    /// still names a point.
    func show(knots newKnots: [CurveKnot], channel newChannel: CurveKind, parametric newParametric: ParametricCurveValues,
              version newVersion: Int = 1) {
        let channelChanged = newChannel != channel
        knots = ToneCurveValues.isValid(newKnots) ? newKnots : ToneCurveValues.identityKnots
        channel = newChannel
        parametric = newParametric
        curveVersion = newVersion
        if channelChanged { selectedIndex = nil }
        if let selectedIndex, selectedIndex >= knots.count { self.selectedIndex = nil }
        refresh()
    }

    func setDisabled(reason: String?) {
        disabledReason = reason
        toolTip = reason ?? enabledToolTip
        setAccessibilityEnabled(reason == nil)
        setAccessibilityHelp(reason)
        if reason != nil {
            endInteraction(commit: true)
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
        refresh()
    }

    private func select(_ index: Int?) {
        selectedIndex = index
        refresh()
    }

    /// Redraws and re-publishes the accessibility elements and the two fields.
    private func refresh() {
        while pointViews.count < knots.count {
            let view = CurvePointView()
            view.editor = self
            pointViews.append(view)
            addSubview(view)
        }
        while pointViews.count > knots.count {
            pointViews.removeLast().removeFromSuperview()
        }
        for (index, view) in pointViews.enumerated() {
            view.index = index
            view.isInner = index > 0 && index < knots.count - 1
            view.frame = pointFrame(knots[index])
            view.setAccessibilityIdentifier("develop.curve.point.\(index)")
            view.setAccessibilityLabel("Point \(index + 1) of \(knots.count)")
            view.setAccessibilityValue("input \(knots[index].x), output \(knots[index].y)")
            view.setAccessibilitySelected(index == selectedIndex)
        }
        let enabled = disabledReason == nil && selectedIndex != nil
        for (field, value) in [(inputField, selectedIndex.map { knots[$0].x }), (outputField, selectedIndex.map { knots[$0].y })] {
            field.isEditable = enabled
            field.isSelectable = enabled
            field.textColor = enabled ? .labelColor : .tertiaryLabelColor
            if field.currentEditor() == nil { field.stringValue = value.map(String.init) ?? "\u{2014}" }
            field.setAccessibilityValue(value.map(String.init) ?? "none")
        }
        let list = knots.map { "\($0.x):\($0.y)" }.joined(separator: " ")
        setAccessibilityValue(
            "channel=\(channel.rawValue) points=\(knots.count) selected=\(selectedIndex.map(String.init) ?? "none") knots=\(list)"
        )
        needsLayout = true
        needsDisplay = true
    }

    /// Takes new transient knots and tells the delegate (a drag or a key step).
    private func change(to next: [CurveKnot], timestamp: TimeInterval) {
        guard next != knots, ToneCurveValues.isValid(next) else { return }
        knots = next
        refresh()
        delegate?.curveEditor(self, didChange: next, timestamp: timestamp)
    }

    // MARK: Drawing

    private var curveColor: NSColor {
        switch channel {
        case .master: .labelColor
        case .red: .systemRed
        case .green: .systemGreen
        case .blue: .systemBlue
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let plot = plotRect
        let enabled = disabledReason == nil
        NSColor.underPageBackgroundColor.setFill()
        plot.fill()
        NSColor.separatorColor.setStroke()
        let grid = NSBezierPath()
        for quarter in 1...3 {
            let offset = plot.width * CGFloat(quarter) / 4
            grid.move(to: NSPoint(x: plot.minX + offset, y: plot.minY))
            grid.line(to: NSPoint(x: plot.minX + offset, y: plot.maxY))
            grid.move(to: NSPoint(x: plot.minX, y: plot.minY + offset))
            grid.line(to: NSPoint(x: plot.maxX, y: plot.minY + offset))
        }
        grid.lineWidth = 0.5
        grid.stroke()
        NSBezierPath(rect: plot).stroke()

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: plot).addClip()
        // The identity line.
        let identity = NSBezierPath()
        identity.move(to: NSPoint(x: plot.minX, y: plot.maxY))
        identity.line(to: NSPoint(x: plot.maxX, y: plot.minY))
        identity.lineWidth = 0.5
        NSColor.tertiaryLabelColor.setStroke()
        identity.stroke()

        let curve = Self.curveFunction(knots, version: curveVersion) ?? { $0 }
        let steps = max(2, Int(plot.width.rounded()))
        func path(_ function: (Double) -> Double) -> NSBezierPath {
            let line = NSBezierPath()
            for step in 0...steps {
                let x = Double(step) / Double(steps)
                let y = min(max(function(x), -0.1), 1.1)
                let point = NSPoint(x: plot.minX + CGFloat(x) * plot.width, y: plot.maxY - CGFloat(y) * plot.height)
                if step == 0 { line.move(to: point) } else { line.line(to: point) }
            }
            return line
        }
        if channel == .master {
            // The splits of the parametric curve, and the curve with the parametric curve in front of it.
            NSColor.quaternaryLabelColor.setStroke()
            for split in parametric.splits {
                let guide = NSBezierPath()
                let x = plot.minX + plot.width * CGFloat(split) / 100
                guide.move(to: NSPoint(x: x, y: plot.minY))
                guide.line(to: NSPoint(x: x, y: plot.maxY))
                guide.setLineDash([2, 3], count: 2, phase: 0)
                guide.stroke()
            }
            if !parametric.isRenderIdentity {
                let regions = ParametricCurve(parametric)
                let combined = path { curve(regions($0)) }
                combined.lineWidth = 1
                combined.setLineDash([4, 3], count: 2, phase: 0)
                curveColor.withAlphaComponent(enabled ? 0.6 : 0.3).setStroke()
                combined.stroke()
            }
        }
        let line = path { curve($0) }
        line.lineWidth = 1.5
        curveColor.withAlphaComponent(enabled ? 1 : 0.4).setStroke()
        line.stroke()
        NSGraphicsContext.restoreGraphicsState()

        for (index, knot) in knots.enumerated() {
            let marker = NSBezierPath(ovalIn: pointFrame(knot).insetBy(dx: 2, dy: 2))
            if index == selectedIndex {
                (enabled ? NSColor.controlAccentColor : NSColor.disabledControlTextColor).setFill()
                marker.fill()
            } else {
                NSColor.underPageBackgroundColor.setFill()
                marker.fill()
            }
            curveColor.withAlphaComponent(enabled ? 1 : 0.4).setStroke()
            marker.lineWidth = 1
            marker.stroke()
        }
    }

    override func drawFocusRingMask() {
        plotRect.insetBy(dx: -2, dy: -2).fill()
    }

    override var focusRingMaskBounds: NSRect { plotRect.insetBy(dx: -2, dy: -2) }

    // MARK: Pointer

    override func mouseDown(with event: NSEvent) {
        guard disabledReason == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        guard plotRect.insetBy(dx: -Self.hitRadius, dy: -Self.hitRadius).contains(point) else { return }
        endKeyboardInteractionIfNeeded()
        let position = gridPoint(point)
        if let index = CurveEditing.nearestKnot(toX: position.x, y: position.y, in: knots, radius: hitRadiusUnits) {
            select(index)
            if event.clickCount >= 2 {
                let reset = CurveEditing.resettingToIdentity(index, in: knots)
                if reset != knots { delegate?.curveEditor(self, didCommit: reset, kind: .reset) }
                return
            }
            guard delegate?.curveEditor(self, shouldBegin: .pointer, timestamp: event.timestamp) == true else { return }
            interaction = .pointer
            dragBase = knots
            dragIndex = index
            dragOffset = CGPoint(x: position.x - Double(knots[index].x), y: position.y - Double(knots[index].y))
            return
        }
        // A click on the curve adds a point there (on the curve, so the shape does not jump) and drags it.
        guard let curve = Self.curveFunction(knots, version: curveVersion) else { return }
        let x = Int(position.x.rounded())
        let onCurve = curve(Double(x) / Double(CurveKnot.maximum)) * Double(CurveKnot.maximum)
        guard abs(position.y - onCurve) <= hitRadiusUnits,
              let inserted = CurveEditing.inserting(CurveKnot(x: x, y: Int(onCurve.rounded())), into: knots)
        else {
            select(nil)
            return
        }
        guard delegate?.curveEditor(self, shouldBegin: .pointer, timestamp: event.timestamp) == true else { return }
        interaction = .pointer
        dragBase = inserted.knots
        dragIndex = inserted.index
        dragOffset = CGPoint(x: position.x - Double(x), y: position.y - Double(inserted.knots[inserted.index].y))
        selectedIndex = inserted.index
        change(to: inserted.knots, timestamp: event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        guard interaction == .pointer else { return }
        let point = convert(event.locationInWindow, from: nil)
        let position = gridPoint(point)
        let outside = !plotRect.insetBy(dx: -Self.removeMargin, dy: -Self.removeMargin).contains(point)
        if outside, let removed = CurveEditing.removing(dragIndex, from: dragBase) {
            selectedIndex = nil
            change(to: removed, timestamp: event.timestamp)
            refresh()
            return
        }
        selectedIndex = dragIndex
        let moved = CurveEditing.moving(
            dragIndex, toX: Int((position.x - Double(dragOffset.x)).rounded()), y: Int((position.y - Double(dragOffset.y)).rounded()),
            in: dragBase
        )
        change(to: moved, timestamp: event.timestamp)
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        guard interaction == .pointer else { return }
        endInteraction(commit: true)
    }

    /// Ends the current interaction (mouse-up, key idle, focus loss, photo or workspace switch)
    /// or cancels it (Escape). On a cancel the controller shows the knots the gesture started from.
    func endInteraction(commit: Bool) {
        keyIdleTimer?.invalidate()
        keyIdleTimer = nil
        guard let ending = interaction else { return }
        interaction = nil
        delegate?.curveEditor(self, didEnd: ending, commit: commit)
    }

    private func endKeyboardInteractionIfNeeded() {
        if interaction == .keyboard { endInteraction(commit: true) }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard disabledReason == nil else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let plain = !flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option)
        switch event.keyCode {
        case 53: // Escape
            if interaction != nil { endInteraction(commit: false) } else { select(nil) }
        case 48 where plain: // Tab, Shift+Tab
            endKeyboardInteractionIfNeeded()
            let backward = flags.contains(.shift)
            let next: Int?
            if let selectedIndex {
                let candidate = selectedIndex + (backward ? -1 : 1)
                next = knots.indices.contains(candidate) ? candidate : nil
            } else {
                next = backward ? knots.count - 1 : 0
            }
            if let next {
                select(next)
                NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
                    .announcement: CurveEditing.description(of: next, in: knots), .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ])
            } else {
                select(nil)
                if backward { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
            }
        case 51 where plain, 117 where plain: // Delete, Forward Delete
            endKeyboardInteractionIfNeeded()
            guard let index = selectedIndex, let removed = CurveEditing.removing(index, from: knots) else { return NSSound.beep() }
            selectedIndex = nil
            delegate?.curveEditor(self, didCommit: removed, kind: .delete)
        case 125 where plain, 126 where plain: // ↓, ↑
            // ADR-098 results item 5 (Lightroom Classic): ↑/↓ nudge the selected point's Output by 1 on the
            // 0…255 scale (Shift 5, unverified). ← and → never move a point: Develop's key routing gives them
            // to photo navigation before this view sees them.
            guard let index = selectedIndex else { return NSSound.beep() }
            guard let dy = CurveKeyRule.pointNudge(keyCode: event.keyCode, shift: flags.contains(.shift)) else { return }
            let dx = 0
            if interaction == nil {
                guard delegate?.curveEditor(self, shouldBegin: .keyboard, timestamp: event.timestamp) == true else { return }
                interaction = .keyboard
            }
            guard interaction == .keyboard else { return }
            change(to: CurveEditing.moving(index, toX: knots[index].x + dx, y: knots[index].y + dy, in: knots), timestamp: event.timestamp)
            keyIdleTimer?.invalidate()
            keyIdleTimer = Timer.scheduledTimer(withTimeInterval: Self.keyIdleInterval, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    if self?.interaction == .keyboard { self?.endInteraction(commit: true) }
                }
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { delegate?.curveEditor(self, focusDidChange: true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            if interaction == .keyboard { endInteraction(commit: true) }
            delegate?.curveEditor(self, focusDidChange: false)
        }
        return accepted
    }

    // MARK: Text entry (Input and Output of the selected point)

    func controlTextDidBeginEditing(_ notification: Notification) {
        endInteraction(commit: true)
        editingField = notification.object as? NSTextField
        (notification.userInfo?["NSFieldEditor"] as? NSTextView)?.allowsUndo = false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        window?.undoManager?.removeAllActions()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let field = control as? NSTextField else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // Return commits the typed value and gives the focus back to the editor, so
            // Edit ▸ Undo reaches the photo's history.
            field.validateEditing()
            fieldCommitted(field)
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            editingField = nil
            window?.makeFirstResponder(self)
            refresh()
            return true
        }
        return false
    }

    /// One to three digits, 0…255 after clamping; anything else is nil (the field shows the point's value again).
    static func parse(_ text: String) -> Int? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = CharacterSet(charactersIn: "0123456789")
        guard !body.isEmpty, body.count <= 3, body.unicodeScalars.allSatisfy(digits.contains), let value = Int(body) else { return nil }
        return min(value, CurveKnot.maximum)
    }

    @objc private func fieldCommitted(_ sender: NSTextField) {
        guard editingField === sender else { return }
        editingField = nil
        defer { refresh() }
        guard let index = selectedIndex, let value = Self.parse(sender.stringValue) else { return }
        let knot = knots[index]
        let moved = sender === inputField
            ? CurveEditing.moving(index, toX: value, y: knot.y, in: knots)
            : CurveEditing.moving(index, toX: knot.x, y: value, in: knots)
        if moved != knots { delegate?.curveEditor(self, didCommit: moved, kind: .text) }
    }

    // MARK: Accessibility actions of one point

    fileprivate func accessibilitySelect(_ index: Int) -> Bool {
        guard disabledReason == nil, knots.indices.contains(index) else { return false }
        window?.makeFirstResponder(self)
        select(index)
        return true
    }

    fileprivate func accessibilityDelete(_ index: Int) -> Bool {
        guard disabledReason == nil, let removed = CurveEditing.removing(index, from: knots) else { return false }
        endInteraction(commit: true)
        selectedIndex = nil
        delegate?.curveEditor(self, didCommit: removed, kind: .delete)
        return true
    }

    fileprivate func accessibilityReset(_ index: Int) -> Bool {
        guard disabledReason == nil, knots.indices.contains(index) else { return false }
        endInteraction(commit: true)
        let reset = CurveEditing.resettingToIdentity(index, in: knots)
        if reset != knots { delegate?.curveEditor(self, didCommit: reset, kind: .reset) }
        return true
    }

    fileprivate func accessibilityNudge(_ index: Int, by delta: Int) -> Bool {
        guard disabledReason == nil, knots.indices.contains(index) else { return false }
        endInteraction(commit: true)
        let moved = CurveEditing.moving(index, toX: knots[index].x, y: knots[index].y + delta, in: knots)
        if moved != knots { delegate?.curveEditor(self, didCommit: moved, kind: .text) }
        return true
    }
}

/// One point's accessibility element (its frame follows the knot, so automation can press and
/// drag it); the editor draws the point and handles every event.
@MainActor
final class CurvePointView: NSView {
    weak var editor: CurveEditorView?
    var index = 0
    var isInner = false

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.handle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityPerformPress() -> Bool {
        editor?.accessibilitySelect(index) ?? false
    }

    override func accessibilityPerformIncrement() -> Bool {
        editor?.accessibilityNudge(index, by: 1) ?? false
    }

    override func accessibilityPerformDecrement() -> Bool {
        editor?.accessibilityNudge(index, by: -1) ?? false
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = [
            NSAccessibilityCustomAction(name: "Reset point to the identity line") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.editor?.accessibilityReset(self.index) ?? false
                }
            },
        ]
        if isInner {
            actions.append(NSAccessibilityCustomAction(name: "Delete point") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.editor?.accessibilityDelete(self.index) ?? false
                }
            })
        }
        return actions
    }
}
