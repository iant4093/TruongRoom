import Foundation

// S17d: OP-DEFRINGE-1 `defringe` version 1 (S17 brief sections 5, 10 and 11; graph v3 slot
// `defringe`, the first stage after the geometry node; C17-1).
//
// **Candidate, unverified.** Experiment E-DF decides whether this operator is accepted; it has not
// run. Every number marked (tune) may change once, with evidence, before the look is frozen;
// changing one is a new operator version. No value here claims Lightroom equivalence: the slider
// names, ranges and defaults are Lightroom's (`crs:Defringe*`, FT-186…191), the windows and the
// formula are ours.

/// The two fringe colours of the Defringe controls.
public enum DefringeColor: String, Sendable, Hashable, CaseIterable, Codable {
    case purple
    case green

    /// "Purple", "Green".
    public var label: String {
        switch self {
        case .purple: "Purple"
        case .green: "Green"
        }
    }

    /// The pinned Oklab hue, in degrees, that hue slider value 0 stands for (tune): the window of a
    /// colour is `[hueBase + lo, hueBase + hi]`. Lightroom's defaults 30–70 and 40–60 then give
    /// 280–320° and 130–150° (S17 brief section 11).
    public var hueBase: Int {
        switch self {
        case .purple: 250
        case .green: 90
        }
    }

    /// Lightroom's default hue endpoints: purple 30 / 70, green 40 / 60.
    public var defaultHueLo: Int {
        switch self {
        case .purple: 30
        case .green: 40
        }
    }

    public var defaultHueHi: Int {
        switch self {
        case .purple: 70
        case .green: 60
        }
    }

    public var amountField: DefringeField {
        switch self {
        case .purple: .purpleAmount
        case .green: .greenAmount
        }
    }

    public var hueLoField: DefringeField {
        switch self {
        case .purple: .purpleHueLo
        case .green: .greenHueLo
        }
    }

    public var hueHiField: DefringeField {
        switch self {
        case .purple: .purpleHueHi
        case .green: .greenHueHi
        }
    }

    /// The history label of the fringe eyedropper's step.
    public var sampleLabel: String { "Sample \(label) Fringe" }
}

/// One field of `defringe` v1. The raw value is the field's key in the recipe's `params` and in a
/// command intent (`purpleAmount`, `purpleHueLo`, …).
public enum DefringeField: String, Sendable, Hashable, CaseIterable, Codable {
    case purpleAmount
    case purpleHueLo
    case purpleHueHi
    case greenAmount
    case greenHueLo
    case greenHueHi

    public enum Part: Sendable, Hashable {
        case amount
        case hueLo
        case hueHi
    }

    public var color: DefringeColor {
        switch self {
        case .purpleAmount, .purpleHueLo, .purpleHueHi: .purple
        case .greenAmount, .greenHueLo, .greenHueHi: .green
        }
    }

    public var part: Part {
        switch self {
        case .purpleAmount, .greenAmount: .amount
        case .purpleHueLo, .greenHueLo: .hueLo
        case .purpleHueHi, .greenHueHi: .hueHi
        }
    }

    /// The row title ("Purple Amount", "Purple Hue Lo", "Purple Hue Hi").
    public var label: String {
        switch part {
        case .amount: "\(color.label) Amount"
        case .hueLo: "\(color.label) Hue Lo"
        case .hueHi: "\(color.label) Hue Hi"
        }
    }

    /// The history label ("Purple Amount", "Green Hue"; S17 brief section 5): the two endpoints of a
    /// colour share one label, as Lightroom's one two-thumb Hue slider does.
    public var historyLabel: String {
        switch part {
        case .amount: "\(color.label) Amount"
        case .hueLo, .hueHi: "\(color.label) Hue"
        }
    }

    /// The slider row's control identifier (`defringe.purpleAmount`; accessibility id
    /// `develop.defringe.purpleAmount`).
    public var controlID: String { "defringe.\(rawValue)" }

    public var recipeKey: String { rawValue }

    /// Lightroom's ranges (FT-186…191): Amount 0…20, hue endpoints 0…100.
    public var range: ClosedRange<Int> {
        switch part {
        case .amount: 0...20
        case .hueLo, .hueHi: 0...100
        }
    }

    public var defaultValue: Int {
        switch part {
        case .amount: 0
        case .hueLo: color.defaultHueLo
        case .hueHi: color.defaultHueHi
        }
    }

    /// Arrow-key step and Shift+arrow fine step: Amount ±1 / ±1, a hue endpoint ±5 / ±1 (to be
    /// checked against Lightroom in the keymap pass).
    public var keyboardStep: Int { part == .amount ? 1 : 5 }
    /// ADR-085 item 2 (batch B1-J) and ADR-098 results item 1: Shift+`+`/`-` on the selected row. A hue endpoint
    /// (a 5-unit row) takes Lightroom's 4× (5 → 20); Amount, whose step is 1 on 0…20, keeps its documented 5× (5).
    /// Not observed on Defringe in Lightroom Classic: unverified.
    public var largeKeyboardStep: Int { part == .amount ? 5 * keyboardStep : SliderKeySteps.large(keyboardStep) }
    public var fineStep: Int { 1 }

    /// The rows of the Defringe group in display order.
    public static let displayOrder: [DefringeField] = [.purpleAmount, .purpleHueLo, .purpleHueHi, .greenAmount, .greenHueLo, .greenHueHi]
}

/// One colour's three numbers.
public struct DefringeWindow: Sendable, Hashable {
    public let amount: Int
    public let hueLo: Int
    public let hueHi: Int

    public init(amount: Int, hueLo: Int, hueHi: Int) {
        self.amount = amount
        self.hueLo = hueLo
        self.hueHi = hueHi
    }
}

/// The six integer parameters of `defringe` v1.
///
/// **Recipe identity is not render identity** (operator sheet 0.6, as for sharpening): the
/// operation is stored when any field differs from its default (a moved hue window with Amount 0
/// survives a reopen), while its graph node exists only when an amount is not 0 (test DF-1).
///
/// **Invariant:** each colour's `hueLo ≤ hueHi`. The endpoints may be equal (a window that is its
/// two feathers only). Whether Lightroom keeps a minimum gap between its two thumbs is unverified;
/// none is enforced here.
public struct DefringeValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "defringe"
    public static let algorithmVersion = 1

    /// Amounts 0, purple hue 30–70, green hue 40–60 (Lightroom's defaults).
    public static let identity = DefringeValues(unchecked: 0, 30, 70, 0, 40, 60)

    public let purpleAmount: Int
    public let purpleHueLo: Int
    public let purpleHueHi: Int
    public let greenAmount: Int
    public let greenHueLo: Int
    public let greenHueHi: Int

    private init(unchecked purpleAmount: Int, _ purpleHueLo: Int, _ purpleHueHi: Int, _ greenAmount: Int, _ greenHueLo: Int, _ greenHueHi: Int) {
        self.purpleAmount = purpleAmount
        self.purpleHueLo = purpleHueLo
        self.purpleHueHi = purpleHueHi
        self.greenAmount = greenAmount
        self.greenHueLo = greenHueLo
        self.greenHueHi = greenHueHi
    }

    /// Validation before any graph execution: a value outside its range, or a window whose low
    /// endpoint is above its high endpoint, is `invalidInput`.
    public init(
        purpleAmount: Int = 0, purpleHueLo: Int = 30, purpleHueHi: Int = 70, greenAmount: Int = 0, greenHueLo: Int = 40, greenHueHi: Int = 60
    ) throws(PhotoError) {
        let all: [(DefringeField, Int)] = [
            (.purpleAmount, purpleAmount), (.purpleHueLo, purpleHueLo), (.purpleHueHi, purpleHueHi),
            (.greenAmount, greenAmount), (.greenHueLo, greenHueLo), (.greenHueHi, greenHueHi),
        ]
        for (field, value) in all {
            guard field.range.contains(value) else {
                throw PhotoError(.invalidInput,
                                 safeDiagnostic: "defringe \(field.recipeKey) \(value) is outside \(field.range.lowerBound)...\(field.range.upperBound)")
            }
        }
        guard purpleHueLo <= purpleHueHi, greenHueLo <= greenHueHi else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a defringe hue window has its low endpoint above its high endpoint")
        }
        self.init(unchecked: purpleAmount, purpleHueLo, purpleHueHi, greenAmount, greenHueLo, greenHueHi)
    }

    public subscript(field: DefringeField) -> Int {
        switch field {
        case .purpleAmount: purpleAmount
        case .purpleHueLo: purpleHueLo
        case .purpleHueHi: purpleHueHi
        case .greenAmount: greenAmount
        case .greenHueLo: greenHueLo
        case .greenHueHi: greenHueHi
        }
    }

    public subscript(color: DefringeColor) -> DefringeWindow {
        switch color {
        case .purple: DefringeWindow(amount: purpleAmount, hueLo: purpleHueLo, hueHi: purpleHueHi)
        case .green: DefringeWindow(amount: greenAmount, hueLo: greenHueLo, hueHi: greenHueHi)
        }
    }

    /// The value a field takes when it is set to `value` here: clamped to its range and, for a hue
    /// endpoint, to the colour's other endpoint (a low endpoint never passes the high one).
    public func clamped(_ field: DefringeField, _ value: Int) -> Int {
        let ranged = min(max(value, field.range.lowerBound), field.range.upperBound)
        let window = self[field.color]
        switch field.part {
        case .amount: return ranged
        case .hueLo: return min(ranged, window.hueHi)
        case .hueHi: return max(ranged, window.hueLo)
        }
    }

    /// The same values with one field changed (``clamped(_:_:)``).
    public func with(_ field: DefringeField, _ value: Int) -> DefringeValues {
        let set = clamped(field, value)
        return DefringeValues(
            unchecked: field == .purpleAmount ? set : purpleAmount, field == .purpleHueLo ? set : purpleHueLo,
            field == .purpleHueHi ? set : purpleHueHi, field == .greenAmount ? set : greenAmount,
            field == .greenHueLo ? set : greenHueLo, field == .greenHueHi ? set : greenHueHi
        )
    }

    /// The same values with one colour's three numbers replaced together (a pasted row, the fringe
    /// eyedropper, a preset): nil when a number is outside its range or the low endpoint is above
    /// the high one. Setting the endpoints one at a time would clamp the first against the old
    /// window, so a whole window is always set here.
    public func with(_ color: DefringeColor, _ window: DefringeWindow) -> DefringeValues? {
        guard color.amountField.range.contains(window.amount), color.hueLoField.range.contains(window.hueLo),
              color.hueHiField.range.contains(window.hueHi), window.hueLo <= window.hueHi
        else { return nil }
        switch color {
        case .purple: return DefringeValues(unchecked: window.amount, window.hueLo, window.hueHi, greenAmount, greenHueLo, greenHueHi)
        case .green: return DefringeValues(unchecked: purpleAmount, purpleHueLo, purpleHueHi, window.amount, window.hueLo, window.hueHi)
        }
    }

    /// Every field at its default: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { self == Self.identity }

    /// Both amounts 0: no graph node, whatever the hue windows are (an exact bypass; DF-1).
    public var isRenderIdentity: Bool { purpleAmount == 0 && greenAmount == 0 }

    /// The window of a colour in pinned Oklab hue degrees: `[hueBase + lo, hueBase + hi]`.
    public func hueWindowDegrees(_ color: DefringeColor) -> (lo: Double, hi: Double) {
        let window = self[color]
        return (Double(color.hueBase + window.hueLo), Double(color.hueBase + window.hueHi))
    }

    public var description: String {
        "purple \(purpleAmount) \(purpleHueLo)-\(purpleHueHi), green \(greenAmount) \(greenHueLo)-\(greenHueHi)"
    }
}

/// The encoder element of one `defringe` operation (version 1; S17 brief section 5):
/// `{"id":"defringe","params":{"greenAmount":0,"greenHueHi":60,"greenHueLo":40,"purpleAmount":5,"purpleHueHi":70,"purpleHueLo":30},"version":1}`.
/// All six keys are always present; the strict decoder requires exactly them.
public struct DefringeOperationElement: Sendable, Hashable, Encodable {
    public let values: DefringeValues

    public init(_ values: DefringeValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let greenAmount: Int
        let greenHueHi: Int
        let greenHueLo: Int
        let purpleAmount: Int
        let purpleHueHi: Int
        let purpleHueLo: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(DefringeValues.operationID, forKey: .id)
        try container.encode(
            Parameters(greenAmount: values.greenAmount, greenHueHi: values.greenHueHi, greenHueLo: values.greenHueLo,
                       purpleAmount: values.purpleAmount, purpleHueHi: values.purpleHueHi, purpleHueLo: values.purpleHueLo),
            forKey: .params
        )
        try container.encode(DefringeValues.algorithmVersion, forKey: .version)
    }
}

/// The Option view of the Defringe rows (document 28: "visualize actual selected/affected fringe
/// regions"; S17 brief section 11): the operator's own field `w_h · w_e · w_c` of the adjusted
/// colour, from the buffers of the operator itself for the same transient recipe. It is shown
/// directly as display gray (an sRGB code value: 0 black, untouched; 1 white, fully treated at
/// Amount 20), with no photo tone curve, as the sharpening mask is. The field does not depend on
/// the amount, so it also describes the selection while Amount is 0 (labelled). Never part of a
/// recipe, the history or an export.
public enum DefringeDiagnosticView: String, Sendable, Hashable, CaseIterable {
    case purple
    case green

    public init(_ color: DefringeColor) {
        switch color {
        case .purple: self = .purple
        case .green: self = .green
        }
    }

    public var color: DefringeColor {
        switch self {
        case .purple: .purple
        case .green: .green
        }
    }

    /// "defringePurple", "defringeGreen" (ledgers and the canvas accessibility value).
    public var identityName: String {
        switch self {
        case .purple: "defringePurple"
        case .green: "defringeGreen"
        }
    }

    /// The label over the canvas.
    public var label: String {
        "\(color.label) fringe selection (white is treated, black is untouched)"
    }

    public func kind(controlID: String, gestureID: UUID) -> DiagnosticKind {
        .defringe(self, controlID: controlID, gestureID: gestureID)
    }

    /// Added to the label while the colour's Amount is 0 (document 28: the field describes the
    /// selection even then).
    public static let amountZeroNote = "Amount 0 — nothing is removed"
    /// Added to the label at fit (the edge window is scaled with the view).
    public static let reducedResolutionNote = "Reduced-resolution preview — zoom to 100%"
    /// The operator is a candidate until E-DF (shown in the row's help text).
    public static let candidateNote = "candidate formula; not measured, not checked against Lightroom"
}

/// The fringe eyedropper (S17 brief section 11): a click on a fringe colour sets that colour's hue
/// window to the sampled hue ± 10° and its Amount to 5 if it was 0, in one history step.
///
/// The sampled colour is the defringe stage's own input at the click (the 5 × 5 mean), so the hue
/// is the one the operator sees. Which colour's window is set follows from the hue: the purple
/// window can represent 250…350°, the green one 90…190° (``DefringeColor/hueBase`` + 0…100). A hue
/// outside both, or a colour too close to neutral to have a hue (chroma below the operator's chroma
/// floor), sets nothing: the tool says so and stays active.
public enum DefringeSampling {
    /// The half width of the window a sample sets, in degrees.
    public static let halfWidth = 10
    /// The amount a sample sets when the colour's amount was 0.
    public static let amountWhenZero = 5
    /// Below this pinned Oklab chroma the sample has no usable hue (the operator's own chroma floor,
    /// where its chroma weight is 0).
    public static let minimumChroma = 0.02

    public enum Outcome: Sendable, Hashable {
        /// The window to set.
        case window(DefringeColor, DefringeWindow)
        /// The sample is (nearly) neutral.
        case neutral
        /// The hue is neither a purple nor a green fringe hue.
        case notAFringeColor(hue: Double)
    }

    /// The message of a refused sample (the panel's note).
    public static func message(_ outcome: Outcome) -> String? {
        switch outcome {
        case .window: nil
        case .neutral: "That point has no color to sample. Click on the purple or green fringe itself."
        case .notAFringeColor: "That color is neither purple nor green fringing. Click on the fringe itself."
        }
    }

    /// The outcome of a sample of pinned Oklab hue `hue` (degrees, [0, 360)) and chroma `chroma`
    /// for a photo whose current values are `values`.
    public static func outcome(hue: Double, chroma: Double, in values: DefringeValues) -> Outcome {
        guard hue.isFinite, chroma.isFinite, chroma >= minimumChroma else { return .neutral }
        for color in DefringeColor.allCases {
            let offset = hue - Double(color.hueBase)
            guard offset >= 0, offset <= 100 else { continue }
            let center = Int(offset.rounded(.toNearestOrAwayFromZero))
            let current = values[color]
            return .window(color, DefringeWindow(
                amount: current.amount == 0 ? amountWhenZero : current.amount,
                hueLo: max(0, center - halfWidth), hueHi: min(100, center + halfWidth)
            ))
        }
        return .notAFringeColor(hue: hue)
    }
}
