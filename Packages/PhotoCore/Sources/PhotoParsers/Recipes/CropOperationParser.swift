/// `crop` version 1 (OP-CROP-GEOM-1; S16 brief section 1), parsed from untrusted recipe bytes.
///
/// `params` is exactly `{angle, aspect, bottom, constrain, flipH, left, quarterTurns, right, top}`:
/// - `left`, `top`, `right`, `bottom`: numbers that are the binary64 nearest an exact millionth,
///   with `0 ≤ left < right ≤ 1` and `0 ≤ top < bottom ≤ 1` (fractions of the straightened
///   frame T);
/// - `angle`: the binary64 nearest an exact hundredth of a degree within ±45;
/// - `aspect`: `"free"`, `"original"`, or exactly `{"h": Int, "w": Int}`, each 1…9999 and reduced;
/// - `quarterTurns`: an integer 0…3; `flipH`, `constrain`: booleans.
/// Every field at its default (the whole frame, angle 0, aspect `original`, no turn, no flip,
/// constrain off, ADR-067) is malformed: identity is encoded as no operation.
public struct ParsedCrop: Sendable, Hashable {
    public enum Aspect: Sendable, Hashable {
        case free
        case original
        case ratio(width: Int, height: Int)
    }

    /// Edges in millionths.
    public let left: Int
    public let top: Int
    public let right: Int
    public let bottom: Int
    public let angleHundredths: Int
    public let aspect: Aspect
    public let quarterTurns: Int
    public let flipH: Bool
    public let constrain: Bool

    public init(left: Int, top: Int, right: Int, bottom: Int, angleHundredths: Int, aspect: Aspect, quarterTurns: Int, flipH: Bool, constrain: Bool) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
        self.angleHundredths = angleHundredths
        self.aspect = aspect
        self.quarterTurns = quarterTurns
        self.flipH = flipH
        self.constrain = constrain
    }

    /// Every field at its default (never decoded: identity is encoded as no operation).
    public var isDefault: Bool {
        left == 0 && top == 0 && right == RecipeDecoder.cropUnits && bottom == RecipeDecoder.cropUnits && angleHundredths == 0
            && aspect == .original && quarterTurns == 0 && !flipH && !constrain
    }
}

extension RecipeDecoder {
    public static let cropKeys: Set<String> = ["angle", "aspect", "bottom", "constrain", "flipH", "left", "quarterTurns", "right", "top"]
    /// Edge units per side (millionths).
    public static let cropUnits = 1_000_000
    public static let cropMaximumAspectTerm = 9999

    /// `crop` version 1 (see ``ParsedCrop``).
    static func cropOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "crop params must be an object") }
        try requireKeys(params, cropKeys, context: "crop params")
        let left = try cropEdge(params["left"], context: "left")
        let top = try cropEdge(params["top"], context: "top")
        let right = try cropEdge(params["right"], context: "right")
        let bottom = try cropEdge(params["bottom"], context: "bottom")
        guard left < right else { throw ParseFailure(.malformed, "crop left is not less than right") }
        guard top < bottom else { throw ParseFailure(.malformed, "crop top is not less than bottom") }
        guard case .number(let angleNumber) = params["angle"] else { throw ParseFailure(.malformed, "crop angle must be a number") }
        let angle = try cropAngleHundredths(angleNumber)
        let aspect = try cropAspect(params["aspect"])
        guard case .number(let turnsNumber) = params["quarterTurns"], let turns = turnsNumber.int64, (0...3).contains(turns) else {
            throw ParseFailure(.malformed, "crop quarterTurns must be an integer 0...3")
        }
        guard case .bool(let flipH) = params["flipH"] else { throw ParseFailure(.malformed, "crop flipH must be a boolean") }
        guard case .bool(let constrain) = params["constrain"] else { throw ParseFailure(.malformed, "crop constrain must be a boolean") }
        let crop = ParsedCrop(left: left, top: top, right: right, bottom: bottom, angleHundredths: angle, aspect: aspect,
                              quarterTurns: Int(turns), flipH: flipH, constrain: constrain)
        guard !crop.isDefault else { throw ParseFailure(.malformed, "crop with every field at its default is encoded as no operation") }
        return .crop(crop)
    }

    /// An edge: the binary64 nearest `n / 1 000 000` for an integer `n` in 0…1 000 000.
    static func cropEdge(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> Int {
        guard case .number(let number) = value else { throw ParseFailure(.malformed, "crop \(context) must be a number") }
        let scaled = (number.value * Double(cropUnits)).rounded(.toNearestOrAwayFromZero)
        guard scaled >= 0, scaled <= Double(cropUnits) else { throw ParseFailure(.malformed, "crop \(context) is outside 0...1") }
        let units = Int(scaled)
        guard Double(units) / Double(cropUnits) == number.value else {
            throw ParseFailure(.malformed, "crop \(context) is not an exact multiple of 0.000001")
        }
        return units
    }

    /// The angle: the binary64 nearest `h / 100` for an integer `h` in −4500…4500.
    static func cropAngleHundredths(_ number: StrictJSONNumber) throws(ParseFailure) -> Int {
        let scaled = (number.value * 100).rounded(.toNearestOrAwayFromZero)
        guard scaled >= -4500, scaled <= 4500 else { throw ParseFailure(.malformed, "crop angle is outside -45...+45 degrees") }
        let hundredths = Int(scaled)
        guard Double(hundredths) / 100 == number.value else { throw ParseFailure(.malformed, "crop angle is not an exact multiple of 0.01 degrees") }
        return hundredths
    }

    static func cropAspect(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedCrop.Aspect {
        switch value {
        case .string(let text) where text == "free": return .free
        case .string(let text) where text == "original": return .original
        case .object(let ratio):
            try requireKeys(ratio, ["h", "w"], context: "crop aspect")
            guard case .number(let w) = ratio["w"], let width = w.int64, case .number(let h) = ratio["h"], let height = h.int64 else {
                throw ParseFailure(.malformed, "crop aspect terms must be integers")
            }
            guard (1...Int64(cropMaximumAspectTerm)).contains(width), (1...Int64(cropMaximumAspectTerm)).contains(height) else {
                throw ParseFailure(.malformed, "crop aspect terms are outside 1...9999")
            }
            guard greatestCommonDivisor(width, height) == 1 else { throw ParseFailure(.malformed, "crop aspect is not reduced") }
            return .ratio(width: Int(width), height: Int(height))
        default:
            throw ParseFailure(.malformed, "crop aspect must be \"free\", \"original\" or {h, w}")
        }
    }

    static func greatestCommonDivisor(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a, y = b
        while y != 0 { (x, y) = (y, x % y) }
        return x
    }
}
