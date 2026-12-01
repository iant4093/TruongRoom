/// The parameter parser of the S14 operation (S10–S15 operator sheet 0.10; graph v3).
///
/// `detailBand` versions 1 and 2 (ADR-095.3: the same parameters; the version selects the
/// operator): `params` is exactly `{clarity, texture}`, each a JSON integer in
/// −100…100. Both at 0 is malformed: the identity operation is encoded as no operation. A
/// fraction, an exponent form that is not an integer, a string, a missing or an extra key is
/// malformed.
///
/// `dehaze` has its own parser since ADR-130 (`DehazeOperationParser.swift`).
extension RecipeDecoder {
    public static let detailBandKeys: Set<String> = ["clarity", "texture"]
    public static let detailBandRange: ClosedRange<Int64> = -100...100

    static func detailBandOperation(_ value: StrictJSONValue?, version: Int) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "detailBand params must be an object") }
        try requireKeys(params, detailBandKeys, context: "detailBand params")
        let clarity = try detailInteger(params["clarity"], range: detailBandRange, operation: "detailBand", context: "clarity")
        let texture = try detailInteger(params["texture"], range: detailBandRange, operation: "detailBand", context: "texture")
        guard clarity != 0 || texture != 0 else {
            throw ParseFailure(.malformed, "detailBand with clarity and texture at 0 is encoded as no operation")
        }
        return .detailBand(clarity: clarity, texture: texture, version: version)
    }
}
