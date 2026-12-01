/// `perspective` versions 1 (candidate OP-PERSPECTIVE-1; S16 brief section 7, S16b) and 2
/// (OP-PERSPECTIVE-2, ADR-099.3: the same parameters; the version selects the model), parsed from
/// untrusted recipe bytes.
///
/// `params` is exactly `{aspect, horizontal, rotate, scale, vertical, x, y}`:
/// - `vertical`, `horizontal`, `aspect`: JSON integers −100…100;
/// - `scale`: a JSON integer 50…150;
/// - `rotate`: the binary64 nearest an exact tenth of a degree within ±10;
/// - `x`, `y`: the binary64 nearest an exact tenth within ±100.
/// Every field at its default (all 0, scale 100) is malformed: identity is encoded as no
/// operation. Values are returned in stored units (tenths for rotate, x and y).
public struct ParsedPerspective: Sendable, Hashable {
    public let vertical: Int
    public let horizontal: Int
    public let rotateTenths: Int
    public let aspect: Int
    public let scale: Int
    public let xTenths: Int
    public let yTenths: Int
    /// The operation version the recipe recorded (1 or 2).
    public let version: Int

    public init(vertical: Int, horizontal: Int, rotateTenths: Int, aspect: Int, scale: Int, xTenths: Int, yTenths: Int, version: Int = 1) {
        self.vertical = vertical
        self.horizontal = horizontal
        self.rotateTenths = rotateTenths
        self.aspect = aspect
        self.scale = scale
        self.xTenths = xTenths
        self.yTenths = yTenths
        self.version = version
    }

    /// Every field at its default (never decoded).
    public var isDefault: Bool {
        vertical == 0 && horizontal == 0 && rotateTenths == 0 && aspect == 0 && scale == 100 && xTenths == 0 && yTenths == 0
    }
}

extension RecipeDecoder {
    public static let perspectiveKeys: Set<String> = ["aspect", "horizontal", "rotate", "scale", "vertical", "x", "y"]

    /// `perspective` versions 1 and 2 (see ``ParsedPerspective``).
    static func perspectiveOperation(_ value: StrictJSONValue?, version: Int = 1) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "perspective params must be an object") }
        try requireKeys(params, perspectiveKeys, context: "perspective params")
        let vertical = try perspectiveInteger(params["vertical"], context: "vertical", range: -100...100)
        let horizontal = try perspectiveInteger(params["horizontal"], context: "horizontal", range: -100...100)
        let aspect = try perspectiveInteger(params["aspect"], context: "aspect", range: -100...100)
        let scale = try perspectiveInteger(params["scale"], context: "scale", range: 50...150)
        let rotate = try perspectiveTenths(params["rotate"], context: "rotate", range: -100...100)
        let x = try perspectiveTenths(params["x"], context: "x", range: -1000...1000)
        let y = try perspectiveTenths(params["y"], context: "y", range: -1000...1000)
        let parsed = ParsedPerspective(vertical: vertical, horizontal: horizontal, rotateTenths: rotate, aspect: aspect, scale: scale,
                                       xTenths: x, yTenths: y, version: version)
        guard !parsed.isDefault else {
            throw ParseFailure(.malformed, "perspective with every field at its default is encoded as no operation")
        }
        return .perspective(parsed)
    }

    /// A JSON integer within `range` (a fraction or an exponent form that is not an integer is
    /// malformed).
    static func perspectiveInteger(_ value: StrictJSONValue?, context: String, range: ClosedRange<Int64>) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "perspective \(context) must be an integer")
        }
        guard range.contains(integer) else {
            throw ParseFailure(.malformed, "perspective \(context) is outside \(range.lowerBound)...\(range.upperBound)")
        }
        return Int(integer)
    }

    /// The exact tenth a number stands for: the binary64 value must equal `Double(t) / 10` for an
    /// integer `t` within `range` (tenths).
    static func perspectiveTenths(_ value: StrictJSONValue?, context: String, range: ClosedRange<Int64>) throws(ParseFailure) -> Int {
        guard case .number(let number) = value else { throw ParseFailure(.malformed, "perspective \(context) must be a number") }
        let scaled = (number.value * 10).rounded(.toNearestOrAwayFromZero)
        guard scaled >= Double(range.lowerBound), scaled <= Double(range.upperBound) else {
            throw ParseFailure(.malformed, "perspective \(context) is out of range")
        }
        let tenths = Int(scaled)
        guard Double(tenths) / 10 == number.value else {
            throw ParseFailure(.malformed, "perspective \(context) is not an exact multiple of 0.1")
        }
        return tenths
    }
}
