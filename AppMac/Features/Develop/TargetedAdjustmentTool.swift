import AppKit
import PhotoApplication
import PhotoDomain

// The AppMac side of the Targeted Adjustment Tool and of the S10 rows (S10–S15 operator sheet
// 1.5; brief sections 5 and 7).
//
// - The state machine is PhotoApplication's `TargetedAdjustmentTracker` (pure, tested without
//   a window): mode, the sampled hue and band weights, drag-to-value mapping, one gesture.
// - `DevelopController` (its S10 extension) owns the tool: `targetedPointerDown` asks the
//   render service for the 5×5 mean of the color mixer's **input** under the pointer (a region
//   render of the shown values up to the mixer stage, never a full re-render), then each
//   vertical pointer move sets the one or two bands under the sampled hue, checkpoints the
//   gesture through the S05 path and renders. Mouse-up commits **one** revision ("Targeted:
//   Orange Saturation"); Escape restores the starting values; a plain click does nothing.
// - `DevelopCanvasView` hands its mouse events to the tool while a mode is on (crosshair
//   cursor; no zoom toggle and no pan then).
// - Entering or leaving a mode, switching the mixer tab and `⌘1`/`⌘3` are display state:
//   never a command, never Saving….
//
// S11 adds the tone curve mode to the same tool (`TargetedMode.toneCurve`; PhotoApplication's
// `TargetedCurveTracker`): the sample is the tone curve's input, and a drag moves a knot of the
// master curve (one revision, "Tone Curve (targeted)").

/// A mouse-down of the targeted tool whose sample has not arrived yet: the pointer moves (and a
/// mouse-up) until then are kept and replayed when the drag begins.
struct TargetedPending {
    struct Move {
        /// Vertical movement in points, positive = down.
        let points: Double
        /// Shift held (one tenth of the speed).
        let fine: Bool
    }

    let serial: Int
    var moves: [Move] = []
    var released = false
}

/// The tabs of the color mixer panel in the Color treatment.
enum MixerTab: String, CaseIterable, Hashable {
    case hue
    case saturation
    case luminance
    case all

    var label: String {
        switch self {
        case .hue: "Hue"
        case .saturation: "Saturation"
        case .luminance: "Luminance"
        case .all: "All"
        }
    }

    /// The fields the tab shows, in order.
    var fields: [MixerField] {
        switch self {
        case .hue: [.hue]
        case .saturation: [.saturation]
        case .luminance: [.luminance]
        case .all: MixerField.colorFields
        }
    }

    /// The tab of one HSL field (the B&W mix has its own panel content: Hue is returned).
    init(field: MixerField) {
        switch field {
        case .hue, .gray: self = .hue
        case .saturation: self = .saturation
        case .luminance: self = .luminance
        }
    }
}

/// The adjustment panels `⌘1`, `⌘2` and `⌘3` bring into view (S12–S15 add theirs).
enum DevelopPanel: String {
    case basic
    /// S11 (`⌘2`).
    case toneCurve
    case colorMixer
    /// S12: `⌘4`.
    case colorGrading
    /// Keymap pass (ADR-090.3): `⌘5`, `⌘6`, `⌘7`.
    case detail
    case lensCorrections
    case transform
    /// S15: `⌘8`.
    case effects
}

extension SliderRowConfiguration {
    /// One S10 row: a Presence field or one band of a color mixer field (Lightroom's numbers,
    /// −100…+100, default 0; arrows ±5, Shift+arrow ±1). No Option view (document 28 defines none
    /// for these rows). A mixer row shows its band ("Orange"); its full name ("Orange
    /// Saturation") is the accessibility label and the Reset item. The accessibility identifier
    /// is `develop.presence.vibrance` or `develop.mixer.sat.orange`; the value reads "+24".
    static func color(_ control: DevelopControl) -> SliderRowConfiguration {
        let label: String
        var fullLabel: String?
        switch control {
        case .mixer(let field, let band):
            label = band.label
            fullLabel = field.label(band)
        default:
            label = control.label
        }
        var configuration = SliderRowConfiguration(
            controlID: control.controlID, label: label, minimum: PresenceValues.minimum, maximum: PresenceValues.maximum,
            defaultValue: 0, step: PresenceValues.keyboardStep, fineStep: PresenceValues.fineStep, unit: "",
            format: { BasicToneValues.displayText($0) }, parse: { BasicToneValues.parse($0) }
        )
        configuration.hasDiagnostic = false
        configuration.fullLabel = fullLabel
        // ADR-085: + and − step by 5 on the selected row; Shift by 20 (ADR-098 results item 1: Lightroom's 4× on a
        // 5-unit row; Vibrance, Saturation and the mixer not observed, unverified).
        configuration.largeStep = SliderKeySteps.large(PresenceValues.keyboardStep)
        return configuration
    }

    static let colorToolTip = "Drag, or click the row and press + or − (steps of 5; Shift for 20). Double-click the label or thumb to reset."
}
