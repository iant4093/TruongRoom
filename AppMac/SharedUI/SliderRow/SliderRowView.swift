import AppKit
import PhotoApplication
import PhotoDomain

/// S08: a non-linear track (Temperature: linear in mired). `position` maps a value to 0…1 along
/// the track, `value` maps back (and clamps), `step` is one arrow key from a value (`direction`
/// ±1, `fine` with Shift). A row without a mapping keeps the linear S04 code path unchanged.
struct SliderValueMapping: Sendable {
    let position: @Sendable (Int) -> Double
    let value: @Sendable (Double) -> Int
    let step: @Sendable (_ value: Int, _ direction: Int, _ fine: Bool) -> Int
}

/// S08: one stop of a colored track (sRGB components).
struct SliderTrackColor: Sendable, Hashable {
    let red: Double
    let green: Double
    let blue: Double
}

/// Configuration of one slider row (integer units: Exposure uses hundredths of an EV).
struct SliderRowConfiguration: Sendable {
    let controlID: String
    let label: String
    let minimum: Int
    let maximum: Int
    let defaultValue: Int
    /// The key step (Exposure 0.1 EV) and, for a row whose arrows step it (`SliderKeyStyle
    /// .arrowsWhenFocused`), the Shift+arrow fine step (ADR-039: 0.1 and 0.01 EV).
    let step: Int
    let fineStep: Int
    let unit: String
    let format: @Sendable (Int) -> String
    let parse: @Sendable (String) -> Int?
    /// False for a row with no Option diagnostic (S09: Contrast): the row then offers no
    /// "Show Adjustment Preview" menu item or accessibility action (document 28: never invent one).
    var hasDiagnostic = true
    /// S08: a non-linear track (nil: linear, the S04 path).
    var mapping: SliderValueMapping?
    /// S08: a colored track, left to right (nil: the plain track). ADR-046 item 2 (U-6).
    var trackColors: [SliderTrackColor]?
    /// Shift+`+`/`-` on a selected row (`SliderKeyStyle.plusMinusWhenSelected`, ADR-085). nil: the
    /// row declares none and Shift steps by `step`. Exposure: 0.33 EV, Lightroom Classic's larger
    /// increment (observed, ADR-098 results item 1; `SliderKeySteps` has every row's). A mapped row (Temperature)
    /// takes `largeStep / step` of its own normal steps.
    var largeStep: Int? = nil
    /// S10: the full name of a row whose visible label is short ("Orange" in the Saturation tab
    /// is "Orange Saturation"): used for accessibility labels and the Reset items. Nil: the label.
    var fullLabel: String?
    /// S12: the value is an angle (a color grading hue): an arrow-key or accessibility step past
    /// one end continues from the other (359 + 5 is 4). A drag still stops at the ends of the track.
    var wraps = false

    /// `value` moved by `delta` key steps' worth: wrapped onto the range for a wrapping row, else
    /// unchanged (the row clamps it).
    func stepped(_ value: Int, by delta: Int) -> Int {
        guard wraps else { return value + delta }
        let period = maximum - minimum + 1
        return ((value + delta - minimum) % period + period) % period + minimum
    }

    /// The name used for accessibility and the Reset items.
    var name: String { fullLabel ?? label }

    /// "+0.37 EV", or just "+24" for a unit-less row (the accessibility value).
    func valueText(_ value: Int) -> String {
        unit.isEmpty ? format(value) : "\(format(value)) \(unit)"
    }

    static let exposure = SliderRowConfiguration(
        controlID: "exposure", label: "Exposure", minimum: -500, maximum: 500, defaultValue: 0, step: 10, fineStep: 1,
        unit: "EV",
        format: { value in
            let magnitude = abs(value)
            let fraction = magnitude % 100
            let body = "\(magnitude / 100).\(fraction < 10 ? "0" : "")\(fraction)"
            return value > 0 ? "+" + body : (value < 0 ? "-" + body : body)
        },
        parse: { text in SliderRowConfiguration.parseHundredths(text) },
        largeStep: SliderKeySteps.exposureLargeStepHundredths
    )

    /// `[-+]d(.dd)` with an optional unit; clamps later. nil for anything else.
    static func parseHundredths(_ text: String) -> Int? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.lowercased().hasSuffix("ev") { body = String(body.dropLast(2)).trimmingCharacters(in: .whitespaces) }
        body = body.replacingOccurrences(of: "\u{2212}", with: "-")
        var negative = false
        if let first = body.first, first == "+" || first == "-" {
            negative = first == "-"
            body.removeFirst()
        }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2, whole.count <= 3, whole.allSatisfy(\.isNumber) else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard !(whole.isEmpty && fraction.isEmpty), fraction.count <= 2, fraction.allSatisfy(\.isNumber),
              !(parts.count == 2 && fraction.isEmpty) else { return nil }
        var hundredths = (Int(whole) ?? 0) * 100 + (Int(fraction) ?? 0) * (fraction.count == 1 ? 10 : 1)
        if negative { hundredths = -hundredths }
        return hundredths
    }
}

/// How a slider interaction was started.
enum SliderInteraction: Equatable {
    case pointer
    case keyboard
}

/// Which keys step a row.
enum SliderKeyStyle: Sendable {
    /// The row that has keyboard focus: ←/↓ and →/↑ step, Shift steps finely (ADR-039 item 3).
    /// The default, and the Export quality row's style.
    case arrowsWhenFocused
    /// Lightroom Classic's rule (ADR-085, Develop): the row last clicked, dragged or focused is the
    /// *selected* row. `+`/`=` and `-` step it, with Shift by its large step, whichever view has
    /// keyboard focus (its host routes the keys with `stepByKey`). The arrows are never the row's: ↑/↓ do nothing to
    /// it and ←/→ change the photo (ADR-098 results item 1, Lightroom Classic observed; ``SliderKeyRule``).
    case plusMinusWhenSelected
}

@MainActor
protocol SliderRowDelegate: AnyObject {
    /// A pointer drag or a run of key steps begins (one gesture).
    func sliderRow(_ row: SliderRowView, didBegin interaction: SliderInteraction, optionHeld: Bool, timestamp: TimeInterval)
    /// The transient value changed (drag or key step).
    func sliderRow(_ row: SliderRowView, didChange value: Int, timestamp: TimeInterval)
    /// The interaction ended: mouse-up, 500 ms of key idle or focus loss (`commit`), or
    /// Escape (`commit == false`: restore the value it started from).
    func sliderRow(_ row: SliderRowView, didEnd interaction: SliderInteraction, commit: Bool)
    /// Option was pressed or released during an interaction or while the row has focus.
    func sliderRow(_ row: SliderRowView, optionDidChange held: Bool, duringInteraction: Bool)
    /// A typed value was committed (one gesture).
    func sliderRow(_ row: SliderRowView, didEnterValue value: Int)
    /// Double-click on the label or thumb, the context menu, or the accessibility action.
    func sliderRowDidRequestReset(_ row: SliderRowView)
    /// The accessible "Show adjustment preview" action toggled.
    func sliderRowDidToggleDiagnostic(_ row: SliderRowView)
    func sliderRow(_ row: SliderRowView, focusDidChange focused: Bool)
    /// Escape while no interaction runs (exits an explicit diagnostic toggle).
    func sliderRowDidPressEscape(_ row: SliderRowView)
    /// A `.plusMinusWhenSelected` row was clicked, dragged or focused and is now selected (ADR-085).
    func sliderRowDidSelect(_ row: SliderRowView)
}

extension SliderRowDelegate {
    /// Hosts whose rows are stepped by the arrows have no selection to keep.
    func sliderRowDidSelect(_ row: SliderRowView) {}
}

/// The project-owned slider row (document 33 R-11; S04 brief section 5): an AppKit NSView
/// that handles mouse, `flagsChanged`, keyboard and accessibility, hosted in SwiftUI.
///
/// - Layout: a row ≥ 30 pt with the label, a track and thumb with a default marker, and an
///   editable value in monospaced digits.
/// - Pointer: a drag changes the value by Δx · range / trackWidth; Shift gives 1/10 of the
///   delta. A modifier change mid-drag rebases the delta, so the thumb never jumps.
/// - Reset: double-click the label or the thumb, or the context menu's "Reset Exposure".
///   A single click on the value edits it.
/// - Keyboard, `keyStyle == .arrowsWhenFocused` (the default; a focused row): ←/↓ and →/↑ step;
///   Shift steps finely; Option adds the diagnostic.
/// - Keyboard, `keyStyle == .plusMinusWhenSelected` (Develop, ADR-085): the row last clicked,
///   dragged or focused is selected (a quiet outline; `isSelected`). `+`/`=` and `-` step it, Shift
///   by the large step, Option adds the diagnostic. The arrows are not the row's (ADR-098 item 1: ↑/↓ do
///   nothing to a slider in Lightroom Classic; ←/→ change the photo).
/// - Either way consecutive key steps form one gesture that ends 500 ms after the last key;
///   Escape restores the value the gesture started from.
/// - Modifiers come from `flagsChanged` on the row plus a window monitor during a drag,
///   never from keyDown/keyUp alone (document 28).
@MainActor
final class SliderRowView: NSView, NSTextFieldDelegate {
    static let rowHeight: CGFloat = 30
    static let keyIdleInterval: TimeInterval = 0.5

    let configuration: SliderRowConfiguration
    weak var delegate: SliderRowDelegate?

    private let labelField = NSTextField(labelWithString: "")
    let valueField = NSTextField(string: "")
    private let thumbView = SliderThumbView()
    private(set) var value: Int
    private(set) var interaction: SliderInteraction?
    private var anchorX: CGFloat = 0
    private var anchorValue: Double = 0
    private var dragValue: Double = 0
    private var fine = false
    private var optionHeld = false
    private var lastDragX: CGFloat = 0
    private var flagsMonitor: Any?
    private var keyIdleTimer: Timer?
    private var editingStartValue: Int?
    /// Which keys step this row. Set once by the host, before the row is shown.
    var keyStyle = SliderKeyStyle.arrowsWhenFocused {
        didSet { if keyStyle != .plusMinusWhenSelected { setSelected(false) } }
    }
    /// The selected row of its panel (`.plusMinusWhenSelected` only): the one `+` and `-` step.
    private(set) var isSelected = false
    /// Why the row is disabled (tooltip and accessibility help), nil when enabled.
    private(set) var disabledReason: String?
    /// S09: the control is not implemented in this build (`setUnavailable`). The row then shows
    /// no thumb and "—" instead of a value, and nothing re-enables it: it must never look like a
    /// working slider.
    private(set) var isUnavailable = false
    /// The tooltip while enabled (set here in AppKit: a SwiftUI `.help` wrapper around the
    /// hosted row is not used, so nothing sits between the pointer and the row).
    var enabledToolTip: String? {
        didSet { if disabledReason == nil { toolTip = enabledToolTip } }
    }
    /// The accessibility help while enabled (ADR-130: Dehaze names its approximation here); a
    /// disabled row's help is its reason, and re-enabling restores this (nil: no help).
    var enabledAccessibilityHelp: String? {
        didSet { if disabledReason == nil { setAccessibilityHelp(enabledAccessibilityHelp) } }
    }
    /// S08: the default marker's value when it depends on the photo (Temperature and Tint: the
    /// As-Shot values); nil: the configuration's default.
    var defaultValueOverride: Int? {
        didSet { needsDisplay = true }
    }
    var effectiveDefaultValue: Int { defaultValueOverride ?? configuration.defaultValue }
    /// S08: false while the row has no meaningful value for the photo (white balance before the
    /// inspection, or on a file whose decoder has no kelvin white balance): "—" instead of a
    /// number, no thumb, no marker. Reversible, unlike `isUnavailable`.
    private(set) var showsValue = true
    /// S08: pointer drag position bookkeeping for a mapped track.
    private var anchorPosition: Double = 0

    init(configuration: SliderRowConfiguration) {
        self.configuration = configuration
        value = configuration.defaultValue
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: Self.rowHeight))
        labelField.stringValue = configuration.label
        labelField.font = .systemFont(ofSize: 12)
        labelField.textColor = .labelColor
        labelField.setAccessibilityIdentifier("develop.\(configuration.controlID).label")
        labelField.setAccessibilityLabel("\(configuration.name) label (double-click to reset)")
        valueField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        valueField.alignment = .right
        valueField.isBordered = false
        valueField.drawsBackground = false
        valueField.isEditable = true
        valueField.isSelectable = true
        valueField.focusRingType = .none
        valueField.delegate = self
        valueField.target = self
        valueField.action = #selector(valueFieldCommitted(_:))
        valueField.setAccessibilityIdentifier("develop.\(configuration.controlID).value")
        valueField.setAccessibilityLabel("\(configuration.name) value")
        (valueField.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        thumbView.setAccessibilityElement(true)
        thumbView.setAccessibilityRole(.handle)
        thumbView.setAccessibilityIdentifier("develop.\(configuration.controlID).thumb")
        thumbView.setAccessibilityLabel("\(configuration.name) slider thumb")
        addSubview(labelField)
        addSubview(thumbView)
        addSubview(valueField)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(configuration.name)
        setAccessibilityIdentifier("develop.\(configuration.controlID)")
        focusRingType = .exterior
        menu = makeContextMenu()
        updateValueDisplay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.rowHeight) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { disabledReason == nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    private var labelRect: NSRect { NSRect(x: 12, y: 0, width: 72, height: bounds.height) }
    private var valueRect: NSRect { NSRect(x: bounds.width - 12 - 56, y: (bounds.height - 18) / 2, width: 56, height: 18) }
    var trackRect: NSRect {
        let minX = labelRect.maxX + 8
        let maxX = valueRect.minX - 10
        return NSRect(x: minX, y: bounds.midY - 1.5, width: max(20, maxX - minX), height: 3)
    }
    private func x(for value: Double) -> CGFloat {
        if let mapping = configuration.mapping {
            return trackRect.minX + CGFloat(mapping.position(Int(value.rounded()))) * trackRect.width
        }
        let span = Double(configuration.maximum - configuration.minimum)
        return trackRect.minX + CGFloat((value - Double(configuration.minimum)) / span) * trackRect.width
    }

    /// S08: the track position (0…1) under a point.
    private func position(atX x: CGFloat) -> Double {
        min(max(Double((x - trackRect.minX) / trackRect.width), 0), 1)
    }
    private var thumbRect: NSRect {
        let center = x(for: Double(value))
        return NSRect(x: center - 6, y: bounds.midY - 6, width: 12, height: 12)
    }

    override func layout() {
        super.layout()
        placeSubviews()
    }

    /// Subview frames follow the bounds and the value directly (not only in a layout pass), so
    /// the thumb's accessibility frame is always where the thumb is drawn.
    private func placeSubviews() {
        labelField.frame = labelRect.insetBy(dx: 0, dy: (bounds.height - 16) / 2)
        valueField.frame = valueRect
        thumbView.frame = thumbRect
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeSubviews()
    }

    override func draw(_ dirtyRect: NSRect) {
        let enabled = disabledReason == nil
        if isSelected {
            // The selected row: a hairline in the focus colour where the focus ring's mask lies.
            // Quiet on purpose, and nothing moves. A row that also has keyboard focus shows the
            // system focus ring around it as before.
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.5, dy: 2.5), xRadius: 4, yRadius: 4)
            outline.lineWidth = 1
            NSColor.keyboardFocusIndicatorColor.withAlphaComponent(enabled ? 0.55 : 0.25).setStroke()
            outline.stroke()
        }
        let track = NSBezierPath(roundedRect: trackRect, xRadius: 1.5, yRadius: 1.5)
        if let colors = configuration.trackColors, colors.count >= 2, !isUnavailable,
           let gradient = NSGradient(colors: colors.map { NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: enabled ? 0.9 : 0.35) }) {
            // S08 (U-6): Temperature blue → yellow, Tint green → magenta.
            gradient.draw(in: track, angle: 0)
        } else {
            (enabled ? NSColor.tertiaryLabelColor : NSColor.quaternaryLabelColor).setFill()
            track.fill()
        }
        // An unavailable control has a bare, dimmed track: no default marker and no thumb.
        if isUnavailable || !showsValue { return }
        // Default marker (0; S08: the photo's As-Shot value for white balance).
        let marker = NSRect(x: x(for: Double(effectiveDefaultValue)) - 0.5, y: trackRect.minY - 4, width: 1, height: trackRect.height + 8)
        NSColor.secondaryLabelColor.setFill()
        marker.fill()
        let thumb = NSBezierPath(ovalIn: thumbRect)
        (enabled ? NSColor.controlAccentColor : NSColor.disabledControlTextColor).setFill()
        thumb.fill()
    }

    override func drawFocusRingMask() {
        bounds.insetBy(dx: 2, dy: 2).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    /// Label, track and thumb belong to the row (reset and drag); the value field edits.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if valueRect.insetBy(dx: -2, dy: -4).contains(local), disabledReason == nil { return valueField }
        return self
    }

    // MARK: Selection (ADR-085)

    /// Sets the selected state (the host keeps one selected row per panel). Never notifies.
    func setSelected(_ selected: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        setAccessibilitySelected(selected)
        needsDisplay = true
    }

    /// A click, a drag, keyboard focus or editing the value selects a `.plusMinusWhenSelected` row.
    private func selectByTouch() {
        guard keyStyle == .plusMinusWhenSelected, disabledReason == nil else { return }
        setSelected(true)
        delegate?.sliderRowDidSelect(self)
    }

    // MARK: Value

    /// Sets the displayed value (from the controller; never emits a change).
    func setValue(_ newValue: Int) {
        value = min(max(newValue, configuration.minimum), configuration.maximum)
        updateValueDisplay()
    }

    func setDisabled(reason: String?) {
        // An unavailable control stays unavailable whatever the photo's or the save state is.
        guard !isUnavailable else { return }
        disabledReason = reason
        valueField.isEditable = reason == nil
        toolTip = reason ?? enabledToolTip
        setAccessibilityEnabled(reason == nil)
        setAccessibilityHelp(reason ?? enabledAccessibilityHelp)
        if reason != nil { endInteraction(commit: true) }
        needsDisplay = true
    }

    /// S08: disabled for the current photo with no meaningful value ("—", no thumb) while
    /// `showsValue` is false; `setValueShown(true)` restores the number. Never permanent.
    func setValueShown(_ shown: Bool) {
        guard shown != showsValue else { return }
        showsValue = shown
        thumbView.setAccessibilityElement(shown && !isUnavailable)
        updateValueDisplay()
        needsDisplay = true
    }

    /// S09: marks the control as not implemented in this build, permanently for this row. The
    /// reason is the tooltip and the accessibility help; the accessibility value is "unavailable".
    func setUnavailable(reason: String) {
        endInteraction(commit: true)
        isUnavailable = true
        disabledReason = reason
        value = configuration.defaultValue
        valueField.isEditable = false
        valueField.isSelectable = false
        valueField.textColor = .tertiaryLabelColor
        labelField.textColor = .tertiaryLabelColor
        thumbView.setAccessibilityElement(false)
        toolTip = reason
        setAccessibilityEnabled(false)
        setAccessibilityHelp(reason)
        menu = nil
        updateValueDisplay()
    }

    private func updateValueDisplay() {
        if isUnavailable || !showsValue {
            valueField.stringValue = "\u{2014}"
            setAccessibilityValue("unavailable")
            valueField.setAccessibilityValue("unavailable")
            needsDisplay = true
            return
        }
        let text = configuration.format(value)
        if window?.firstResponder !== valueField.currentEditor() || valueField.currentEditor() == nil {
            valueField.stringValue = text
        }
        setAccessibilityValue(configuration.valueText(value))
        valueField.setAccessibilityValue(configuration.valueText(value))
        thumbView.frame = thumbRect
        needsLayout = true
        needsDisplay = true
    }

    private func change(to newValue: Int, timestamp: TimeInterval) {
        let clamped = min(max(newValue, configuration.minimum), configuration.maximum)
        guard clamped != value else { return }
        value = clamped
        updateValueDisplay()
        delegate?.sliderRow(self, didChange: clamped, timestamp: timestamp)
    }

    // MARK: Pointer

    override func mouseDown(with event: NSEvent) {
        guard disabledReason == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        selectByTouch()
        if labelRect.contains(point) {
            if event.clickCount >= 2 { delegate?.sliderRowDidRequestReset(self) }
            return
        }
        let onThumb = thumbRect.insetBy(dx: -4, dy: -6).contains(point)
        if onThumb, event.clickCount >= 2 {
            endInteraction(commit: true)
            delegate?.sliderRowDidRequestReset(self)
            return
        }
        guard trackRect.insetBy(dx: -8, dy: -12).contains(point) || onThumb else { return }
        endKeyboardInteractionIfNeeded()
        optionHeld = event.modifierFlags.contains(.option)
        fine = event.modifierFlags.contains(.shift)
        interaction = .pointer
        delegate?.sliderRow(self, didBegin: .pointer, optionHeld: optionHeld, timestamp: event.timestamp)
        if !onThumb {
            // A click on the track moves the thumb there, then drags relatively.
            if let mapping = configuration.mapping {
                change(to: mapping.value(position(atX: point.x)), timestamp: event.timestamp)
            } else {
                let span = Double(configuration.maximum - configuration.minimum)
                let target = Double(configuration.minimum) + Double((point.x - trackRect.minX) / trackRect.width) * span
                change(to: Int(target.rounded()), timestamp: event.timestamp)
            }
        }
        anchorX = point.x
        lastDragX = point.x
        anchorValue = Double(value)
        dragValue = anchorValue
        anchorPosition = configuration.mapping?.position(value) ?? 0
        installFlagsMonitor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard interaction == .pointer else { return }
        let point = convert(event.locationInWindow, from: nil)
        lastDragX = point.x
        applyModifierFlags(event.modifierFlags, timestamp: event.timestamp)
        if let mapping = configuration.mapping {
            // S08: ΔP = Δx / track width (Shift: a tenth), then the mapped value (operator sheet 1.2).
            let delta = Double((point.x - anchorX) / trackRect.width) * (fine ? 0.1 : 1)
            change(to: mapping.value(min(max(anchorPosition + delta, 0), 1)), timestamp: event.timestamp)
            return
        }
        let span = Double(configuration.maximum - configuration.minimum)
        let delta = Double(point.x - anchorX) * span / Double(trackRect.width) * (fine ? 0.1 : 1)
        dragValue = anchorValue + delta
        change(to: Int(dragValue.rounded()), timestamp: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        guard interaction == .pointer else { return }
        endInteraction(commit: true)
    }

    /// A modifier change mid-drag rebases the drag: the delta restarts from the current
    /// pointer position and value, so the thumb never jumps (document 28).
    private func applyModifierFlags(_ flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        let newFine = flags.contains(.shift)
        let newOption = flags.contains(.option)
        if newFine != fine {
            fine = newFine
            anchorX = lastDragX
            anchorValue = Double(value)
            dragValue = anchorValue
            anchorPosition = configuration.mapping?.position(value) ?? 0
        }
        if newOption != optionHeld {
            optionHeld = newOption
            delegate?.sliderRow(self, optionDidChange: newOption, duringInteraction: interaction != nil)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if interaction != nil || window?.firstResponder === self {
            applyModifierFlags(event.modifierFlags, timestamp: event.timestamp)
        } else {
            super.flagsChanged(with: event)
        }
    }

    private func installFlagsMonitor() {
        removeFlagsMonitor()
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                // A drag, or key steps routed to a selected row that does not have keyboard focus.
                if let self, self.interaction != nil, self.window?.firstResponder !== self {
                    self.applyModifierFlags(event.modifierFlags, timestamp: event.timestamp)
                }
            }
            return event
        }
    }

    private func removeFlagsMonitor() {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
    }

    /// Ends the current interaction (mouse-up, key idle, focus loss, photo or workspace
    /// switch) or cancels it (Escape).
    func endInteraction(commit: Bool) {
        keyIdleTimer?.invalidate()
        keyIdleTimer = nil
        removeFlagsMonitor()
        guard let ending = interaction else { return }
        interaction = nil
        delegate?.sliderRow(self, didEnd: ending, commit: commit)
        if optionHeld, !commit {
            optionHeld = false
        }
    }

    private func endKeyboardInteractionIfNeeded() {
        if interaction == .keyboard { endInteraction(commit: true) }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard disabledReason == nil else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53 { // Escape
            if interaction != nil {
                endInteraction(commit: false)
            } else {
                delegate?.sliderRowDidPressEscape(self)
            }
            return
        }
        switch keyStyle {
        case .arrowsWhenFocused:
            // ←, ↓, →, ↑
            guard [123, 125, 124, 126].contains(event.keyCode), !flags.contains(.command), !flags.contains(.control) else {
                return super.keyDown(with: event)
            }
            let direction = (event.keyCode == 124 || event.keyCode == 126) ? 1 : -1
            step(direction: direction, size: flags.contains(.shift) ? .fine : .normal, event: event)
        case .plusMinusWhenSelected:
            // Reached only when the host's key router did not take the key first.
            guard isSelected, stepByKey(event) else { return super.keyDown(with: event) }
        }
    }

    /// The step a key-down asks of a `.plusMinusWhenSelected` row: `+` or `=` up, `-` down, with Shift
    /// the large step. `base` is the key's character on the current layout without any modifier
    /// (`NSEvent.characters(byApplyingModifiers: [])`), so `=` and Shift+`=` are the same key, and
    /// a layout with its own `+` key works without Shift. Never with ⌘ (⌘= and ⌘− are View ▸ Zoom;
    /// ⌘↑/⌘↓ change the flag) or ⌃. Option does not matter here (it adds the diagnostic).
    /// ADR-098 results item 1 (Lightroom Classic, observed; replaces the keymap pass's §10 Q1 default): ↑ and ↓
    /// never step the row, and ← and → change the photo (ADR-085.1). The rule is ``SliderKeyRule``.
    nonisolated static func keyStep(base: String?, keyCode: UInt16 = 0, shift: Bool, command: Bool, control: Bool)
        -> (direction: Int, large: Bool)? {
        SliderKeyRule.step(base: base, keyCode: keyCode, shift: shift, command: command, control: control)
    }

    /// Steps a `.plusMinusWhenSelected` row for `+`/`=` or `-` (ADR-085). Returns false, and does
    /// nothing, for any other key, another key style or a disabled row. The row need not have
    /// keyboard focus: its host calls this for the selected row. The steps run through the same
    /// keyboard gesture as arrow steps do (one gesture until 500 ms after the last key).
    @discardableResult
    func stepByKey(_ event: NSEvent) -> Bool {
        guard keyStyle == .plusMinusWhenSelected, disabledReason == nil, event.type == .keyDown else { return false }
        let flags = event.modifierFlags
        guard let key = Self.keyStep(
            base: event.characters(byApplyingModifiers: []), keyCode: event.keyCode, shift: flags.contains(.shift), command: flags.contains(.command),
            control: flags.contains(.control)
        ) else { return false }
        step(direction: key.direction, size: key.large ? .large : .normal, event: event)
        return true
    }

    /// The size of one key step: Shift+arrow on a focused `.arrowsWhenFocused` row is fine; `+`/`-`
    /// on a selected row is normal, and large with Shift (ADR-085).
    private enum KeyStepSize { case fine, normal, large }

    /// The value one key step away. A linear row adds its `fineStep`, `step` or `largeStep`. A mapped
    /// row (S08: Temperature, in mired) steps on its own scale: the mapping's fine or normal step,
    /// and for a large step `largeStep / step` normal steps in a row.
    private func steppedValue(direction: Int, size: KeyStepSize) -> Int {
        if let mapping = configuration.mapping {
            switch size {
            case .fine: return mapping.step(value, direction, true)
            case .normal: return mapping.step(value, direction, false)
            case .large:
                let count = max(1, (configuration.largeStep ?? configuration.step) / max(1, configuration.step))
                return (0..<count).reduce(value) { stepped, _ in mapping.step(stepped, direction, false) }
            }
        }
        // S12: a wrapping row (a hue angle) continues from the other end (`stepped`).
        switch size {
        case .fine: return configuration.stepped(value, by: direction * configuration.fineStep)
        case .normal: return configuration.stepped(value, by: direction * configuration.step)
        case .large: return configuration.stepped(value, by: direction * (configuration.largeStep ?? configuration.step))
        }
    }

    /// One key step: begins the keyboard gesture if none runs, changes the value, restarts the
    /// idle timer that ends the gesture.
    private func step(direction: Int, size: KeyStepSize, event: NSEvent) {
        let option = event.modifierFlags.contains(.option)
        if interaction == nil {
            optionHeld = option
            interaction = .keyboard
            delegate?.sliderRow(self, didBegin: .keyboard, optionHeld: optionHeld, timestamp: event.timestamp)
            // A selected row without keyboard focus does not get `flagsChanged`: watch Option here.
            if keyStyle == .plusMinusWhenSelected { installFlagsMonitor() }
        } else if option != optionHeld {
            applyModifierFlags(event.modifierFlags, timestamp: event.timestamp)
        }
        change(to: steppedValue(direction: direction, size: size), timestamp: event.timestamp)
        keyIdleTimer?.invalidate()
        keyIdleTimer = Timer.scheduledTimer(withTimeInterval: Self.keyIdleInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.interaction == .keyboard { self?.endInteraction(commit: true) }
            }
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            delegate?.sliderRow(self, focusDidChange: true)
            selectByTouch() // Tab (Full Keyboard Access) selects the row, so `+` and `-` then step it
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            if interaction == .keyboard { endInteraction(commit: true) }
            if optionHeld, interaction == nil { optionHeld = false }
            delegate?.sliderRow(self, focusDidChange: false)
        }
        return accepted
    }

    // MARK: Text entry

    func controlTextDidBeginEditing(_ notification: Notification) {
        endInteraction(commit: true)
        selectByTouch()
        editingStartValue = value
        // No typing undo either: ⌘Z stays disabled in S04 (no history; ADR-039).
        (notification.userInfo?["NSFieldEditor"] as? NSTextView)?.allowsUndo = false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        window?.undoManager?.removeAllActions()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // Return commits the typed value and ends editing: focus goes back to the row, so
            // Edit ▸ Undo reaches the photo's history (S05 review must-fix 1).
            valueField.validateEditing()
            valueFieldCommitted(valueField)
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            // Escape restores the value and ends editing without a change.
            valueField.stringValue = configuration.format(editingStartValue ?? value)
            editingStartValue = nil
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    @objc private func valueFieldCommitted(_ sender: NSTextField) {
        guard editingStartValue != nil else { return }
        editingStartValue = nil
        guard let parsed = configuration.parse(sender.stringValue) else {
            sender.stringValue = configuration.format(value)
            return
        }
        let clamped = min(max(parsed, configuration.minimum), configuration.maximum)
        sender.stringValue = configuration.format(clamped)
        if clamped != value {
            delegate?.sliderRow(self, didEnterValue: clamped)
        }
    }

    // MARK: Menus and accessibility

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: configuration.name)
        let reset = NSMenuItem(title: "Reset \(configuration.name)", action: #selector(resetFromMenu(_:)), keyEquivalent: "")
        reset.target = self
        reset.identifier = NSUserInterfaceItemIdentifier("develop.\(configuration.controlID).reset")
        menu.addItem(reset)
        if configuration.hasDiagnostic {
            let preview = NSMenuItem(title: "Show Adjustment Preview", action: #selector(toggleDiagnosticFromMenu(_:)), keyEquivalent: "")
            preview.target = self
            menu.addItem(preview)
        }
        return menu
    }

    @objc private func resetFromMenu(_ sender: Any?) {
        guard disabledReason == nil else { return }
        endInteraction(commit: true)
        delegate?.sliderRowDidRequestReset(self)
    }

    @objc private func toggleDiagnosticFromMenu(_ sender: Any?) {
        guard disabledReason == nil else { return }
        delegate?.sliderRowDidToggleDiagnostic(self)
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard disabledReason == nil else { return false }
        let next = configuration.mapping?.step(value, 1, false) ?? configuration.stepped(value, by: configuration.step)
        delegate?.sliderRow(self, didEnterValue: min(next, configuration.maximum))
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard disabledReason == nil else { return false }
        let next = configuration.mapping?.step(value, -1, false) ?? configuration.stepped(value, by: -configuration.step)
        delegate?.sliderRow(self, didEnterValue: max(next, configuration.minimum))
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        if isUnavailable { return [] }
        var actions = [
            NSAccessibilityCustomAction(name: "Reset \(configuration.name)") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.disabledReason == nil else { return false }
                    self.delegate?.sliderRowDidRequestReset(self)
                    return true
                }
            },
        ]
        if configuration.hasDiagnostic {
            actions.append(NSAccessibilityCustomAction(name: "Show adjustment preview") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.disabledReason == nil else { return false }
                    self.delegate?.sliderRowDidToggleDiagnostic(self)
                    return true
                }
            })
        }
        return actions
    }

    override func accessibilityMinValue() -> Any? { configuration.valueText(configuration.minimum) }
    override func accessibilityMaxValue() -> Any? { configuration.valueText(configuration.maximum) }
}

/// The thumb's accessibility element (its frame follows the value, so automation can
/// press it); the row draws the thumb and handles every event.
final class SliderThumbView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
