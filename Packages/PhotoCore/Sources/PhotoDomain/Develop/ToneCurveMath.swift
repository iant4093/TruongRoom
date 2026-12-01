import Foundation

// What the values of `toneCurve` v1 mean, as Float64 functions (S10–S15 operator sheets 0.5, 2.1
// and 2.2; ADR-053; ADR-060 item 4). They are here, beside the values, because three layers need
// exactly the same definition: PhotoImaging bakes its lookup tables from them and measures the
// GPU against them, the curve editor draws them, and the Targeted Adjustment Tool places a knot
// with them. None claims Lightroom equivalence (the interpolation between Lightroom's integer
// knots is this project's own).

/// TR-C, the transfer of the curve domain (operator sheet 0.5; it corrects document 29's card,
/// C-18): the sRGB curve shape with the toe slope chosen so that the two pieces meet exactly.
///
///     E(v) = k·v                         for v ≤ 0.0031308
///          = 1.055·v^(1/2.4) − 0.055     above
///     k    = (1.055·0.0031308^(1/2.4) − 0.055) / 0.0031308  = 12.919990891366…
///
/// (With the standard 12.92 the encoded value drops by 2.9×10⁻⁸ at the break: a fold.) A negative
/// value continues the linear toe and a value above 1 continues the power branch. It is applied
/// per channel on the working primaries (linear Rec.2020); no primaries conversion.
public enum TransferTRC {
    /// The linear value at which the toe ends.
    public static let breakLinear = 0.0031308
    public static let scale = 1.055
    public static let offset = 0.055
    public static let gamma = 2.4
    /// The encoded value at the break: 0.040449907483…
    public static let breakEncoded = scale * pow(breakLinear, 1 / gamma) - offset
    /// The toe slope k = 12.919990891366…
    public static let toeSlope = breakEncoded / breakLinear

    /// Linear → encoded.
    public static func encode(_ value: Double) -> Double {
        value <= breakLinear ? toeSlope * value : scale * pow(value, 1 / gamma) - offset
    }

    /// Encoded → linear.
    public static func decode(_ encoded: Double) -> Double {
        encoded <= breakEncoded ? encoded / toeSlope : pow((encoded + offset) / scale, gamma)
    }

    /// The Rec.2020 luminance weights of the working space (Y = 0.2627 R + 0.6780 G + 0.0593 B).
    public static let luminanceWeights = (red: 0.2627, green: 0.6780, blue: 0.0593)
}

/// OP-CURVE-1: one point curve as a function on the encoded domain (operator sheet 2.1). One
/// interpolation policy for every knot list, monotone or not: the shape-preserving cubic Hermite
/// (Fritsch–Carlson tangents with the circle limit).
///
/// - Knots: the stored integers divided by 255.
/// - Secants `d_i`. Tangents: `m₀ = d₀`, `m_last = d_last`; inside, `m_i = 0` where the two
///   secants differ in sign or one is 0, else their mean. Then, for the intervals in ascending
///   order: if `d_i = 0`, both of its tangents are 0; else with `a = m_i / d_i`, `b = m_{i+1} / d_i`,
///   if `a² + b² > 9` both are scaled by `3 / √(a² + b²)`.
/// - Inside [0, 1]: the cubic Hermite basis on the knot's interval. Each interval is monotone
///   between its two knots, so the curve never leaves the range of an interval's knots.
/// - Outside [0, 1]: linear with the end tangent (nothing is clamped).
public struct PointCurve: Sendable, Hashable {
    /// Knot positions and values, each stored integer / 255. `xs` runs from 0 to 1.
    public let xs: [Double]
    public let ys: [Double]
    /// One tangent per knot (dy/dx in the encoded domain).
    public let tangents: [Double]

    public static let identity = PointCurve(unchecked: ToneCurveValues.identityKnots)

    /// Nil when the list is not a point curve (``ToneCurveValues/knotFault(_:)``).
    public init?(_ knots: [CurveKnot]) {
        guard ToneCurveValues.isValid(knots) else { return nil }
        self.init(unchecked: knots)
    }

    init(unchecked knots: [CurveKnot]) {
        let scale = Double(CurveKnot.maximum)
        let xs = knots.map { Double($0.x) / scale }
        let ys = knots.map { Double($0.y) / scale }
        self.xs = xs
        self.ys = ys
        tangents = Self.tangents(xs: xs, ys: ys)
    }

    /// The tangent rule above.
    public static func tangents(xs: [Double], ys: [Double]) -> [Double] {
        let count = xs.count
        guard count >= 2 else { return [Double](repeating: 0, count: count) }
        var secants = [Double](repeating: 0, count: count - 1)
        for index in 0..<(count - 1) {
            secants[index] = (ys[index + 1] - ys[index]) / (xs[index + 1] - xs[index])
        }
        var tangents = [Double](repeating: 0, count: count)
        tangents[0] = secants[0]
        tangents[count - 1] = secants[count - 2]
        if count > 2 {
            for index in 1..<(count - 1) {
                tangents[index] = secants[index - 1] * secants[index] <= 0 ? 0 : (secants[index - 1] + secants[index]) / 2
            }
        }
        for index in 0..<(count - 1) {
            if secants[index] == 0 {
                tangents[index] = 0
                tangents[index + 1] = 0
                continue
            }
            let a = tangents[index] / secants[index]
            let b = tangents[index + 1] / secants[index]
            let squared = a * a + b * b
            if squared > 9 {
                let limit = 3 / squared.squareRoot()
                tangents[index] = limit * a * secants[index]
                tangents[index + 1] = limit * b * secants[index]
            }
        }
        return tangents
    }

    /// The value at `x = 0` and the slope there (the linear extension below 0).
    public var startValue: Double { ys[0] }
    public var startSlope: Double { tangents[0] }
    /// The value at `x = 1` and the slope there (the linear extension above 1).
    public var endValue: Double { ys[ys.count - 1] }
    public var endSlope: Double { tangents[tangents.count - 1] }

    /// The curve at an encoded value.
    public func callAsFunction(_ x: Double) -> Double {
        if x <= 0 { return startValue + startSlope * x }
        if x >= 1 { return endValue + endSlope * (x - 1) }
        var lower = 0
        var upper = xs.count - 1
        while upper - lower > 1 {
            let middle = (lower + upper) / 2
            if xs[middle] <= x { lower = middle } else { upper = middle }
        }
        let width = xs[lower + 1] - xs[lower]
        let t = (x - xs[lower]) / width
        let t2 = t * t
        let t3 = t2 * t
        let h00 = 2 * t3 - 3 * t2 + 1
        let h10 = t3 - 2 * t2 + t
        let h01 = -2 * t3 + 3 * t2
        let h11 = t3 - t2
        return h00 * ys[lower] + h10 * width * tangents[lower] + h01 * ys[lower + 1] + h11 * width * tangents[lower + 1]
    }
}

/// OP-CURVE-PARAM-1: the parametric curve as a function on the encoded domain (operator sheet
/// 2.2; C-10), monotone by construction.
///
/// - Splits `s₁ < s₂ < s₃` (stored / 100). Each region reaches half way into its neighbors:
///   Shadows [0, (s₁+s₂)/2], Darks [s₁/2, (s₂+s₃)/2], Lights [(s₁+s₂)/2, (s₃+1)/2],
///   Highlights [(s₂+s₃)/2, 1]. At most two regions overlap at any x.
/// - `y = x + Σ (v_k / 100) · κ · w_k · B_k(x)`, `B_k = ½ (1 − cos(2π (x − l_k) / w_k))` inside the
///   region and 0 outside, `w_k` the region's width, **κ = 0.475 / π** (tune).
/// - One bump's slope lies within ±0.475 whatever its width, so with two overlapping bumps
///   `dy/dx ≥ 0.05` for every setting (a build-time test; there is no runtime rescale).
/// - `y(0) = 0`, `y(1) = 1`; outside [0, 1] it is the identity.
public struct ParametricCurve: Sendable, Hashable {
    public static let kappa = 0.475 / Double.pi

    public struct Region: Sendable, Hashable {
        public let lower: Double
        public let upper: Double
        /// `v / 100`.
        public let amount: Double

        public var width: Double { upper - lower }
    }

    /// Shadows, Darks, Lights, Highlights.
    public let regions: [Region]

    public init(_ values: ParametricCurveValues) {
        let s1 = Double(values.splits[0]) / 100
        let s2 = Double(values.splits[1]) / 100
        let s3 = Double(values.splits[2]) / 100
        regions = [
            Region(lower: 0, upper: (s1 + s2) / 2, amount: Double(values.shadows) / 100),
            Region(lower: s1 / 2, upper: (s2 + s3) / 2, amount: Double(values.darks) / 100),
            Region(lower: (s1 + s2) / 2, upper: (s3 + 1) / 2, amount: Double(values.lights) / 100),
            Region(lower: (s2 + s3) / 2, upper: 1, amount: Double(values.highlights) / 100),
        ]
    }

    public var isIdentity: Bool { regions.allSatisfy { $0.amount == 0 } }

    /// The curve at an encoded value.
    public func callAsFunction(_ x: Double) -> Double {
        guard x > 0, x < 1 else { return x }
        var y = x
        for region in regions where region.amount != 0 && x > region.lower && x < region.upper {
            y += region.amount * Self.kappa * region.width * 0.5 * (1 - cos(2 * Double.pi * (x - region.lower) / region.width))
        }
        return y
    }

    /// `dy/dx` at an encoded value (1 outside [0, 1]).
    public func slope(at x: Double) -> Double {
        guard x > 0, x < 1 else { return 1 }
        var slope = 1.0
        for region in regions where region.amount != 0 && x > region.lower && x < region.upper {
            slope += region.amount * Self.kappa * Double.pi * sin(2 * Double.pi * (x - region.lower) / region.width)
        }
        return slope
    }
}

/// `toneCurve` v1 as functions (operator sheet 2.1 "Graph order"): per channel, in the encoded
/// domain, the parametric curve, then the master curve, then the channel's own curve.
///
/// A stage that is the identity is **skipped**, not evaluated: a channel with no stage is
/// returned unchanged, bit for bit. The GPU evaluates the parametric curve analytically and each
/// point curve through its own table (orchestrator ruling on S11, 2026-10-02), so the stages are
/// kept apart here too.
public struct ToneCurveFunction: Sendable, Hashable {
    public let parametric: ParametricCurve
    public let master: PointCurve
    public let red: PointCurve
    public let green: PointCurve
    public let blue: PointCurve
    /// Whether some region value is not 0 (moved splits alone are no stage).
    public let hasParametricStage: Bool
    /// Whether the master point curve is not the identity.
    public let hasMasterStage: Bool
    /// Whether the red, green and blue curves are not the identity.
    public let hasChannelStage: [Bool]

    public init(_ values: ToneCurveValues) {
        parametric = ParametricCurve(values.parametric)
        master = PointCurve(unchecked: values.master)
        red = PointCurve(unchecked: values.red)
        green = PointCurve(unchecked: values.green)
        blue = PointCurve(unchecked: values.blue)
        hasParametricStage = !values.parametric.isRenderIdentity
        hasMasterStage = !values.isIdentity(.master)
        hasChannelStage = CurveKind.channels.map { !values.isIdentity($0) }
    }

    /// The point curve of one kind.
    public func pointCurve(_ kind: CurveKind) -> PointCurve {
        switch kind {
        case .master: master
        case .red: red
        case .green: green
        case .blue: blue
        }
    }

    /// Whether any stage changes one channel (0 red, 1 green, 2 blue).
    public func touches(channel: Int) -> Bool {
        hasParametricStage || hasMasterStage || hasChannelStage[channel]
    }

    /// The stages every channel shares at an encoded value: `master(parametric(x))`, each only
    /// when it is not the identity.
    public func masterStage(_ x: Double) -> Double {
        var value = x
        if hasParametricStage { value = parametric(value) }
        if hasMasterStage { value = master(value) }
        return value
    }

    /// One channel (0 red, 1 green, 2 blue) at an encoded value: its own curve after the shared
    /// stages, each only when it is not the identity.
    public func encoded(_ x: Double, channel: Int) -> Double {
        var value = masterStage(x)
        if hasChannelStage[channel] { value = pointCurve(CurveKind.channels[channel])(value) }
        return value
    }

    /// One channel at a linear working value: `D(curve(E(v)))`; `v` itself when the channel has
    /// no stage.
    public func linear(_ value: Double, channel: Int) -> Double {
        guard touches(channel: channel) else { return value }
        return TransferTRC.decode(encoded(TransferTRC.encode(value), channel: channel))
    }
}
