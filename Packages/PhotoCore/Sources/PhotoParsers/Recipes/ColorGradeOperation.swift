/// One range of a decoded `colorGrade` operation: hue 0…359, saturation 0…100, luminance −100…100.
public struct ParsedGradeRange: Sendable, Hashable {
    public let hue: Int
    public let saturation: Int
    public let luminance: Int

    public init(hue: Int, saturation: Int, luminance: Int) {
        self.hue = hue
        self.saturation = saturation
        self.luminance = luminance
    }

    /// The default of a range: every value 0.
    public var isDefault: Bool { hue == 0 && saturation == 0 && luminance == 0 }
}

/// The parameter parser of the S12 operation (graph v3; S10–S15 operator sheets 0.10 and 3):
///
/// - `colorGrade` version 1: `params` is exactly `{balance, blending, global, highlights,
///   midtones, shadows}`. Each of the four ranges is exactly `{hue, lum, sat}` with `hue` an
///   integer in 0…359, `sat` in 0…100 and `lum` in −100…100. `balance` is an integer in
///   −100…100 and `blending` in 0…100.
/// - Every value at its default (hue, sat, lum and balance 0; **blending 50**) is malformed: it
///   is encoded as no operation. A recipe may carry hues, a balance or a blending while every
///   saturation and luminance is 0: they are stored, not rendered (operator sheet 0.6), and this
///   parser reads them like the others.
///
/// Everything else (a missing or extra key, a fraction, hue 360, a range that is not an object)
/// is malformed. Whether a build can render the operation is the caller's decision (the
/// catalog's recipe codec checks the graph registry).
extension RecipeDecoder {
    public static let colorGradeKeys: Set<String> = ["balance", "blending", "global", "highlights", "midtones", "shadows"]
    public static let colorGradeRangeKeys: Set<String> = ["hue", "lum", "sat"]
    /// The blending of an operation that was never touched (ADR-053 item 2).
    public static let colorGradeDefaultBlending = 50

    /// `colorGrade` version 1.
    static func colorGradeOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "colorGrade params must be an object") }
        try requireKeys(params, colorGradeKeys, context: "colorGrade params")
        let shadows = try gradeRange(params["shadows"], context: "colorGrade shadows")
        let midtones = try gradeRange(params["midtones"], context: "colorGrade midtones")
        let highlights = try gradeRange(params["highlights"], context: "colorGrade highlights")
        let global = try gradeRange(params["global"], context: "colorGrade global")
        let balance = try rangedInteger(params["balance"], -100, 100, context: "colorGrade balance")
        let blending = try rangedInteger(params["blending"], 0, 100, context: "colorGrade blending")
        let allDefault = shadows.isDefault && midtones.isDefault && highlights.isDefault && global.isDefault
            && balance == 0 && blending == colorGradeDefaultBlending
        guard !allDefault else {
            throw ParseFailure(.malformed, "colorGrade with every value at its default is encoded as no operation")
        }
        return .colorGrade(shadows: shadows, midtones: midtones, highlights: highlights, global: global, balance: balance, blending: blending)
    }

    /// One range: exactly `{hue, lum, sat}`.
    static func gradeRange(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> ParsedGradeRange {
        guard case .object(let range) = value else { throw ParseFailure(.malformed, "\(context) must be an object") }
        try requireKeys(range, colorGradeRangeKeys, context: context)
        return ParsedGradeRange(
            hue: try rangedInteger(range["hue"], 0, 359, context: "\(context) hue"),
            saturation: try rangedInteger(range["sat"], 0, 100, context: "\(context) sat"),
            luminance: try rangedInteger(range["lum"], -100, 100, context: "\(context) lum")
        )
    }

    /// A JSON integer in `minimum…maximum` (a fraction, an exponent form that is not an integer
    /// or a value outside the range is malformed).
    static func rangedInteger(_ value: StrictJSONValue?, _ minimum: Int64, _ maximum: Int64, context: String) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard integer >= minimum, integer <= maximum else { throw ParseFailure(.malformed, "\(context) is outside \(minimum)...\(maximum)") }
        return Int(integer)
    }
}
