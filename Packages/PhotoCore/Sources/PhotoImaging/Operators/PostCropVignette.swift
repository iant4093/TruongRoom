import Foundation
import PhotoDomain

/// OP-VIGNETTE-PC-1 version 1, **Highlight Priority** style: the CPU reference (Float64) of the
/// post-crop vignette and the uniforms of the GPU kernel `trVignette` (S10–S15 operator sheets
/// section 6.1, C-17; ADR-053 item 4).
///
/// **Domain.** Extended linear Rec.2020 after the geometry slot. No formula here claims Lightroom
/// equivalence. Color Priority and Paint Overlay are not implemented (U-10): a recipe that
/// carries one never reaches this operator (the strict codec reports it as unsupported).
///
/// **Geometry**, on the output frame (``EffectsFrame``; before S16 the whole oriented image):
/// `u, v ∈ [−1, 1]` from the frame's center to its edges. With `ρ = roundness/100`: for `ρ > 0`,
/// `u ← u·((1 − ρ) + ρ·W/max(W, H))` and the same for `v` with `H` (ρ = 1 is a pixel-space
/// circle); the exponent is `p = 2 + 6·max(0, −ρ)` (ρ = −1 is near-rectangular);
/// `r = (|u|^p + |v|^p)^(1/p)`. So r is 0 at the center, 1 at the edge midpoints and 1.4142 /
/// 1.0905 / 1.2019 (3:2) at the corners for ρ = 0 / −1 / +1.
///
/// **Falloff.** `m = 0.25 + midpoint/100`, `f = 0.02 + 1.18·feather/100`,
/// `e = S((r − (m − f/2))/f)`: 50% at `r = m`; feather 0 is a near-hard edge, continuous in
/// feather.
///
/// **Equation.** `A = 1.5·amount/100` EV. For `A < 0`:
/// `A_eff = A·(1 − (highlights/100)·S((L − 1)/2))` with `L = log2(max(Y, F)/0.18)` of the stage
/// input; for `A ≥ 0`, `A_eff = A` (Highlights applies to darkening only). Then
/// `RGB′ = RGB·2^(A_eff·e)`: one factor for the three channels, so ratios and signs are kept;
/// alpha is unchanged and nothing is clamped. For `A < 0`, `dY′/dY ≥ 2^−1.5 = 0.3536`
/// (build-time test). Pointwise with frame-normalized coordinates: tiles, zoom levels and
/// export agree by construction (halo 0). At amount 0 the operation has no node.
///
/// The constants marked (tune) may change once, with evidence, before the look is frozen; they
/// are not tuned here.
public struct VignetteOperator: Sendable, Hashable {
    /// `A = strengthEV · amount/100` (tune).
    public static let strengthEV = 1.5
    /// `m = midpointBase + midpoint/100` (tune).
    public static let midpointBase = 0.25
    /// `f = featherBase + featherSpan · feather/100` (tune).
    public static let featherBase = 0.02
    public static let featherSpan = 1.18
    /// `p = 2 + roundnessExponent · max(0, −ρ)`.
    public static let roundnessExponent = 6.0
    /// The highlight protection `S((L − highlightStart)/highlightSpan)`.
    public static let highlightStart = 1.0
    public static let highlightSpan = 2.0
    /// The least `dY′/dY` of a darkening vignette: `2^(−strengthEV)`.
    public static let minimumSlope = pow(2, -strengthEV)

    /// `A` in EV.
    public let strength: Double
    /// `m` and `f`.
    public let midpoint: Double
    public let feather: Double
    /// `ρ`.
    public let roundness: Double
    /// `highlights / 100`.
    public let highlights: Double

    public init(_ values: VignetteValues) {
        strength = Self.strengthEV * Double(values.amount) / 100
        midpoint = Self.midpointBase + Double(values.midpoint) / 100
        feather = Self.featherBase + Self.featherSpan * Double(values.feather) / 100
        roundness = Double(values.roundness) / 100
        highlights = Double(values.highlights) / 100
    }

    /// The factors `u` and `v` are multiplied by for `ρ > 0` (1 otherwise) on a `width × height` frame.
    public func roundScale(width: Double, height: Double) -> (u: Double, v: Double) {
        guard roundness > 0 else { return (1, 1) }
        let longest = max(width, height)
        return ((1 - roundness) + roundness * width / longest, (1 - roundness) + roundness * height / longest)
    }

    /// `p`.
    public var exponent: Double { 2 + Self.roundnessExponent * max(0, -roundness) }

    /// `r` at normalized coordinates `(u, v)` on a `width × height` frame.
    public func radius(u: Double, v: Double, width: Double, height: Double) -> Double {
        let scale = roundScale(width: width, height: height)
        let p = exponent
        return pow(pow(abs(u * scale.u), p) + pow(abs(v * scale.v), p), 1 / p)
    }

    /// The effect weight `e` at radius `r`.
    public func weight(radius r: Double) -> Double {
        Oklab.smoothstep((r - (midpoint - feather / 2)) / feather)
    }

    /// `A_eff` for a pixel of luminance `y` (the stage input).
    public func effectiveStrength(luminance y: Double) -> Double {
        guard strength < 0 else { return strength }
        let l = log2(max(y, BasicToneCurve.floor) / BasicToneCurve.middleGray)
        return strength * (1 - highlights * Oklab.smoothstep((l - Self.highlightStart) / Self.highlightSpan))
    }

    /// The factor the three channels of a pixel of luminance `y` are multiplied by at weight `e`.
    public func gain(luminance y: Double, weight e: Double) -> Double {
        pow(2, effectiveStrength(luminance: y) * e)
    }

    public static func luminance(_ rgb: Oklab.Vector) -> Double {
        let weights = BasicToneCurve.luminanceWeights
        return weights.red * rgb.x + weights.green * rgb.y + weights.blue * rgb.z
    }

    /// One pixel (extended linear Rec.2020) at weight `e`.
    public func apply(_ rgb: Oklab.Vector, weight e: Double) -> Oklab.Vector {
        rgb * gain(luminance: Self.luminance(rgb), weight: e)
    }

    /// One pixel `(i, j)` of an image rendered in `frame` (row 0 at the top).
    public func apply(_ rgb: Oklab.Vector, i: Int, j: Int, frame: EffectsFrame) -> Oklab.Vector {
        let point = frame.vignettePoint(i: i, j: j)
        let r = radius(u: point.u, v: point.v, width: frame.vignetteWidth, height: frame.vignetteHeight)
        return apply(rgb, weight: weight(radius: r))
    }

    /// The uniforms of `trVignette` (float32) for an image whose Core Image extent is
    /// `(extentMinX, extentMinY, extentWidth, extentHeight)` (upright: row 0 is at `maxY`),
    /// rendered in `frame`:
    /// - `geometry = (originX − minX, 2/Wo, originY + maxY, 2/Ho)`: at the destination coordinate
    ///   (x, y) the kernel forms the output-frame pixel center `X = x + g.x`, `Y = g.z − y` (exact:
    ///   half-integers below 2²³ are exact in float32, so a region and the whole frame compute the
    ///   same numbers for the same pixel), then `u = X·g.y − 1` and `v = Y·g.w − 1`;
    /// - `shape = (round scale u, round scale v, p, 1/p)`;
    /// - `falloff = (m − f/2, 1/f, A, highlights/100)`;
    /// - `tone = (highlight start, 1/highlight span, log2(0.18), F)`;
    /// - `luma = (0.2627, 0.6780, 0.0593, 0)`.
    public func kernelParameters(frame: EffectsFrame, extentMinX: Double, extentMinY: Double, extentHeight: Double)
        -> (geometry: [Float], shape: [Float], falloff: [Float], tone: [Float], luma: [Float]) {
        let wo = Double(frame.outputWidth), ho = Double(frame.outputHeight)
        let maxY = extentMinY + extentHeight
        let scale = roundScale(width: frame.vignetteWidth, height: frame.vignetteHeight)
        let p = exponent
        let weights = BasicToneCurve.luminanceWeights
        return (
            [Float(Double(frame.originX) - extentMinX), Float(2 / wo), Float(Double(frame.originY) + maxY), Float(2 / ho)],
            [Float(scale.u), Float(scale.v), Float(p), Float(1 / p)],
            [Float(midpoint - feather / 2), Float(1 / feather), Float(strength), Float(highlights)],
            [Float(Self.highlightStart), Float(1 / Self.highlightSpan), Float(log2(BasicToneCurve.middleGray)), Float(BasicToneCurve.floor)],
            [Float(weights.red), Float(weights.green), Float(weights.blue), 0]
        )
    }
}
