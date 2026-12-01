import Foundation
import PhotoDomain

/// `grain` version 4 (ADR-103): E-FX card 3's arm G4, frozen in the lab card's `frozen.json`
/// (sha256 `ae6bc45c8d1b95e069f71c009b9f3b0ff8760ac7c5ddc399ec3d08be6ed2cc08`; Float64 reference
/// `s/fx3_grain.py` `field4`, `blur1`, `G_of`). CONFIRMED on the batch-3 held-out rows (13/16 met).
/// It renders recipes that recorded version 4; version 1 (``GrainOperator``) is unchanged.
///
/// **The field** (``GrainFieldV4``), content-independent like version 1:
/// - a **pixel-aligned** lattice: the output pixel whose crop-frame centre is at `frame + (k + 0.5)·step`
///   reads the lattice point `q = round(frame + (k + 0.5)·step − 0.5)` (at full resolution without a crop,
///   `q = k`), with taps `exp(−j²/2σ²)` at the integer offsets `j = −R…R`, `R = ⌈3σ⌉ + 1`, summing to 1.
///   σ → 0 gives white noise. The same PCG lattice and stored seed as version 1 (``SeededNoise``);
/// - two octaves, `σ₀(size)` from the knot law and `σ₁ = c_r·σ₀`, mixed `cos θ·F₀ + sin θ·F₁`, `θ = (π/2)·roughness/100`;
/// - for Size < 25 a fine-size high-pass `F ← (F − h·B₁(F))/s` with `B₁` the 3×3 binomial and `h(size)` from
///   its knots. `B₁` is applied in lattice space (`(δ − h·B₁)∗G` is two separable sums), so a pixel needs no
///   neighbouring pixel's field; `s` is the exact standard deviation of the combined kernel;
/// - unit variance by the exact normaliser of the full-resolution kernel (the reference divides by the
///   empirical deviation); then `F_c = 4·tanh(F/4)`.
///
/// **Where it runs (ADR-103 follow-up).** The field is generated for each region a render asks for on the GPU
/// (``GrainFieldV4GPU``, `trGrainV4*` in the compute library) in float32, with explicit fused multiply-adds in a fixed
/// order; its CPU twin ``GrainFieldV4Float`` gives the same bits (and is the fallback). Both differ from the Float64
/// definition here (which the oracle checks to 1e-15) by float32 rounding only. The image holds the unbounded `F`;
/// the amplitude kernel bounds it. Nothing is cached.
///
/// **Determinism and tiles.** A field value depends only on the spec (seed, size, roughness, frame,
/// scale) and the pixel's absolute place in the output frame, so a tile, a band, a 100% region and an
/// export hold bit-identical values, at any tiling (ADR-102). With the fixed seed (``GrainSeed/lightroomLike``)
/// two photos with the same settings show the same field, anchored at the full-resolution frame's top-left.
///
/// **Render scale (declared approximation, as version 1's C-30).** At one lattice step per pixel the field is
/// exact. On a reduced surface (step > 1) each pixel reads its nearest lattice point through the kernel at
/// `σ_eff = √(σ² + (step² − 1)/12)` (the variance of a box average over `step` lattice points) with the
/// full-resolution normaliser, so the grain is naturally weaker, as in a downsized export: its deviation is
/// within 0.94–1.17× of the full-resolution field box-averaged to the same size (L-PE report, scales ½ and ⅓;
/// version 1's wider prefilter gave 0.35–0.94×). ADR-063's settled fit view renders the full-resolution
/// field. Above 100% (step < 1) the kernel stays at σ.
///
/// **The amplitude** (``GrainOperatorV4``): a constant tone weight in `V = Y^(1/γ_g)`, `Y` the CIE Y of the
/// working Rec.2020 pixel (D50 row, as the card's emulator): `Y′ = max(V + a·F_c, 0)^γ_g`, the pixel scaled by
/// `Y′/Y` (a neutral offset where `Y ≤ 10⁻¹²`), `a = k_a·(amount/100)^η_a·m_s(size)·m_r(roughness)`. The
/// map `V → V′` has slope 1 (L-MONO-G).
public enum GrainV4Model {
    /// The lab card's frozen state (E-FX card 3) these numbers are copied from, to 4 significant digits.
    public static let frozenSHA256 = "ae6bc45c8d1b95e069f71c009b9f3b0ff8760ac7c5ddc399ec3d08be6ed2cc08"

    // MARK: Frozen parameters (arm G4)

    static let s0 = 0.2731
    static let ds10 = 0.009483
    static let ds25 = 0.3161
    static let ds50 = 0.2913
    static let ds75 = 0.2916
    static let ds100 = 0.1548
    static let ms0 = 2.976
    static let ms10 = 1.703
    static let ms50 = 0.8842
    static let ms75 = 0.86
    static let ms100 = 1.016
    static let mr0 = 1.53
    static let mr25 = 1.146
    static let mr75 = 1.129
    static let mr100 = 1.34
    /// σ₁ = c_r·σ₀.
    public static let roughnessSigmaRatio = 1.786
    static let kA = 0.06165
    static let etaA = 0.9759
    /// γ_g: the tone domain `V = Y^(1/γ_g)`.
    public static let gamma = 2.271
    static let h0 = 0.8948
    static let h10 = 0.0
    static let h25 = 0.6687

    // MARK: Knot laws (piecewise linear, as numpy.interp)

    static let sizeKnots: [Double] = [0, 10, 25, 50, 75, 100]
    static let roughnessKnots: [Double] = [0, 25, 50, 75, 100]
    /// σ₀ at the size knots: the running sum of `s0, ds10, …, ds100` (numpy.cumsum order).
    static let sigmaKnots: [Double] = {
        var knots = [s0]
        for step in [ds10, ds25, ds50, ds75, ds100] { knots.append(knots[knots.count - 1] + step) }
        return knots
    }()
    /// m_s at the size knots (25 is the reference size: 1).
    static let sizeAmplitudeKnots: [Double] = [ms0, ms10, 1, ms50, ms75, ms100]
    /// m_r at the roughness knots (50 is the reference: 1).
    static let roughnessAmplitudeKnots: [Double] = [mr0, mr25, 1, mr75, mr100]
    /// h at sizes 0, 10, 25 and 100; used only below 25.
    static let highPassSizes: [Double] = [0, 10, 25, 100]
    static let highPassKnots: [Double] = [h0, h10, h25, 0]

    /// The CIE Y row of linear Rec.2020 adapted to D50 (the card's emulator `REC2020_TO_XYZD50[1]`).
    public static let luminanceWeights: (red: Double, green: Double, blue: Double) = (0.2790587937268015, 0.6753179325300688, 0.04562327164895299)
    /// Below this `Y` the grain is a neutral offset instead of a ratio.
    public static let ratioFloor = 1e-12

    /// numpy.interp for `x` within or beyond increasing knots (clamped at both ends).
    static func interpolate(_ x: Double, _ xs: [Double], _ ys: [Double]) -> Double {
        if x <= xs[0] { return ys[0] }
        if x >= xs[xs.count - 1] { return ys[ys.count - 1] }
        var index = 0
        while xs[index + 1] <= x { index += 1 }
        let slope = (ys[index + 1] - ys[index]) / (xs[index + 1] - xs[index])
        return slope * (x - xs[index]) + ys[index]
    }

    /// σ of an octave in full-resolution pixels: `σ₀(size)` for octave 0, `c_r·σ₀` for octave 1.
    public static func sigma(size: Int, octave: Int) -> Double {
        let sigma0 = interpolate(Double(size), sizeKnots, sigmaKnots)
        return octave == 0 ? sigma0 : roughnessSigmaRatio * sigma0
    }

    /// The high-pass weight h: from its knots below Size 25, else 0.
    public static func highPass(size: Int) -> Double {
        size < 25 ? interpolate(Double(size), highPassSizes, highPassKnots) : 0
    }

    /// `a = k_a·(amount/100)^η_a·m_s(size)·m_r(roughness)`.
    public static func amplitude(amount: Int, size: Int, roughness: Int) -> Double {
        guard amount > 0 else { return 0 }
        let sizeFactor = interpolate(Double(size), sizeKnots, sizeAmplitudeKnots)
        let roughnessFactor = interpolate(Double(roughness), roughnessKnots, roughnessAmplitudeKnots)
        return kA * pow(Double(amount) / 100, etaA) * sizeFactor * roughnessFactor
    }
}

/// The field of `grain` version 4 (see ``GrainV4Model``): Float64 throughout, sums in a fixed order.
/// ``values(_:x:y:width:height:)`` sums separably (one horizontal pass per lattice row, then the vertical
/// pass); ``value(_:x:y:)`` is the same definition pixel by pixel. The two give bit-identical numbers.
public enum GrainFieldV4 {
    /// One axis's kernels of one octave at one render step.
    struct Axis: Sendable {
        /// `exp(−j²/2σ²)`, `j = −R…R`, normalised to sum 1 (summed in ascending j).
        let gaussian: [Double]
        /// `[¼, ½, ¼] ∗ gaussian`, `j = −R − 1…R + 1` (only when the high-pass is on).
        let blurred: [Double]
        var radius: Int { (gaussian.count - 1) / 2 }
    }

    /// Everything one octave needs: its kernels, normaliser and (with the high-pass) its relative deviation.
    struct Octave: Sendable {
        let x: Axis
        let y: Axis
        let normalizer: Double
        let highPassDeviation: Double
    }

    /// The octaves and mixing of one spec.
    struct Plan: Sendable {
        let octaves: [Octave]
        let mix: (octave0: Double, octave1: Double)
        let highPass: Double
        /// `√(m₀²s₀² + m₁²s₁²)` with the high-pass; nil without it (the plain mix has unit variance).
        let deviation: Double?
    }

    static func gaussianTaps(sigma: Double) -> [Double] {
        let radius = SeededNoise.tapRadius(sigma: sigma)
        var weights = [Double](repeating: 0, count: 2 * radius + 1)
        var total = 0.0
        for n in 0..<weights.count {
            let offset = Double(n - radius)
            weights[n] = exp(-(offset * offset) / (2 * sigma * sigma))
            total += weights[n]
        }
        for n in 0..<weights.count { weights[n] /= total }
        return weights
    }

    /// `[¼, ½, ¼] ∗ taps` (full convolution: two more taps).
    static func blurredTaps(_ taps: [Double]) -> [Double] {
        var result = [Double](repeating: 0, count: taps.count + 2)
        for (n, weight) in taps.enumerated() {
            result[n] += 0.25 * weight
            result[n + 1] += 0.5 * weight
            result[n + 2] += 0.25 * weight
        }
        return result
    }

    /// The kernel width at `step` lattice steps per render pixel: σ at or above 100%, below it
    /// `√(σ² + (step² − 1)/12)` (a box average's variance; version 1 uses `(step² − 1)/4`).
    static func renderSigma(_ sigma: Double, step: Double) -> Double {
        step <= 1 ? sigma : (sigma * sigma + (step * step - 1) / 12).squareRoot()
    }

    /// `1/√((Σw²)²/3)`: unit variance at full resolution (lattice values have variance 1/3).
    static func normalizer(sigma: Double) -> Double {
        let squares = gaussianTaps(sigma: sigma).reduce(0) { $0 + $1 * $1 }
        return 1 / (squares * squares / 3).squareRoot()
    }

    /// The deviation of `(δ − h·B₁)∗G` relative to `G` (two-dimensional, separable factors):
    /// `√(1 − 2h·(Σg·bg)²/(Σg²)² + h²·(Σbg²)²/(Σg²)²)`.
    static func highPassDeviation(sigma: Double, highPass h: Double) -> Double {
        let g = gaussianTaps(sigma: sigma), b = blurredTaps(g)
        var gg = 0.0, gb = 0.0, bb = 0.0
        for n in 0..<g.count {
            gg += g[n] * g[n]
            gb += g[n] * b[n + 1]
        }
        for weight in b { bb += weight * weight }
        return (1 - 2 * h * (gb * gb) / (gg * gg) + h * h * (bb * bb) / (gg * gg)).squareRoot()
    }

    static func plan(_ spec: GrainFieldSpec) -> Plan {
        let h = GrainV4Model.highPass(size: spec.size)
        var octaves: [Octave] = []
        for octave in 0..<2 {
            let sigma = GrainV4Model.sigma(size: spec.size, octave: octave)
            func axis(_ step: Double) -> Axis {
                let gaussian = gaussianTaps(sigma: renderSigma(sigma, step: step))
                return Axis(gaussian: gaussian, blurred: h > 0 ? blurredTaps(gaussian) : [])
            }
            octaves.append(Octave(x: axis(spec.stepX), y: axis(spec.stepY), normalizer: normalizer(sigma: sigma),
                                  highPassDeviation: h > 0 ? highPassDeviation(sigma: sigma, highPass: h) : 1))
        }
        let mix = spec.mix
        let deviation: Double? = h > 0
            ? (mix.octave0 * mix.octave0 * octaves[0].highPassDeviation * octaves[0].highPassDeviation
                + mix.octave1 * mix.octave1 * octaves[1].highPassDeviation * octaves[1].highPassDeviation).squareRoot()
            : nil
        return Plan(octaves: octaves, mix: mix, highPass: h, deviation: deviation)
    }

    /// The lattice point read by crop-frame pixel `k` of one axis: `round(frame + (k + 0.5)·step − 0.5)`
    /// (ties away from zero).
    static func latticeIndex(frame: Double, pixel: Int, step: Double) -> Int {
        Int((frame + (Double(pixel) + 0.5) * step - 0.5).rounded(.toNearestOrAwayFromZero))
    }

    /// The lattice point of output-frame pixel `(x, y)`.
    public static func latticePoint(_ spec: GrainFieldSpec, x: Int, y: Int) -> (x: Int, y: Int) {
        let pixel = spec.dihedral.sourcePixel(x: x, y: y, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
        return (latticeIndex(frame: spec.frameX, pixel: pixel.x, step: spec.stepX), latticeIndex(frame: spec.frameY, pixel: pixel.y, step: spec.stepY))
    }

    /// One octave's unbounded, normalised field at one output-frame pixel (before the high-pass's division).
    static func octave(_ spec: GrainFieldSpec, _ plan: Plan, octave: Int, x: Int, y: Int) -> Double {
        let parameters = plan.octaves[octave]
        let point = latticePoint(spec, x: x, y: y)
        let base = SeededNoise.octaveHash(seed: spec.seed, octave: octave)
        func sum(_ wx: [Double], _ wy: [Double]) -> Double {
            let rx = (wx.count - 1) / 2, ry = (wy.count - 1) / 2
            var outer = 0.0
            for (m, weightY) in wy.enumerated() {
                var inner = 0.0
                for (n, weightX) in wx.enumerated() {
                    inner += weightX * SeededNoise.value(SeededNoise.columnHash(base, qx: point.x - rx + n), qy: point.y - ry + m)
                }
                outer += weightY * inner
            }
            return outer
        }
        let smooth = sum(parameters.x.gaussian, parameters.y.gaussian)
        guard plan.highPass > 0 else { return parameters.normalizer * smooth }
        return parameters.normalizer * (smooth - plan.highPass * sum(parameters.x.blurred, parameters.y.blurred))
    }

    /// Both octaves mixed (and, with the high-pass, divided by its deviation).
    static func combine(_ plan: Plan, _ f0: Double, _ f1: Double) -> Double {
        let mixed = plan.mix.octave0 * f0 + plan.mix.octave1 * f1
        guard let deviation = plan.deviation else { return mixed }
        return mixed / deviation
    }

    /// `F` (unbounded) at one output-frame pixel.
    public static func unbounded(_ spec: GrainFieldSpec, x: Int, y: Int) -> Double {
        let plan = Self.plan(spec)
        return combine(plan, octave(spec, plan, octave: 0, x: x, y: y), octave(spec, plan, octave: 1, x: x, y: y))
    }

    /// `F_c = 4·tanh(F/4)` at one output-frame pixel (the reference the tests compare everything with).
    public static func value(_ spec: GrainFieldSpec, x: Int, y: Int) -> Double {
        GrainFieldGenerator.bounded(unbounded(spec, x: x, y: y))
    }

    /// `F_c` for the rectangle `[x, x + width) × [y, y + height)` of the output frame, row-major, row 0 at the
    /// top. Bit-identical to ``value(_:x:y:)`` at every pixel, for every rectangle.
    public static func values(_ spec: GrainFieldSpec, x: Int, y: Int, width: Int, height: Int) -> [Double] {
        guard width > 0, height > 0 else { return [] }
        let cornerA = spec.dihedral.sourcePixel(x: x, y: y, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
        let cornerB = spec.dihedral.sourcePixel(x: x + width - 1, y: y + height - 1, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
        let kx0 = min(cornerA.x, cornerB.x), ky0 = min(cornerA.y, cornerB.y)
        let kWidth = abs(cornerA.x - cornerB.x) + 1, kHeight = abs(cornerA.y - cornerB.y) + 1
        let plan = Self.plan(spec)
        let f0 = octaveRectangle(spec, plan, octave: 0, kx: kx0, ky: ky0, width: kWidth, height: kHeight)
        let f1 = octaveRectangle(spec, plan, octave: 1, kx: kx0, ky: ky0, width: kWidth, height: kHeight)
        var output = [Double](repeating: 0, count: width * height)
        for row in 0..<height {
            for column in 0..<width {
                let pixel = spec.dihedral.sourcePixel(x: x + column, y: y + row, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
                let index = (pixel.y - ky0) * kWidth + (pixel.x - kx0)
                output[row * width + column] = GrainFieldGenerator.bounded(combine(plan, f0[index], f1[index]))
            }
        }
        return output
    }

    /// One octave for a rectangle of the crop frame K (row-major), separably: the same sums, in the same
    /// order, as ``octave(_:_:octave:x:y:)``.
    static func octaveRectangle(_ spec: GrainFieldSpec, _ plan: Plan, octave: Int, kx: Int, ky: Int, width: Int, height: Int) -> [Double] {
        let parameters = plan.octaves[octave]
        let highPass = plan.highPass > 0
        let qx = (0..<width).map { latticeIndex(frame: spec.frameX, pixel: kx + $0, step: spec.stepX) }
        let qy = (0..<height).map { latticeIndex(frame: spec.frameY, pixel: ky + $0, step: spec.stepY) }
        let gx = parameters.x.gaussian, gy = parameters.y.gaussian, bx = parameters.x.blurred, by = parameters.y.blurred
        let rx = parameters.x.radius, ry = parameters.y.radius
        // The widest reach of each axis (one more lattice point for the blurred taps).
        let reachX = highPass ? rx + 1 : rx, reachY = highPass ? ry + 1 : ry
        let latticeX0 = min(qx[0], qx[width - 1]) - reachX, latticeX1 = max(qx[0], qx[width - 1]) + reachX
        let latticeY0 = min(qy[0], qy[height - 1]) - reachY, latticeY1 = max(qy[0], qy[height - 1]) + reachY
        let base = SeededNoise.octaveHash(seed: spec.seed, octave: octave)
        let columnHashes = (latticeX0...latticeX1).map { SeededNoise.columnHash(base, qx: $0) }
        let latticeRows = latticeY1 - latticeY0 + 1
        // Horizontal pass: for each lattice row, the inner sums at each column (Gaussian, and blurred).
        var smoothRows = [Double](repeating: 0, count: latticeRows * width)
        var blurredRows = [Double](repeating: 0, count: highPass ? latticeRows * width : 0)
        var line = [Double](repeating: 0, count: columnHashes.count)
        for latticeRow in 0..<latticeRows {
            let qyRow = latticeY0 + latticeRow
            for index in 0..<columnHashes.count { line[index] = SeededNoise.value(columnHashes[index], qy: qyRow) }
            for column in 0..<width {
                let start = qx[column] - rx - latticeX0
                var inner = 0.0
                for n in 0..<gx.count { inner += gx[n] * line[start + n] }
                smoothRows[latticeRow * width + column] = inner
                if highPass {
                    let blurredStart = start - 1
                    var blurred = 0.0
                    for n in 0..<bx.count { blurred += bx[n] * line[blurredStart + n] }
                    blurredRows[latticeRow * width + column] = blurred
                }
            }
        }
        // Vertical pass: the outer sums, the high-pass, the normaliser.
        var result = [Double](repeating: 0, count: width * height)
        for row in 0..<height {
            let start = qy[row] - ry - latticeY0
            for column in 0..<width {
                var smooth = 0.0
                for m in 0..<gy.count { smooth += gy[m] * smoothRows[(start + m) * width + column] }
                if highPass {
                    var blurred = 0.0
                    for m in 0..<by.count { blurred += by[m] * blurredRows[(start - 1 + m) * width + column] }
                    result[row * width + column] = parameters.normalizer * (smooth - plan.highPass * blurred)
                } else {
                    result[row * width + column] = parameters.normalizer * smooth
                }
            }
        }
        return result
    }
}

/// The CPU reference (Float64) of version 4's amplitude and the uniforms of `trGrainApplyV4`.
public struct GrainOperatorV4: Sendable, Hashable {
    /// `a = k_a·(amount/100)^η_a·m_s·m_r`.
    public let amplitude: Double
    public let gamma: Double

    public init(_ values: GrainValues) {
        amplitude = GrainV4Model.amplitude(amount: values.amount, size: values.size, roughness: values.roughness)
        gamma = GrainV4Model.gamma
    }

    /// The working pixel's Y (D50 row).
    public static func luminance(_ rgb: Oklab.Vector) -> Double {
        let w = GrainV4Model.luminanceWeights
        return w.red * rgb.x + w.green * rgb.y + w.blue * rgb.z
    }

    /// `V = max(Y, 0)^(1/γ)`: the domain the amplitude is defined in (and the precision contract's).
    public func toneValue(_ rgb: Oklab.Vector) -> Double {
        pow(max(Self.luminance(rgb), 0), 1 / gamma)
    }

    /// One pixel (extended linear Rec.2020) for the bounded field value at its lattice point.
    public func apply(_ rgb: Oklab.Vector, field: Double) -> Oklab.Vector {
        let y = Self.luminance(rgb)
        let clamped = max(y, 0)
        let shifted = pow(max(pow(clamped, 1 / gamma) + amplitude * field, 0), gamma)
        if y > GrainV4Model.ratioFloor { return rgb * (shifted / y) }
        return rgb + Oklab.Vector(repeating: shifted - clamped)
    }

    /// One pixel for the UNBOUNDED field value `F` (what the v4 field image holds): ``apply(_:field:)`` of `4·tanh(F/4)`.
    public func apply(_ rgb: Oklab.Vector, unboundedField: Double) -> Oklab.Vector {
        apply(rgb, field: GrainFieldGenerator.bounded(unboundedField))
    }

    /// The uniforms of `trGrainApplyV4` (float32): `(a, 1/γ, γ, Y floor)` and `(the Y row, the field bound)`.
    public var kernelParameters: [Float] { [Float(amplitude), Float(1 / gamma), Float(gamma), Float(GrainV4Model.ratioFloor)] }
    public static var kernelLuminance: [Float] {
        let w = GrainV4Model.luminanceWeights
        return [Float(w.red), Float(w.green), Float(w.blue), Float(GrainFieldSpec.bound)]
    }
}
