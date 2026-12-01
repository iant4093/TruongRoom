/// The parameter parsers of the two S13 operations (S10–S15 operator sheet 0.10; graph v3).
///
/// `sharpen` version 1: `params` is exactly `{amount, detail, masking, radiusTenths}`:
/// - `amount` a JSON integer in 0…150, `radiusTenths` in 5…30 (tenths of a pixel), `detail` and
///   `masking` in 0…100;
/// - all four at their defaults (0, 10, 25, 0) is malformed: the default operation is encoded as
///   no operation. (A stored Radius, Detail or Masking with Amount 0 is valid: recipe identity is
///   not render identity, operator sheet 0.6.)
///
/// `noiseReduction` version 1: `params` is exactly `{color, colorDetail, colorSmoothness,
/// luminance, luminanceContrast, luminanceDetail}`, each a JSON integer in 0…100;
/// - all six at their defaults (25, 50, 50, 0, 0, 50) is malformed, for the same reason.
/// - `luminanceDetail`, `colorDetail` and `colorSmoothness` are reserved fields of the schema
///   (no provider control: ADR-058 item 3, ADR-053 item 1): this parser reads them like the
///   others; whether a build can render a non-default value is the caller's decision (the
///   catalog's recipe codec refuses them).
///
/// A fraction, an exponent form that is not an integer, a string, a missing or an extra key is
/// malformed.
extension RecipeDecoder {
    public static let sharpenKeys: Set<String> = ["amount", "detail", "masking", "radiusTenths"]
    public static let sharpenAmountRange: ClosedRange<Int64> = 0...150
    public static let sharpenRadiusTenthsRange: ClosedRange<Int64> = 5...30
    public static let sharpenPercentRange: ClosedRange<Int64> = 0...100
    /// The defaults in the order amount, radiusTenths, detail, masking.
    public static let sharpenDefaults: [Int] = [0, 10, 25, 0]

    public static let noiseReductionKeys: Set<String> = [
        "color", "colorDetail", "colorSmoothness", "luminance", "luminanceContrast", "luminanceDetail",
    ]
    public static let noiseReductionRange: ClosedRange<Int64> = 0...100
    /// The defaults in the order luminance, luminanceDetail, luminanceContrast, color, colorDetail, colorSmoothness.
    public static let noiseReductionDefaults: [Int] = [0, 50, 0, 25, 50, 50]

    static func sharpenOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "sharpen params must be an object") }
        try requireKeys(params, sharpenKeys, context: "sharpen params")
        let amount = try detailInteger(params["amount"], range: sharpenAmountRange, operation: "sharpen", context: "amount")
        let radiusTenths = try detailInteger(params["radiusTenths"], range: sharpenRadiusTenthsRange, operation: "sharpen", context: "radiusTenths")
        let detail = try detailInteger(params["detail"], range: sharpenPercentRange, operation: "sharpen", context: "detail")
        let masking = try detailInteger(params["masking"], range: sharpenPercentRange, operation: "sharpen", context: "masking")
        guard [amount, radiusTenths, detail, masking] != sharpenDefaults else {
            throw ParseFailure(.malformed, "sharpen with every field at its default is encoded as no operation")
        }
        return .sharpen(amount: amount, radiusTenths: radiusTenths, detail: detail, masking: masking)
    }

    static func noiseReductionOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "noiseReduction params must be an object") }
        try requireKeys(params, noiseReductionKeys, context: "noiseReduction params")
        func field(_ name: String) throws(ParseFailure) -> Int {
            try detailInteger(params[name], range: noiseReductionRange, operation: "noiseReduction", context: name)
        }
        let luminance = try field("luminance")
        let luminanceDetail = try field("luminanceDetail")
        let luminanceContrast = try field("luminanceContrast")
        let color = try field("color")
        let colorDetail = try field("colorDetail")
        let colorSmoothness = try field("colorSmoothness")
        guard [luminance, luminanceDetail, luminanceContrast, color, colorDetail, colorSmoothness] != noiseReductionDefaults else {
            throw ParseFailure(.malformed, "noiseReduction with every field at its default is encoded as no operation")
        }
        return .noiseReduction(luminance: luminance, luminanceDetail: luminanceDetail, luminanceContrast: luminanceContrast,
                               color: color, colorDetail: colorDetail, colorSmoothness: colorSmoothness)
    }

    /// One S13 number: a JSON integer inside its range.
    static func detailInteger(_ value: StrictJSONValue?, range: ClosedRange<Int64>, operation: String, context: String)
        throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(operation) \(context) must be an integer")
        }
        guard range.contains(integer) else {
            throw ParseFailure(.malformed, "\(operation) \(context) is outside \(range.lowerBound)...\(range.upperBound)")
        }
        return Int(integer)
    }
}
