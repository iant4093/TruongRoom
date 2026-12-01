import CoreImage
import Foundation
import PhotoDomain

/// OP-CURVE-PARAM-1 and OP-CURVE-1 version 1 (`toneCurve`): the CPU reference (Float64, analytic),
/// the Float32 emulation of the GPU kernel `trToneCurve` on its baked tables, and the kernel's
/// uniforms (S10–S15 operator sheets 0.5, 2.1, 2.2; ADR-053; ADR-060 item 4).
///
/// **Domain.** Each channel of the working image (extended linear Rec.2020, after Presence) is
/// encoded with TR-C on the working primaries (no primaries conversion), passed through the
/// curves and decoded. The curve functions themselves are PhotoDomain's (``ToneCurveFunction``):
/// the editor draws the same ones. No formula here claims Lightroom equivalence.
///
/// **Stages**, per channel: the parametric curve, the master curve, then the channel's own
/// curve. A stage that is the identity is skipped, and a channel with no stage is returned
/// unchanged, bit for bit. Because each channel has its own curve value, an S-curve also adds
/// saturation, as per-channel curves do in general.
///
/// **GPU** (orchestrator ruling on S11, 2026-10-02). The parametric curve is evaluated
/// analytically in Float32 from four per-region uniforms (no table); the master curve and each
/// channel curve are one 16,384-entry table each (``CurveLUT``), so a channel costs at most two
/// lookups. The parametric curve is never composed into the master table: that single table
/// missed the curve by 6.70×10⁻⁴ where the parametric curve steepens a one-unit step, while each
/// stage on its own keeps T-LUT (≤ 2×10⁻⁴; the analytic stage adds ≈ 10⁻⁷ before the table).
/// Outside [0, 1] the parametric curve is the identity and a table's curve is its linear
/// extension, evaluated analytically. Alpha is unchanged and nothing is clamped: negative
/// channels follow the TR-C toe and the curve's lower extension, headroom follows the upper one.
///
/// With every curve at the identity and every region value 0 the operation has no node.
public struct ToneCurveOperator: Sendable {
    public let values: ToneCurveValues
    public let function: ToneCurveFunction

    public init(_ values: ToneCurveValues) {
        self.values = values
        function = ToneCurveFunction(values)
    }

    /// One pixel (extended linear Rec.2020): the Float64 analytic reference.
    public func apply(_ rgb: Oklab.Vector) -> Oklab.Vector {
        Oklab.Vector(function.linear(rgb.x, channel: 0), function.linear(rgb.y, channel: 1), function.linear(rgb.z, channel: 2))
    }

    // MARK: The GPU's arithmetic

    /// The baked tables of the four point curves (the cache keys are their knots).
    public struct Tables: Sendable {
        public let master: BakedCurve
        public let red: BakedCurve
        public let green: BakedCurve
        public let blue: BakedCurve

        /// The channel tables in the order red, green, blue.
        public var channels: [BakedCurve] { [red, green, blue] }
    }

    /// The four tables, from the shared cache (a curve that is the identity gets the identity
    /// table, which the kernel never reads).
    public func tables(cache: CurveLUTCache = .shared) -> Tables {
        Tables(
            master: cache.baked(CurveLUTKey(values.master)), red: cache.baked(CurveLUTKey(values.red)),
            green: cache.baked(CurveLUTKey(values.green)), blue: cache.baked(CurveLUTKey(values.blue))
        )
    }

    /// The uniforms of `trToneCurve` (float32).
    public struct KernelParameters: Sendable, Hashable {
        /// `(f(0), f′(0), f(1), f′(1))` of the master stage and of the red, green and blue curves.
        public let endsMaster: [Float]
        public let endsRed: [Float]
        public let endsGreen: [Float]
        public let endsBlue: [Float]
        /// `(master curve present, red, green, blue)`, each 0 or 1.
        public let stages: [Float]
        /// The parametric curve, one entry per region in the order shadows, darks, lights,
        /// highlights: each region's lower and upper end, its frequency `2π / width`, and its
        /// amount `(v / 100) · κ · width / 2` (0 for a region whose value is 0: never evaluated;
        /// all four 0 when the parametric curve is no stage).
        public let regionLower: [Float]
        public let regionUpper: [Float]
        public let regionFrequency: [Float]
        public let regionAmount: [Float]
        /// `(toe slope k, linear break, encoded break, table size − 1)`.
        public let transferA: [Float]
        /// `(1.055, 0.055, 2.4, 1 / 2.4)`.
        public let transferB: [Float]
    }

    /// The transfer's constants as the kernel receives them: one definition (``TransferTRC``)
    /// for the CPU reference and the GPU.
    public static let transferA: [Float] = [
        Float(TransferTRC.toeSlope), Float(TransferTRC.breakLinear), Float(TransferTRC.breakEncoded), Float(CurveLUT.sampleCount - 1),
    ]
    public static let transferB: [Float] = [
        Float(TransferTRC.scale), Float(TransferTRC.offset), Float(TransferTRC.gamma), Float(1 / TransferTRC.gamma),
    ]

    public func kernelParameters(_ tables: Tables) -> KernelParameters {
        let regions = function.parametric.regions
        let active = function.hasParametricStage
        return KernelParameters(
            endsMaster: tables.master.table.ends, endsRed: tables.red.table.ends, endsGreen: tables.green.table.ends,
            endsBlue: tables.blue.table.ends,
            stages: [function.hasMasterStage ? 1 : 0] + function.hasChannelStage.map { $0 ? Float(1) : Float(0) },
            regionLower: regions.map { Float($0.lower) }, regionUpper: regions.map { Float($0.upper) },
            regionFrequency: regions.map { Float(2 * Double.pi / $0.width) },
            regionAmount: regions.map { active ? Float($0.amount * ParametricCurve.kappa * $0.width * 0.5) : 0 },
            transferA: Self.transferA, transferB: Self.transferB
        )
    }

    /// The parametric curve in Float32, as the kernel computes it (`trCurveParametric`): the
    /// bumps of the regions summed in the order shadows, darks, lights, highlights, then added to
    /// `x`; the identity outside (0, 1).
    public static func parametric(_ x: Float, _ p: KernelParameters) -> Float {
        if x <= 0 || x >= 1 { return x }
        var delta: Float = 0
        for region in 0..<4 where p.regionAmount[region] != 0 && x > p.regionLower[region] && x < p.regionUpper[region] {
            delta += p.regionAmount[region] * (1 - cos(p.regionFrequency[region] * (x - p.regionLower[region])))
        }
        return x + delta
    }

    /// TR-C in Float32, as the kernel computes it (`trCurveEncode`).
    public static func encode(_ value: Float) -> Float {
        value <= transferA[1] ? transferA[0] * value : transferB[0] * powf(value, transferB[3]) - transferB[1]
    }

    /// The inverse in Float32 (`trCurveDecode`).
    public static func decode(_ encoded: Float) -> Float {
        encoded <= transferA[2] ? encoded / transferA[0] : powf((encoded + transferB[1]) / transferB[0], transferB[2])
    }

    /// The shared stages in the encoded domain (Float32): the analytic parametric curve, then the
    /// master table, each only when present.
    public func masterStageThroughTables(_ x: Float, tables: Tables, parameters: KernelParameters) -> Float {
        var value = x
        if function.hasParametricStage { value = Self.parametric(value, parameters) }
        if function.hasMasterStage { value = tables.master.table(value) }
        return value
    }

    /// One channel (0 red, 1 green, 2 blue) in the encoded domain through the GPU's stages
    /// (Float32).
    public func encodedThroughTables(_ x: Float, channel: Int, tables: Tables) -> Float {
        var value = masterStageThroughTables(x, tables: tables, parameters: kernelParameters(tables))
        if function.hasChannelStage[channel] { value = tables.channels[channel].table(value) }
        return value
    }

    /// One pixel through the GPU's stages: the Float32 emulation of `trToneCurve`, statement for
    /// statement. A channel with no stage is returned unchanged. Pass `parameters` (this
    /// operator's ``kernelParameters(_:)``) when calling it per pixel.
    public func applyTables(_ rgb: SIMD3<Float>, tables: Tables, parameters: KernelParameters? = nil) -> SIMD3<Float> {
        let parameters = parameters ?? kernelParameters(tables)
        var result = rgb
        for channel in 0..<3 where function.touches(channel: channel) {
            var value = masterStageThroughTables(Self.encode(rgb[channel]), tables: tables, parameters: parameters)
            if function.hasChannelStage[channel] { value = tables.channels[channel].table(value) }
            result[channel] = Self.decode(value)
        }
        return result
    }
}

/// The executor of the S11 graph node through the Core Image kernel `trToneCurve`
/// (`Shaders/TRCurveKernels.ci.metal`). A missing kernel library is an error
/// (`resourceUnavailable`), never a skipped operation.
extension DevelopGraph {
    static let curveKernelUnavailable = "the tone curve kernel is unavailable"

    /// `toneCurve` v1: `trToneCurve` with the four tables, their end values and slopes, the
    /// stage flags, the parametric curve's region uniforms and the transfer's constants. The kernel reads the source only at the
    /// destination pixel, so its region of interest is the destination rectangle; a table's is
    /// the whole table.
    static func applyToneCurve(
        _ values: ToneCurveValues, to image: CIImage, kernels: PhotoImagingKernels?, cache: CurveLUTCache = .shared
    ) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: curveKernelUnavailable)
        }
        let curve = ToneCurveOperator(values)
        let tables = curve.tables(cache: cache)
        let p = curve.kernelParameters(tables)
        let tableExtent = tables.master.image.extent
        let arguments: [Any] = [
            image, tables.master.image, tables.red.image, tables.green.image, tables.blue.image,
            vector(p.endsMaster), vector(p.endsRed), vector(p.endsGreen), vector(p.endsBlue), vector(p.stages),
            vector(p.regionLower), vector(p.regionUpper), vector(p.regionFrequency), vector(p.regionAmount),
            vector(p.transferA), vector(p.transferB),
        ]
        let output = kernels.toneCurve.apply(extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : tableExtent },
                                             arguments: arguments)
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the tone curve kernel could not be applied")
        }
        return output
    }
}
