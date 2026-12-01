import Foundation

/// The structural mapping between Camera Raw settings names (`crs:`) and the fields of
/// `colorGrade` v1 (S10–S15 operator sheets section 3 "XMP" and section 8; Q05 field table rows
/// FT-117 … FT-130). Pure and free of UI, parsing and rendering, so the preset slice (S22) and
/// the Lightroom catalog import can adopt it as it is.
///
/// **Status: structural, unverified against Lightroom.** It says which stored number goes to
/// which field. It makes no claim that a photo then looks as it does in Lightroom: the operator
/// is our own, the direction of Balance follows Adobe's help text only (C-11), and the meaning
/// of the hue number is recalled, not measured (Q-10; ADR-049 item 5 forbids reference runs).
///
/// Facts the mapping relies on (observed, Q05 C-03 and C-15):
/// - At process version 15.4 the shadow and highlight wheels are stored **only** under
///   `SplitToningShadowHue/Saturation`, `SplitToningHighlightHue/Saturation` and
///   `SplitToningBalance`. These are the current storage, not a legacy form: there is one
///   operator and one mapping.
/// - `ColorGradeMidtone*`, `ColorGradeGlobal*`, `ColorGradeShadowLum`, `ColorGradeHighlightLum`
///   and `ColorGradeBlending` carry the remaining fields.
///
/// Rules:
/// - A name that is absent leaves its field untouched. In particular a preset without
///   `ColorGradeBlending` leaves Blending as it is (Q05 OQ-05), and an imported photo keeps the
///   Blending it came with (ADR-053 item 2); only a photo that was never graded has 50.
/// - A hue of 360 is the same angle as 0 and is stored as 0 (the recipe keeps 0…359).
/// - A value outside its range is rejected and reported; the field is left untouched. Nothing
///   is clamped silently.
/// - Export writes every one of the fourteen names, the `SplitToning*` names for the shadow and
///   highlight hue and saturation and for Balance.
public enum ColorGradeXMP {
    /// One row: a `crs:` name (without the prefix) and the field it stores.
    public struct Row: Sendable, Hashable {
        public let name: String
        public let field: GradeField
        /// The Q05 field-table row ("FT-117").
        public let fieldTableID: String
    }

    /// The fourteen rows in field-table order (FT-117 … FT-130).
    public static let rows: [Row] = [
        Row(name: "SplitToningShadowHue", field: .range(.shadows, .hue), fieldTableID: "FT-117"),
        Row(name: "SplitToningShadowSaturation", field: .range(.shadows, .saturation), fieldTableID: "FT-118"),
        Row(name: "SplitToningHighlightHue", field: .range(.highlights, .hue), fieldTableID: "FT-119"),
        Row(name: "SplitToningHighlightSaturation", field: .range(.highlights, .saturation), fieldTableID: "FT-120"),
        Row(name: "SplitToningBalance", field: .balance, fieldTableID: "FT-121"),
        Row(name: "ColorGradeMidtoneHue", field: .range(.midtones, .hue), fieldTableID: "FT-122"),
        Row(name: "ColorGradeMidtoneSat", field: .range(.midtones, .saturation), fieldTableID: "FT-123"),
        Row(name: "ColorGradeMidtoneLum", field: .range(.midtones, .luminance), fieldTableID: "FT-124"),
        Row(name: "ColorGradeShadowLum", field: .range(.shadows, .luminance), fieldTableID: "FT-125"),
        Row(name: "ColorGradeHighlightLum", field: .range(.highlights, .luminance), fieldTableID: "FT-126"),
        Row(name: "ColorGradeGlobalHue", field: .range(.global, .hue), fieldTableID: "FT-127"),
        Row(name: "ColorGradeGlobalSat", field: .range(.global, .saturation), fieldTableID: "FT-128"),
        Row(name: "ColorGradeGlobalLum", field: .range(.global, .luminance), fieldTableID: "FT-129"),
        Row(name: "ColorGradeBlending", field: .blending, fieldTableID: "FT-130"),
    ]

    /// The names this mapping owns.
    public static let names: Set<String> = Set(rows.map(\.name))

    /// The field a name stores; nil for a name this mapping does not own.
    public static func field(named name: String) -> GradeField? {
        rows.first { $0.name == name }?.field
    }

    /// The name a field is written under at export.
    public static func name(of field: GradeField) -> String {
        // Every field has exactly one row (`S12DomainTests` checks the table is a bijection).
        rows.first { $0.field == field }?.name ?? ""
    }

    /// The hue value XMP may carry in addition to 0…359: the full turn, the same angle as 0.
    public static let fullTurnHue = 360

    /// A setting that was present but not applied.
    public struct Rejection: Sendable, Hashable {
        public let name: String
        public let value: Int
        /// "outside 0...100".
        public let reason: String
    }

    /// The result of applying settings to a photo's grading values.
    public struct Mapped: Sendable, Hashable {
        public let values: ColorGradeValues
        /// The names that were present and applied, in table order (a name whose value equals
        /// the field's current value is applied too: it is part of the preset).
        public let applied: [String]
        public let rejected: [Rejection]
    }

    /// Applies the settings that are present (`name → integer`, names without the `crs:` prefix)
    /// to `base`. Names this mapping does not own are ignored (they belong to other operations).
    public static func applying(_ settings: [String: Int], to base: ColorGradeValues) -> Mapped {
        var values = base
        var applied: [String] = []
        var rejected: [Rejection] = []
        for row in rows {
            guard let raw = settings[row.name] else { continue }
            let value = row.field.wraps && raw == fullTurnHue ? 0 : raw
            guard (row.field.minimum...row.field.maximum).contains(value) else {
                rejected.append(Rejection(name: row.name, value: raw, reason: "outside \(row.field.minimum)...\(row.field.maximum)"))
                continue
            }
            values = values.with(row.field, value)
            applied.append(row.name)
        }
        return Mapped(values: values, applied: applied, rejected: rejected)
    }

    /// One setting to write.
    public struct Setting: Sendable, Hashable {
        public let name: String
        public let value: Int
    }

    /// All fourteen settings of these values, in table order (export writes every name, so a
    /// reader never has to guess a default).
    public static func settings(of values: ColorGradeValues) -> [Setting] {
        rows.map { Setting(name: $0.name, value: values[$0.field]) }
    }

    /// The integer an XMP attribute value stands for: an optional `+` or `-` and one to three
    /// digits ("+15", "-20", "215"). Anything else is nil (the caller reports it).
    public static func integer(_ text: String) -> Int? {
        var body = Substring(text)
        var negative = false
        if let first = body.first, first == "+" || first == "-" {
            negative = first == "-"
            body = body.dropFirst()
        }
        guard !body.isEmpty, body.count <= 3, body.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let magnitude = Int(body) else { return nil }
        return negative ? -magnitude : magnitude
    }
}
