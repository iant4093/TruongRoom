import CoreImage
import Foundation
import PhotoDomain

/// `grain` version 5 (ADR-144 item 1(c)) = the lab's frozen G12: `e-grain-u-2026-11-14/frozen-8/G12.json`
/// (sha256 `9480c037a4b2dc01de5b97f96d0619441f92b24b5fab2c7b822a3dfbde7ed69d`) with the reference code `tools/grain_u.py`
/// (`480e5be9c9623145822dae31420141d35025028e0fd36bb6540d05e6f13655c3`; design `DESIGN.md` §"Grain v5 = G12",
/// `81f8d594ec80e29e07d519d315707d439d6a60d94dc80db04c818c591603a090`). The reference code governs (PLAN §3.3).
///
/// Order (DESIGN §1): **plan** (``GrainV5Plan``, Float64) → **blur-mix** (Size > 30 and Amount > 0: the image mixed with
/// its per-channel Gaussian blur, linear Rec.2020, ``GrainV5Blur``) → **field** (``GrainFieldV5``: octave 0 a DoG band-pass
/// `G(σ₀) − G(k·σ₀)` on lattice 0, octave 1 the low-pass `G(c_r·σ₀)` on lattice 1, mixed `cos θ`/`sin θ` with the exact
/// unit-variance normalisers, on the numpy lattice of ruling Q1 = A, ``GrainV5Lattice``) → **gain** (``GrainOperatorV5``:
/// per linear-ProPhoto channel with the product's true matrices, `c′ = c + c⁺·(gain − 1)`).
///
/// Coordinates are version 4's: the lattice sits on the full-resolution source frame T through ``EffectsFrame``; at
/// 100 % and in export (one lattice step per pixel) everything is exact. Reduced surfaces (step > 1) are declared
/// approximation D-G1 (ruling Q6): each DoG component's σ and σ₁ become `√(σ² + (step² − 1)/12)` with the full-resolution
/// normalisers, and the blur runs at `σ_b/step` render pixels (reported like v4's L-PE, not gated).
///
/// Precision: float32 or wider everywhere (lattice, field, blur passes, gain); never float16 (ADR-144 item 3(c)).
public struct GrainV5Model: Sendable, Hashable {
    /// The frozen sources (sha256) the port pins.
    public static let frozenParametersSHA256 = "9480c037a4b2dc01de5b97f96d0619441f92b24b5fab2c7b822a3dfbde7ed69d"
    public static let referenceCodeSHA256 = "480e5be9c9623145822dae31420141d35025028e0fd36bb6540d05e6f13655c3"
    public static let designSHA256 = "81f8d594ec80e29e07d519d315707d439d6a60d94dc80db04c818c591603a090"

    public let amount: Int
    public let size: Int
    public let roughness: Int

    public init(amount: Int, size: Int, roughness: Int) {
        self.amount = amount
        self.size = size
        self.roughness = roughness
    }

    /// Amount 0 renders no node (output = input bit for bit).
    public var isIdentity: Bool { amount <= 0 }

    public var plan: GrainV5Plan { GrainV5Plan(self) }

    /// The blur-mix's halo `⌈3σ_b⌉ + 1` at one lattice step per pixel (0 without the blur-mix): what the tiled export
    /// adds to its declared halo and what bounds the 100 % region halo (≤ ``maximumBlurHalo``).
    public var blurHalo: Int { plan.blurHalo }

    /// The largest blur halo of any setting (Size 100: `⌈3·4.433⌉ + 1`).
    public static let maximumBlurHalo = 15

    /// **Declared deviation D-G2** (ADR-144 Amendment 1, `TestWork/adr144-plan/AMENDMENT-1-DG2.md` and its erratum): the gain
    /// applies only where the linear-ProPhoto channel `c > ε`; at or below it `c⁺ = 0` and the channel passes unchanged.
    /// G12's gain is discontinuous at c = 0⁺ (with V_k = 0 the output tends to a finite non-zero limit while c ≤ 0 passes),
    /// so a channel whose true value is 0 would be decided by the sign of a rounding residue. ε is the smallest power of two
    /// above the a-priori float32 error bound of the gain stage's input for a unit-max image: input storage u·S, coefficient
    /// storage u·S and the three-term dot product 3u·S, u = 2⁻²⁴, S = 1.0047 (the largest row abs sum of
    /// `CurveV2Domain.rec2020ToProPhoto`): 5u·S ≈ 2.99·10⁻⁷ ≤ 2⁻²¹. Absolute (images with headroom scale the bound; declared).
    /// In 16-bit ProPhoto (γ 461/256) ε is code 65535·ε^(256/461) = 20.23: codes 0–20 get no grain gain. The one source of
    /// truth for the Float64 reference and the GPU kernel's uniform (exact in float32). Everything else of G12 is unchanged.
    public static let gainEpsilon: Double = 0x1p-21

    // MARK: numpy helpers (exact semantics of grain_u.py)

    /// `numpy.interp(x, knots, values)`: piecewise linear, clamped at both ends.
    static func law(_ knots: [Double], _ values: [Double], _ x: Double) -> Double {
        GrainV4Model.interpolate(x, knots, values)
    }

    /// `grain_u.law2`: for each y-knot column `j`, `interp(x, xs, values[:, j])`; then `interp(y, ys, column)`. The rows
    /// of `values` are the x knots.
    static func law2(_ xs: [Double], _ ys: [Double], _ values: [[Double]], _ x: Double, _ y: Double) -> Double {
        let column = (0..<ys.count).map { j in law(xs, values.map { $0[j] }, x) }
        return law(ys, column, y)
    }

    /// numpy's pairwise summation (`pairwise_sum` for n ≤ 128, which covers every tap vector here), started from the
    /// additive identity as `ndarray.sum()`.
    static func numpySum(_ values: [Double]) -> Double {
        func pairwise(_ start: Int, _ count: Int) -> Double {
            if count < 8 {
                var result = 0.0
                for index in start..<(start + count) { result += values[index] }
                return result
            }
            if count <= 128 {
                var r = Array(values[start..<(start + 8)])
                let blocked = count - count % 8
                var index = 8
                while index < blocked {
                    for lane in 0..<8 { r[lane] += values[start + index + lane] }
                    index += 8
                }
                var result = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]))
                for rest in blocked..<count { result += values[start + rest] }
                return result
            }
            var half = count / 2
            half -= half % 8
            return pairwise(start, half) + pairwise(start + half, count - half)
        }
        return 0.0 + pairwise(0, values.count)
    }

    /// `grain_u.gauss_taps(s)`: `R = ⌈3s⌉ + 1`, `exp(−j²/(2s²))` for `j = −R…R`, divided by its sum.
    public static func gaussianTaps(sigma s: Double) -> [Double] {
        let radius = Int((3 * s).rounded(.up)) + 1
        let raw = (-radius...radius).map { j in exp(-Double(j * j) / (2 * s * s)) }
        let total = numpySum(raw)
        return raw.map { $0 / total }
    }

    /// `np.pad(taps, ((n − len)//2,))`: zeros on both sides to length `n`.
    static func centrallyPadded(_ taps: [Double], to length: Int) -> [Double] {
        let pad = (length - taps.count) / 2
        return [Double](repeating: 0, count: pad) + taps + [Double](repeating: 0, count: length - taps.count - pad)
    }

    /// Ascending dot product.
    static func dot(_ a: [Double], _ b: [Double]) -> Double {
        var sum = 0.0
        for index in 0..<a.count { sum += a[index] * b[index] }
        return sum
    }

    /// D-G1: the kernel width at `step` lattice steps per render pixel (version 4's rule): σ at or above 100 %, below it
    /// `√(σ² + (step² − 1)/12)`.
    public static func renderSigma(_ sigma: Double, step: Double) -> Double {
        step <= 1 ? sigma : (sigma * sigma + (step * step - 1) / 12).squareRoot()
    }
}

/// `grain_u.Plan` for G12 (the `form == 'bp'` branch), Float64, in the reference's step order.
public struct GrainV5Plan: Sendable, Hashable {
    typealias T = ProcessBump2Tables.Grain

    public let model: GrainV5Model
    /// σ₀ after the large-Size term; σ₁ = c_r·σ₀.
    public let sigma0: Double
    public let sigma1: Double
    /// The DoG ratio: octave 0 = G(σ₀) − G(k·σ₀).
    public let k: Double
    public let theta: Double
    public let mix0: Double
    public let mix1: Double
    /// The amplitude `a` (0 when Amount ≤ 0).
    public let a: Double
    public let gamma: Double
    /// `V_k` (the stored knee; the gain uses `max(V_k, 10⁻⁹)`).
    public let knee: Double
    public let beta: Double
    public let vS: Double
    public let w18: Double
    /// The blur-mix weight w_b and σ_b (both 0 without the blur-mix).
    public let blurWeight: Double
    public let blurSigma: Double
    /// `⌈3σ_b⌉ + 1` when w_b > 0, else 0 (`GrainOp.halo`).
    public let blurHalo: Int
    /// The full-resolution taps: g = G(σ₀), b = G(k·σ₀), padded centrally to one length; g₁ = G(σ₁).
    public let g: [Double]
    public let b: [Double]
    public let g1: [Double]
    public let gUnpaddedLength: Int
    public let bUnpaddedLength: Int
    /// `n₀ = 1/√(((g·g)² − 2(g·b)² + (b·b)²)/3)` from the padded taps; `n₁ = 1/√((g₁·g₁)²/3)`.
    public let n0: Double
    public let n1: Double

    public init(_ model: GrainV5Model) {
        self.model = model
        let size = Double(model.size), rough = Double(model.roughness), amount = Double(model.amount)
        var s0 = GrainV5Model.law(T.sigmaKnots, T.sigmaValues, size)
        if model.size > 30 { s0 *= GrainV5Model.law2(T.sSRX, T.sSRY, T.sSRValues, size, rough) }
        sigma0 = s0
        sigma1 = T.cR * s0
        theta = Double.pi / 2 * pow(rough / 100, T.thetaPower)
        mix0 = cos(theta)
        mix1 = sin(theta)
        var a = model.amount <= 0 ? 0.0
            : T.kA * pow(amount / 100, T.etaA) * GrainV5Model.law(T.msKnots, T.msValues, size) * GrainV5Model.law(T.mrKnots, T.mrValues, rough)
        gamma = T.gamma
        knee = GrainV5Model.law2(T.kneeX, T.kneeY, T.kneeValues, amount, rough)
        if model.size > 30, a > 0 { a *= GrainV5Model.law2(T.mxX, T.mxY, T.mxValues, size, rough) }
        var beta = GrainV5Model.law(T.betaKnots, T.betaValues, amount)
        vS = T.vS
        let w18 = min(max((amount - 20) / 10, 0.0), 1.0) * max(0.0, 1 - abs(size - 18) / 10) * max(0.0, 1 - abs(rough - 35) / 15)
        self.w18 = w18
        beta = min(0.9, beta + T.dBeta18 * w18)
        beta = min(0.9, beta + T.dBeta0 * max(0.0, 1 - size / 10) * max(0.0, 1 - rough / 25))
        self.beta = beta
        if model.amount > 30, a > 0 { a *= GrainV5Model.law(T.mAKnots, T.mAValues, amount) }
        self.a = a
        if model.size > 30, model.amount > 0 {
            let weight = GrainV5Model.law(T.blurWKnots, T.blurWValues, size) * GrainV5Model.law(T.blurWRKnots, T.blurWRValues, rough)
                * pow(amount / 30, T.blurEta)
            blurWeight = min(max(weight, 0), 1)
            blurSigma = GrainV5Model.law(T.blurSigmaKnots, T.blurSigmaValues, size)
        } else {
            blurWeight = 0
            blurSigma = 0
        }
        blurHalo = blurWeight > 0 ? Int((3 * blurSigma).rounded(.up)) + 1 : 0
        k = GrainV5Model.law(T.kKnots, T.kValues, size)
        let gRaw = GrainV5Model.gaussianTaps(sigma: s0), bRaw = GrainV5Model.gaussianTaps(sigma: k * s0)
        let length = max(gRaw.count, bRaw.count)
        g = GrainV5Model.centrallyPadded(gRaw, to: length)
        b = GrainV5Model.centrallyPadded(bRaw, to: length)
        gUnpaddedLength = gRaw.count
        bUnpaddedLength = bRaw.count
        g1 = GrainV5Model.gaussianTaps(sigma: sigma1)
        let gg = GrainV5Model.dot(g, g), gb = GrainV5Model.dot(g, b), bb = GrainV5Model.dot(b, b)
        n0 = 1 / ((gg * gg - 2 * (gb * gb) + bb * bb) / 3).squareRoot()
        let g1g1 = GrainV5Model.dot(g1, g1)
        n1 = 1 / (g1g1 * g1g1 / 3).squareRoot()
    }

    /// The field's taps on one axis at `step` lattice steps per render pixel (D-G1; exact at step ≤ 1): octave 0's g and b
    /// at their render σ, padded centrally to one length; octave 1's g₁.
    public struct Axis: Sendable, Hashable {
        public let g: [Double]
        public let b: [Double]
        public let g1: [Double]
        public var radius0: Int { (g.count - 1) / 2 }
        public var radius1: Int { (g1.count - 1) / 2 }
        public var reach: Int { max(radius0, radius1) }
    }

    public func axis(step: Double) -> Axis {
        guard step > 1 else { return Axis(g: g, b: b, g1: g1) }
        let gRaw = GrainV5Model.gaussianTaps(sigma: GrainV5Model.renderSigma(sigma0, step: step))
        let bRaw = GrainV5Model.gaussianTaps(sigma: GrainV5Model.renderSigma(k * sigma0, step: step))
        let length = max(gRaw.count, bRaw.count)
        return Axis(g: GrainV5Model.centrallyPadded(gRaw, to: length), b: GrainV5Model.centrallyPadded(bRaw, to: length),
                    g1: GrainV5Model.gaussianTaps(sigma: GrainV5Model.renderSigma(sigma1, step: step)))
    }

    /// The blur taps at `step` lattice steps per render pixel: `gauss_taps(σ_b / max(step, 1))` (D-G1); empty without the
    /// blur-mix.
    public func blurTaps(step: Double) -> [Double] {
        guard blurWeight > 0 else { return [] }
        return GrainV5Model.gaussianTaps(sigma: blurSigma / max(step, 1))
    }

    /// `max(V_k, 10⁻⁹)`: the knee as the gain uses it.
    public var kneeFloored: Double { max(knee, ProcessBump2Tables.Grain.kneeFloor) }
}

/// The Float64 CPU reference of version 5's gain (`grain_u.apply_rgb`, per-channel path) with the product's true
/// matrices (``CurveV2Domain``; never the lab's mis-adapted `Space.R2P`, research/grain.md §1.1).
public struct GrainOperatorV5: Sendable, Hashable {
    public let plan: GrainV5Plan
    public static let toProPhoto = CurveV2Domain.rec2020ToProPhoto
    public static let fromProPhoto = CurveV2Domain.proPhotoToRec2020

    public init(_ plan: GrainV5Plan) { self.plan = plan }

    static func multiply(_ m: [[Double]], _ v: (Double, Double, Double)) -> (Double, Double, Double) {
        (m[0][0] * v.0 + m[0][1] * v.1 + m[0][2] * v.2, m[1][0] * v.0 + m[1][1] * v.1 + m[1][2] * v.2, m[2][0] * v.0 + m[2][1] * v.1 + m[2][2] * v.2)
    }

    /// `knee_denom`: `D = max(V, max(V_k, 1e-9))`, times `1 − β·(1 − min(V/V_s, 1))²` when β > 0 (V unfloored there).
    public func kneeDenominator(_ v: Double) -> Double {
        var d = max(v, plan.kneeFloored)
        if plan.beta > 0 {
            let t = 1 - min(v / plan.vS, 1)
            d *= 1 - plan.beta * (t * t)
        }
        return d
    }

    /// One linear-ProPhoto channel for the bounded field value `fc`. D-G2: `c⁺ = c` only where `c > ε`
    /// (``GrainV5Model/gainEpsilon``), else 0, so the channel passes unchanged.
    public func channel(_ c: Double, boundedField fc: Double) -> Double {
        let positive = c > GrainV5Model.gainEpsilon ? c : 0
        let d = kneeDenominator(pow(positive, 1 / plan.gamma))
        let gain = pow(max(d + plan.a * fc, 0) / d, plan.gamma)
        return c + positive * (gain - 1)
    }

    /// One linear Rec.2020 pixel for the UNBOUNDED field value `F` (`F_c = 4·tanh(F/4)`).
    public func apply(_ rgb: (Double, Double, Double), unboundedField field: Double) -> (Double, Double, Double) {
        let fc = ProcessBump2Tables.Grain.fieldClip * tanh(field / ProcessBump2Tables.Grain.fieldClip)
        let pro = Self.multiply(Self.toProPhoto, rgb)
        let out = (channel(pro.0, boundedField: fc), channel(pro.1, boundedField: fc), channel(pro.2, boundedField: fc))
        return Self.multiply(Self.fromProPhoto, out)
    }

    /// The uniforms of `trGrainApplyV5` (float32): the two matrices' rows, `(a, γ, 1/γ, max(V_k, 1e-9))`,
    /// `(β, V_s, bound, ε)` with ε = ``GrainV5Model/gainEpsilon`` (D-G2; 2⁻²¹ is exact in float32).
    public var kernelUniforms: [[Float]] {
        func row(_ m: [[Double]], _ i: Int) -> [Float] { [Float(m[i][0]), Float(m[i][1]), Float(m[i][2]), 0] }
        return [row(Self.toProPhoto, 0), row(Self.toProPhoto, 1), row(Self.toProPhoto, 2),
                row(Self.fromProPhoto, 0), row(Self.fromProPhoto, 1), row(Self.fromProPhoto, 2),
                [Float(plan.a), Float(plan.gamma), Float(1 / plan.gamma), Float(plan.kneeFloored)],
                [Float(plan.beta), Float(plan.vS), Float(ProcessBump2Tables.Grain.fieldClip), Float(GrainV5Model.gainEpsilon)]]
    }
}

/// ADR-144 (packet P4): grain version 5's kernels. The gain `trGrainApplyV5` and the blur-mix passes `trGrainV5BlurH`/
/// `trGrainV5BlurV` (`Shaders/TRGrainV5Kernels.ci.metal`, each loaded once at ``PhotoImagingKernels/rgbHandoffFormat``),
/// and the field's compute pipelines `trGrainV5Horizontal`/`trGrainV5Vertical` (`TRCompute.metal`, from the compute library
/// next to this one; nil when missing: the bit-identical CPU twin fills the field). Nil when a Core Image kernel is missing:
/// a version-5 grain node then fails with a typed error.
struct GrainV5Kernels: Sendable {
    /// The per-channel gain in linear ProPhoto (G12's `apply_rgb`).
    let apply: CIColorKernel
    /// The blur-mix: horizontal pass, then vertical pass with the mix.
    let blurHorizontal: CIKernel
    let blurVertical: CIKernel
    let field: GrainFieldV5GPU?

    /// ADR-143: every function loaded with ``PhotoImagingKernels/rgbHandoffFormat`` (one format per function).
    init?(metallibData data: Data, computeLibraryURL: URL) {
        guard let apply = try? CIColorKernel(functionName: "trGrainApplyV5", fromMetalLibraryData: data,
                                             outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat),
              let blurHorizontal = try? CIKernel(functionName: "trGrainV5BlurH", fromMetalLibraryData: data,
                                                 outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat),
              let blurVertical = try? CIKernel(functionName: "trGrainV5BlurV", fromMetalLibraryData: data,
                                               outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
        else { return nil }
        self.apply = apply
        self.blurHorizontal = blurHorizontal
        self.blurVertical = blurVertical
        field = GrainFieldV5GPU(computeLibraryURL: computeLibraryURL)
    }
}

/// The executor of `grain` version 5. The graph's grain node dispatches here for a version-5 operation; versions 1
/// and 4 keep ``DevelopGraph/applyGrain(_:to:frame:kernels:storeField:)`` byte-unchanged.
extension DevelopGraph {
    static let grainV5Unavailable = "grain version 5 is not available in this build"

    /// `grain` v5. Reads only Amount, Size, Roughness and the stored seed (the lattice's first entropy word; the fixed
    /// ``GrainSeed/lightroomLike`` is the reference's `SEED`). `storeField` is unused: version 5 caches nothing (the field
    /// is generated for each region a render asks for).
    static func applyGrainV5(
        _ values: GrainValues, to image: CIImage, frame: EffectsFrame?, kernels: PhotoImagingKernels?, storeField: Bool = true
    ) throws(PhotoError) -> CIImage {
        guard let seed = values.seed else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "grain has no stored seed")
        }
        return try applyGrainV5(GrainV5Model(amount: values.amount, size: values.size, roughness: values.roughness), seed: seed,
                                to: image, frame: frame, kernels: kernels)
    }

    /// `grain` v5 for a model (operator level): Amount 0 adds no node; else blur-mix (when active) → field → gain.
    /// `fieldForm` is the field's summation form (tests compare the two; the product renders ``GrainFieldV5Float32Plan/productForm``).
    static func applyGrainV5(
        _ model: GrainV5Model, seed: UInt32, to image: CIImage, frame: EffectsFrame?, kernels: PhotoImagingKernels?,
        fieldForm: GrainFieldV5Float32Plan.Form = GrainFieldV5Float32Plan.productForm
    ) throws(PhotoError) -> CIImage {
        guard !model.isIdentity else { return image }
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: effectsKernelsUnavailable)
        }
        guard let grain = kernels.grainV5 else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: grainV5Unavailable)
        }
        let frame = frame ?? defaultEffectsFrame(for: image)
        guard frame.isValid, !image.extent.isInfinite else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "grain has no usable output frame")
        }
        let plan = model.plan
        let mixed = try grainV5BlurMix(image, plan: plan, frame: frame, kernels: grain)
        let spec = GrainFieldSpec(seed: seed, size: model.size, roughness: model.roughness, frame: frame, version: 5)
        let field: CIImage
        do {
            field = try grainFieldImageV5(spec, plan: plan, extent: image.extent, frame: frame, gpu: grain.field, form: fieldForm)
        } catch {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the grain field could not be built")
        }
        let arguments: [Any] = [mixed, field] + GrainOperatorV5(plan).kernelUniforms.map { vector($0) }
        guard let output = grain.apply.apply(extent: image.extent, arguments: arguments) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the grain kernel could not be applied")
        }
        return output
    }

    /// The v5 field image (one float32 channel, the unbounded `F`) for an image of `extent` at `frame`'s place.
    static func grainFieldImageV5(_ spec: GrainFieldSpec, plan: GrainV5Plan, extent: CGRect, frame: EffectsFrame, gpu: GrainFieldV5GPU?,
                                  form: GrainFieldV5Float32Plan.Form = GrainFieldV5Float32Plan.productForm) throws -> CIImage {
        let request = GrainFieldV5Request(spec: spec, plan: GrainFieldV5Float32Plan(plan, spec: spec, form: form), originX: frame.originX, originY: frame.originY,
                                          extentMinX: Int(extent.minX.rounded()), extentMaxY: Int(extent.maxY.rounded()), gpu: gpu)
        return try GrainFieldV5Processor.apply(withExtent: extent, inputs: nil, arguments: [GrainFieldV5Processor.requestKey: request])
    }
}
