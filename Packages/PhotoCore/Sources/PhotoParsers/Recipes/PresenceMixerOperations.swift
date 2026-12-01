/// The parameter parsers of the S10 operations (graph v3; S10–S15 operator sheets 0.10):
///
/// - `presence` version 1: `params` is exactly `{saturation, vibrance}`, each an integer in
///   −100…100, not both zero (an operation whose every stored value is its default is encoded
///   as no operation).
/// - `colorMixer` version 1: `params` is exactly `{gray, hue, luminance, mode, saturation}`.
///   `mode` is `"color"` or `"grayscale"`; each of the four lists has exactly eight integers in
///   −100…100 (bands red, orange, yellow, green, aqua, blue, purple, magenta). `"color"` with
///   every value zero is malformed (it is encoded as no operation). A recipe may carry B&W mix
///   values in color mode and HSL values in grayscale mode: they are stored, not rendered
///   (operator sheet 0.6), and this parser reads them like the others.
///
/// Everything else (a missing or extra key, a fraction, a ninth value, another mode string) is
/// malformed. Whether a build can render the operation is the caller's decision (the catalog's
/// recipe codec checks the graph registry).
extension RecipeDecoder {
    public static let presenceKeys: Set<String> = ["saturation", "vibrance"]
    public static let colorMixerKeys: Set<String> = ["gray", "hue", "luminance", "mode", "saturation"]
    public static let colorMixerModes: Set<String> = ["color", "grayscale"]
    public static let colorMixerBandCount = 8

    /// `presence` version 1.
    static func presenceOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "presence params must be an object") }
        try requireKeys(params, presenceKeys, context: "presence params")
        let saturation = try boundedInteger(params["saturation"], context: "presence saturation")
        let vibrance = try boundedInteger(params["vibrance"], context: "presence vibrance")
        guard saturation != 0 || vibrance != 0 else {
            throw ParseFailure(.malformed, "presence with every field 0 is encoded as no operation")
        }
        return .presence(saturation: saturation, vibrance: vibrance)
    }

    /// `colorMixer` version 1.
    static func colorMixerOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "colorMixer params must be an object") }
        try requireKeys(params, colorMixerKeys, context: "colorMixer params")
        guard case .string(let mode) = params["mode"] else { throw ParseFailure(.malformed, "colorMixer mode must be a string") }
        guard colorMixerModes.contains(mode) else { throw ParseFailure(.malformed, "colorMixer mode is not color or grayscale") }
        let hue = try bandList(params["hue"], context: "colorMixer hue")
        let saturation = try bandList(params["saturation"], context: "colorMixer saturation")
        let luminance = try bandList(params["luminance"], context: "colorMixer luminance")
        let gray = try bandList(params["gray"], context: "colorMixer gray")
        let allZero = (hue + saturation + luminance + gray).allSatisfy { $0 == 0 }
        guard mode != "color" || !allZero else {
            throw ParseFailure(.malformed, "colorMixer in color mode with every value 0 is encoded as no operation")
        }
        return .colorMixer(mode: mode, hue: hue, saturation: saturation, luminance: luminance, gray: gray)
    }

    /// Exactly eight integers in −100…100.
    static func bandList(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> [Int] {
        guard case .array(let elements) = value else { throw ParseFailure(.malformed, "\(context) must be an array") }
        guard elements.count == colorMixerBandCount else {
            throw ParseFailure(.malformed, "\(context) must have exactly \(colorMixerBandCount) values")
        }
        var values: [Int] = []
        values.reserveCapacity(colorMixerBandCount)
        for element in elements {
            values.append(try boundedInteger(element, context: context))
        }
        return values
    }

    /// A JSON integer in −100…100 (a fraction, an exponent form or a value outside the range is
    /// malformed).
    static func boundedInteger(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard integer >= -100, integer <= 100 else { throw ParseFailure(.malformed, "\(context) is outside -100...100") }
        return Int(integer)
    }
}
