/// The parameter parser of `whiteBalance` version 1 (S08; S08/S09 operator sheet 0.6; graph v2
/// and later, first in the canonical order).
///
/// `params` is exactly `{mode, temperature, tint}`:
/// - `mode` is the string `"custom"` or `"auto"`. `"asShot"` is malformed: As Shot is encoded as
///   no operation. Any other string is malformed (version 1 has no other mode; presets such as
///   Daylight come with a later version).
/// - `temperature` is a JSON integer in 2000…50000 (kelvin on the provider's scale).
/// - `tint` is a JSON integer in −150…150.
/// A fraction, an exponent form that is not an integer, a string, a missing or an extra key is
/// malformed. The mode only labels the popup; it does not change what the numbers mean.
extension RecipeDecoder {
    public static let whiteBalanceKeys: Set<String> = ["mode", "temperature", "tint"]
    public static let whiteBalanceModes: Set<String> = ["custom", "auto"]
    public static let whiteBalanceTemperatureRange: ClosedRange<Int64> = 2000...50000
    public static let whiteBalanceTintRange: ClosedRange<Int64> = -150...150

    static func whiteBalanceOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "whiteBalance params must be an object") }
        try requireKeys(params, whiteBalanceKeys, context: "whiteBalance params")
        guard case .string(let mode) = params["mode"] else { throw ParseFailure(.malformed, "whiteBalance mode must be a string") }
        guard mode != "asShot" else { throw ParseFailure(.malformed, "whiteBalance As Shot is encoded as no operation") }
        guard whiteBalanceModes.contains(mode) else { throw ParseFailure(.malformed, "whiteBalance mode is not custom or auto") }
        let temperature = try whiteBalanceInteger(params["temperature"], range: whiteBalanceTemperatureRange, context: "temperature")
        let tint = try whiteBalanceInteger(params["tint"], range: whiteBalanceTintRange, context: "tint")
        return .whiteBalance(mode: mode, temperature: temperature, tint: tint)
    }

    /// One `whiteBalance` number: a JSON integer inside its range.
    static func whiteBalanceInteger(_ value: StrictJSONValue?, range: ClosedRange<Int64>, context: String) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "whiteBalance \(context) must be an integer")
        }
        guard range.contains(integer) else {
            throw ParseFailure(.malformed, "whiteBalance \(context) is outside \(range.lowerBound)...\(range.upperBound)")
        }
        return Int(integer)
    }
}
