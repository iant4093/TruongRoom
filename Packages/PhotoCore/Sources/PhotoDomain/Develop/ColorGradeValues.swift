import Foundation

/// The four tonal ranges of OP-GRADE-1 (`colorGrade` v1; S10–S15 operator sheets section 3), in
/// panel order. The raw value is the range's key in recipe bytes.
public enum GradeRange: String, Sendable, Hashable, CaseIterable, Codable {
    case shadows
    case midtones
    case highlights
    case global

    /// "Shadows", "Midtones", "Highlights", "Global" (group titles and history labels).
    public var label: String {
        switch self {
        case .shadows: "Shadows"
        case .midtones: "Midtones"
        case .highlights: "Highlights"
        case .global: "Global"
        }
    }
}

/// The three values of one range. The raw value is the key in recipe bytes (`hue`, `sat`, `lum`)
/// and the last part of a row's control identifier.
public enum GradeComponent: String, Sendable, Hashable, CaseIterable, Codable {
    case hue
    case saturation = "sat"
    case luminance = "lum"

    /// "Hue", "Saturation", "Luminance" (row titles and history labels).
    public var label: String {
        switch self {
        case .hue: "Hue"
        case .saturation: "Saturation"
        case .luminance: "Luminance"
        }
    }

    /// Lightroom's numbers: hue 0…359 (a circle), saturation 0…100, luminance −100…100.
    public var minimum: Int { self == .luminance ? -100 : 0 }
    public var maximum: Int {
        switch self {
        case .hue: 359
        case .saturation, .luminance: 100
        }
    }
}

/// One editable value of `colorGrade` v1: one component of one range, the Balance or the
/// Blending. It names the slider row (`grade.shadows.hue`), the patch (`setGrade`) and the
/// history step ("Shadows Hue").
public enum GradeField: Sendable, Hashable {
    case range(GradeRange, GradeComponent)
    case balance
    case blending

    /// Every field in panel order: Shadows, Midtones, Highlights and Global (Hue, Saturation,
    /// Luminance each), then Balance and Blending.
    public static let allFields: [GradeField] = GradeRange.allCases.flatMap { range in
        GradeComponent.allCases.map { GradeField.range(range, $0) }
    } + [.balance, .blending]

    /// "shadows.hue", "global.lum", "balance", "blending": the field's name in a command intent
    /// and in ledgers.
    public var token: String {
        switch self {
        case .range(let range, let component): "\(range.rawValue).\(component.rawValue)"
        case .balance: "balance"
        case .blending: "blending"
        }
    }

    public init?(token: String) {
        guard let field = GradeField.allFields.first(where: { $0.token == token }) else { return nil }
        self = field
    }

    /// `grade.shadows.hue`, `grade.balance` (accessibility id `develop.grade.shadows.hue`).
    public var controlID: String { "grade.\(token)" }

    /// The history label and the row's full name: "Shadows Hue", "Global Luminance",
    /// "Color Grading Balance", "Color Grading Blending" (menus read "Undo Shadows Hue").
    public var label: String {
        switch self {
        case .range(let range, let component): "\(range.label) \(component.label)"
        case .balance: "Color Grading Balance"
        case .blending: "Color Grading Blending"
        }
    }

    /// The short title of the row inside its group: "Hue", "Saturation", "Luminance",
    /// "Balance", "Blending".
    public var rowLabel: String {
        switch self {
        case .range(_, let component): component.label
        case .balance: "Balance"
        case .blending: "Blending"
        }
    }

    public var minimum: Int {
        switch self {
        case .range(_, let component): component.minimum
        case .balance: -100
        case .blending: 0
        }
    }

    public var maximum: Int {
        switch self {
        case .range(_, let component): component.maximum
        case .balance, .blending: 100
        }
    }

    /// The value of a photo that was never graded. Blending is 50 (user decision U-4, ADR-053
    /// item 2: new edits start at 50; an imported photo keeps the value it came with).
    public var defaultValue: Int { self == .blending ? ColorGradeValues.defaultBlending : 0 }

    /// True for a hue: the value is an angle, so 359 + 1 is 0 and 0 − 1 is 359.
    public var wraps: Bool {
        if case .range(_, .hue) = self { return true }
        return false
    }

    /// A value brought into the field's range: a hue wraps around the circle, every other field
    /// is clamped.
    public func normalized(_ value: Int) -> Int {
        if wraps {
            let period = maximum - minimum + 1
            return ((value - minimum) % period + period) % period + minimum
        }
        return min(max(value, minimum), maximum)
    }
}

/// The hue, saturation and luminance of one range.
public struct GradeRangeValues: Sendable, Hashable, CustomStringConvertible {
    public static let zero = GradeRangeValues(unchecked: 0, 0, 0)

    public let hue: Int
    public let saturation: Int
    public let luminance: Int

    fileprivate init(unchecked hue: Int, _ saturation: Int, _ luminance: Int) {
        self.hue = hue
        self.saturation = saturation
        self.luminance = luminance
    }

    /// Validation before any graph execution: hue 0…359, saturation 0…100, luminance −100…100,
    /// else `invalidInput`. A hue is never wrapped here: stored bytes must already be in range.
    public init(hue: Int = 0, saturation: Int = 0, luminance: Int = 0) throws(PhotoError) {
        for (component, value) in [(GradeComponent.hue, hue), (.saturation, saturation), (.luminance, luminance)] {
            guard (component.minimum...component.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic:
                    "colorGrade \(component.rawValue) \(value) is outside \(component.minimum)...\(component.maximum)")
            }
        }
        self.init(unchecked: hue, saturation, luminance)
    }

    public subscript(component: GradeComponent) -> Int {
        switch component {
        case .hue: hue
        case .saturation: saturation
        case .luminance: luminance
        }
    }

    fileprivate func with(_ component: GradeComponent, normalized value: Int) -> GradeRangeValues {
        GradeRangeValues(unchecked: component == .hue ? value : hue, component == .saturation ? value : saturation,
                         component == .luminance ? value : luminance)
    }

    /// Saturation and luminance both 0: the range changes no pixel, whatever its hue.
    public var isRenderIdentity: Bool { saturation == 0 && luminance == 0 }

    public var description: String { "(\(hue), \(saturation), \(luminance))" }
}

/// The parameters of `colorGrade` v1 (OP-GRADE-1; operator sheets 0.10 and 3; ADR-053 item 2):
/// shadows, midtones, highlights and global (hue 0…359, saturation 0…100, luminance −100…100
/// each), Balance −100…100 and Blending 0…100. All are **Lightroom's numbers**; the operator
/// runs after the color mixer, in the pinned Oklab of the working image. No pixel match with
/// Lightroom is claimed for any value, and the direction of Balance and the meaning of the hue
/// wheel are unverified against Lightroom (C-11, Q-10).
///
/// **Recipe identity and render identity differ (operator sheet 0.6, C-20).** The operation is
/// in the recipe when any stored value differs from its default (hue, saturation, luminance and
/// Balance 0; Blending 50), so a hue set while its saturation is still 0, a Balance or a
/// Blending survive a reopen. Its graph node exists only when it changes pixels: when a
/// saturation or a luminance is not 0.
public struct ColorGradeValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "colorGrade"
    public static let algorithmVersion = 1
    /// The Blending of a photo that was never graded (U-4).
    public static let defaultBlending = 50
    /// Arrow-key step and Shift+arrow fine step (brief section 7; to be verified against Lightroom).
    public static let keyboardStep = 5
    public static let fineStep = 1

    public static let identity = ColorGradeValues(
        unchecked: .zero, midtones: .zero, highlights: .zero, global: .zero, balance: 0, blending: ColorGradeValues.defaultBlending
    )

    public let shadows: GradeRangeValues
    public let midtones: GradeRangeValues
    public let highlights: GradeRangeValues
    public let global: GradeRangeValues
    public let balance: Int
    public let blending: Int

    private init(unchecked shadows: GradeRangeValues, midtones: GradeRangeValues, highlights: GradeRangeValues, global: GradeRangeValues,
                 balance: Int, blending: Int) {
        self.shadows = shadows
        self.midtones = midtones
        self.highlights = highlights
        self.global = global
        self.balance = balance
        self.blending = blending
    }

    /// Validation before any graph execution: Balance −100…100 and Blending 0…100, else
    /// `invalidInput` (the ranges validate themselves).
    public init(shadows: GradeRangeValues = .zero, midtones: GradeRangeValues = .zero, highlights: GradeRangeValues = .zero,
                global: GradeRangeValues = .zero, balance: Int = 0, blending: Int = ColorGradeValues.defaultBlending) throws(PhotoError) {
        for (field, value) in [(GradeField.balance, balance), (.blending, blending)] {
            guard (field.minimum...field.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "colorGrade \(field.token) \(value) is outside \(field.minimum)...\(field.maximum)")
            }
        }
        self.init(unchecked: shadows, midtones: midtones, highlights: highlights, global: global, balance: balance, blending: blending)
    }

    public subscript(range: GradeRange) -> GradeRangeValues {
        switch range {
        case .shadows: shadows
        case .midtones: midtones
        case .highlights: highlights
        case .global: global
        }
    }

    public subscript(field: GradeField) -> Int {
        switch field {
        case .range(let range, let component): self[range][component]
        case .balance: balance
        case .blending: blending
        }
    }

    /// The same values with one field changed (a hue wraps around the circle; every other field
    /// is clamped to its range).
    public func with(_ field: GradeField, _ value: Int) -> ColorGradeValues {
        let normalized = field.normalized(value)
        switch field {
        case .range(let range, let component):
            let changed = self[range].with(component, normalized: normalized)
            return ColorGradeValues(
                unchecked: range == .shadows ? changed : shadows, midtones: range == .midtones ? changed : midtones,
                highlights: range == .highlights ? changed : highlights, global: range == .global ? changed : global,
                balance: balance, blending: blending
            )
        case .balance:
            return ColorGradeValues(unchecked: shadows, midtones: midtones, highlights: highlights, global: global,
                                    balance: normalized, blending: blending)
        case .blending:
            return ColorGradeValues(unchecked: shadows, midtones: midtones, highlights: highlights, global: global,
                                    balance: balance, blending: normalized)
        }
    }

    /// Every value at its default (Blending 50, everything else 0): the operation is absent from
    /// the recipe.
    public var isRecipeIdentity: Bool { self == .identity }

    /// No graph node: every saturation and every luminance is 0 (stored hues, Balance and
    /// Blending are inert then).
    public var isRenderIdentity: Bool { GradeRange.allCases.allSatisfy { self[$0].isRenderIdentity } }

    public var description: String {
        "shadows \(shadows), midtones \(midtones), highlights \(highlights), global \(global), balance \(balance), blending \(blending)"
    }
}

/// The encoder element of one `colorGrade` operation (version 1):
/// `{"id":"colorGrade","params":{"balance":15,"blending":100,"global":{"hue":0,"lum":0,"sat":0},"highlights":{"hue":47,"lum":0,"sat":5},"midtones":{"hue":0,"lum":0,"sat":0},"shadows":{"hue":215,"lum":0,"sat":5}},"version":1}`.
/// All six keys, and all three keys of each range, are always present; the strict decoder
/// requires exactly them.
public struct ColorGradeOperationElement: Sendable, Hashable, Encodable {
    public let grade: ColorGradeValues

    public init(_ grade: ColorGradeValues) {
        self.grade = grade
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct RangeParameters: Encodable {
        let hue: Int
        let lum: Int
        let sat: Int

        init(_ values: GradeRangeValues) {
            hue = values.hue
            lum = values.luminance
            sat = values.saturation
        }
    }

    private struct Parameters: Encodable {
        let balance: Int
        let blending: Int
        let global: RangeParameters
        let highlights: RangeParameters
        let midtones: RangeParameters
        let shadows: RangeParameters
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ColorGradeValues.operationID, forKey: .id)
        try container.encode(
            Parameters(balance: grade.balance, blending: grade.blending, global: RangeParameters(grade.global),
                       highlights: RangeParameters(grade.highlights), midtones: RangeParameters(grade.midtones),
                       shadows: RangeParameters(grade.shadows)),
            forKey: .params
        )
        try container.encode(ColorGradeValues.algorithmVersion, forKey: .version)
    }
}

/// The label of a recovered grading gesture (launch recovery names the recovered step from the
/// checkpointed recipe, which stores no label).
public enum ColorGradeLabels {
    /// The label of the gesture that changed the grading from `base` to `recipe`: the field's
    /// label when exactly one field differs ("Shadows Hue"), else nil.
    public static func gestureLabel(from base: ColorGradeValues, to grade: ColorGradeValues) -> String? {
        let changed = GradeField.allFields.filter { base[$0] != grade[$0] }
        return changed.count == 1 ? changed[0].label : nil
    }
}
