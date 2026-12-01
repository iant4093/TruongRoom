import Foundation
import PhotoDomain

/// Catmull-Rom (Mitchell B = 0, C = 0.5), the interpolation of the geometry node (S16 brief
/// section 2 step 6): `k(x) = 1.5|x|³ − 2.5|x|² + 1` for `|x| < 1`,
/// `−0.5|x|³ + 2.5|x|² − 4|x| + 2` for `1 ≤ |x| < 2`, else 0. Separable 4 × 4 taps.
public enum CatmullRom {
    public static func kernel(_ x: Double) -> Double {
        let a = abs(x)
        if a < 1 { return 1.5 * a * a * a - 2.5 * a * a + 1 }
        if a < 2 { return -0.5 * a * a * a + 2.5 * a * a - 4 * a + 2 }
        return 0
    }

    /// The weights of the taps at offsets −1, 0, 1, 2 from the texel at or before the sample, for
    /// the fraction `f` in [0, 1): `k(1 + f), k(f), k(1 − f), k(2 − f)` as polynomials in `f` (the
    /// form the kernel evaluates). They sum to 1; at `f = 0` they are exactly (0, 1, 0, 0), so a
    /// sample on a texel center copies the texel.
    public static func weights(_ f: Double) -> [Double] {
        let f2 = f * f, f3 = f2 * f
        return [-0.5 * f3 + f2 - 0.5 * f, 1.5 * f3 - 2.5 * f2 + 1, -1.5 * f3 + 2 * f2 + 0.5 * f, 0.5 * f3 - 0.5 * f2]
    }

    /// The same weights in float32, statement for statement as `trCatmullRomWeights`.
    public static func weights(_ f: Float) -> [Float] {
        let f2 = f * f, f3 = f2 * f
        return [-0.5 * f3 + f2 - 0.5 * f, 1.5 * f3 - 2.5 * f2 + 1, -1.5 * f3 + 2 * f2 + 0.5 * f, 0.5 * f3 - 0.5 * f2]
    }
}

/// An interleaved RGB (or RGBA) raster in Float64, row-major, top-down: the CPU side of the
/// geometry tests and of the fixture and oracle comparisons.
public struct GeometryRaster: Sendable, Hashable {
    public let width: Int
    public let height: Int
    public let channels: Int
    public var samples: [Double]

    public init(width: Int, height: Int, channels: Int, samples: [Double]) {
        precondition(samples.count == width * height * channels, "the raster is not width × height × channels")
        self.width = width
        self.height = height
        self.channels = channels
        self.samples = samples
    }

    public init(width: Int, height: Int, channels: Int, repeating value: Double = 0) {
        self.init(width: width, height: height, channels: channels, samples: [Double](repeating: value, count: width * height * channels))
    }

    /// The texel at `(x, y)` with both indices clamped to the raster (the edge rule of the taps).
    @inline(__always)
    public func clamped(_ x: Int, _ y: Int, _ channel: Int) -> Double {
        samples[(min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * channels + channel]
    }
}

/// The Float64 reference of the geometry node (S16 brief section 2): the same inverse map,
/// taps, edge rule, coverage and compose as the GPU kernels, with no anchor and no float32. The
/// unit tests compare the GPU with it (G-5) and it with the independent Python oracle
/// (`Tests/IndependentVerifier/s16_oracle.py`) through committed fixtures.
public enum GeometryReference {
    /// The result of the node: unpremultiplied color and coverage per output pixel.
    public struct Output: Sendable, Hashable {
        public var color: GeometryRaster
        /// One coverage value per output pixel, row-major.
        public var alpha: [Double]
    }

    /// One Catmull-Rom sample of every channel of `source` at the continuous point `point`
    /// (pixel centers at half-integers; taps outside clamp to the edge texel).
    public static func sample(_ source: GeometryRaster, at point: GeometryPoint) -> [Double] {
        let u = point.x - 0.5, v = point.y - 0.5
        // A non-finite position has no sample (never a trap on the integer conversion below).
        guard u.isFinite, v.isFinite, abs(u) < 1e9, abs(v) < 1e9 else { return [Double](repeating: 0, count: source.channels) }
        let cellX = u.rounded(.down), cellY = v.rounded(.down)
        let wx = CatmullRom.weights(u - cellX), wy = CatmullRom.weights(v - cellY)
        let baseX = Int(cellX), baseY = Int(cellY)
        var result = [Double](repeating: 0, count: source.channels)
        for channel in 0..<source.channels {
            var total = 0.0
            for j in 0..<4 {
                var line = 0.0
                for i in 0..<4 { line += wx[i] * source.clamped(baseX - 1 + i, baseY - 1 + j, channel) }
                total += wy[j] * line
            }
            result[channel] = total
        }
        return result
    }

    /// The geometry node on a raster that holds the whole source at any scale: the output has
    /// ``GeometryPlan/surfaceOutputSize(surfaceWidth:surfaceHeight:)`` pixels. With the lens hooks
    /// at identity all channels share one sample position; otherwise red, green and blue (the
    /// first three channels) are sampled at their own positions.
    public static func resample(_ source: GeometryRaster, plan: GeometryPlan) -> Output {
        // S16b: with a homography the map of steps 1–4 is one projective matrix.
        if let matrix = plan.projective(surfaceWidth: source.width, surfaceHeight: source.height) {
            return resampleProjective(source, plan: plan, matrix: matrix)
        }
        let size = plan.surfaceOutputSize(surfaceWidth: source.width, surfaceHeight: source.height)
        let affine = plan.affine(surfaceWidth: source.width, surfaceHeight: source.height)
        var color = GeometryRaster(width: size.width, height: size.height, channels: source.channels)
        var alpha = [Double](repeating: 1, count: size.width * size.height)
        let hooks = plan.hooks
        // S17b: the lens map is defined on full-resolution S; this raster may hold S at another scale.
        let scaleX = Double(source.width) / Double(plan.sourceWidth), scaleY = Double(source.height) / Double(plan.sourceHeight)
        let lensScales = plan.lensEdgeScales(surfaceWidth: source.width, surfaceHeight: source.height)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let q = GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let green = hooks.distorted(affine.source(q), scaleX: scaleX, scaleY: scaleY)
                let index = (y * size.width + x) * source.channels
                if hooks.isIdentity {
                    let value = sample(source, at: green)
                    for channel in 0..<source.channels { color.samples[index + channel] = value[channel] }
                } else {
                    let points = hooks.channelPoints(green: green, scaleX: scaleX, scaleY: scaleY)
                    let red = sample(source, at: points.red), middle = sample(source, at: points.green), blue = sample(source, at: points.blue)
                    for channel in 0..<source.channels {
                        color.samples[index + channel] = channel == 0 ? red[channel] : (channel == 2 ? blue[channel] : middle[channel])
                    }
                }
                if !plan.isOpaque {
                    alpha[y * size.width + x] = hooks.hasLens
                        ? GeometryPlan.lensCoverage(source: green, edgeScaleX: lensScales.x, edgeScaleY: lensScales.y,
                                                    surfaceWidth: Double(source.width), surfaceHeight: Double(source.height))
                        : GeometryPlan.coverage(source: green, affine: affine, surfaceWidth: Double(source.width), surfaceHeight: Double(source.height))
                }
            }
        }
        return Output(color: color, alpha: alpha)
    }

    /// S16b: the node under a homography. An output pixel whose map is behind the camera
    /// (`w ≤ 1e-6`) or beyond the far limit is fill: color 0 and coverage 0. Elsewhere the color
    /// is the Catmull-Rom sample at `p = (X / w, Y / w)` and the coverage is
    /// ``GeometryPlan/projectiveCoverageDistance(output:matrix:surfaceWidth:surfaceHeight:)`` + 0.5,
    /// clamped (1 everywhere when the plan is opaque).
    static func resampleProjective(_ source: GeometryRaster, plan: GeometryPlan, matrix: ProjectiveMatrix) -> Output {
        if plan.hooks.hasLens { return resampleProjectiveLens(source, plan: plan, matrix: matrix) }
        let size = plan.surfaceOutputSize(surfaceWidth: source.width, surfaceHeight: source.height)
        var color = GeometryRaster(width: size.width, height: size.height, channels: source.channels)
        var alpha = [Double](repeating: 1, count: size.width * size.height)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let q = GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let index = (y * size.width + x) * source.channels
                guard let point = GeometryPlan.projectiveSource(output: q, matrix: matrix) else {
                    alpha[y * size.width + x] = 0
                    continue
                }
                let value = sample(source, at: point)
                for channel in 0..<source.channels { color.samples[index + channel] = value[channel] }
                if !plan.isOpaque {
                    let distance = GeometryPlan.projectiveCoverageDistance(
                        output: q, matrix: matrix, surfaceWidth: Double(source.width), surfaceHeight: Double(source.height)
                    )
                    alpha[y * size.width + x] = min(max(0.5 + distance, 0), 1)
                }
            }
        }
        return Output(color: color, alpha: alpha)
    }

    /// S17b: the node under a homography and a lens map: steps 1–4 projective (fill behind the
    /// camera), then step 5 on the result, each channel at its own position, and the lens coverage
    /// rule (the green position, the map's edge scales at the output centre).
    static func resampleProjectiveLens(_ source: GeometryRaster, plan: GeometryPlan, matrix: ProjectiveMatrix) -> Output {
        let size = plan.surfaceOutputSize(surfaceWidth: source.width, surfaceHeight: source.height)
        var color = GeometryRaster(width: size.width, height: size.height, channels: source.channels)
        var alpha = [Double](repeating: 1, count: size.width * size.height)
        let hooks = plan.hooks
        let scaleX = Double(source.width) / Double(plan.sourceWidth), scaleY = Double(source.height) / Double(plan.sourceHeight)
        let scales = plan.lensEdgeScales(surfaceWidth: source.width, surfaceHeight: source.height)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let q = GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let index = (y * size.width + x) * source.channels
                guard let point = GeometryPlan.projectiveSource(output: q, matrix: matrix) else {
                    alpha[y * size.width + x] = 0
                    continue
                }
                let green = hooks.distorted(point, scaleX: scaleX, scaleY: scaleY)
                let points = hooks.channelPoints(green: green, scaleX: scaleX, scaleY: scaleY)
                let red = sample(source, at: points.red), middle = sample(source, at: points.green), blue = sample(source, at: points.blue)
                for channel in 0..<source.channels {
                    color.samples[index + channel] = channel == 0 ? red[channel] : (channel == 2 ? blue[channel] : middle[channel])
                }
                if !plan.isOpaque {
                    alpha[y * size.width + x] = GeometryPlan.lensCoverage(
                        source: green, edgeScaleX: scales.x, edgeScaleY: scales.y, surfaceWidth: Double(source.width), surfaceHeight: Double(source.height)
                    )
                }
            }
        }
        return Output(color: color, alpha: alpha)
    }

    /// The final compose: `α·rgb + (1 − α)·fill` on the first three channels (linear working
    /// RGB; the fill is white, ADR-054 item 3).
    public static func composed(_ output: Output, fill: [Double] = GeometryFill.linearWhite) -> GeometryRaster {
        var result = output.color
        let channels = result.channels
        for pixel in 0..<(result.width * result.height) {
            let a = output.alpha[pixel]
            for channel in 0..<min(3, channels) {
                result.samples[pixel * channels + channel] = a * result.samples[pixel * channels + channel] + (1 - a) * fill[channel]
            }
            if channels == 4 { result.samples[pixel * channels + 3] = 1 }
        }
        return result
    }
}

/// The fill of uncovered output (S16 brief section 2 step 7; user decision ADR-054 item 3).
public enum GeometryFill {
    /// Linear white in the working space: display and export show (1, 1, 1) after their transfer.
    public static let linearWhite: [Double] = [1, 1, 1]
}

/// The uniforms of `trGeometryResample` for one render (see the kernel's comment): the Float64
/// affine evaluated at an anchor output pixel and split into an integer texel and a fraction, so
/// the float32 kernel only multiplies short offsets — and the affine matrix itself split into a
/// part whose products with those offsets are exact and a small remainder, so the kernel's
/// sample position is within a few float32 ulps of 1 px of the Float64 map (about 2e-7 px),
/// not within an ulp of the offset (2e-5 px at 256 px).
public struct GeometryKernelUniforms: Sendable, Hashable {
    public let m: [Float]
    public let anchor: [Float]
    public let frac: [Float]
    public let bounds: [Float]
    public let extra: [Float]
    /// S16b: `(h.x, h.y, w at the anchor, 1)` with a homography (`Perspective.swift`); with
    /// `(0, 0, 1, 0)` the kernel runs S16's affine path.
    public let persp: [Float]
    /// S16b: the gradient lengths of the four edge functions (left, right, top, bottom; output
    /// pixels, divided by the anchor's `w`), for the projective coverage; unused without one.
    public let edges: [Float]
    /// The low parts of `m` (Float64 element − `m`): without a homography `m` holds multiples of
    /// 2⁻⁷ (exact products, see the affine init); with one, each element's float32 rounding, the
    /// kernel then evaluating `M′ · δ` in double-float (see `Perspective.swift`).
    public let mlo: [Float]
    /// S16b: `(h.x low, h.y low, 0, 0)`, the low parts of `persp.xy` for the double-float
    /// denominator; zeros without a homography.
    public let hlo: [Float]
    /// S17b: hook 5's ten float4 uniforms (`LensHook.swift`); all zero (mode 0) without a lens map,
    /// so the kernel runs S16/S16b's statements unchanged.
    public internal(set) var lens: [Float] = [Float](repeating: 0, count: 40)
    /// Hook 5's nine float4 low-part uniforms (lens-df follow-up of batch B1-H; `LensHook.swift`): the
    /// double-float partners of `lens`, after it in the kernel's argument order; all zero without a lens map.
    public internal(set) var lensLow: [Float] = [Float](repeating: 0, count: 36)
    /// S17b: the coverage edge scales of a lens render (``GeometryPlan/lensEdgeScales(surfaceWidth:surfaceHeight:)``).
    public internal(set) var lensEdgeScales: [Float] = []

    /// - `affine`: output pixels → surface pixels of the whole source at the surface's scale.
    /// - `anchor`: an output point with integer coordinates (a tile or view center).
    /// - `imageOrigin`, `imageHeight`: where the input image's first texel sits in the surface
    ///   and how many rows it has (a 100 % region surface holds only part of the source).
    public init(
        affine: GeometryAffine, anchor: GeometryPoint, outputHeight: Int, surfaceWidth: Int, surfaceHeight: Int,
        imageOriginX: Int, imageOriginY: Int, imageHeight: Int, opaque: Bool
    ) {
        let anchorX = anchor.x.rounded(), anchorY = anchor.y.rounded()
        let source = affine.source(GeometryPoint(x: anchorX, y: anchorY))
        let u = source.x - 0.5, v = source.y - 0.5
        let baseX = u.rounded(.down), baseY = v.rounded(.down)
        // The matrix is split so the kernel's products are exact (batch B1-C, G-5 review): `m` holds
        // each element rounded to a multiple of 2⁻⁷, `mlo` the remainder (at most 2⁻⁸). An offset
        // from the anchor is a multiple of ½ below 2¹³, so `m · offset` is a multiple of 2⁻⁸ below
        // 2¹⁶: exactly representable in float32, whatever the order or fusing of the operations.
        // Only the remainder's small product and the two additions below 4 round.
        let elements = [affine.m00, affine.m01, affine.m10, affine.m11]
        let high = elements.map { ($0 * Self.matrixQuantum).rounded() / Self.matrixQuantum }
        m = high.map { Float($0) }
        self.anchor = [Float(anchorX), Float(anchorY), Float(baseX), Float(baseY)]
        frac = [Float(u - baseX), Float(v - baseY), Float(outputHeight), opaque ? 1 : 0]
        bounds = [Float(surfaceWidth), Float(surfaceHeight), Float(imageOriginX), Float(imageOriginY)]
        // The edge scales divide in the kernel: never 0 (a degenerate matrix has no useful ramp anyway).
        extra = [Float(imageHeight), Float(max(affine.edgeScaleX, 1e-6)), Float(max(affine.edgeScaleY, 1e-6)), 0]
        persp = [0, 0, 1, 0]
        edges = [1, 1, 1, 1]
        mlo = zip(elements, high).map { Float($0 - $1) }
        hlo = [0, 0, 0, 0]
    }

    /// The affine matrix's high parts are multiples of 1 / `matrixQuantum` (2⁻⁷).
    static let matrixQuantum = 128.0

    /// The memberwise form (S16b's projective uniforms are built in `Perspective.swift`).
    init(m: [Float], anchor: [Float], frac: [Float], bounds: [Float], extra: [Float], persp: [Float], edges: [Float], mlo: [Float],
         hlo: [Float]) {
        self.m = m
        self.mlo = mlo
        self.hlo = hlo
        self.anchor = anchor
        self.frac = frac
        self.bounds = bounds
        self.extra = extra
        self.persp = persp
        self.edges = edges
    }

    /// What the kernel computes for an output pixel center, in float32, statement for statement:
    /// the texel index of the tap at or before the sample and the fraction. Tests bound its
    /// distance from the Float64 map (the G-5 precision argument).
    public func kernelSample(outputX: Float, outputY: Float) -> (tapX: Float, tapY: Float, fx: Float, fy: Float) {
        let dx = outputX - anchor[0], dy = outputY - anchor[1]
        // Exact: the high parts times an offset (see the affine init).
        let highX = m[0] * dx + m[1] * dy, highY = m[2] * dx + m[3] * dy
        let highCellX = highX.rounded(.down), highCellY = highY.rounded(.down)
        let restX = (highX - highCellX) + ((mlo[0] * dx + mlo[1] * dy) + frac[0])
        let restY = (highY - highCellY) + ((mlo[2] * dx + mlo[3] * dy) + frac[1])
        let restCellX = restX.rounded(.down), restCellY = restY.rounded(.down)
        return (anchor[2] + (highCellX + restCellX), anchor[3] + (highCellY + restCellY), restX - restCellX, restY - restCellY)
    }
}
