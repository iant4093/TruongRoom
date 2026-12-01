/// The decoded parameters of `toneCurve` version 1 (PhotoParsers imports no project module, so
/// the catalog's recipe codec maps this to the Domain values).
public struct ParsedToneCurve: Sendable, Hashable {
    /// One knot: both coordinates in 0…255.
    public struct Knot: Sendable, Hashable {
        public let x: Int
        public let y: Int

        public init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }
    }

    public let master: [Knot]
    public let red: [Knot]
    public let green: [Knot]
    public let blue: [Knot]
    /// The four region values, each in −100…100.
    public let shadows: Int
    public let darks: Int
    public let lights: Int
    public let highlights: Int
    /// Three strictly increasing values in 1…99.
    public let splits: [Int]

    public init(master: [Knot], red: [Knot], green: [Knot], blue: [Knot], shadows: Int, darks: Int, lights: Int, highlights: Int,
                splits: [Int]) {
        self.master = master
        self.red = red
        self.green = green
        self.blue = blue
        self.shadows = shadows
        self.darks = darks
        self.lights = lights
        self.highlights = highlights
        self.splits = splits
    }

    /// The four knot lists in the order master, red, green, blue.
    public var curves: [[Knot]] { [master, red, green, blue] }

    /// Every stored value at its default: such an operation is encoded as no operation.
    public var isAllDefault: Bool {
        let identity = [Knot(x: 0, y: 0), Knot(x: 255, y: 255)]
        return curves.allSatisfy { $0 == identity } && shadows == 0 && darks == 0 && lights == 0 && highlights == 0
            && splits == RecipeDecoder.toneCurveDefaultSplits
    }
}

/// The parameter parser of the S11 operation (graph v3; S10–S15 operator sheets 0.10, 2.1, 2.2):
///
/// - `toneCurve` version 1: `params` is exactly `{blue, green, master, parametric, red}`.
///   - Each of `master`, `red`, `green`, `blue` is a list of 2…64 knots. A knot is a list of
///     exactly two integers `[x, y]`, each in 0…255. The first x is 0, the last x is 255 and x
///     is strictly increasing. A duplicate or decreasing x is malformed: nothing is reordered.
///   - `parametric` is exactly `{darks, highlights, lights, shadows, splits}`: the four region
///     values are integers in −100…100; `splits` is a list of exactly three integers in 1…99,
///     strictly increasing.
///   - Every value at its default (four identity curves `[[0,0],[255,255]]`, region values 0,
///     splits `[25,50,75]`) is malformed: it is encoded as no operation. Splits that differ from
///     the default with every region value 0 are a valid recipe: they are stored, not rendered
///     (operator sheet 0.6).
///
/// Everything else (a missing or extra key, a fraction, a knot with three numbers, a 65th knot)
/// is malformed. Whether a build can render the operation is the caller's decision (the catalog's
/// recipe codec checks the graph registry).
extension RecipeDecoder {
    public static let toneCurveKeys: Set<String> = ["blue", "green", "master", "parametric", "red"]
    public static let toneCurveParametricKeys: Set<String> = ["darks", "highlights", "lights", "shadows", "splits"]
    public static let toneCurveMinimumKnots = 2
    public static let toneCurveMaximumKnots = 64
    public static let toneCurveMaximumCoordinate: Int64 = 255
    public static let toneCurveDefaultSplits = [25, 50, 75]

    /// `toneCurve` version 1.
    static func toneCurveOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "toneCurve params must be an object") }
        try requireKeys(params, toneCurveKeys, context: "toneCurve params")
        let master = try knotList(params["master"], context: "toneCurve master")
        let red = try knotList(params["red"], context: "toneCurve red")
        let green = try knotList(params["green"], context: "toneCurve green")
        let blue = try knotList(params["blue"], context: "toneCurve blue")
        guard case .object(let parametric) = params["parametric"] else {
            throw ParseFailure(.malformed, "toneCurve parametric must be an object")
        }
        try requireKeys(parametric, toneCurveParametricKeys, context: "toneCurve parametric")
        let shadows = try boundedInteger(parametric["shadows"], context: "toneCurve parametric shadows")
        let darks = try boundedInteger(parametric["darks"], context: "toneCurve parametric darks")
        let lights = try boundedInteger(parametric["lights"], context: "toneCurve parametric lights")
        let highlights = try boundedInteger(parametric["highlights"], context: "toneCurve parametric highlights")
        let splits = try splitList(parametric["splits"])
        let curve = ParsedToneCurve(master: master, red: red, green: green, blue: blue, shadows: shadows, darks: darks, lights: lights,
                                    highlights: highlights, splits: splits)
        guard !curve.isAllDefault else {
            throw ParseFailure(.malformed, "toneCurve with every value at its default is encoded as no operation")
        }
        return .toneCurve(curve)
    }

    /// 2…64 knots `[x, y]`, integers in 0…255, x from 0 to 255 and strictly increasing.
    static func knotList(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> [ParsedToneCurve.Knot] {
        guard case .array(let elements) = value else { throw ParseFailure(.malformed, "\(context) must be an array") }
        guard elements.count >= toneCurveMinimumKnots else {
            throw ParseFailure(.malformed, "\(context) must have at least \(toneCurveMinimumKnots) knots")
        }
        guard elements.count <= toneCurveMaximumKnots else {
            throw ParseFailure(.malformed, "\(context) must have at most \(toneCurveMaximumKnots) knots")
        }
        var knots: [ParsedToneCurve.Knot] = []
        knots.reserveCapacity(elements.count)
        for element in elements {
            guard case .array(let pair) = element, pair.count == 2 else {
                throw ParseFailure(.malformed, "\(context) knot must be a list of two integers")
            }
            let x = try coordinate(pair[0], context: context)
            let y = try coordinate(pair[1], context: context)
            if let last = knots.last, x <= last.x {
                throw ParseFailure(.malformed, "\(context) x values must be strictly increasing")
            }
            knots.append(ParsedToneCurve.Knot(x: x, y: y))
        }
        guard knots[0].x == 0 else { throw ParseFailure(.malformed, "\(context) must start at x 0") }
        guard knots[knots.count - 1].x == Int(toneCurveMaximumCoordinate) else {
            throw ParseFailure(.malformed, "\(context) must end at x 255")
        }
        return knots
    }

    /// A JSON integer in 0…255.
    static func coordinate(_ value: StrictJSONValue, context: String) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) knot must be a list of two integers")
        }
        guard integer >= 0, integer <= toneCurveMaximumCoordinate else {
            throw ParseFailure(.malformed, "\(context) has a coordinate outside 0...255")
        }
        return Int(integer)
    }

    /// Exactly three integers in 1…99, strictly increasing.
    static func splitList(_ value: StrictJSONValue?) throws(ParseFailure) -> [Int] {
        guard case .array(let elements) = value, elements.count == 3 else {
            throw ParseFailure(.malformed, "toneCurve parametric splits must be a list of three integers")
        }
        var splits: [Int] = []
        for element in elements {
            guard case .number(let number) = element, let integer = number.int64 else {
                throw ParseFailure(.malformed, "toneCurve parametric splits must be a list of three integers")
            }
            guard integer >= 1, integer <= 99 else { throw ParseFailure(.malformed, "toneCurve parametric split is outside 1...99") }
            if let last = splits.last, Int(integer) <= last {
                throw ParseFailure(.malformed, "toneCurve parametric splits must be strictly increasing")
            }
            splits.append(Int(integer))
        }
        return splits
    }
}
