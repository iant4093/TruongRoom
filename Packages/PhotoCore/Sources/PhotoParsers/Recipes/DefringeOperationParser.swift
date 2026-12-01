/// `defringe` version 1 (OP-DEFRINGE-1; S17d; S17 brief section 5), parsed from untrusted recipe
/// bytes. PhotoParsers imports no project module, so the values are returned in a plain structure;
/// the catalog codec maps them to Domain values (which validate again).
///
/// `defringe.params` is exactly
/// `{greenAmount, greenHueHi, greenHueLo, purpleAmount, purpleHueHi, purpleHueLo}`:
/// - the two amounts are integers in 0…20;
/// - the four hue endpoints are integers in 0…100, with each colour's `HueLo` not above its `HueHi`.
///
/// Every field at its default (amounts 0, purple 30 / 70, green 40 / 60) is malformed: that is
/// encoded as no operation. Everything else (a missing or extra key, a fraction, a value outside
/// its range, an inverted window) is malformed too.
public struct ParsedDefringe: Sendable, Hashable {
    public let purpleAmount: Int
    public let purpleHueLo: Int
    public let purpleHueHi: Int
    public let greenAmount: Int
    public let greenHueLo: Int
    public let greenHueHi: Int
}

extension RecipeDecoder {
    public static let defringeKeys: Set<String> = ["greenAmount", "greenHueHi", "greenHueLo", "purpleAmount", "purpleHueHi", "purpleHueLo"]
    /// PhotoDomain `DefringeValues.identity` (a Domain test compares the two).
    public static let defringeDefaults = ParsedDefringe(purpleAmount: 0, purpleHueLo: 30, purpleHueHi: 70, greenAmount: 0, greenHueLo: 40,
                                                        greenHueHi: 60)
    public static let defringeAmountMaximum: Int64 = 20
    public static let defringeHueMaximum: Int64 = 100

    /// `defringe` version 1 (see ``ParsedDefringe``).
    static func defringeOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "defringe params must be an object") }
        try requireKeys(params, defringeKeys, context: "defringe params")
        let parsed = ParsedDefringe(
            purpleAmount: try rangedInteger(params["purpleAmount"], 0, defringeAmountMaximum, context: "defringe purpleAmount"),
            purpleHueLo: try rangedInteger(params["purpleHueLo"], 0, defringeHueMaximum, context: "defringe purpleHueLo"),
            purpleHueHi: try rangedInteger(params["purpleHueHi"], 0, defringeHueMaximum, context: "defringe purpleHueHi"),
            greenAmount: try rangedInteger(params["greenAmount"], 0, defringeAmountMaximum, context: "defringe greenAmount"),
            greenHueLo: try rangedInteger(params["greenHueLo"], 0, defringeHueMaximum, context: "defringe greenHueLo"),
            greenHueHi: try rangedInteger(params["greenHueHi"], 0, defringeHueMaximum, context: "defringe greenHueHi")
        )
        guard parsed.purpleHueLo <= parsed.purpleHueHi, parsed.greenHueLo <= parsed.greenHueHi else {
            throw ParseFailure(.malformed, "a defringe hue window has its low endpoint above its high endpoint")
        }
        guard parsed != defringeDefaults else {
            throw ParseFailure(.malformed, "defringe with every field at its default is encoded as no operation")
        }
        return .defringe(parsed)
    }
}
