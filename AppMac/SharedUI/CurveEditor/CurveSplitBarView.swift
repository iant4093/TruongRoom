import AppKit
import PhotoApplication
import PhotoDomain

@MainActor
protocol CurveSplitBarDelegate: AnyObject {
    /// A pointer drag of a handle or a run of key steps is about to begin (one gesture). False
    /// refuses it.
    func splitBar(_ bar: CurveSplitBarView, shouldBegin interaction: CurveEditorInteraction, on field: ParametricField,
                  timestamp: TimeInterval) -> Bool
    /// The handle asks for a value (1…99, not yet kept apart from its neighbors: the receiver
    /// clamps and shows the result through `show(splits:)`).
    func splitBar(_ bar: CurveSplitBarView, didChange value: Int, of field: ParametricField, timestamp: TimeInterval)
    /// The interaction ended: mouse-up, 500 ms of key idle or focus loss (`commit`), or Escape.
    func splitBar(_ bar: CurveSplitBarView, didEnd interaction: CurveEditorInteraction, on field: ParametricField, commit: Bool)
    /// Double-click on a handle, or its accessibility action: back to 25, 50 or 75.
    func splitBar(_ bar: CurveSplitBarView, didRequestResetOf field: ParametricField)
    func splitBar(_ bar: CurveSplitBarView, focusDidChange focused: Bool)
}

/// The three split handles of the parametric curve, under the curve editor's plot and aligned
/// with it (S11; S10–S15 brief section 7): Shadow Split, Midtone Split, Highlight Split, each
/// 1…99 (default 25 / 50 / 75). The controller keeps two splits at least 5 apart.
///
/// - Pointer: drag a handle; double-click resets it. One drag is one gesture.
/// - Keyboard (focused): Tab and Shift+Tab step through the handles (past the last or first one
///   the focus moves on); ↑/↓ move the selected handle right/left by 5 (Shift: 1); ←/→ change the
///   photo (ADR-098 item 5; unverified for the split bar); consecutive steps form
///   one gesture that ends 500 ms after the last key; Escape restores the value it started from.
/// - Accessibility: each handle is a slider element `develop.curve.split.shadow`, `….midtone`,
///   `….highlight` with its value ("25"), increment and decrement, and a Reset action.
@MainActor
final class CurveSplitBarView: NSView {
    static let barHeight: CGFloat = 22
    static let keyIdleInterval: TimeInterval = 0.5

    weak var delegate: CurveSplitBarDelegate?

    private(set) var splits = ParametricCurveValues.defaultSplits
    private(set) var selectedIndex: Int?
    private(set) var interaction: CurveEditorInteraction?
    private(set) var disabledReason: String?
    var enabledToolTip: String? {
        didSet { if disabledReason == nil { toolTip = enabledToolTip } }
    }

    private var activeIndex = 0
    private var keyIdleTimer: Timer?
    private let handleViews: [CurveSplitHandleView]

    init() {
        handleViews = ParametricField.splits.map { CurveSplitHandleView(field: $0) }
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.barHeight))
        for view in handleViews {
            view.bar = self
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Parametric curve splits")
        setAccessibilityIdentifier("develop.curve.splits")
        focusRingType = .exterior
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.barHeight) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { disabledReason == nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry (the track spans the curve editor's plot)

    var trackRect: NSRect {
        let side = max(64, min(CurveEditorView.plotSide, bounds.width - 24))
        return NSRect(x: (bounds.width - side) / 2, y: 4, width: side, height: 3)
    }

    private func x(for value: Int) -> CGFloat {
        trackRect.minX + trackRect.width * CGFloat(value) / 100
    }

    private func handleFrame(_ index: Int) -> NSRect {
        NSRect(x: x(for: splits[index]) - 6, y: trackRect.maxY, width: 12, height: 12)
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
        for (index, view) in handleViews.enumerated() { view.frame = handleFrame(index) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    // MARK: Content

    /// Shows the three splits (from the controller; never emits a change).
    func show(splits newSplits: [Int]) {
        guard ParametricCurveValues.areValidSplits(newSplits) else { return }
        splits = newSplits
        refresh()
    }

    func setDisabled(reason: String?) {
        disabledReason = reason
        toolTip = reason ?? enabledToolTip
        setAccessibilityEnabled(reason == nil)
        setAccessibilityHelp(reason)
        for view in handleViews { view.setAccessibilityEnabled(reason == nil) }
        if reason != nil {
            endInteraction(commit: true)
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
        refresh()
    }

    private func refresh() {
        for (index, view) in handleViews.enumerated() {
            view.frame = handleFrame(index)
            view.setAccessibilityValue("\(splits[index])")
            view.setAccessibilitySelected(index == selectedIndex)
        }
        setAccessibilityValue("splits=\(splits.map(String.init).joined(separator: ",")) selected=\(selectedIndex.map(String.init) ?? "none")")
        needsLayout = true
        needsDisplay = true
    }

    private func request(_ value: Int, of index: Int, timestamp: TimeInterval) {
        let clamped = min(max(value, ParametricCurveValues.minimumSplit), ParametricCurveValues.maximumSplit)
        delegate?.splitBar(self, didChange: clamped, of: ParametricField.splits[index], timestamp: timestamp)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let enabled = disabledReason == nil
        let track = NSBezierPath(roundedRect: trackRect, xRadius: 1.5, yRadius: 1.5)
        (enabled ? NSColor.tertiaryLabelColor : NSColor.quaternaryLabelColor).setFill()
        track.fill()
        for index in splits.indices {
            let frame = handleFrame(index)
            let triangle = NSBezierPath()
            triangle.move(to: NSPoint(x: frame.midX, y: frame.minY))
            triangle.line(to: NSPoint(x: frame.maxX - 1, y: frame.maxY - 2))
            triangle.line(to: NSPoint(x: frame.minX + 1, y: frame.maxY - 2))
            triangle.close()
            if !enabled {
                NSColor.disabledControlTextColor.setFill()
            } else if index == selectedIndex {
                NSColor.controlAccentColor.setFill()
            } else {
                NSColor.secondaryLabelColor.setFill()
            }
            triangle.fill()
        }
    }

    override func drawFocusRingMask() {
        bounds.insetBy(dx: 2, dy: 1).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    // MARK: Pointer

    private func nearestHandle(to point: NSPoint) -> Int? {
        var best: Int?
        var bestDistance = CGFloat(10)
        for index in splits.indices {
            let distance = abs(x(for: splits[index]) - point.x)
            if distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    override func mouseDown(with event: NSEvent) {
        guard disabledReason == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        endKeyboardInteractionIfNeeded()
        guard let index = nearestHandle(to: point) else { return }
        selectedIndex = index
        refresh()
        if event.clickCount >= 2 {
            delegate?.splitBar(self, didRequestResetOf: ParametricField.splits[index])
            return
        }
        guard delegate?.splitBar(self, shouldBegin: .pointer, on: ParametricField.splits[index], timestamp: event.timestamp) == true else { return }
        interaction = .pointer
        activeIndex = index
    }

    override func mouseDragged(with event: NSEvent) {
        guard interaction == .pointer else { return }
        let point = convert(event.locationInWindow, from: nil)
        let value = Int((Double(point.x - trackRect.minX) / Double(trackRect.width) * 100).rounded())
        request(value, of: activeIndex, timestamp: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        guard interaction == .pointer else { return }
        endInteraction(commit: true)
    }

    /// Ends the current interaction (mouse-up, key idle, focus loss, photo or workspace switch)
    /// or cancels it (Escape).
    func endInteraction(commit: Bool) {
        keyIdleTimer?.invalidate()
        keyIdleTimer = nil
        guard let ending = interaction else { return }
        interaction = nil
        delegate?.splitBar(self, didEnd: ending, on: ParametricField.splits[activeIndex], commit: commit)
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
            if interaction != nil { endInteraction(commit: false) } else { selectedIndex = nil; refresh() }
        case 48 where plain: // Tab, Shift+Tab
            endKeyboardInteractionIfNeeded()
            let backward = flags.contains(.shift)
            let next: Int?
            if let selectedIndex {
                let candidate = selectedIndex + (backward ? -1 : 1)
                next = splits.indices.contains(candidate) ? candidate : nil
            } else {
                next = backward ? splits.count - 1 : 0
            }
            selectedIndex = next
            refresh()
            if next == nil {
                if backward { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
            }
        case 125 where plain, 126 where plain: // ↓, ↑
            // ADR-098 results item 5: ←/→ change the photo (Develop's key routing takes them first); ↑ moves the
            // selected split right and ↓ left (no Lightroom keyboard path was observed; unverified).
            guard let index = selectedIndex else { return NSSound.beep() }
            guard let direction = CurveKeyRule.splitDirection(keyCode: event.keyCode) else { return }
            let step = flags.contains(.shift) ? ParametricCurveValues.fineStep : ParametricCurveValues.keyboardStep
            if interaction == nil {
                guard delegate?.splitBar(self, shouldBegin: .keyboard, on: ParametricField.splits[index], timestamp: event.timestamp) == true
                else { return }
                interaction = .keyboard
                activeIndex = index
            }
            guard interaction == .keyboard, activeIndex == index else { return }
            request(splits[index] + direction * step, of: index, timestamp: event.timestamp)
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
        if accepted { delegate?.splitBar(self, focusDidChange: true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            if interaction == .keyboard { endInteraction(commit: true) }
            delegate?.splitBar(self, focusDidChange: false)
        }
        return accepted
    }

    // MARK: Accessibility actions of one handle

    /// One step of 5 as its own gesture (increment or decrement).
    fileprivate func accessibilityStep(_ field: ParametricField, by delta: Int) -> Bool {
        guard disabledReason == nil, let index = field.splitIndex else { return false }
        endInteraction(commit: true)
        guard delegate?.splitBar(self, shouldBegin: .keyboard, on: field, timestamp: ProcessInfo.processInfo.systemUptime) == true else { return false }
        interaction = .keyboard
        activeIndex = index
        request(splits[index] + delta, of: index, timestamp: ProcessInfo.processInfo.systemUptime)
        endInteraction(commit: true)
        return true
    }

    fileprivate func accessibilityReset(_ field: ParametricField) -> Bool {
        guard disabledReason == nil else { return false }
        endInteraction(commit: true)
        delegate?.splitBar(self, didRequestResetOf: field)
        return true
    }
}

/// One split handle's accessibility element (its frame follows the value, so automation can
/// drag it); the bar draws the handle and handles every event.
@MainActor
final class CurveSplitHandleView: NSView {
    let field: ParametricField
    weak var bar: CurveSplitBarView?

    init(field: ParametricField) {
        self.field = field
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(field.label)
        setAccessibilityIdentifier("develop.\(field.controlID)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityPerformIncrement() -> Bool {
        bar?.accessibilityStep(field, by: ParametricCurveValues.keyboardStep) ?? false
    }

    override func accessibilityPerformDecrement() -> Bool {
        bar?.accessibilityStep(field, by: -ParametricCurveValues.keyboardStep) ?? false
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(name: "Reset \(field.label)") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.bar?.accessibilityReset(self.field) ?? false
                }
            },
        ]
    }

    override func accessibilityMinValue() -> Any? { "\(ParametricCurveValues.minimumSplit)" }
    override func accessibilityMaxValue() -> Any? { "\(ParametricCurveValues.maximumSplit)" }
}
