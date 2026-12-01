/// The parameter parser of `dehaze` (ADR-130; graph v3 slot `dehaze`).
///
/// `dehaze` version 1: `params` is exactly `{amount}`, a JSON integer in −100…100. Amount 0 is
/// malformed: the identity operation is encoded as no operation. A fraction, an exponent form that
/// is not an integer, a string, a missing or an extra key is malformed. A later version (a matched
/// Dehaze, ADR-130 item 3) has no case here until it ships, so it stays unsupported.
extension RecipeDecoder {
    public static let dehazeKeys: Set<String> = ["amount"]
    public static let dehazeRange: ClosedRange<Int64> = -100...100

    static func dehazeOperation(_ value: StrictJSONValue?, version: Int) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "dehaze params must be an object") }
        try requireKeys(params, dehazeKeys, context: "dehaze params")
        let amount = try detailInteger(params["amount"], range: dehazeRange, operation: "dehaze", context: "amount")
        guard amount != 0 else {
            throw ParseFailure(.malformed, "dehaze with amount 0 is encoded as no operation")
        }
        return .dehaze(amount: amount, version: version)
    }
}
