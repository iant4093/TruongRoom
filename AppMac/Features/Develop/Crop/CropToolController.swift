import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// What a crop session starts from: the active photo, its predicted head's crop and the oriented
/// source size.
struct CropToolContext {
    let variantID: VariantID
    let crop: CropValues
    let sourceWidth: Int
    let sourceHeight: Int
    /// S16b: the head's perspective (fixed while the tool is open).
    var perspective: PerspectiveValues = .identity
    /// B1 review F1: the head's lens operations (fixed while the tool is open); their geometry is
    /// part of the warp Constrain to Image keeps the rectangle inside.
    var lens: LensCorrectionValues = .identity
}

/// The Develop controller as the crop tool sees it. The tool owns the session and the overlay;
/// the host owns rendering, the durable command path and the view state.
@MainActor
protocol CropToolHost: AnyObject {
    /// The facts a session starts from, or nil (``cropToolBlockedReason`` then says why).
    func cropToolContext() -> CropToolContext?
    /// Why the crop tool cannot start now, or nil.
    var cropToolBlockedReason: String? { get }
    /// The canvas mapping of the crop tool's view (the whole straightened frame with the turns
    /// and flip) for these transient crop values.
    func cropToolMapping(for crop: CropValues) -> CanvasSourceMapping?
    func cropToolDidBegin(_ session: CropSession)
    /// The session's crop changed. `viewChanged`: the angle, a turn or a flip changed, so the
    /// canvas frame itself must be rendered again (a rectangle change only moves the overlay).
    func cropToolDidChange(_ session: CropSession, viewChanged: Bool, timestamp: TimeInterval?)
    /// The session ended. True when a commit was accepted (or nothing needed saving).
    func cropToolDidEnd(_ session: CropSession, end: CropSessionEnd, timestamp: TimeInterval?) -> Bool
    /// The Angle row was clicked, dragged or focused: it is the selected Develop row now (ADR-085).
    func cropToolRowDidSelect(_ row: SliderRowView)
}

/// The crop tool (S16 brief sections 4–5): `R` or the Crop button opens it, the overlay and the
/// panel edit the transient crop of one ``CropSession``, and Done / Return / `R` commit **one**
/// history step while Escape cancels without history.
///
/// It owns the overlay view and the Angle row, so they survive SwiftUI rebuilds like the other
/// controller-owned AppKit views. It never renders and never writes: the host does.
@MainActor
@Observable
final class CropToolController: SliderRowDelegate, CropOverlayDelegate {
    private(set) var session: CropSession?
    /// The crop guide (`O` cycles it; ⇧O turns the diagonal guide). Display state only.
    private(set) var guide = CropGuide.thirds
    private(set) var guideFlipped = false
    /// The level tool is picked: the next drag on the canvas draws a reference line.
    private(set) var straightenArmed = false
    /// A one-line note under the crop controls ("Constrain kept the crop inside the photo").
    private(set) var note = ""

    @ObservationIgnored weak var host: (any CropToolHost)?
    @ObservationIgnored let overlay = CropOverlayView()
    @ObservationIgnored let angleRow = SliderRowView(configuration: .cropAngle)
    @ObservationIgnored var ledger: FrameLedger?
    /// The angle when the Angle row's own interaction began (Escape on the row restores it).
    @ObservationIgnored private var angleAtInteractionStart: Int?
    /// The ratio the last committed crop left in this app session (`⇧A`; keymap pass, ADR-090.3). UI
    /// state only, never stored.
    @ObservationIgnored private(set) var previousAspect: PreviousCropAspect?

    init() {
        overlay.delegate = self
        overlay.isHidden = true
        angleRow.delegate = self
        angleRow.keyStyle = .plusMinusWhenSelected // ADR-085, like every Develop row
        angleRow.enabledToolTip = "Drag, or click the row and press + or − (0.1°; Shift for 0.5°). Double-click the label to reset. "
            + "Positive turns the photo counterclockwise."
        angleRow.setDisabled(reason: "Open the crop tool (R) to straighten")
    }

    var isActive: Bool { session != nil }
    /// The transient crop of the open session.
    var current: CropValues? { session?.current }

    // MARK: Session

    /// `R`, the Crop button or Photo ▸ Crop: opens the tool, or commits and closes it.
    func toggle(source: String) {
        if isActive { commit(source: source) } else { begin(source: source) }
    }

    @discardableResult
    func begin(source: String) -> Bool {
        guard session == nil else { return true }
        guard let host, let context = host.cropToolContext() else {
            note = host?.cropToolBlockedReason ?? "Open a photo in Develop to crop it"
            ledger?.record("cropRefused", ["reason": note, "source": source])
            NSSound.beep()
            return false
        }
        let started = CropSession(variantID: context.variantID, entry: context.crop, sourceWidth: context.sourceWidth,
                                  sourceHeight: context.sourceHeight, perspective: context.perspective, lens: context.lens)
        session = started
        note = ""
        straightenArmed = false
        angleRow.setDisabled(reason: nil)
        angleRow.setValue(started.current.angleHundredths)
        overlay.isHidden = false
        ledger?.record("cropBegan", ["variant": context.variantID.description, "gesture": started.gestureID.description, "source": source,
                                     "crop": CropOverlayView.accessibilityValue(started.current, guide: guide)])
        host.cropToolDidBegin(started)
        // A refit at entry (Constrain on, a rectangle that is no longer valid) is already a change.
        if started.hasChanges { host.cropToolDidChange(started, viewChanged: false, timestamp: nil) }
        overlay.refresh()
        return true
    }

    /// Done, Return or `R`: one history step when the session changed the crop, none otherwise.
    func commit(source: String) {
        end(.commit, source: source)
    }

    /// Escape: back to the crop at entry; no revision, no history event.
    func cancel(source: String) {
        end(.cancel, source: source)
    }

    private enum Ending { case commit, cancel }

    private func end(_ ending: Ending, source: String) {
        guard let finished = session else { return }
        angleRow.endInteraction(commit: true)
        // The row's end may have changed the session once more.
        let last = session ?? finished
        let outcome: CropSessionEnd = ending == .cancel ? .cancelled : CropSessionEnd.committing(last)
        session = nil
        straightenArmed = false
        overlay.isHidden = true
        angleRow.setDisabled(reason: "Open the crop tool (R) to straighten")
        let accepted = host?.cropToolDidEnd(last, end: outcome, timestamp: NSApp.currentEvent?.timestamp) ?? false
        // ⇧A's "previous crop": the crop the tool closed on with Return, R, Done or W (accepted).
        if ending == .commit, accepted, let ratio = PreviousCropAspect(of: last.current, sourceWidth: last.sourceWidth,
                                                                      sourceHeight: last.sourceHeight) {
            previousAspect = ratio
        }
        let name: String = switch outcome {
        case .commit: accepted ? "commit" : "refused"
        case .unchanged: "unchanged"
        case .cancelled: "cancelled"
        }
        ledger?.record("cropEnded", ["variant": last.variantID.description, "gesture": last.gestureID.description, "source": source,
                                     "outcome": name, "step": last.step.rawValue, "updates": last.updates,
                                     "crop": CropOverlayView.accessibilityValue(last.current, guide: guide)])
        overlay.refresh()
    }

    /// The host closed the photo, the workspace or the catalog: the session ends with a commit
    /// (a photo or workspace switch ends a gesture with one intent) or is dropped.
    func endForHost(commit: Bool, source: String) {
        guard isActive else { return }
        end(commit ? .commit : .cancel, source: source)
    }

    /// Applies one operation to the session and tells the host.
    private func edit(timestamp: TimeInterval? = NSApp.currentEvent?.timestamp, _ operation: (inout CropSession) -> Bool) {
        guard var working = session else { return }
        let before = working.current
        guard operation(&working) else { return }
        session = working
        let after = working.current
        let viewChanged = before.angleHundredths != after.angleHundredths || before.dihedral != after.dihedral
        if angleRow.value != after.angleHundredths, angleRow.interaction == nil { angleRow.setValue(after.angleHundredths) }
        host?.cropToolDidChange(working, viewChanged: viewChanged, timestamp: timestamp)
        overlay.refresh()
    }

    // MARK: Panel and menu commands

    func setAspect(_ preset: CropAspectPreset) {
        edit { session in
            let rect = session.current.rect
            let landscape = rect.width * Double(session.sourceWidth) >= rect.height * Double(session.sourceHeight)
            return session.setAspect(preset.aspect(landscape: landscape))
        }
    }

    /// Custom… (two integers). Returns false for terms that are not 1…9999.
    @discardableResult
    func setCustomAspect(width: Int, height: Int) -> Bool {
        guard let aspect = CropAspect.reduced(width: width, height: height) else {
            note = "A custom aspect needs two whole numbers from 1 to 9999"
            return false
        }
        note = ""
        edit { $0.setAspect(aspect) }
        return true
    }

    /// `X`.
    func swapAspect() { edit { $0.swapAspect() } }
    /// `A` or the lock button.
    func toggleLock() { edit { $0.toggleLock() } }
    func setConstrain(_ on: Bool) { edit { $0.setConstrain(on) } }
    func rotate(clockwise: Bool) { edit { $0.rotate(clockwise: clockwise) } }
    func flip(_ axis: CropFlipAxis) { edit { $0.flip(axis) } }
    func reset() { edit { $0.reset() } }
    /// ⌥⇧⌘R (ADR-090.3): the whole frame at the Original aspect, inside the session.
    func cropToOriginal() { edit { $0.cropToOriginal() } }

    /// `⇧A` (ADR-090.3): the previous committed crop's aspect ratio, locked, in this rectangle's
    /// orientation. Without a previous crop in this app session the tool says so and nothing changes.
    func applyPreviousAspect() {
        guard isActive else { return }
        guard let previousAspect else {
            note = "No earlier crop in this session to take the aspect ratio from"
            ledger?.record("cropPreviousAspect", ["applied": false])
            return NSSound.beep()
        }
        note = ""
        edit { session in
            let rect = session.current.rect
            let landscape = rect.width * Double(session.sourceWidth) >= rect.height * Double(session.sourceHeight)
            return session.setAspect(previousAspect.aspect(landscape: landscape))
        }
        ledger?.record("cropPreviousAspect", ["applied": true, "short": previousAspect.short, "long": previousAspect.long,
                                              "crop": current.map { CropOverlayView.accessibilityValue($0, guide: guide) } ?? ""])
    }

    /// `O`: the next guide; ⇧O: the diagonal guide's other pair of corners.
    func cycleGuide() {
        guide = guide.next
        overlay.refresh()
    }

    func flipGuide() {
        guideFlipped.toggle()
        overlay.refresh()
    }

    func toggleStraightenTool() {
        guard isActive else { return }
        straightenArmed.toggle()
        overlay.refresh()
    }

    /// The aspect menu's selection: a preset, or nil for a custom ratio.
    var aspectPreset: CropAspectPreset? { current.flatMap { CropAspectPreset.preset(of: $0.aspect) } }
    var aspectText: String { current.map { aspectPreset?.label ?? $0.aspect.description } ?? "Original" }

    // MARK: Keys (the crop tool only; the router asks before the flag and rating keys)

    /// `X` swap, `A` lock, `⇧A` the previous crop's aspect (ADR-090.3), `O` / ⇧O guides, Return commit,
    /// Escape cancel, while the tool is open. (`W` applies the crop and opens the white balance selector:
    /// the Develop controller's key, ADR-090.3.)
    /// None of them depends on which view has keyboard focus (ADR-085: a slider row keeps no keys
    /// of its own). Escape first cancels a gesture of the Angle row that is still running (a drag,
    /// or `+`/`−` steps inside their 500 ms window: the angle goes back to where that gesture began
    /// and the tool stays open; that Escape is left to the Develop controller's own Escape rule) and
    /// only then cancels the crop. Return applies the crop, a running Angle gesture included.
    func handleKey(_ event: NSEvent) -> Bool {
        guard isActive, !event.isARepeat else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags.isEmpty {
            if event.keyCode == 36 || event.keyCode == 76 { // Return, keypad Enter
                commit(source: "return")
                return true
            }
            if event.keyCode == 53 { // Escape
                guard angleRow.interaction == nil else { return false }
                cancel(source: "escape")
                return true
            }
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.isEmpty, key == "x" {
            swapAspect()
            return true
        }
        if flags.isEmpty, key == "a" {
            toggleLock()
            return true
        }
        if flags == [.shift], key == "a" {
            applyPreviousAspect()
            return true
        }
        if flags.isEmpty, key == "o" {
            cycleGuide()
            return true
        }
        if flags == [.shift], key == "o" {
            flipGuide()
            return true
        }
        return false
    }

    // MARK: CropOverlayDelegate

    var cropOverlayState: CropOverlayState? {
        guard let current = session?.current, let mapping = host?.cropToolMapping(for: current) else { return nil }
        return CropOverlayState(crop: current, mapping: mapping, guide: guide, guideFlipped: guideFlipped, straightenArmed: straightenArmed)
    }

    func cropOverlayDrag(_ handle: CropHandle, from start: CropRect, to point: (x: Double, y: Double), symmetric: Bool, toggleLock: Bool,
                         timestamp: TimeInterval) {
        edit(timestamp: timestamp) { $0.drag(handle, from: start, to: point, symmetric: symmetric, toggleLock: toggleLock) }
    }

    func cropOverlayMove(from start: CropRect, byX dx: Double, y dy: Double, timestamp: TimeInterval) {
        edit(timestamp: timestamp) { $0.move(from: start, byX: dx, y: dy) }
    }

    func cropOverlayRotate(toHundredths hundredths: Int, timestamp: TimeInterval) {
        edit(timestamp: timestamp) { $0.setAngle(hundredths: hundredths) }
    }

    func cropOverlayStraighten(from start: GeometryPoint, to end: GeometryPoint, timestamp: TimeInterval) {
        let before = session?.current.angleHundredths
        edit(timestamp: timestamp) { $0.straighten(from: start, to: end) }
        // The uitest ledger records the line (source pixels) and the angle before and after, so an
        // independent check can recompute the angle from the line alone.
        if let session, let before {
            ledger?.record("cropLine", ["gesture": session.gestureID.description, "x0": start.x, "y0": start.y, "x1": end.x, "y1": end.y,
                                        "angleBefore": before, "angle": session.current.angleHundredths])
        }
        // The level tool is one-shot, like Lightroom's.
        straightenArmed = false
    }

    func cropOverlayGestureEnded() {
        if let session { ledger?.record("cropGesture", ["gesture": session.gestureID.description, "updates": session.updates,
                                                        "crop": CropOverlayView.accessibilityValue(session.current, guide: guide)]) }
    }

    // MARK: SliderRowDelegate (the Angle row)

    func sliderRow(_ row: SliderRowView, didBegin interaction: SliderInteraction, optionHeld: Bool, timestamp: TimeInterval) {
        angleAtInteractionStart = session?.current.angleHundredths
    }

    func sliderRow(_ row: SliderRowView, didChange value: Int, timestamp: TimeInterval) {
        edit(timestamp: timestamp) { $0.setAngle(hundredths: value) }
    }

    func sliderRow(_ row: SliderRowView, didEnd interaction: SliderInteraction, commit: Bool) {
        // Escape during the row's own interaction restores the angle it started from; the crop
        // session stays open.
        if !commit, let start = angleAtInteractionStart {
            edit { $0.setAngle(hundredths: start) }
            row.setValue(session?.current.angleHundredths ?? start)
        }
        angleAtInteractionStart = nil
    }

    func sliderRow(_ row: SliderRowView, optionDidChange held: Bool, duringInteraction: Bool) {}

    func sliderRow(_ row: SliderRowView, didEnterValue value: Int) {
        edit { $0.setAngle(hundredths: value) }
        row.setValue(session?.current.angleHundredths ?? value)
    }

    func sliderRowDidRequestReset(_ row: SliderRowView) {
        edit { $0.setAngle(hundredths: 0) }
        row.setValue(session?.current.angleHundredths ?? 0)
    }

    func sliderRowDidToggleDiagnostic(_ row: SliderRowView) {}

    func sliderRow(_ row: SliderRowView, focusDidChange focused: Bool) {}

    /// Escape on the focused Angle row with no interaction running cancels the crop session.
    func sliderRowDidPressEscape(_ row: SliderRowView) {
        cancel(source: "escape")
    }

    /// ADR-085: the Angle row is one of the Develop rows; the host keeps the one selected row.
    func sliderRowDidSelect(_ row: SliderRowView) {
        host?.cropToolRowDidSelect(row)
    }
}

extension SliderRowConfiguration {
    /// The crop tool's Angle row (S16 brief section 4): −45…+45° in hundredths; selected (clicked or
    /// dragged), `+`/`=` and `−` step it by 0.1° and with Shift by 0.5° (ADR-085; its documented 5×, kept by
    /// ADR-098 for a row that is not a 5-unit row; Lightroom's own Shift step is unverified); a finer value is typed. Double-click the label
    /// resets. Accessibility identifier `develop.crop.angle`; no Option diagnostic.
    static let cropAngle: SliderRowConfiguration = {
        var configuration = SliderRowConfiguration(
            controlID: "crop.angle", label: "Angle", minimum: CropValues.minimumAngleHundredths, maximum: CropValues.maximumAngleHundredths,
            defaultValue: 0, step: CropValues.keyboardStepHundredths, fineStep: CropValues.fineStepHundredths, unit: "",
            format: { CropValues.angleText($0) }, parse: { CropValues.parseAngle($0) }
        )
        configuration.hasDiagnostic = false
        configuration.largeStep = CropValues.largeKeyboardStepHundredths
        return configuration
    }()
}
