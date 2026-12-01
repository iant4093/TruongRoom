import Foundation
import PhotoDomain

// ADR-140 packet P3c: the CPU reference (Float64) of VG-1, `postCropVignette` version 2, and of the Lightroom base response
// L it reads through. Normative text: e-vignette-2026-11-14 DESIGN.md §5.1–§5.7 (frozen params `050ab42f…`, through
// Tests/Fixtures/adr140/tables.json and ToneProcessV3Tables.generated.swift). The structure follows the frozen lab
// reference (`frozen/vop.py`, `frozen/lcurve.py`) operation by operation, so the goldens of the PG packet
// (Tests/Fixtures/adr140/{vg1,l}-golden.json) are reproduced to rounding; the GPU kernel `trSceneVignette` mirrors it.
// No pixel match with Lightroom is claimed: VG-1 is "closer to Lightroom, not matched" (ADR-140 item 1).

/// The tone lane's response L (tone v5 RUN-REPORT §17; `lcurve.py`): `l(s) = log2 L(2^s)` at 81 knots s = −13…+7, linear
/// in (s, l), slope 1 below the first knot, constant above the last. L⁻¹ is the inverse interpolation of the same table.
public enum SceneResponse {
    static let knotS = ToneProcessV3Tables.Scene.lKnotS
    static let knotL = ToneProcessV3Tables.Scene.lKnotL
    /// The floor of `log2` arguments (`np.maximum(…, 1e-12)` in the frozen code). So `L(max(·, 0))` of DESIGN §5.5 reads
    /// L at 10⁻¹² for a zero or negative argument, as the goldens do (P5v item 4), never at 0.
    static let logFloor = 1e-12

    /// Scene-linear u → rendered linear Y (`lcurve.fwd`).
    public static func forward(_ u: Double) -> Double {
        let s = log2(max(u, logFloor))
        if s < knotS[0] { return exp2(knotL[0] + (s - knotS[0])) }
        return exp2(interpolate(s, knotS, knotL))
    }

    /// Rendered linear Y → scene-linear u (`lcurve.inv`). L's knots are non-decreasing with two flat runs (s 1.5–1.75 and
    /// s ≥ 5.5): on a flat run the inverse takes the upper knot (the last knot at or below l; at or above the last knot,
    /// s = +7), as `np.interp` does and as the independent verifier reads it (P5v item 3). The kernel's search is the same.
    public static func inverse(_ y: Double) -> Double {
        let l = log2(max(y, logFloor))
        if l < knotL[0] { return exp2(knotS[0] + (l - knotL[0])) }
        return exp2(interpolate(l, knotL, knotS))
    }

    /// `np.interp(x, xp, fp)`: linear between the bracketing knots (xp increasing), the end values outside.
    static func interpolate(_ x: Double, _ xp: [Double], _ fp: [Double]) -> Double {
        let last = xp.count - 1
        if x <= xp[0] { return fp[0] }
        if x >= xp[last] { return fp[last] }
        var low = 0, high = last
        while high - low > 1 {
            let mid = (low + high) / 2
            if xp[mid] <= x { low = mid } else { high = mid }
        }
        let t = (x - xp[low]) / (xp[high] - xp[low])
        return fp[low] + t * (fp[high] - fp[low])
    }
}

/// VG-1 for one set of slider values on one output frame (`vop.Vig`): the weight w(u_O, v_O) and the scene operation.
/// Styles 2 and 3 are implemented for golden completeness; the product refuses them (ADR-140 Q6, `VignetteStyle.isSupported`).
public struct SceneVignetteOperator: Sendable {
    /// The floor of the darkening gain and of Paint Overlay (2⁻⁸).
    public static let gainFloor = exp2(ToneProcessV3Tables.Scene.gFloorLog2)
    /// Where the product form takes R = 1 (DESIGN §5.6): L(2^E u) below 2⁻²⁰.
    public static let blackLimit = exp2(-20.0)

    public let amount: Double
    public let midpoint: Double
    public let feather: Double
    public let roundness: Double
    public let highlights: Double
    public let style: Int
    /// The Midpoint warp γ(M).
    public let gamma: Double
    /// The Feather profile W_F at the abscissae ``rho`` (64 values; re-tabulated between the measured knots).
    public let featherTable: [Double]
    /// The darkening strength k(|A|/100) of the style's law.
    public let k: Double

    static let rho = ToneProcessV3Tables.VG1.rho

    /// `amount` −100…100, `midpoint`/`feather`/`highlights` 0…100, `roundness` −100…100 (Lightroom's numbers), `style` 1…3.
    /// `featherTable` is ``featherTable(_:)`` of `feather`, when the caller already has it (it depends on Feather only).
    public init(amount: Double, midpoint: Double = 50, feather: Double = 50, roundness: Double = 0, highlights: Double = 0, style: Int = 1,
                featherTable: [Double]? = nil) {
        self.amount = amount
        self.midpoint = midpoint
        self.feather = feather
        self.roundness = roundness
        self.highlights = highlights
        self.style = style
        let t = ToneProcessV3Tables.VG1.self
        gamma = exp(SceneResponse.interpolate(midpoint, t.midpointGammaKnots, t.midpointGammaValues.map { log($0) }))
        self.featherTable = featherTable ?? Self.featherTable(feather)
        let x = abs(amount) / 100
        let (c1, c2) = style == 2 ? (t.style2C1, t.style2C2) : style == 3 ? (t.style3C1, t.style3C2) : (t.style1C1, t.style1C2)
        k = c1 * x + c2 * x * x
    }

    /// The operator of stored values (Highlight Priority is style 1; the refused styles map to 2 and 3).
    public init(_ values: VignetteValues) {
        let style = switch values.style {
        case .highlightPriority: 1
        case .colorPriority: 2
        case .paintOverlay: 3
        }
        self.init(amount: Double(values.amount), midpoint: Double(values.midpoint), feather: Double(values.feather),
                  roundness: Double(values.roundness), highlights: Double(values.highlights), style: style)
    }

    // MARK: Weight

    /// `vop.Vig._feather_table`: the measured table at F = 0 or 100 (and outside), else the quantile interpolation of the
    /// two neighbouring knots' inverse functions at the levels j/400, j = 1…399, re-tabulated at ``rho``.
    public static func featherTable(_ f: Double) -> [Double] {
        let knots = ToneProcessV3Tables.VG1.featherKnots, tables = ToneProcessV3Tables.VG1.featherTables
        if f <= knots[0] { return tables[0] }
        if f >= knots[knots.count - 1] { return tables[knots.count - 1] }
        // np.searchsorted(ks, f) - 1: the knot below f (f equal to an inner knot interpolates from the knot below with t = 1).
        let upper = knots.firstIndex { $0 >= f } ?? knots.count - 1
        let i = upper - 1
        let t = (f - knots[i]) / (knots[i + 1] - knots[i])
        let levels = (1..<400).map { Double($0) / 400 }
        let r0 = inverse(tables[i], levels), r1 = inverse(tables[i + 1], levels)
        let rr = zip(r0, r1).map { (1 - t) * $0 + t * $1 }
        let xs = [0] + rr + [1], ys = [0] + levels + [1]
        return rho.map { SceneResponse.interpolate($0, xs, ys) }
    }

    /// `vop.Vig._inv`: ρ(w) at `levels` from a table made non-decreasing (running maximum plus 1e-9 per index).
    static func inverse(_ table: [Double], _ levels: [Double]) -> [Double] {
        let x = [0] + rho + [1]
        var y = [0] + table + [1]
        var running = -Double.infinity
        for index in y.indices {
            running = max(running, y[index])
            y[index] = running + Double(index) * 1e-9
        }
        return levels.map { SceneResponse.interpolate($0, y, x) }
    }

    /// The radius r(u, v) on a `width × height` output frame (DESIGN §5.3; `vop.Vig.radius`).
    public func radius(u: Double, v: Double, width: Double, height: Double) -> Double {
        let t = ToneProcessV3Tables.VG1.self
        if roundness >= 0 {
            let e = SceneResponse.interpolate(roundness, t.roundPositiveKnots, t.roundPositiveE)
            let a = pow(width / height, e / 2)
            return ((u * a) * (u * a) + (v / a) * (v / a)).squareRoot()
        }
        let p = exp(SceneResponse.interpolate(roundness, t.roundNegativeKnots, t.roundNegativeP.map { log($0) }))
        return (pow(abs(u), p) + pow(abs(v), p)).squareRoot()
    }

    /// The radius law's shape for the kernel: (mode 0 = Roundness ≥ 0 with the aspect factor a, 1 = superellipse with p).
    public func radiusShape(width: Double, height: Double) -> (superellipse: Bool, parameter: Double) {
        let t = ToneProcessV3Tables.VG1.self
        if roundness >= 0 {
            return (false, pow(width / height, SceneResponse.interpolate(roundness, t.roundPositiveKnots, t.roundPositiveE) / 2))
        }
        return (true, exp(SceneResponse.interpolate(roundness, t.roundNegativeKnots, t.roundNegativeP.map { log($0) })))
    }

    /// w(u_O, v_O) ∈ [0, 1]: 0 at the centre, 1 at the corner (`vop.Vig.weight`).
    public func weight(u: Double, v: Double, width: Double, height: Double) -> Double {
        let r = min(radius(u: u, v: v, width: width, height: height) / 2.0.squareRoot(), 1)
        return Self.tableValue(pow(r, gamma), featherTable)
    }

    /// `np.interp(t, rho, table, left = 0, right = 1)`.
    static func tableValue(_ t: Double, _ table: [Double]) -> Double {
        if t < rho[0] { return 0 }
        if t > rho[rho.count - 1] { return 1 }
        return SceneResponse.interpolate(t, rho, table)
    }

    // MARK: Scene operation

    static func smooth(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c * c * (3 - 2 * c)
    }

    /// The darkening strength after Highlights for a pixel whose largest scene channel is `key` (DESIGN §5.4).
    func darkeningStrength(key: Double) -> Double {
        guard highlights > 0, style != 3 else { return k }
        let h = ToneProcessV3Tables.VG1.self
        let l2 = log2(max(key, SceneResponse.logFloor))
        return k * (1 - highlights / 100 * h.highlightsAh * Self.smooth((l2 - h.highlightsS0) / h.highlightsDs))
    }

    /// The brightening lift d(w) (DESIGN §5.4, A > 0).
    func brighteningLift(w: Double) -> Double {
        let b = ToneProcessV3Tables.VG1.self
        let c = b.brightC100 * pow(amount / 100, b.brightEta)
        return min(c * (exp2(b.brightAlpha * w) - 1), 0.98 * b.brightSW)
    }

    /// s′ for the scene values `s` (one per channel, s = u + β) at weight `w` (`vop.Vig.scene`; the key of Highlights is the
    /// pixel's largest channel).
    public func scene(_ s: [Double], w: Double) -> [Double] {
        if amount == 0 { return s }
        if amount < 0 {
            let strength = darkeningStrength(key: s.max() ?? 0)
            let g = max(1 - strength * w, Self.gainFloor)
            return s.map { $0 * g }
        }
        let d = brighteningLift(w: w), sw = ToneProcessV3Tables.VG1.brightSW
        return s.map { $0 + d * max(1 - $0 / sw, 0) }
    }

    /// Paint Overlay (style 3) on rendered linear values (`vop.Vig.paint`).
    public func paint(_ y: Double, w: Double) -> Double {
        if amount < 0 { return y * max(1 - k * w, Self.gainFloor) }
        let kp = ToneProcessV3Tables.VG1.style3BrightPerX * amount / 100
        return y + (1 - min(max(y, 0), 1)) * kp * w
    }

    /// The product factor R_c (DESIGN §5.5) for scene values `u` (per channel, unexposed) at weight `w` and exposure `ev`:
    /// `R_c = L(max(2^E (s′_c − β), 0)) / L(2^E u_c)`, s = u + β; Style 3: `paint(L(u))/L(u)` (E = 0 only, as the frozen
    /// text defines it). This is the frozen formula, without the §5.6 product rules (``factor(u:w:exposure:)``).
    public func frozenRatio(u: [Double], w: Double, exposure ev: Double) -> [Double] {
        let beta = ToneProcessV3Tables.Scene.beta
        if style == 3 {
            return u.map { value in
                let v0 = SceneResponse.forward(value)
                return paint(v0, w: w) / v0
            }
        }
        let e = exp2(ev)
        let shifted = scene(u.map { $0 + beta }, w: w)
        return zip(u, shifted).map { value, s in SceneResponse.forward(max(e * (s - beta), 0)) / SceneResponse.forward(e * value) }
    }

    /// The product form (DESIGN §5.5 with §5.6): per channel the factor R and an absolute lift. Where L(2^E u) < 2⁻²⁰
    /// there is nothing to darken: R = 1, and brightening adds `L(max(2^E (s′ − β), 0)) − L(2^E u)` instead.
    public func factor(u: [Double], w: Double, exposure ev: Double) -> (ratio: [Double], lift: [Double]) {
        let beta = ToneProcessV3Tables.Scene.beta
        if amount == 0 { return ([1, 1, 1], [0, 0, 0]) }
        if style == 3 {
            let r = u.map { value -> Double in
                let v0 = SceneResponse.forward(exp2(ev) * value)
                return v0 < Self.blackLimit ? 1 : paint(v0, w: w) / v0
            }
            return (r, [0, 0, 0])
        }
        let e = exp2(ev)
        let shifted = scene(u.map { $0 + beta }, w: w)
        var ratio = [Double](repeating: 1, count: u.count), lift = [Double](repeating: 0, count: u.count)
        for c in u.indices {
            let numerator = SceneResponse.forward(max(e * (shifted[c] - beta), 0))
            let denominator = SceneResponse.forward(e * u[c])
            if denominator < Self.blackLimit {
                if amount > 0 { lift[c] = numerator - denominator }
            } else {
                ratio[c] = numerator / denominator
            }
        }
        return (ratio, lift)
    }

    /// The oracle form (plan §5.3; no scene data): u from the stage input through L⁻¹ (`in` is the exposed rendered value,
    /// so u = L⁻¹(in)/2^E), then ``factor(u:w:exposure:)``. Applied to Lightroom's own baseline this is the reading the
    /// card governed brightening with; on our render it is labelled "approximate (no scene data)".
    public func oracleFactor(rendered: [Double], w: Double, exposure ev: Double) -> (ratio: [Double], lift: [Double]) {
        let e = exp2(ev)
        return factor(u: rendered.map { SceneResponse.inverse(max($0, 0)) / e }, w: w, exposure: ev)
    }

    /// `vop.Vig.apply_rendered` (mode "channel"), the form E-SAFE checks: the virtual scene image seeded from the rendered
    /// linear ProPhoto values `y` (E = 0), `yRow` the ProPhoto → XYZ D50 Y row.
    public func applyRendered(_ y: [Double], u: Double, v: Double, width: Double, height: Double) -> [Double] {
        if amount == 0 { return y }
        let w = weight(u: u, v: v, width: width, height: height)
        if style == 3 { return y.map { paint($0, w: w) } }
        let beta = ToneProcessV3Tables.Scene.beta
        let s0 = y.map { SceneResponse.inverse(max($0, 0)) }
        let s2 = scene(s0.map { $0 + beta }, w: w)
        return y.indices.map { c in y[c] * (SceneResponse.forward(max(s2[c] - beta, 0)) / max(SceneResponse.forward(s0[c]), 1e-12)) }
    }
}

/// The scene-stage colour transforms (plan §3.1): linear Rec.2020 (D65) → linear ProPhoto (ROMM, D50) through the lab's
/// `c7lib.M2020_XYZ50` (Bradford D65 → D50) and the inverse of its ROMM matrix, and back. Float64, derived once.
public enum SceneColor {
    static let rec2020ToXYZ65: [[Double]] = [[0.636958048301291, 0.144616903586208, 0.168880975164172],
                                             [0.262700212011267, 0.677998071518871, 0.059301716469862],
                                             [0.0, 0.028072693049087, 1.060985057710791]]
    /// c7lib `_BRAD`: Bradford D50 → D65 (its inverse adapts D65 → D50).
    static let bradfordD50ToD65: [[Double]] = [[0.9555766, -0.0230393, 0.0631636], [-0.0282895, 1.0099416, 0.0210077],
                                               [0.0122982, -0.0204830, 1.3299098]]
    /// c7lib `M_ROMM_XYZ50`: linear ProPhoto → XYZ D50.
    public static let prophotoToXYZ50: [[Double]] = [[0.7977, 0.1352, 0.0314], [0.2880, 0.7119, 0.0001], [0.0, 0.0, 0.8252]]
    /// Linear Rec.2020 → linear ProPhoto.
    public static let rec2020ToProPhoto: [[Double]] = multiply(invert(prophotoToXYZ50), multiply(invert(bradfordD50ToD65), rec2020ToXYZ65))
    /// Linear ProPhoto → linear Rec.2020.
    public static let prophotoToRec2020: [[Double]] = invert(rec2020ToProPhoto)

    static func multiply(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
        (0..<3).map { r in (0..<3).map { c in (0..<3).reduce(0) { $0 + a[r][$1] * b[$1][c] } } }
    }

    static func invert(_ m: [[Double]]) -> [[Double]] {
        let a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
                [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
                [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]
    }

    public static func apply(_ m: [[Double]], _ v: [Double]) -> [Double] {
        (0..<3).map { r in m[r][0] * v[0] + m[r][1] * v[1] + m[r][2] * v[2] }
    }
}

/// The whole scene-stage operation on one pixel, as the kernel computes it (plan §2–§3.1): the stage input `rendered`
/// (linear Rec.2020, looked, ×2^E) and, for the ratio form, the scene tap `scene` (linear Rec.2020); both to linear
/// ProPhoto, u = 2^κ (x + b), out_ProPhoto = in_ProPhoto · R + lift, back to Rec.2020. Without a scene tap: the oracle form.
public struct SceneStagePixel: Sendable {
    public let vignette: SceneVignetteOperator
    public let exposure: Double

    public init(vignette: SceneVignetteOperator, exposure: Double) {
        self.vignette = vignette
        self.exposure = exposure
    }

    public func apply(rendered: [Double], scene: [Double]?, w: Double) -> [Double] {
        let input = SceneColor.apply(SceneColor.rec2020ToProPhoto, rendered)
        let factor: (ratio: [Double], lift: [Double])
        if let scene {
            let x = SceneColor.apply(SceneColor.rec2020ToProPhoto, scene)
            let k = exp2(ToneProcessV3Tables.Scene.kappa), b = ToneProcessV3Tables.Scene.b
            factor = vignette.factor(u: x.map { k * ($0 + b) }, w: w, exposure: exposure)
        } else {
            factor = vignette.oracleFactor(rendered: input, w: w, exposure: exposure)
        }
        let out = input.indices.map { input[$0] * factor.ratio[$0] + factor.lift[$0] }
        return SceneColor.apply(SceneColor.prophotoToRec2020, out)
    }
}
