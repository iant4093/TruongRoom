import Foundation
import PhotoDomain

/// OP-AUTO-1 algorithm 1 (S08/S09 operator sheet section 3; ADR-046 item 3: the conservative
/// proposal constants, frozen only after the measured E-AUTO checks). CPU, Float64,
/// deterministic: the same analysis image always gives the same values.
///
/// Input: the analysis image of the **current decode** with Exposure and Basic tone at
/// identity (C-8), so Auto is idempotent. Provider-clipped pixels (plateau rule) are excluded
/// from every statistic and counted in the report.
///
/// Steps:
/// 1. Exposure `E = clamp(−0.3 − M, −3, +3)` rounded to 0.01 EV half away from zero, with `M`
///    the mean of the 25th–75th nearest-rank percentiles of L0.
/// 2. Highlights (S09b): `f_hi` = the percentage of included pixels with `L0 + E > 1.5`; if
///    `f_hi > 5` then `h = −round(min(60, 8·(f_hi − 5)))`, else 0.
/// 3. Shadows (S09b): `f_lo` = the percentage with `L0 + E < −3`; if `f_lo > 10` then
///    `s = +round(min(50, 5·(f_lo − 10)))`, else 0. Both are the sheet's conservative proposal
///    (steps 2 and 3), applied with the global curve (no base-layer analysis).
/// 4. Contrast = 0.
/// 5. Whites, with `h` and `s` fixed: the smallest integer `w` with `P99.5(L′) ≥ 2.4 EV` (±100 when unreachable); if
///    `w > 0` adds more than 0.1 % highlight-clipped pixels over the baseline `C(0)`, the
///    largest `w′ ∈ [0, w]` within that excess.
/// 6. Blacks, with `w` fixed: the largest integer `b` with `P0.5(L′) ≤ −6 EV` (±100 when
///    unreachable); if `b < 0` adds more than 0.1 % shadow-clipped pixels over `K(0)`, the
///    smallest `b′ ∈ [b, 0]` within that excess.
/// "Clipped" in the caps means any linear-sRGB channel ≥ 1 (highlights) or ≤ 0 (shadows),
/// the same flags as the Option diagnostic and the `J` overlay.
///
/// Auto Tone targets use v1 Whites/Blacks maths (ADR-144 D-W2): the forward model of steps 5 and 6 is `basicTone`
/// version 1's curve (``BasicToneCurve``) whatever version the photo's operation has; the solver is unchanged by
/// ADR-144. Versions (ruling Q5): the result's ``AutoToneResult/tone`` is a new operation's values (recorded at
/// ``BasicToneValues/algorithmVersion``); applied to a photo that already has a `basicTone`, it keeps that operation's
/// version (``AutoToneResult/keepingVersion(of:)``, ``BasicToneValues/replacingValues(with:)``).
public enum AutoToneSolver {
    public static let exposureTargetEV = -0.3
    public static let exposureLimitEV = 3.0
    public static let whiteTargetEV = 2.4
    public static let blackTargetEV = -6.0
    public static let whitePercentile = 99.5
    public static let blackPercentile = 0.5
    public static let clipExcessLimit = 0.001
    /// Steps 2 and 3 (tune; E-AUTO): the bright and dark thresholds in EV, the fractions (in
    /// percent) above which Auto acts, the slopes and the limits of the values it sets.
    public static let highlightThresholdEV = 1.5
    public static let highlightFractionPercent = 5.0
    public static let highlightSlope = 8.0
    public static let highlightLimit = 60.0
    public static let shadowThresholdEV = -3.0
    public static let shadowFractionPercent = 10.0
    public static let shadowSlope = 5.0
    public static let shadowLimit = 50.0

    /// Step 2: Highlights from the percentage of included pixels brighter than +1.5 EV.
    static func highlightsValue(fractionPercent: Double) -> Int {
        guard fractionPercent > highlightFractionPercent else { return 0 }
        return -Int(min(highlightLimit, highlightSlope * (fractionPercent - highlightFractionPercent)).rounded(.toNearestOrAwayFromZero))
    }

    /// Step 3: Shadows from the percentage of included pixels darker than −3 EV.
    static func shadowsValue(fractionPercent: Double) -> Int {
        guard fractionPercent > shadowFractionPercent else { return 0 }
        return Int(min(shadowLimit, shadowSlope * (fractionPercent - shadowFractionPercent)).rounded(.toNearestOrAwayFromZero))
    }

    /// Nearest rank over values sorted ascending: `P_q = x[⌈q·n/100⌉ − 1]`.
    static func rank(_ percentile: Double, count: Int) -> Int {
        min(count - 1, max(0, Int((percentile * Double(count) / 100).rounded(.up)) - 1))
    }

    public static func solve(_ analysis: ToneAnalysisImage) -> AutoToneResult {
        let total = analysis.pixelCount
        var included: [Int] = []
        included.reserveCapacity(total)
        for pixel in 0..<total where !analysis.clipped[pixel] { included.append(pixel) }
        let count = included.count
        guard count > 0 else {
            // Nothing measurable (every pixel provider-clipped): Auto changes nothing.
            return AutoToneResult(exposure: .zero, tone: .identity, report: AutoToneReport(
                analysisWidth: analysis.width, analysisHeight: analysis.height, includedPixels: 0, clippedPixels: analysis.clippedCount,
                trimmedMeanEV: 0, whitePointEV: 0, blackPointEV: 0, whitesCapped: false, blacksCapped: false, highlightClipBaseline: 0,
                highlightClipAfter: 0, shadowClipBaseline: 0, shadowClipAfter: 0
            ))
        }
        let sorted = included.map { Double(analysis.logLuminance[$0]) }.sorted()

        // 1. Exposure.
        let low = rank(25, count: count), high = rank(75, count: count)
        var sum = 0.0
        for index in low...high { sum += sorted[index] }
        let trimmedMean = sum / Double(high - low + 1)
        let wanted = min(max(exposureTargetEV - trimmedMean, -exposureLimitEV), exposureLimitEV)
        let exposure = ExposureValue.clamping(hundredths: Int((wanted * 100).rounded(.toNearestOrAwayFromZero)))
        let ev = exposure.ev
        let scale = exp2(ev)

        // Per included pixel after exposure: L (of max(Y, F)) and the extreme linear-sRGB channels.
        let matrix = WorkingSpaces.rec2020ToLinearSRGB.map { $0.map(Double.init) }
        var logs = [Double](repeating: 0, count: count)
        var maxChannel = [Double](repeating: 0, count: count)
        var minChannel = [Double](repeating: 0, count: count)
        for (slot, pixel) in included.enumerated() {
            let r = Double(analysis.rgb[pixel * 3]) * scale
            let g = Double(analysis.rgb[pixel * 3 + 1]) * scale
            let b = Double(analysis.rgb[pixel * 3 + 2]) * scale
            logs[slot] = BasicToneCurve.logLuminance(BasicToneCurve.luminance(r, g, b))
            let sr = matrix[0][0] * r + matrix[0][1] * g + matrix[0][2] * b
            let sg = matrix[1][0] * r + matrix[1][1] * g + matrix[1][2] * b
            let sb = matrix[2][0] * r + matrix[2][1] * g + matrix[2][2] * b
            maxChannel[slot] = max(sr, sg, sb)
            minChannel[slot] = min(sr, sg, sb)
        }
        let white = sorted[rank(whitePercentile, count: count)] + ev
        let black = sorted[rank(blackPercentile, count: count)] + ev

        // 2./3. Highlights and Shadows from the bright and dark fractions after exposure.
        var bright = 0, dark = 0
        for slot in 0..<count {
            if logs[slot] > highlightThresholdEV { bright += 1 }
            if logs[slot] < shadowThresholdEV { dark += 1 }
        }
        let highlights = highlightsValue(fractionPercent: 100 * Double(bright) / Double(count))
        let shadows = shadowsValue(fractionPercent: 100 * Double(dark) / Double(count))

        func curve(whites: Int, blacks: Int) -> BasicToneCurve {
            // Contrast is 0; every value is within range, so the initializers cannot fail. Version 1: the solver's forward
            // model is version 1's curve (ADR-144 D-W2), whatever version the result records.
            let values = (try? BasicToneValues(highlights: highlights, shadows: shadows, whites: whites, blacks: blacks,
                                               version: BasicToneValues.legacyVersion)) ?? .identity
            return (try? BasicToneCurve(values)) ?? Self.identityCurve
        }

        /// C(w): the fraction of included pixels with any linear-sRGB channel ≥ 1 at Whites `w`.
        /// The change is a pure ratio (Whites never reaches Y′ ≤ 0), so the largest channel
        /// scales by `Y′/Y_c = 2^(L′ − L)`. ADR-086 rule G: a pixel at or below the floor takes
        /// the ratio of the floor (`logs` is already `L` of `max(Y, F)`).
        func highlightClip(_ w: Int) -> Double {
            let tone = curve(whites: w, blacks: 0)
            var clippedPixels = 0
            for slot in 0..<count {
                let value = maxChannel[slot] * exp2(tone.whitesStage(tone.highlightsShadowsStage(logs[slot])) - logs[slot])
                if value >= 1 { clippedPixels += 1 }
            }
            return Double(clippedPixels) / Double(count)
        }

        // 5. Whites.
        // Every stage is increasing in L, so the percentile of L′ is the stages of the percentile.
        func whitePoint(_ w: Int) -> Double {
            let tone = curve(whites: w, blacks: 0)
            return tone.whitesStage(tone.highlightsShadowsStage(white))
        }
        var whites: Int
        if whitePoint(BasicToneValues.maximum) < whiteTargetEV {
            whites = BasicToneValues.maximum
        } else {
            var lower = BasicToneValues.minimum, upper = BasicToneValues.maximum
            while lower < upper {
                let middle = Int((Double(lower + upper) / 2).rounded(.down))
                if whitePoint(middle) >= whiteTargetEV { upper = middle } else { lower = middle + 1 }
            }
            whites = lower
        }
        let highlightBaseline = highlightClip(0)
        var whitesCapped = false
        if whites > 0, highlightClip(whites) - highlightBaseline > clipExcessLimit {
            whitesCapped = true
            var lower = 0, upper = whites
            while lower < upper {
                let middle = (lower + upper + 1) / 2
                if highlightClip(middle) - highlightBaseline <= clipExcessLimit { lower = middle } else { upper = middle - 1 }
            }
            whites = lower
        }

        // 6. Blacks, with Whites fixed.
        let afterWhites = curve(whites: whites, blacks: 0)
        func blackPoint(_ b: Int) -> Double {
            let tone = curve(whites: whites, blacks: b)
            return BasicToneCurve.logLuminance(tone.blackPointStage(BasicToneCurve.middleGray * exp2(tone.logStages(black))))
        }
        /// K(b): the fraction with any linear-sRGB channel ≤ 0 at Blacks `b ≤ 0`. A pixel driven
        /// to Y′ ≤ 0 becomes neutral non-positive; otherwise the ratio keeps every sign. ADR-086
        /// rule G: a pixel at or below the floor follows the same rule with the floor's `Y′`
        /// (`logs` is already `L` of `max(Y, F)`).
        func shadowClip(_ b: Int) -> Double {
            let tone = curve(whites: whites, blacks: b)
            var clippedPixels = 0
            for slot in 0..<count {
                let y1 = BasicToneCurve.middleGray * exp2(afterWhites.whitesStage(afterWhites.highlightsShadowsStage(logs[slot])))
                if minChannel[slot] <= 0 || tone.blackPointStage(y1) <= 0 { clippedPixels += 1 }
            }
            return Double(clippedPixels) / Double(count)
        }
        var blacks: Int
        if blackPoint(BasicToneValues.maximum) <= blackTargetEV {
            blacks = BasicToneValues.maximum
        } else if blackPoint(BasicToneValues.minimum) > blackTargetEV {
            blacks = BasicToneValues.minimum
        } else {
            var lower = BasicToneValues.minimum, upper = BasicToneValues.maximum
            while lower < upper {
                let middle = Int((Double(lower + upper + 1) / 2).rounded(.down))
                if blackPoint(middle) <= blackTargetEV { lower = middle } else { upper = middle - 1 }
            }
            blacks = lower
        }
        let shadowBaseline = shadowClip(0)
        var blacksCapped = false
        if blacks < 0, shadowClip(blacks) - shadowBaseline > clipExcessLimit {
            blacksCapped = true
            var lower = blacks, upper = 0
            while lower < upper {
                let middle = Int((Double(lower + upper) / 2).rounded(.down))
                if shadowClip(middle) - shadowBaseline <= clipExcessLimit { upper = middle } else { lower = middle + 1 }
            }
            blacks = lower
        }

        // A new operation's values (``BasicToneValues/algorithmVersion``); a photo's existing operation keeps its version
        // where the result is applied (ruling Q5).
        let tone = (try? BasicToneValues(highlights: highlights, shadows: shadows, whites: whites, blacks: blacks)) ?? .identity
        return AutoToneResult(exposure: exposure, tone: tone, report: AutoToneReport(
            analysisWidth: analysis.width, analysisHeight: analysis.height, includedPixels: count, clippedPixels: analysis.clippedCount,
            trimmedMeanEV: trimmedMean, whitePointEV: whitePoint(whites), blackPointEV: blackPoint(blacks), whitesCapped: whitesCapped,
            blacksCapped: blacksCapped, highlightClipBaseline: highlightBaseline, highlightClipAfter: highlightClip(whites),
            shadowClipBaseline: shadowBaseline, shadowClipAfter: blacks < 0 ? shadowClip(blacks) : shadowBaseline
        ))
    }

    /// The curve of all-zero values.
    static let identityCurve: BasicToneCurve = {
        guard let curve = try? BasicToneCurve(.identity) else { preconditionFailure("the identity tone curve always exists") }
        return curve
    }()
}
