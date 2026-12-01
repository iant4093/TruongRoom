import CoreImage
import Foundation
import PhotoDomain

/// **The masking rule of OP-SHARPEN-BASELINE-1, behind one type** (ADR-062 item 3, amending
/// ADR-060 item 6; lab card E-SHARP-b). It is the **candidate**, not frozen:
///
/// - `θ_f` = the nearest-rank 95th percentile of the operator's own edge measure `g` over the
///   whole frame at render resolution, with the pixels within 16 px of the frame border left out;
/// - `ω_f = θ_f / 3`;
/// - `e = S((g − θ_f·m)/ω_f + 1)`, `m = masking/100`: at `m = 0` every pixel is eligible; at
///   `m = 1`, `g ≥ θ_f` is fully eligible and `g ≤ ⅔·θ_f` is protected.
///
/// What is measured and what is not (E-SHARP-b): S1, S2 and S5 pass with it; **S3 (fit against
/// 100 %) and S4 (DIAG-02 truth in the app) are not run**; the cost of the statistic, its
/// agreement between preview and export, and its weaker protection of flat noise at high ISO are
/// unmeasured. Phase 2 measures them (`Evidence/2026-10-02-S13/phase2-measurements.md`). Until
/// then nothing outside this type may assume the rule: every user of the mask asks it.
///
/// `θ_f` is a statistic of the sharpen stage's input, so it depends on the render scale, on the
/// radius (through σ) and on every operation before sharpening; the cache key of the analysis
/// (`SharpenAnalysisKey`) carries all three.
public struct SharpenMaskPolicy: Sendable, Hashable {
    /// 1: the E-SHARP-b candidate ("v1b"). A change of any number below is a new version.
    public let version: Int
    /// The percentile as a fraction of integers (95/100), so the rank is exact integer arithmetic.
    public let percentileNumerator: Int
    public let percentileDenominator: Int
    /// `ω_f = θ_f / widthDivisor`.
    public let widthDivisor: Double
    /// Pixels closer than this to the frame border (render pixels) are left out of the statistic.
    public let borderExclusion: Int

    public init(version: Int, percentileNumerator: Int, percentileDenominator: Int, widthDivisor: Double, borderExclusion: Int) {
        self.version = version
        self.percentileNumerator = percentileNumerator
        self.percentileDenominator = percentileDenominator
        self.widthDivisor = widthDivisor
        self.borderExclusion = borderExclusion
    }

    /// The candidate of ADR-062 item 3.
    public static let candidate = SharpenMaskPolicy(version: 1, percentileNumerator: 95, percentileDenominator: 100, widthDivisor: 3,
                                                    borderExclusion: 16)
    /// False until E-SHARP's open points are measured and the orchestrator freezes the rule.
    public static let isFrozen = false

    /// The 1-based nearest rank among `count` sorted samples: `⌈p·n⌉`, at least 1.
    public func rank(count: Int) -> Int {
        max(1, (percentileNumerator * count + percentileDenominator - 1) / percentileDenominator)
    }

    /// The part of a `width × height` frame the statistic reads: the frame without its border
    /// when that leaves something, else the whole frame (a frame at most 32 px wide or tall).
    public func interior(width: Int, height: Int) -> (columns: Range<Int>, rows: Range<Int>) {
        guard width > 2 * borderExclusion, height > 2 * borderExclusion else { return (0..<width, 0..<height) }
        return (borderExclusion..<(width - borderExclusion), borderExclusion..<(height - borderExclusion))
    }

    /// `θ_f` of an edge-measure plane (row-major). Non-finite samples are left out; no sample gives 0.
    public func threshold(edge: [Double], width: Int, height: Int) -> (value: Double, samples: Int) {
        let region = interior(width: width, height: height)
        var samples: [Double] = []
        samples.reserveCapacity(region.columns.count * region.rows.count)
        for y in region.rows {
            for x in region.columns where edge[y * width + x].isFinite { samples.append(edge[y * width + x]) }
        }
        guard !samples.isEmpty else { return (0, 0) }
        samples.sort()
        return (samples[rank(count: samples.count) - 1], samples.count)
    }

    /// `e` for an edge measure `g`, a frame threshold and `m = masking/100`.
    public func eligibility(edge g: Double, threshold: Double, masking m: Double) -> Double {
        guard m > 0, threshold > 0 else { return 1 }
        let omega = threshold / widthDivisor
        return BasicToneCurve.smoothstep((g - threshold * m) / omega + 1)
    }
}

/// The mask threshold a render uses, with where it came from.
public struct SharpenMaskThreshold: Sendable, Hashable {
    public enum Reference: String, Sendable, Hashable {
        /// The statistic of the rendered frame itself: the fit surface for a fit render, the
        /// whole full-resolution frame for a 100 % render and an export.
        case frame
        /// A 100 % render whose full-resolution statistic does not exist yet: the fit frame's
        /// statistic expressed per source pixel (multiplied by the fit scale). A declared estimate
        /// (`FrameApproximation.maskStatistic`), replaced when the full-resolution one exists;
        /// never used by an export.
        case fitEstimate
    }

    /// `θ_f` in J per render pixel.
    public let value: Double
    public let reference: Reference
    public let policyVersion: Int
    /// The samples the statistic was taken over (0 for an estimate).
    public let samples: Int

    public init(value: Double, reference: Reference, policyVersion: Int = SharpenMaskPolicy.candidate.version, samples: Int = 0) {
        self.value = value
        self.reference = reference
        self.policyVersion = policyVersion
        self.samples = samples
    }
}

/// OP-SHARPEN-BASELINE-1 version 1: the CPU reference (Float64) of our sharpening and the
/// uniforms of its GPU kernel `trDetailSharpen` (S10–S15 operator sheet sections 0.3, 0.9, 4.1,
/// 4.2; the eligibility of ``SharpenMaskPolicy``).
///
/// **Domain.** The stage input: extended linear Rec.2020 after color grading (the provider's own
/// sharpening is already in it at 100 % and in exports; ADR-058 item 1: ours is added on top).
/// It works on `J = cbrt(Y)` (signed cube root), `Y = 0.2627 R + 0.6780 G + 0.0593 B`.
///
/// **Fields**, all in J units:
/// - `G` = the Gaussian of J at `σ_render = max(0.5, σ·s)` and `F` = the Gaussian at 0.5
///   (``LocalFilters``: normalized, truncated at ⌈3σ⌉, mirrored at image borders);
/// - response `R = (1 − d)·(J − G) + d·(J − F)`;
/// - edge measure `g = ½·√((G[x+1] − G[x−1])² + (G[y+1] − G[y−1])²)`, neighbours mirrored;
/// - eligibility `e` from the policy; `J′ = J + a·e·R`, `Y′ = J′³`.
///
/// **Ratio-preserving change** (operator sheet 0.3 with ADR-086 form L): for `Y > F = 2⁻²⁰`,
/// `RGB′ = RGB·max(Y′, 0)/Y + min(Y′, 0)`; for `Y ≤ F` the chroma takes the gain of the floor,
/// `max((cbrt(F) + a·e·R)³, 0)/F`, and the luminance is exactly `Y′`. **Chroma-gain bound**
/// (ADR-090.1, ``PixelChromaBound``): a pixel whose chroma `m = max|RGB − Y|` exceeds `16·Y_c`
/// takes the chroma gain `1 + β·(G − 1)`, `β = 16·Y_c/m`, instead (luminance unchanged; every
/// in-gamut pixel is in band and bit-identical). Alpha is unchanged and nothing is clamped.
/// There is no halo limiter in version 1.
///
/// No pixel match with Lightroom is claimed for any value.
public struct SharpenOperator: Sendable, Hashable {
    /// σ of the fine term's Gaussian, in render pixels.
    public static let fineSigma = 0.5
    /// The luminance floor F = 2⁻²⁰ (operator sheet 0.2).
    public static let luminanceFloor = BasicToneCurve.floor
    /// `cbrt(F)`.
    public static let floorRoot = cbrt(BasicToneCurve.floor)

    /// `a = amount/100`, `d = detail/100`, `m = masking/100`.
    public let amount: Double
    public let detail: Double
    public let masking: Double
    /// `σ_render`.
    public let sigma: Double
    public let policy: SharpenMaskPolicy

    public init(_ values: SharpenValues, scale: Double = 1, policy: SharpenMaskPolicy = .candidate) {
        amount = Double(values.amount) / 100
        detail = Double(values.detail) / 100
        masking = Double(values.masking) / 100
        sigma = LocalFilters.renderSigma(sourceSigma: Double(values.radiusTenths) / 10, scale: scale)
        self.policy = policy
    }

    /// `⌈3σ⌉`.
    public var radius: Int { LocalFilters.gaussianRadius(sigma: sigma) }
    /// The rows a band reads beyond its own: `⌈3σ⌉ + 2`.
    public var halo: Int { LocalFilters.sharpenHalo(sigma: sigma) }
    /// Whether the eligibility depends on the frame statistic (Masking above 0).
    public var needsThreshold: Bool { masking > 0 }

    /// Whether a render of `values`, or one of its sharpening views, needs the frame's mask
    /// threshold: Masking above 0 and either a sharpen node (Amount above 0) or the mask view.
    public static func needsThreshold(_ values: SharpenValues, view: SharpenDiagnosticView?) -> Bool {
        values.masking > 0 && (values.amount > 0 || view == .mask)
    }

    public static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        BasicToneCurve.luminance(r, g, b)
    }

    /// The operator's fields for some rows of an image.
    public struct Fields: Sendable {
        public let width: Int
        /// The image rows the arrays cover.
        public let rows: Range<Int>
        /// `J`, the response `R` and the edge measure `g`, row-major from `rows.lowerBound`.
        public let root: [Double]
        public let response: [Double]
        public let edge: [Double]
    }

    /// One band with its result.
    public struct Output: Sendable {
        public let fields: Fields
        public let threshold: Double
        /// `e` per pixel.
        public let eligibility: [Double]
        /// `J′` per pixel.
        public let sharpenedRoot: [Double]
        /// Linear Rec.2020 RGB, three values per pixel.
        public let rgb: [Double]

        /// The display gray of the Masking view (operator sheet 4.2): `e`, shown directly.
        public var maskView: [Double] { eligibility }
        /// The display gray of the Radius and Detail views: `clamp(0.5 + 4·R, 0, 1)`.
        public var responseView: [Double] {
            fields.response.map { min(max(0.5 + SharpenDiagnosticView.responseGain * $0, 0), 1) }
        }
        /// The Amount view's value before the display transform: the luminance of the output.
        public var amountView: [Double] {
            stride(from: 0, to: rgb.count, by: 3).map { SharpenOperator.luminance(rgb[$0], rgb[$0 + 1], rgb[$0 + 2]) }
        }
    }

    /// `J` of an RGB window (three values per pixel, the window's rows only).
    static func root(rgb: [Double], width: Int, imageHeight: Int, firstRow: Int, rowCount: Int) -> LocalFilters.RowWindow {
        precondition(rgb.count == width * rowCount * 3, "three values per pixel")
        var plane = [Double](repeating: 0, count: width * rowCount)
        for index in 0..<(width * rowCount) {
            plane[index] = cbrt(luminance(rgb[index * 3], rgb[index * 3 + 1], rgb[index * 3 + 2]))
        }
        return LocalFilters.RowWindow(width: width, imageHeight: imageHeight, firstRow: firstRow, rowCount: rowCount, values: plane)
    }

    /// The fields for the image rows `rows`, read from a window of J that holds them and their
    /// halo (``halo`` rows on each side, clamped to the image).
    public func fields(root window: LocalFilters.RowWindow, rows: Range<Int>) -> Fields {
        let width = window.width
        let height = window.imageHeight
        // G is needed one row beyond the band (the centered difference), clamped to the image.
        let coarseRows = LocalFilters.RowWindow.rowsNeeded(for: rows, halo: 1, imageHeight: height)
        let coarse = LocalFilters.gaussian(window, sigma: sigma, outputRows: coarseRows)
        let fine = LocalFilters.gaussian(window, sigma: Self.fineSigma, outputRows: rows)
        var root = [Double](repeating: 0, count: rows.count * width)
        var response = [Double](repeating: 0, count: rows.count * width)
        var edge = [Double](repeating: 0, count: rows.count * width)
        for (index, y) in rows.enumerated() {
            let here = window.offset(ofRow: y)
            let center = coarse.offset(ofRow: y)
            let above = coarse.offset(ofRow: y - 1)
            let below = coarse.offset(ofRow: y + 1)
            for x in 0..<width {
                let j = window.values[here + x]
                let g = coarse.values[center + x]
                let f = fine.values[index * width + x]
                let dx = coarse.values[center + LocalFilters.mirror(x + 1, width)] - coarse.values[center + LocalFilters.mirror(x - 1, width)]
                let dy = coarse.values[below + x] - coarse.values[above + x]
                root[index * width + x] = j
                response[index * width + x] = (1 - detail) * (j - g) + detail * (j - f)
                edge[index * width + x] = 0.5 * (dx * dx + dy * dy).squareRoot()
            }
        }
        return Fields(width: width, rows: rows, root: root, response: response, edge: edge)
    }

    /// The fields of a whole image (three RGB values per pixel).
    public func fields(rgb: [Double], width: Int, height: Int) -> Fields {
        fields(root: Self.root(rgb: rgb, width: width, imageHeight: height, firstRow: 0, rowCount: height), rows: 0..<height)
    }

    /// `θ_f` of a whole image (the policy's statistic of its edge measure).
    public func frameThreshold(rgb: [Double], width: Int, height: Int) -> (value: Double, samples: Int) {
        policy.threshold(edge: fields(rgb: rgb, width: width, height: height).edge, width: width, height: height)
    }

    /// One pixel: the ratio-preserving change for `delta = a·e·R`, with `Λ(Y) = (cbrt(Y) + δ)³`.
    /// Above the floor: `RGB′ = RGB·max(Λ(Y), 0)/Y + min(Λ(Y), 0)`. At or below it (ADR-086
    /// form L): the chroma takes the gain of the floor, `γ = max(Λ(F), 0)/F`, and the luminance
    /// stays exactly `Λ(Y) = (J + δ)³` — `RGB′ = γ·RGB + (Λ(Y) − γ·Y)`. The two meet at `Y = F`.
    /// Both are the in-band result; a pixel whose chroma `m = max|RGB − Y|` exceeds `16·Y_c`
    /// (ADR-090.1, ``PixelChromaBound``) gets `Λ(Y) + (1 + β·(G − 1))·(RGB − Y)` with the same
    /// gain `G` (the ratio above the floor, `γ` at or below it) and `β = 16·Y_c/m`. That branch
    /// is taken first, so the in-band code below is exactly the code before ADR-090.
    public static func changed(_ r: Double, _ g: Double, _ b: Double, root j: Double, delta: Double) -> (r: Double, g: Double, b: Double) {
        let y = luminance(r, g, b)
        let target = j + delta
        let out = target * target * target
        if let beta = PixelChromaBound.blend(r, g, b, luminance: y) {
            let gain: Double
            if y > luminanceFloor {
                gain = max(out, 0) / y
            } else {
                let low = floorRoot + delta
                gain = max(low * low * low, 0) / luminanceFloor
            }
            return PixelChromaBound.bounded(r, g, b, luminance: y, newLuminance: out, gain: gain, blend: beta)
        }
        guard y > luminanceFloor else {
            let low = floorRoot + delta
            let gain = max(low * low * low, 0) / luminanceFloor
            let offset = out - gain * y
            return (r * gain + offset, g * gain + offset, b * gain + offset)
        }
        let ratio = max(out, 0) / y
        let offset = min(out, 0)
        return (r * ratio + offset, g * ratio + offset, b * ratio + offset)
    }

    /// The operator on the image rows `rows` of a window of RGB rows (three values per pixel)
    /// that holds them and their halo. `threshold` is the **frame's** `θ_f` (never a band's);
    /// it is not read when Masking is 0.
    public func apply(rgb window: [Double], width: Int, imageHeight: Int, firstRow: Int, rowCount: Int, rows: Range<Int>,
                      threshold: Double) -> Output {
        let rootWindow = Self.root(rgb: window, width: width, imageHeight: imageHeight, firstRow: firstRow, rowCount: rowCount)
        let fields = self.fields(root: rootWindow, rows: rows)
        var eligibility = [Double](repeating: 1, count: rows.count * width)
        var sharpened = [Double](repeating: 0, count: rows.count * width)
        var out = [Double](repeating: 0, count: rows.count * width * 3)
        for (index, y) in rows.enumerated() {
            let source = (y - firstRow) * width * 3
            for x in 0..<width {
                let pixel = index * width + x
                let e = policy.eligibility(edge: fields.edge[pixel], threshold: threshold, masking: masking)
                let delta = amount * e * fields.response[pixel]
                let changed = Self.changed(window[source + x * 3], window[source + x * 3 + 1], window[source + x * 3 + 2],
                                           root: fields.root[pixel], delta: delta)
                eligibility[pixel] = e
                sharpened[pixel] = fields.root[pixel] + delta
                out[pixel * 3] = changed.r
                out[pixel * 3 + 1] = changed.g
                out[pixel * 3 + 2] = changed.b
            }
        }
        return Output(fields: fields, threshold: threshold, eligibility: eligibility, sharpenedRoot: sharpened, rgb: out)
    }

    /// The operator on a whole image. With `threshold` nil the frame's own statistic is used
    /// (computed only when Masking is above 0).
    public func apply(rgb: [Double], width: Int, height: Int, threshold: Double? = nil) -> Output {
        let theta = threshold ?? (needsThreshold ? frameThreshold(rgb: rgb, width: width, height: height).value : 0)
        return apply(rgb: rgb, width: width, imageHeight: height, firstRow: 0, rowCount: height, rows: 0..<height, threshold: theta)
    }

    // MARK: GPU uniforms

    /// What `trDetailSharpen` draws.
    public enum KernelMode: Float, Sendable {
        case output = 0
        case mask = 1
        case response = 2
    }

    /// The uniforms of `trDetailSharpen` (float32):
    /// `p0 = (a, d, θ_f·m, 1/ω_f)` (`θ_f·m` and `1/ω_f` are 0 when every pixel is eligible),
    /// `p1 = (mode, response gain, cbrt(F), F)`, `fine = (w₀, w₁, w₂, 0)` of the fine Gaussian.
    public func kernelParameters(threshold: Double, mode: KernelMode) -> (p0: [Float], p1: [Float], fine: [Float]) {
        var edge = 0.0
        var inverseWidth = 0.0
        if masking > 0, threshold > 0 {
            edge = threshold * masking
            inverseWidth = policy.widthDivisor / threshold
        }
        let fine = LocalFilters.gaussianWeights(sigma: Self.fineSigma)
        return (
            [Float(amount), Float(detail), Float(edge), Float(inverseWidth)],
            [mode.rawValue, Float(SharpenDiagnosticView.responseGain), Float(Self.floorRoot), Float(Self.luminanceFloor)],
            [Float(fine[0]), Float(fine[1]), Float(fine[2]), 0]
        )
    }
}

/// The executor of the sharpen graph node and its diagnostic branch, through the Core Image
/// kernels of `Shaders/TRDetailKernels.ci.metal`. A missing kernel library, a missing frame or a
/// missing mask threshold is an error, never a skipped or unmasked operation.
extension DevelopGraph {
    static let detailKernelsUnavailable = "the detail kernels are unavailable"

    /// The packed J plane and its Gaussian `G` at the operator's σ, for the stage input `image`.
    static func sharpenPlanes(_ image: CIImage, sigma: Double, kernels: DetailKernels) throws(PhotoError) -> (root: CIImage, coarse: CIImage) {
        guard !image.extent.isInfinite, !image.extent.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "sharpening needs a working image with a finite extent")
        }
        guard let root = kernels.luminanceRoot.apply(extent: image.extent, arguments: [image]) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the sharpening kernel could not be applied")
        }
        let coarse = try packedGaussian(root, sigma: sigma, extent: image.extent, kernels: kernels)
        return (root, coarse)
    }

    /// The edge measure `g` of the stage input (gray, alpha 1): what the mask statistic reads.
    static func sharpenEdgeMeasure(_ image: CIImage, values: SharpenValues, frame: LocalFilterFrame, kernels: PhotoImagingKernels?)
        throws(PhotoError) -> CIImage {
        guard let detail = kernels?.detail else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailKernelsUnavailable)
        }
        let operation = SharpenOperator(values, scale: frame.scale)
        let planes = try sharpenPlanes(image, sigma: operation.sigma, kernels: detail)
        guard let edge = detail.edge.apply(
            extent: image.extent, roiCallback: { _, rect in rect.insetBy(dx: -1, dy: -1) },
            arguments: [planes.coarse.samplingNearest(), boundsVector(image.extent)]
        ) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the sharpening kernel could not be applied")
        }
        return edge
    }

    /// OP-SHARPEN-BASELINE-1 v1 on the stage input: the sharpened image (`mode` `.output`), or
    /// one of its fields as display gray (`.mask`, `.response`), all from one kernel and the same
    /// planes. The threshold is required when the eligibility depends on it.
    static func applySharpen(
        _ values: SharpenValues, to image: CIImage, local: LocalFilterContext?, kernels: PhotoImagingKernels?,
        mode: SharpenOperator.KernelMode = .output
    ) throws(PhotoError) -> CIImage {
        guard let detail = kernels?.detail else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailKernelsUnavailable)
        }
        guard let local else {
            throw PhotoError(.invalidInput, safeDiagnostic: "sharpening needs the frame of its working image (its render scale)")
        }
        let operation = SharpenOperator(values, scale: local.frame.scale)
        var threshold = 0.0
        if operation.needsThreshold, mode != .response {
            guard let known = local.sharpenThreshold else {
                throw PhotoError(.invalidInput, safeDiagnostic: "sharpening with Masking needs the frame's mask threshold")
            }
            threshold = known.value
        }
        let planes = try sharpenPlanes(image, sigma: operation.sigma, kernels: detail)
        let parameters = operation.kernelParameters(threshold: threshold, mode: mode)
        func vector(_ values: [Float]) -> CIVector {
            CIVector(x: CGFloat(values[0]), y: CGFloat(values[1]), z: CGFloat(values[2]), w: CGFloat(values[3]))
        }
        // Regions of interest: the image itself; J two pixels around (the fine Gaussian); G one
        // pixel around (the centered difference). G's own Gaussian adds ⌈3σ⌉ upstream: the halo.
        let output = detail.sharpen.apply(
            extent: image.extent,
            roiCallback: { index, rect in
                switch index {
                case 0: rect
                case 1: rect.insetBy(dx: -2, dy: -2)
                default: rect.insetBy(dx: -1, dy: -1)
                }
            },
            arguments: [
                image.samplingNearest(), planes.root.samplingNearest(), planes.coarse.samplingNearest(), boundsVector(image.extent),
                vector(parameters.p0), vector(parameters.p1), vector(parameters.fine),
            ]
        )
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the sharpening kernel could not be applied")
        }
        return output
    }

    /// The Amount view of an already rendered frame: its luminance as a neutral working image
    /// (the normal display transform follows). Batch B1-C: the render engine gives it the frame
    /// of its own staged graph (with the surface, the anchor and the effects frame of the
    /// request), so the view has the geometry and the crop-relative stages of the photo it shows.
    static func sharpenAmountView(of final: CIImage, kernels: PhotoImagingKernels?) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailKernelsUnavailable)
        }
        guard let gray = kernels.detail.luminanceGray.apply(extent: final.extent, arguments: [final]) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the sharpening view could not be built")
        }
        return gray
    }

    /// One of the Option views of the sharpening rows (document 28 DIAG-02; operator sheet 4.2)
    /// for these values on the graph's input image:
    /// - Masking: `e` as display gray, shown directly (an sRGB code value, no photo tone curve);
    /// - Radius and Detail: `clamp(0.5 + 4·R, 0, 1)` as display gray, shown directly;
    /// - Amount: the luminance of the final graph output (sharpening included) as a neutral
    ///   working image; the normal display transform follows.
    /// The mask and the response are computed from the sharpen stage's actual input with the
    /// actual kernel, also while Amount is 0 (when the graph itself has no sharpen node).
    static func sharpenDiagnostic(
        _ view: SharpenDiagnosticView, values: DevelopValues, input: CIImage, execution: ExposureExecution = .kernel,
        kernels: PhotoImagingKernels?, local: LocalFilterContext?, looks: CameraLookRenderResources? = nil
    ) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailKernelsUnavailable)
        }
        switch view {
        case .amount:
            let final = try apply(values, to: input, execution: execution, kernels: kernels, local: local, looks: looks)
            return try sharpenAmountView(of: final, kernels: kernels)
        case .mask, .response:
            let stage = try apply(values, to: input, execution: execution, kernels: kernels, local: local, before: .sharpen, looks: looks)
            let field = try applySharpen(values.sharpen, to: stage, local: local, kernels: kernels, mode: view == .mask ? .mask : .response)
            // Display grays meant as sRGB code values: tell Core Image so, and the display
            // transform shows exactly them (as the clipping maps do).
            guard let shown = field.matchedToWorkingSpace(from: WorkingSpaces.sRGB) else {
                throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the sharpening view could not be built")
            }
            return shown
        }
    }
}
