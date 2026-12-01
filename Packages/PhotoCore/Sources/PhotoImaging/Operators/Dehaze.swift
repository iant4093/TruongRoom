import Foundation
import PhotoDomain

/// One fitted arm of card 5's operator OP-DEHAZE-5 "LRR-H" (lab `e-dehaze-card5-2026-10-24`): the frozen θ of
/// `run/results/fit_H-c.json` (a > 0) or `fit_N-b.json` (a < 0), at full precision (lab hand-off
/// `e-dehaze-card7-2026-11-03/goldens/manifest.json`, `theta`).
public struct DehazeArm: Sendable, Hashable {
    /// γ, o, c_lo, c_hi, s, t_q, c_q, β, h_q, ω (ω = 0: no desaturation weight, W = 1).
    public let gamma: Double
    public let offset: Double
    public let curveLow: Double
    public let curveHigh: Double
    public let saturation: Double
    public let textureGain: Double
    public let clarityGain: Double
    public let beta: Double
    public let hazeGain: Double
    public let omega: Double
    /// σ_s of the haze band's recursive filter, in analysis pixels (96 for both arms).
    public let sigmaSpatial: Double
}

/// The frozen constants of `dehaze` version 1 (ADR-130; IMPLEMENTATION-NOTES of lab card 7). **Not Lightroom-matched**:
/// E-DH-7 found no arm that passes LR-D, and these are card 5's best arms, shipped "approximate — not matching
/// Lightroom". A change of any value is a new ``version`` (and a new `dehaze` operation version, ADR-100.1).
public enum DehazeConstants {
    /// The operator version (equal to `DehazeValues.algorithmVersion` 1).
    public static let version = 1
    /// H-c (card 5; sha256 e823d6c5…2d98).
    public static let positive = DehazeArm(
        gamma: 1.1380799518926408, offset: -0.4449464727919945, curveLow: 0.03361852456953973, curveHigh: 0.08000324999388608,
        saturation: 0.22575760559487068, textureGain: 0.2806997645650662, clarityGain: 0.7353094712050279, beta: -3.217551078810562,
        hazeGain: 0.5441018703611409, omega: 0.09817934244792426, sigmaSpatial: 96
    )
    /// N-b (card 5; sha256 54f4eee6…c46b).
    public static let negative = DehazeArm(
        gamma: 1.0493685516737812, offset: -1.7348988178885236, curveLow: 0.24250263109130343, curveHigh: 0.5120020338485631,
        saturation: 0.61689299101679, textureGain: 0.3403802708113468, clarityGain: 0.046477172690228885, beta: -1.3253654092452258,
        hazeGain: 0.19699816664118242, omega: 0, sigmaSpatial: 96
    )
    /// F = 2⁻²⁰ and the 0.18 pivot of `L = log2(max(Y, F)/0.18)` (``BasicToneCurve``).
    public static let floor = BasicToneCurve.floor
    /// w of the scene-pivot curve (EV).
    public static let curveWidth = 0.5
    /// σ_r of the recursive filter (EV) and its iteration count.
    public static let sigmaRange = 0.3
    public static let filterIterations = 3
    /// The JBU range σ (EV) and its floor.
    public static let upsampleSigma = 0.15
    public static let upsampleFloor = 1e-4
    /// The floor of min/max for the desaturation cue Q.
    public static let ratioFloor = 1e-9
    /// The scene statistic h counts pixels with L in this band (EV); without one, h = 0.5.
    public static let hazeBand: ClosedRange<Double> = -3...2
    /// κ of rule A′ (``PixelChromaBound/rho``).
    public static let chromaBound = PixelChromaBound.rho

    public static func arm(for amount: Int) -> DehazeArm { amount > 0 ? positive : negative }

    /// e = sign(a)·|a|^γ·max(0, 1 + β·(h − 0.5)), a ∈ [−1, 1].
    public static func strength(_ a: Double, arm: DehazeArm, h: Double) -> Double {
        guard a != 0 else { return 0 }
        let m = max(0, 1 + arm.beta * (h - 0.5))
        return (a < 0 ? -1 : 1) * pow(abs(a), arm.gamma) * m
    }
}

/// **The whole-frame analysis fields of Dehaze** (IMPLEMENTATION-NOTES steps 1 and 5): computed once per analysis
/// image I_a (the 1024-px area downsample of the dehaze slot's own input), independent of the amount and θ (both
/// arms use σ_s = 96). Reconstructible, never authoritative. Float64, CPU (the recursive filter is sequential).
///
/// - P: nearest-rank median of L over max(I_a, 0); h: nearest-rank median of min_c/max_c over pixels with
///   L ∈ [−3, 2] and max_c > 0 (0.5 when none qualifies).
/// - L_a = L of max(I_a, 0); B = RF(L_a; guide L_a; σ_s 96, σ_r 0.3, 3 iterations).
/// - Q_a = min_c/max_c of max(I_a, 10⁻⁹); Q_s = RF(Q_a; guide L_a); Qmed = nearest-rank median of Q_a.
public struct DehazeAnalysis: Sendable {
    /// This computation's identity (a render request compares analyses by it, never by their planes).
    public let id: UUID
    public let width: Int
    public let height: Int
    public let pivot: Double
    public let hazeRatio: Double
    public let logLuminance: [Double]
    public let base: [Double]
    public let ratioBase: [Double]
    public let ratioMedian: Double

    /// The fields of an analysis image given as linear Rec.2020 RGB (three Float64 per pixel, row-major top-down).
    public static func make(rgb: [Double], width: Int, height: Int) -> DehazeAnalysis {
        precondition(width > 0 && height > 0 && rgb.count == width * height * 3, "a non-empty RGB analysis image")
        let count = width * height
        let floor = DehazeConstants.floor
        var logL = [Double](repeating: 0, count: count)
        var ratio = [Double](repeating: 0, count: count)
        var hazeSamples: [Double] = []
        hazeSamples.reserveCapacity(count)
        for pixel in 0..<count {
            let r = rgb[3 * pixel], g = rgb[3 * pixel + 1], b = rgb[3 * pixel + 2]
            let pr = max(r, 0), pg = max(g, 0), pb = max(b, 0)
            let l = log2(max(DehazeMath.luminance(pr, pg, pb), floor) / 0.18)
            logL[pixel] = l
            let hi = max(pr, pg, pb)
            if l >= DehazeConstants.hazeBand.lowerBound, l <= DehazeConstants.hazeBand.upperBound, hi > 0 {
                hazeSamples.append(min(pr, pg, pb) / hi)
            }
            let fr = max(r, DehazeConstants.ratioFloor), fg = max(g, DehazeConstants.ratioFloor), fb = max(b, DehazeConstants.ratioFloor)
            ratio[pixel] = min(fr, fg, fb) / max(fr, fg, fb)
        }
        let pivot = DehazeMath.nearestRank(logL, percent: 50)
        let haze = hazeSamples.isEmpty ? 0.5 : DehazeMath.nearestRank(hazeSamples, percent: 50)
        let sigma = DehazeConstants.positive.sigmaSpatial
        let base = DehazeMath.recursiveFilter(logL, guide: logL, width: width, height: height, sigmaSpatial: sigma)
        let ratioBase = DehazeMath.recursiveFilter(ratio, guide: logL, width: width, height: height, sigmaSpatial: sigma)
        return DehazeAnalysis(id: UUID(), width: width, height: height, pivot: pivot, hazeRatio: haze, logLuminance: logL, base: base,
                              ratioBase: ratioBase, ratioMedian: DehazeMath.nearestRank(ratio, percent: 50))
    }

    /// The fields of the dehaze slot's analysis image in graph v3: the analysis node's image A3 = Look(Vig(A0)) times
    /// the recipe's exposure gain 2^EV (the slot input is exposure × A3; Dehaze is not exposure-equivariant, so the
    /// gain is part of its input and of its cache key).
    public static func make(tone: ToneAnalysisImage, exposure: ExposureValue) -> DehazeAnalysis {
        // The exposure node multiplies by this same Float gain (``ExposureValue/linearScale``).
        let gain = Double(exposure.linearScale)
        let rgb = tone.rgb.map { Double($0) * gain }
        return make(rgb: rgb, width: tone.width, height: tone.height)
    }
}

/// The operator's pure functions (Float64), shared by the reference, the band processor and the tests.
public enum DehazeMath {
    /// Y = 0.2627 R + 0.6780 G + 0.0593 B (``BasicToneCurve/luminance(_:_:_:)``).
    @inline(__always)
    public static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double { BasicToneCurve.luminance(r, g, b) }

    /// Nearest rank: s[⌈p·n/100⌉ − 1] of the sorted values (NaN for no values).
    public static func nearestRank(_ values: [Double], percent: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let rank = max(1, Int((percent / 100 * Double(sorted.count)).rounded(.up)))
        return sorted[rank - 1]
    }

    /// The Gastal–Oliveira recursive filter (domain transform, N iterations; card 3's `dh3.rf`) of a plane with a
    /// one-channel guide: d = 1 + (σ_s/σ_r)·|ΔG| between neighbours; iteration i uses
    /// σ_H = σ_s·√3·2^(N−i)/√(4^N − 1) and a = exp(−√2/σ_H); each iteration runs left→right, right→left, then
    /// top→bottom, bottom→top, X[x] += a^d·(X[x∓1] − X[x]).
    public static func recursiveFilter(_ plane: [Double], guide: [Double], width: Int, height: Int, sigmaSpatial: Double,
                                       sigmaRange: Double = DehazeConstants.sigmaRange,
                                       iterations: Int = DehazeConstants.filterIterations) -> [Double] {
        var x = plane
        let ratio = sigmaSpatial / sigmaRange
        // dx[y][x − 1]: the edge between x − 1 and x; dy[y − 1][x]: the edge between rows y − 1 and y.
        var dx = [Double](repeating: 0, count: max(0, width - 1) * height)
        var dy = [Double](repeating: 0, count: width * max(0, height - 1))
        for row in 0..<height where width > 1 {
            for column in 1..<width {
                dx[row * (width - 1) + column - 1] = 1 + ratio * abs(guide[row * width + column] - guide[row * width + column - 1])
            }
        }
        for row in 1..<max(1, height) {
            for column in 0..<width {
                dy[(row - 1) * width + column] = 1 + ratio * abs(guide[row * width + column] - guide[(row - 1) * width + column])
            }
        }
        let n = Double(iterations)
        var vx = [Double](repeating: 0, count: dx.count)
        var vy = [Double](repeating: 0, count: dy.count)
        for i in 1...iterations {
            let sigmaH = sigmaSpatial * 3.0.squareRoot() * pow(2, n - Double(i)) / (pow(4, n) - 1).squareRoot()
            let a = exp(-(2.0.squareRoot()) / sigmaH)
            for index in dx.indices { vx[index] = pow(a, dx[index]) }
            for index in dy.indices { vy[index] = pow(a, dy[index]) }
            if width > 1 {
                for row in 0..<height {
                    let base = row * width, edge = row * (width - 1)
                    for column in 1..<width {
                        x[base + column] += vx[edge + column - 1] * (x[base + column - 1] - x[base + column])
                    }
                    for column in stride(from: width - 2, through: 0, by: -1) {
                        x[base + column] += vx[edge + column] * (x[base + column + 1] - x[base + column])
                    }
                }
            }
            if height > 1 {
                for row in 1..<height {
                    let base = row * width, edge = (row - 1) * width
                    for column in 0..<width {
                        x[base + column] += vy[edge + column] * (x[base - width + column] - x[base + column])
                    }
                }
                for row in stride(from: height - 2, through: 0, by: -1) {
                    let base = row * width, edge = row * width
                    for column in 0..<width {
                        x[base + column] += vy[edge + column] * (x[base + width + column] - x[base + column])
                    }
                }
            }
        }
        return x
    }

    /// One axis of the 4×4 joint bilateral upsampling (card 5's `_axis`): for frame pixel p of an axis of `frame`
    /// pixels, x_a = (p + 0.5)/frame·analysis − 0.5, f = ⌊x_a⌋, taps f − 1…f + 2 (clamped into the analysis grid)
    /// with the tent weight max(0, 1 − |x_a − (f + k)|/2) of the unclamped tap.
    @inline(__always)
    static func axis(_ p: Int, frame: Int, analysis: Int) -> (index: SIMD4<Int>, weight: SIMD4<Double>) {
        let xa = (Double(p) + 0.5) / Double(frame) * Double(analysis) - 0.5
        let f = Int(xa.rounded(.down))
        var index = SIMD4<Int>(repeating: 0)
        var weight = SIMD4<Double>(repeating: 0)
        for k in 0..<4 {
            let i = f + k - 1
            index[k] = min(max(i, 0), analysis - 1)
            weight[k] = max(0, 1 - abs(xa - Double(i)) / 2)
        }
        return (index, weight)
    }

    /// ln(1 + e^z), stable (numpy's `logaddexp(0, z)`).
    @inline(__always)
    static func softplus(_ z: Double) -> Double { max(z, 0) + log1p(exp(-abs(z))) }
}

/// **`dehaze` version 1** (ADR-130; OP-DEHAZE-5 "LRR-H", card 5's H-c for a > 0 and N-b for a < 0), the Float64
/// reference and the render path's CPU implementation (one code path: preview and export run it through
/// ``DehazeProcessor``). Labelled "approximate — not matching Lightroom"; never described as Lightroom-matched.
///
/// Per render pixel with L = log2(max(Y, F)/0.18) of the slot input and a = amount/100:
/// 1. e = sign(a)·|a|^γ·max(0, 1 + β(h − 0.5)) (P, h from the analysis fields);
/// 2. ΔL_c = e·[o + c_lo·x + (c_hi − c_lo)·w·(ln(1 + e^{x/w}) − ln 2)], x = L − P, w = 0.5;
/// 3. ΔL_d = (T/100)·Ut + (C/100)·Uc, T = clip(100·e·t_q, ±100), C = clip(100·e·c_q, ±100), with the detailBand v2
///    (OP-DETAIL-BAND-2, LLF3) unit responses on the render-resolution L of the frame: Ut = ΔL(Texture +100) for
///    T > 0 and −ΔL(Texture −100) for T < 0, Uc = ΔL(Clarity +100) (exact: LLF3 is linear in its gain for a fixed sign);
/// 4. ΔL_h = e·h_q·W·tanh(L − B↑), B↑ (and Q_s↑) the 4×4 JBU of the analysis fields at the pixel,
///    W = clip(1 + ω(Q_s↑ − Qmed), 0, 2) (H-c) or 1 (N-b);
/// 5. rule G: t = Y_c·2^(ΔL_c + ΔL_d + ΔL_h), G = max(t, 0)/Y_c, out = RGB·G + min(t, 0); then A′ (κ = 16);
/// 6. Oklab (a, b) × max(0, 1 + e·s).
///
/// **Tiling.** Pointwise apart from the JBU (analysis grid only) and the detail term, whose dependency radius is
/// detailBand v2's (``dependencyRadius``): a window holding the output rows ± that radius (clipped to the frame)
/// equals whole-frame evaluation.
public struct DehazeOperator: Sendable {
    public let values: DehazeValues
    public let arm: DehazeArm
    public let analysis: DehazeAnalysis
    public let frameWidth: Int
    public let frameHeight: Int
    /// e for this amount and the analysis's h.
    public let strength: Double
    /// T and C of the detail term (0 when absent).
    public let textureAmount: Double
    public let clarityAmount: Double

    public init(_ values: DehazeValues, analysis: DehazeAnalysis, frameWidth: Int, frameHeight: Int) throws(PhotoError) {
        guard DehazeValues.renderableVersions.contains(values.version), values.version == DehazeConstants.version else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: "dehaze version \(values.version) is not rendered by this build")
        }
        guard frameWidth > 0, frameHeight > 0 else { throw PhotoError(.invalidInput, safeDiagnostic: "Dehaze needs a non-empty frame") }
        self.values = values
        arm = DehazeConstants.arm(for: values.amount)
        self.analysis = analysis
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        let e = DehazeConstants.strength(values.strength, arm: arm, h: analysis.hazeRatio)
        strength = e
        textureAmount = min(max(100 * e * arm.textureGain, -100), 100)
        clarityAmount = min(max(100 * e * arm.clarityGain, -100), 100)
    }

    public var renderLongEdge: Int { max(frameWidth, frameHeight) }

    /// The rows a window needs beyond its own output rows on each side (detailBand v2's R_dep; 0 without a detail term).
    public var dependencyRadius: Int {
        (textureAmount == 0 && clarityAmount == 0) ? 0 : DetailBandPyramid.dependencyRadius(renderLongEdge: renderLongEdge)
    }

    /// One window's result (row-major from `rows.lowerBound`, every column of the window).
    public struct Output: Sendable {
        public let width: Int
        public let rows: Range<Int>
        /// Linear Rec.2020 RGB, three values per pixel.
        public let rgb: [Double]
        public let curve: [Double]
        public let detail: [Double]
        public let haze: [Double]
    }

    /// The operator on the window rows `rows` of an RGB window (three Float64 per pixel, `width × height`, top-down)
    /// whose top-left sits at (`originX`, `originY`) in the frame. The detail term reads the whole window (its edges
    /// mirrored: exact at the frame's borders, and inside the frame when the window holds `rows` ±
    /// ``dependencyRadius``).
    ///
    /// `units` are the detail term's LLF3 unit responses of exactly this window, origin and rows
    /// (``detailUnits(logLuminance:width:height:originX:originY:rows:)``), when the caller already has them: they do not
    /// depend on the amount, so several amounts of one arm share them. Nil: computed here.
    public func apply(rgb window: [Double], width: Int, height: Int, originX: Int = 0, originY: Int = 0, rows: Range<Int>? = nil,
                      units: DetailUnits? = nil) throws(PhotoError) -> Output {
        let rows = rows ?? 0..<height
        precondition(window.count == width * height * 3 && rows.lowerBound >= 0 && rows.upperBound <= height, "rows of the window")
        let floor = DehazeConstants.floor
        // L of the whole window (the detail term reads it all).
        var plane = [Double](repeating: 0, count: width * height)
        for pixel in plane.indices {
            plane[pixel] = log2(max(DehazeMath.luminance(window[3 * pixel], window[3 * pixel + 1], window[3 * pixel + 2]), floor) / 0.18)
        }
        let detail = try detailTerm(plane: plane, width: width, height: height, originX: originX, originY: originY, rows: rows, units: units)
        let count = rows.count * width
        var output = [Double](repeating: 0, count: count * 3)
        var curveOut = [Double](repeating: 0, count: count)
        var hazeOut = [Double](repeating: 0, count: count)
        let e = self.strength
        let arm = self.arm
        let analysis = self.analysis
        let pivot = analysis.pivot
        let w = DehazeConstants.curveWidth
        let ln2 = log(2.0)
        let saturationScale = max(0, 1 + e * arm.saturation)
        let kappa = DehazeConstants.chromaBound
        let twoSigma2 = 2 * DehazeConstants.upsampleSigma * DehazeConstants.upsampleSigma
        let usesWeight = arm.omega != 0
        let columnAxes = (0..<width).map { DehazeMath.axis(originX + $0, frame: frameWidth, analysis: analysis.width) }
        let frameHeight = self.frameHeight
        output.withUnsafeMutableBufferPointer { out in
            curveOut.withUnsafeMutableBufferPointer { curves in
                hazeOut.withUnsafeMutableBufferPointer { hazes in
                    let outBase = DehazeRowPointer(out.baseAddress!), curveBase = DehazeRowPointer(curves.baseAddress!)
                    let hazeBase = DehazeRowPointer(hazes.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: rows.count) { index in
                        let row = rows.lowerBound + index
                        let rowAxis = DehazeMath.axis(originY + row, frame: frameHeight, analysis: analysis.height)
                        let ys = rowAxis.index, wys = rowAxis.weight
                        for column in 0..<width {
                            let pixel = row * width + column
                            let r = window[3 * pixel], g = window[3 * pixel + 1], b = window[3 * pixel + 2]
                            let y = DehazeMath.luminance(r, g, b)
                            let yc = max(y, floor)
                            let l = log2(yc / 0.18)
                            // Step 2: the scene-pivot curve.
                            let x = l - pivot
                            let curve = e * (arm.offset + arm.curveLow * x + (arm.curveHigh - arm.curveLow) * w * (DehazeMath.softplus(x / w) - ln2))
                            // Step 4: the haze band (JBU of B, and of Q_s for H-c).
                            let xs = columnAxes[column].index, wxs = columnAxes[column].weight
                            var numB = 0.0, numQ = 0.0, den = 0.0
                            for a in 0..<4 {
                                let rowBase = ys[a] * analysis.width
                                for c in 0..<4 {
                                    let j = rowBase + xs[c]
                                    let d = l - analysis.logLuminance[j]
                                    let weight = (wys[a] * wxs[c]) * (exp(-d * d / twoSigma2) + DehazeConstants.upsampleFloor)
                                    den += weight
                                    numB += weight * analysis.base[j]
                                    if usesWeight { numQ += weight * analysis.ratioBase[j] }
                                }
                            }
                            let upBase = numB / den
                            var weightW = 1.0
                            if usesWeight { weightW = min(max(1 + arm.omega * (numQ / den - analysis.ratioMedian), 0), 2) }
                            let haze = e * arm.hazeGain * weightW * tanh(l - upBase)
                            let outIndex = index * width + column
                            let delta = curve + detail[outIndex] + haze
                            // Step 5: rule G, then A′.
                            let t = yc * pow(2, delta)
                            let gain = max(t, 0) / yc
                            let lift = min(t, 0)
                            var o0 = r * gain + lift, o1 = g * gain + lift, o2 = b * gain + lift
                            let m = max(abs(r - y), abs(g - y), abs(b - y))
                            if m > kappa * yc {
                                let beta = kappa * yc / m
                                let yOut = DehazeMath.luminance(o0, o1, o2)
                                let chroma = 1 + beta * (gain - 1)
                                o0 = yOut + (r - y) * chroma
                                o1 = yOut + (g - y) * chroma
                                o2 = yOut + (b - y) * chroma
                            }
                            // Step 6: Oklab chroma.
                            if saturationScale != 1 { (o0, o1, o2) = DehazeOklab.scaleChroma(o0, o1, o2, by: saturationScale) }
                            outBase[3 * outIndex] = o0
                            outBase[3 * outIndex + 1] = o1
                            outBase[3 * outIndex + 2] = o2
                            curveBase[outIndex] = curve
                            hazeBase[outIndex] = haze
                        }
                    }
                }
            }
        }
        return Output(width: width, rows: rows, rgb: output, curve: curveOut, detail: detail, haze: hazeOut)
    }

    /// The detail term's LLF3 unit responses on the rows of a window (row-major, every window column): ΔL(Texture +100),
    /// ΔL(Texture −100) and ΔL(Clarity +100) of detailBand v2. They depend only on the window's L, its place in the frame
    /// and the frame's long edge, never on the Dehaze amount.
    public struct DetailUnits: Sendable {
        public var texturePositive: [Double]?
        public var textureNegative: [Double]?
        public var clarity: [Double]?

        public init(texturePositive: [Double]? = nil, textureNegative: [Double]? = nil, clarity: [Double]? = nil) {
            self.texturePositive = texturePositive
            self.textureNegative = textureNegative
            self.clarity = clarity
        }
    }

    /// One LLF3 unit response (detailBand v2 at Texture or Clarity ±100) of the window rows `rows`.
    public static func unitResponse(texture: Int, clarity: Int, logLuminance plane: [Double], width: Int, height: Int, frameWidth: Int,
                                    frameHeight: Int, originX: Int = 0, originY: Int = 0, rows: Range<Int>) throws(PhotoError) -> [Double] {
        let unit = DetailBandPyramidOperator(try DetailBandValues(texture: texture, clarity: clarity, version: 2),
                                             renderLongEdge: max(frameWidth, frameHeight))
        let placement = DetailBandOperator.Placement(frameWidth: frameWidth, frameHeight: frameHeight, originX: originX, originY: originY)
        return unit.deltaL(logLuminance: plane, width: width, height: height, placement: placement, rows: rows)
    }

    /// Every unit response of a window (three LLF3 evaluations), for callers that render several amounts of one input.
    public static func detailUnits(logLuminance plane: [Double], width: Int, height: Int, frameWidth: Int, frameHeight: Int,
                                   originX: Int = 0, originY: Int = 0, rows: Range<Int>) throws(PhotoError) -> DetailUnits {
        func response(_ texture: Int, _ clarity: Int) throws(PhotoError) -> [Double] {
            try unitResponse(texture: texture, clarity: clarity, logLuminance: plane, width: width, height: height, frameWidth: frameWidth,
                             frameHeight: frameHeight, originX: originX, originY: originY, rows: rows)
        }
        return DetailUnits(texturePositive: try response(100, 0), textureNegative: try response(-100, 0), clarity: try response(0, 100))
    }

    /// Step 3: ΔL_d of `rows` (all window columns), from detailBand v2's LLF3 (one evaluation per non-zero control, unless
    /// `units` already holds it): (T/100)·Ut + (C/100)·Uc, with Ut = ΔL(Texture +100) for T > 0 and −ΔL(Texture −100) for
    /// T < 0, so (T/100)·Ut_n = (|T|/100)·ΔL(Texture −100).
    func detailTerm(plane: [Double], width: Int, height: Int, originX: Int, originY: Int, rows: Range<Int>, units: DetailUnits? = nil)
        throws(PhotoError) -> [Double] {
        var detail = [Double](repeating: 0, count: rows.count * width)
        guard textureAmount != 0 || clarityAmount != 0 else { return detail }
        func response(_ texture: Int, _ clarity: Int) throws(PhotoError) -> [Double] {
            try Self.unitResponse(texture: texture, clarity: clarity, logLuminance: plane, width: width, height: height, frameWidth: frameWidth,
                                  frameHeight: frameHeight, originX: originX, originY: originY, rows: rows)
        }
        if textureAmount != 0 {
            let unit: [Double]
            if let known = textureAmount > 0 ? units?.texturePositive : units?.textureNegative {
                unit = known
            } else {
                unit = try response(textureAmount > 0 ? 100 : -100, 0)
            }
            precondition(unit.count == detail.count, "the texture unit response of these rows")
            let scale = abs(textureAmount) / 100
            for index in detail.indices { detail[index] += scale * unit[index] }
        }
        if clarityAmount != 0 {
            let unit: [Double]
            if let known = units?.clarity {
                unit = known
            } else {
                unit = try response(0, 100)
            }
            precondition(unit.count == detail.count, "the clarity unit response of these rows")
            let scale = clarityAmount / 100
            for index in detail.indices { detail[index] += scale * unit[index] }
        }
        return detail
    }
}

/// Oklab with the pinned matrices (S10–S15 operator sheet 0.4; ``ColorConstantsTable``), signed cube roots, and the
/// Float64 inverses (card 4's `M1i`, `M2i`).
enum DehazeOklab {
    static let m1: [[Double]] = [ColorConstantsTable.oklabM1Row0, ColorConstantsTable.oklabM1Row1, ColorConstantsTable.oklabM1Row2]
    static let m2: [[Double]] = [ColorConstantsTable.oklabM2Row0, ColorConstantsTable.oklabM2Row1, ColorConstantsTable.oklabM2Row2]
    static let m1Inverse = inverse(m1)
    static let m2Inverse = inverse(m2)

    @inline(__always)
    static func multiply(_ m: [[Double]], _ v: (Double, Double, Double)) -> (Double, Double, Double) {
        (m[0][0] * v.0 + m[0][1] * v.1 + m[0][2] * v.2, m[1][0] * v.0 + m[1][1] * v.1 + m[1][2] * v.2,
         m[2][0] * v.0 + m[2][1] * v.1 + m[2][2] * v.2)
    }

    /// RGB → Oklab, (a, b) × `scale`, → RGB.
    @inline(__always)
    static func scaleChroma(_ r: Double, _ g: Double, _ b: Double, by scale: Double) -> (Double, Double, Double) {
        let lms = multiply(m1, (r, g, b))
        let lab = multiply(m2, (cbrt(lms.0), cbrt(lms.1), cbrt(lms.2)))
        let back = multiply(m2Inverse, (lab.0, lab.1 * scale, lab.2 * scale))
        return multiply(m1Inverse, (back.0 * back.0 * back.0, back.1 * back.1 * back.1, back.2 * back.2 * back.2))
    }

    static func inverse(_ m: [[Double]]) -> [[Double]] {
        let a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2]
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
        let det = a * A + b * B + c * C
        return [[A / det, -(b * i - c * h) / det, (b * f - c * e) / det],
                [B / det, (a * i - c * g) / det, -(a * f - c * d) / det],
                [C / det, -(a * h - b * g) / det, (a * e - b * d) / det]]
    }
}

/// Moves an output pointer into `concurrentPerform`'s closure: every iteration writes its own row.
struct DehazeRowPointer: @unchecked Sendable {
    let base: UnsafeMutablePointer<Double>
    init(_ base: UnsafeMutablePointer<Double>) { self.base = base }
    subscript(index: Int) -> Double {
        get { base[index] }
        nonmutating set { base[index] = newValue }
    }
}
