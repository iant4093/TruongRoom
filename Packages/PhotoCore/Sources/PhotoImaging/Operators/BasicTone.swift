import Foundation
import PhotoDomain

/// OP-TONE-BASIC-1 version 1: the CPU reference (Float64) of the Basic tone operator and the
/// uniforms of its GPU kernel `trBasicTone` (S08/S09 operator sheet sections 0.2–0.3, 2.1,
/// 2.4–2.6, with the corrections C-1 and C-3 accepted in ADR-046 item 5).
///
/// **Domain.** The input is the post-exposure working image: provider-rendered extended
/// linear Rec.2020 (Apple's own tone rendering is already in it; operator sheet 0.1). No
/// formula here claims Lightroom equivalence.
///
/// **Stages**, in this order, on `L = log2(max(Y, F) / 0.18)` with
/// `Y = 0.2627 R + 0.6780 G + 0.0593 B` and `F = 2⁻²⁰`:
/// 1. *Highlights, then Shadows* (S09b; ADR-063 item 3): the **global curve** the lab selected
///    (E-T1b, ADR-060 item 1; 100 % halo gate passed, ADR-062 item 2): pointwise on L itself
///    (the sheet's base layer with B = L, so there is no analysis node and no halo):
///    `L ← L + 1.25·(h/100)·S(L/3)`, then `L ← L + 1.5·(s/100)·(1 − S((L + 4)/3.5))`
///    (operator sheet 2.2 and 2.3; the Highlights coefficient is the sheet's 1.25, C-2).
///    Texture inside a compressed range is compressed with it (slope down to 0.375 and 0.357).
///    This is our own method, not Lightroom's (which is local); no equivalence is claimed.
///    The kernel uniforms `p1.z` and `p1.w` carry `h/100` and `s/100`.
/// 2. Contrast: `L ← L + (k − 1)·g(L)`, `k = 2^(0.6·c/100)`, `g(L) = 1.5·tanh(L/1.5)` for
///    `L ≥ 0` and `4·tanh(L/4)` below (C-1; slope within [min(1,k), max(1,k)]).
/// 3. Whites: `L ← L + (w/100)·S((L − 1)/3)`.
/// 4. Blacks, `b > 0`: `L ← L + (b/100)·(1 − S((L + 6)/3))`.
/// 5. `Y₁ = 0.18·2^L`; Blacks, `b < 0` (C-3, a linear black point):
///    `Y′ = Y₁ − β·(1 − S(Y₁/(8β)))`, `β = (−b/100)·0.0028125`.
/// 6. Ratio-preserving change (operator sheet 0.3): for `Y > F`,
///    `RGB′ = RGB·max(Y′, 0)/Y + min(Y′, 0)`; for `Y ≤ F`, `RGB′ = RGB + (T(F) − F)`.
///    Alpha is unchanged and nothing is clamped.
/// `S(t) = t²(3 − 2t)` with `t` clamped to [0, 1]. Middle gray (Y = 0.18) maps to itself for
/// every parameter combination.
public struct BasicToneCurve: Sendable, Hashable {
    public static let middleGray = 0.18
    /// The luminance floor F = 2⁻²⁰.
    public static let floor = 0x1p-20
    public static let luminanceWeights = (red: 0.2627, green: 0.6780, blue: 0.0593)
    /// `k = 2^(contrastGain · c/100)` (tune).
    public static let contrastGain = 0.6
    /// The tanh scales above and below middle gray (tune: a_hi, a_lo).
    public static let contrastScaleHigh = 1.5
    public static let contrastScaleLow = 4.0
    /// Highlights: `1.25·(h/100)·S(L/3)` (tune; the sheet's coefficient, C-2).
    public static let highlightsGain = 1.25
    public static let highlightsWidth = 3.0
    /// Shadows: `1.5·(s/100)·(1 − S((L + 4)/3.5))` (tune).
    public static let shadowsGain = 1.5
    public static let shadowsStart = -4.0
    public static let shadowsWidth = 3.5
    public static let whitesStart = 1.0
    public static let whitesWidth = 3.0
    public static let blacksStart = -6.0
    public static let blacksWidth = 3.0
    /// 0.18·2⁻⁶ (tune) and the knee factor 8 (tune) of the negative-Blacks black point.
    public static let blackPointBase = 0.0028125
    public static let blackPointKnee = 8.0
    /// The white of this SDR domain in EV: log2(1 / 0.18).
    public static let whiteEV = 2.473931188332412

    /// `h / 100`.
    public let highlights: Double
    /// `s / 100`.
    public let shadows: Double
    /// `k − 1`.
    public let contrastGainMinusOne: Double
    /// `w / 100`.
    public let whites: Double
    /// `b / 100` for `b > 0`, else 0.
    public let blacksLift: Double
    /// `β` for `b < 0`, else 0.
    public let blackPoint: Double

    /// Every `basicTone` v1 value has a curve (S09b). The initializer keeps its `throws` so that
    /// call sites stay as they are; it does not throw in this build.
    public init(_ tone: BasicToneValues) throws(PhotoError) {
        highlights = Double(tone.highlights) / 100
        shadows = Double(tone.shadows) / 100
        contrastGainMinusOne = exp2(Self.contrastGain * Double(tone.contrast) / 100) - 1
        whites = Double(tone.whites) / 100
        blacksLift = tone.blacks > 0 ? Double(tone.blacks) / 100 : 0
        blackPoint = tone.blacks < 0 ? Double(-tone.blacks) / 100 * Self.blackPointBase : 0
    }

    /// `S(t) = t²(3 − 2t)`, `t` clamped to [0, 1].
    public static func smoothstep(_ t: Double) -> Double {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// `log2(max(Y, F) / 0.18)`.
    public static func logLuminance(_ y: Double) -> Double {
        log2(max(y, floor) / middleGray)
    }

    public static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        luminanceWeights.red * r + luminanceWeights.green * g + luminanceWeights.blue * b
    }

    /// Highlights: zero effect at and below 0 EV (Y ≤ 0.18), a constant `1.25·h/100` EV shift
    /// from +3 EV up.
    public func highlightsStage(_ l: Double) -> Double {
        l + Self.highlightsGain * highlights * Self.smoothstep(l / Self.highlightsWidth)
    }

    /// Shadows: zero effect at and above −0.5 EV, a constant `1.5·s/100` EV shift from −4 EV down.
    public func shadowsStage(_ l: Double) -> Double {
        l + Self.shadowsGain * shadows * (1 - Self.smoothstep((l - Self.shadowsStart) / Self.shadowsWidth))
    }

    /// The pointwise global Highlights/Shadows curve (ADR-060): Highlights, then Shadows, first,
    /// on L itself (no base layer).
    public func highlightsShadowsStage(_ l: Double) -> Double { shadowsStage(highlightsStage(l)) }

    public func contrastStage(_ l: Double) -> Double {
        let scale = l >= 0 ? Self.contrastScaleHigh : Self.contrastScaleLow
        return l + contrastGainMinusOne * scale * tanh(l / scale)
    }

    public func whitesStage(_ l: Double) -> Double {
        l + whites * Self.smoothstep((l - Self.whitesStart) / Self.whitesWidth)
    }

    public func blacksLiftStage(_ l: Double) -> Double {
        l + blacksLift * (1 - Self.smoothstep((l - Self.blacksStart) / Self.blacksWidth))
    }

    /// Stages 1–4: `L → L′`.
    public func logStages(_ l: Double) -> Double {
        blacksLiftStage(whitesStage(contrastStage(highlightsShadowsStage(l))))
    }

    /// Stage 5: `Y₁ → Y′` (may be ≤ 0: crushed).
    public func blackPointStage(_ y1: Double) -> Double {
        guard blackPoint > 0 else { return y1 }
        return y1 - blackPoint * (1 - Self.smoothstep(y1 / (Self.blackPointKnee * blackPoint)))
    }

    /// The whole luminance map `T` at a luminance `Y ≥ F`.
    public func luminanceMap(_ y: Double) -> Double {
        blackPointStage(Self.middleGray * exp2(logStages(Self.logLuminance(y))))
    }

    /// Stage 6 for one pixel (linear Rec.2020 after exposure). ADR-086 rule G: the luminance is
    /// floored, not the pixel — `Y_c = max(Y, F)`, `t = T(Y_c)`, `RGB′ = RGB·max(t, 0)/Y_c + min(t, 0)`.
    /// Above the floor this is the ratio rule unchanged; at or below it the pixel takes the gain
    /// of the floor, so the result is continuous at `Y = F` for a pixel with chroma, a neutral
    /// stays neutral, black stays exactly 0 when `T(F) ≥ 0`, and a negative luminance keeps its sign.
    public func apply(_ r: Double, _ g: Double, _ b: Double) -> (r: Double, g: Double, b: Double) {
        let y = Self.luminance(r, g, b)
        let floored = y > Self.floor ? y : Self.floor
        let out = luminanceMap(floored)
        let ratio = max(out, 0) / floored
        let offset = min(out, 0)
        return (r * ratio + offset, g * ratio + offset, b * ratio + offset)
    }

    /// The uniforms of `trBasicTone` (float32):
    /// `p0 = (exposure scale, k − 1, w/100, b/100 lift)`, `p1 = (β, 0, h/100, s/100)`. `p1.y` held
    /// the additive floor shift `T(F) − F` before ADR-086; the kernel no longer reads it (the
    /// uniform layout is unchanged).
    public func kernelParameters(exposureScale: Float) -> (p0: [Float], p1: [Float]) {
        ([exposureScale, Float(contrastGainMinusOne), Float(whites), Float(blacksLift)],
         [Float(blackPoint), 0, Float(highlights), Float(shadows)])
    }
}
