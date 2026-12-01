import CoreImage
import Foundation
import PhotoDomain

/// `toneCurve` version 2 (ADR-140; ADR-120 item 9: V5-PC point curves, PERCEPTUAL-MATCH; plan §3.3): the CPU
/// reference (Float64), the Float32 emulation of the GPU kernel `trToneCurveV2`, and the kernel's uniforms.
///
/// **Stages**, on the stage input (extended linear Rec.2020, after Presence, in the existing toneCurve slot):
/// 1. **Parametric stage: version 1, unchanged** (per channel in TR-C: ``ToneCurveFunction`` with identity point
///    curves; the census has it on 0/450 photos; not re-measured, labelled). Skipped when every region value is 0.
/// 2. **V5-PC point curves** (frozen `vpc.py` `apply` with arm sRGB / natural / O1), only when some point curve is
///    not the identity:
///    - to linear ProPhoto (``CurveV2Domain/rec2020ToProPhoto``), clipped to [0, 1], sRGB-encoded × 255;
///    - the composite (master) curve **hue-preserving**: the max and min channels through the curve, every
///      channel at `f(min) + (f(max) − f(min)) · (x − min) / max(max − min, 1e-9)`;
///    - then the red, green and blue curves per channel (order O1);
///    - clipped to [0, 255], decoded, back to linear Rec.2020.
///
///    Each curve is its 4,081-sample natural-spline table read by linear interpolation (``CurveLUTV2``). A curve
///    equal to the identity `[(0, 0), (255, 255)]` is skipped, as in the frozen arm.
///
/// **Disclosed:** the [0, 1] clip in ProPhoto (frozen arm: Lightroom's pre-curve values never exceed 1) removes
/// headroom and out-of-gamut values wherever a point curve renders; the version-1 parametric stage runs before it
/// unclipped. With every point curve at the identity, only stage 1 runs (no clip). Alpha is unchanged.
///
/// Pointwise: tiles, zoom and export agree by construction.
public struct ToneCurveV2Operator: Sendable {
    public let values: ToneCurveValues
    /// Stage 1: version 1's functions of these values with every point curve at the identity.
    public let parametricStage: ToneCurveFunction
    public let hasParametricStage: Bool
    /// The composite (master) table; nil when that curve is the identity.
    public let composite: CurveLUTV2?
    /// The red, green and blue tables; nil where a curve is the identity.
    public let channels: [CurveLUTV2?]

    /// Whether stage 2 runs (some point curve is not the identity).
    public var hasPointStage: Bool { composite != nil || channels.contains { $0 != nil } }

    public init(_ values: ToneCurveValues, cache: CurveLUTV2Cache = .shared) {
        self.values = values
        parametricStage = ToneCurveFunction(ToneCurveValues.identity.with(parametric: values.parametric))
        hasParametricStage = !values.parametric.isRenderIdentity
        composite = values.isIdentity(.master) ? nil : cache.baked(values.master).table
        channels = CurveKind.channels.map { values.isIdentity($0) ? nil : cache.baked(values[$0]).table }
    }

    // MARK: The CPU reference (Float64)

    static let toProPhoto: Oklab.Matrix = CurveV2Domain.rec2020ToProPhoto.map { Oklab.Vector($0[0], $0[1], $0[2]) }
    static let fromProPhoto: Oklab.Matrix = CurveV2Domain.proPhotoToRec2020.map { Oklab.Vector($0[0], $0[1], $0[2]) }
    /// The frozen floor of the composite's denominator on the 0…255 axis.
    public static let compositeFloor = 1e-9

    /// Stage 2 on one linear-ProPhoto pixel: the frozen `vpc.apply` statement for statement (Float64). Runs the
    /// clip, the encoding and the decoding even when every table is nil (the frozen arm's neutral case).
    public static func pointStage(proPhoto p: Oklab.Vector, composite: CurveLUTV2?, channels: [CurveLUTV2?]) -> Oklab.Vector {
        func clip(_ v: Double) -> Double { min(max(v, 0), 1) }
        var x = [p.x, p.y, p.z].map { CurveV2Domain.encode(clip($0)) * 255 }
        if let composite {
            let high = x.max()!, low = x.min()!
            let fHigh = composite(high), fLow = composite(low)
            let span = max(high - low, compositeFloor)
            x = x.map { fLow + (fHigh - fLow) * ($0 - low) / span }
        }
        for channel in 0..<3 {
            if let table = channels[channel] { x[channel] = table(x[channel]) }
        }
        let out = x.map { CurveV2Domain.decode(min(max($0, 0), 255) / 255) }
        return Oklab.Vector(out[0], out[1], out[2])
    }

    /// One pixel (extended linear Rec.2020): stage 1 when present, then stage 2 when present.
    public func apply(_ rgb: Oklab.Vector) -> Oklab.Vector {
        var x = rgb
        if hasParametricStage {
            x = Oklab.Vector(parametricStage.linear(x.x, channel: 0), parametricStage.linear(x.y, channel: 1),
                             parametricStage.linear(x.z, channel: 2))
        }
        guard hasPointStage else { return x }
        let p = Self.pointStage(proPhoto: Oklab.multiply(Self.toProPhoto, x), composite: composite, channels: channels)
        return Oklab.multiply(Self.fromProPhoto, p)
    }

    // MARK: The GPU's arithmetic

    /// The uniforms of `trToneCurveV2` (float32).
    public struct KernelParameters: Sendable, Hashable {
        /// `(composite present, red, green, blue)`, each 0 or 1.
        public let stages: [Float]
        /// `(parametric stage present, point stage present, table size − 1, composite floor on the [0, 1] axis)`.
        public let flags: [Float]
        /// Version 1's parametric uniforms (``ToneCurveOperator/KernelParameters``): lower and upper ends,
        /// frequency and amount per region (shadows, darks, lights, highlights), and TR-C's constants.
        public let regionLower: [Float]
        public let regionUpper: [Float]
        public let regionFrequency: [Float]
        public let regionAmount: [Float]
        public let transferA: [Float]
        public let transferB: [Float]
        /// Rec.2020 → ProPhoto and back, three rows each (`(m0, m1, m2, 0)`).
        public let toProPhoto: [[Float]]
        public let fromProPhoto: [[Float]]
        /// `(linear limit, slope 12.92, decode limit, 1 / gamma)` and `(scale, offset, gamma, 0)`.
        public let srgbA: [Float]
        public let srgbB: [Float]
    }

    public func kernelParameters() -> KernelParameters {
        let regions = parametricStage.parametric.regions
        let active = hasParametricStage
        func rows(_ m: [[Double]]) -> [[Float]] { m.map { [Float($0[0]), Float($0[1]), Float($0[2]), 0] } }
        return KernelParameters(
            stages: [composite == nil ? 0 : 1] + channels.map { $0 == nil ? Float(0) : Float(1) },
            flags: [active ? 1 : 0, hasPointStage ? 1 : 0, Float(CurveLUTV2.sampleCount - 1), Float(Self.compositeFloor / 255)],
            regionLower: regions.map { Float($0.lower) }, regionUpper: regions.map { Float($0.upper) },
            regionFrequency: regions.map { Float(2 * Double.pi / $0.width) },
            regionAmount: regions.map { active ? Float($0.amount * ParametricCurve.kappa * $0.width * 0.5) : 0 },
            transferA: ToneCurveOperator.transferA, transferB: ToneCurveOperator.transferB,
            toProPhoto: rows(CurveV2Domain.rec2020ToProPhoto), fromProPhoto: rows(CurveV2Domain.proPhotoToRec2020),
            srgbA: [Float(CurveV2Domain.linearLimit), Float(CurveV2Domain.linearSlope), Float(CurveV2Domain.decodeLimit),
                    Float(1 / CurveV2Domain.gamma)],
            srgbB: [Float(CurveV2Domain.scale), Float(CurveV2Domain.offset), Float(CurveV2Domain.gamma), 0]
        )
    }

    /// The sRGB encoding in Float32, as the kernel computes it (`trCurveV2Encode`), for a value in [0, 1].
    static func encode(_ v: Float, _ p: KernelParameters) -> Float {
        v <= p.srgbA[0] ? p.srgbA[1] * v : p.srgbB[0] * powf(max(v, 1e-12), p.srgbA[3]) - p.srgbB[1]
    }

    /// The inverse in Float32 (`trCurveV2Decode`).
    static func decode(_ e: Float, _ p: KernelParameters) -> Float {
        e <= p.srgbA[2] ? e / p.srgbA[1] : powf((max(e, 0) + p.srgbB[1]) / p.srgbB[0], p.srgbB[2])
    }

    static func multiply(_ rows: [[Float]], _ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3((0..<3).map { rows[$0][0] * v.x + rows[$0][1] * v.y + rows[$0][2] * v.z })
    }

    /// One pixel through the GPU's stages: the Float32 emulation of `trToneCurveV2`, statement for statement
    /// (Metal may contract multiply-adds, so the kernel agrees with it to about 1e-6, not bit for bit).
    public func applyTables(_ rgb: SIMD3<Float>, parameters: KernelParameters? = nil) -> SIMD3<Float> {
        let p = parameters ?? kernelParameters()
        var x = rgb
        if p.flags[0] > 0.5 {
            let v1 = ToneCurveOperator.KernelParameters(
                endsMaster: [], endsRed: [], endsGreen: [], endsBlue: [], stages: [0, 0, 0, 0], regionLower: p.regionLower,
                regionUpper: p.regionUpper, regionFrequency: p.regionFrequency, regionAmount: p.regionAmount,
                transferA: p.transferA, transferB: p.transferB
            )
            for channel in 0..<3 {
                x[channel] = ToneCurveOperator.decode(ToneCurveOperator.parametric(ToneCurveOperator.encode(x[channel]), v1))
            }
        }
        guard p.flags[1] > 0.5 else { return x }
        var e = Self.multiply(p.toProPhoto, x)
        for channel in 0..<3 { e[channel] = Self.encode(min(max(e[channel], 0), 1), p) }
        if let composite {
            let high = max(e.x, max(e.y, e.z)), low = min(e.x, min(e.y, e.z))
            let fHigh = composite.lookup(high), fLow = composite.lookup(low)
            let span = max(high - low, p.flags[3])
            for channel in 0..<3 { e[channel] = fLow + (fHigh - fLow) * (e[channel] - low) / span }
        }
        for channel in 0..<3 {
            if let table = channels[channel] { e[channel] = table.lookup(e[channel]) }
        }
        for channel in 0..<3 { e[channel] = Self.decode(min(max(e[channel], 0), 1), p) }
        return Self.multiply(p.fromProPhoto, e)
    }
}

/// The executor of `toneCurve` version 2 through the Core Image kernel `trToneCurveV2`
/// (`Shaders/TRCurveV2Kernels.ci.metal`). A missing kernel is an error (`resourceUnavailable`), never a skipped
/// operation and never version 1's kernel. The graph's toneCurve node dispatches here for a version-2 operation
/// (that one line belongs to the integration packet, once the values carry their version).
extension DevelopGraph {
    static let curveV2KernelUnavailable = "the tone curve version 2 kernel is unavailable"

    /// `toneCurve` v2: `trToneCurveV2` with the four tables, the stage flags, version 1's parametric uniforms, the
    /// two matrices and the sRGB constants. Pointwise: the source's region of interest is the destination
    /// rectangle; a table's is the whole table.
    static func applyToneCurveV2(
        _ values: ToneCurveValues, to image: CIImage, kernels: PhotoImagingKernels?, cache: CurveLUTV2Cache = .shared
    ) throws(PhotoError) -> CIImage {
        guard let kernel = kernels?.toneCurveV2 else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: curveV2KernelUnavailable)
        }
        let curve = ToneCurveV2Operator(values, cache: cache)
        let p = curve.kernelParameters()
        let identity = cache.baked(ToneCurveValues.identityKnots).image
        let images = [CurveKind.master, .red, .green, .blue].map { kind in
            values.isIdentity(kind) ? identity : cache.baked(values[kind]).image
        }
        let tableExtent = identity.extent
        let arguments: [Any] = [
            image, images[0], images[1], images[2], images[3],
            vector(p.stages), vector(p.flags),
            vector(p.regionLower), vector(p.regionUpper), vector(p.regionFrequency), vector(p.regionAmount),
            vector(p.transferA), vector(p.transferB),
            vector(p.toProPhoto[0]), vector(p.toProPhoto[1]), vector(p.toProPhoto[2]),
            vector(p.fromProPhoto[0]), vector(p.fromProPhoto[1]), vector(p.fromProPhoto[2]),
            vector(p.srgbA), vector(p.srgbB),
        ]
        let output = kernel.apply(extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : tableExtent },
                                  arguments: arguments)
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent,
                             safeDiagnostic: "the tone curve version 2 kernel could not be applied")
        }
        return output
    }
}
