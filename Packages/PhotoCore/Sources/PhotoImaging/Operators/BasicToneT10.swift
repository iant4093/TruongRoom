import CoreImage
import Foundation
import PhotoDomain

/// ADR-144 item 1(b): **T10 Whites and Blacks**, the second half of `basicTone` version 2 (PLAN §3.2; research note
/// `whites-blacks.md` §1). A pointwise map on linear ProPhoto (the golden ICC matrix M_P), one generic table pair
/// (``ProcessBump2Tables/WhitesBlacks``), never re-fitted or smoothed:
/// - **knots:** the table of the current slider value `s` is `knot_m(tab, s)`: `s = 0` is the bin centres CEN (identity);
///   otherwise the same-sign knots plus 0, linear between the two around `s` (`m₀ = CEN`), the end knot beyond;
///   the offsets are `off = m_s − CEN` (Float64);
/// - **F(v)** `= 2^(log2 v + interp(log2 v − a; CEN, off))`, `np.interp` with constant end extension;
/// - **colour model by sign:** Whites `+` P-hue, Whites `−` Y-ratio, Blacks `−` P-RGB, Blacks `+` Y-ratio; the
///   Y-ratio models take the gain of `Y_f = max(Y, 2⁻¹²)` (F-ID) on every channel; `Y = M_P row 1 · x`;
/// - **order:** Whites (a = the Whites anchor, ``WhitesAnchor``), then Blacks (a = 0); a slider at 0 is no stage.
///
/// The Float64 CPU reference has two forms: ``reference(_:control:amount:anchor:)`` replicates the lab's
/// `fit10wb.T10` exactly as it rounds (Float32 input and Y dot product, Float64 maths, Float32 output: the P-G CPU
/// line), and ``stage(_:whites:blacks:anchor:)`` is the product's stage on linear Rec.2020 in Float64 throughout
/// (the GPU kernel `trBasicToneT10`'s reference). The lab's ``analysisP99(y:width:height:)`` is ported exactly for
/// the goldens; the product's anchor is ``WhitesAnchorBlocks``'s declared approximation (D-W1).
public enum BasicToneT10 {
    public enum Control: Sendable, Hashable {
        case whites
        case blacks
    }

    /// The colour models (their ids are the kernel's `stage.y`).
    public enum ColourModel: Int, Sendable {
        case pHue = 0
        case yRatio = 1
        case pRGB = 2

        init(_ name: String) {
            switch name {
            case "P-hue": self = .pHue
            case "Y-ratio": self = .yRatio
            default:
                precondition(name == "P-RGB", "unknown T10 colour model \(name)")
                self = .pRGB
            }
        }
    }

    typealias Tables = ProcessBump2Tables.WhitesBlacks

    public static let binCount = Tables.binCount
    /// `CEN_i = LO + (i + 0.5)·BW` in Float64 (`fit10wb.py`: `LO + (np.arange(NB) + 0.5) * BW`).
    public static let centres: [Double] = (0..<Tables.binCount).map { Tables.binLow + (Double($0) + 0.5) * Tables.binWidth }
    /// F-ID floor of the Y-ratio models (2⁻¹²) and the positive floor of F's argument (1e-12).
    public static let fIdFloor = Tables.fIdFloor
    public static let positiveFloor = Tables.epsilon

    /// M_P (linear ProPhoto → XYZ D50, the golden file's ICC colorants) and the lab's M2020_XYZ50.
    public static let proPhotoToXYZ50: [[Double]] = Tables.matrixProPhotoToXYZD50
    public static let rec2020ToXYZ50: [[Double]] = Tables.rec2020ToXYZD50
    /// P = inv(M_P) · M2020_XYZ50 (linear Rec.2020 → linear ProPhoto) and its inverse, Float64.
    public static let rec2020ToProPhoto: [[Double]] = multiply(inverse(proPhotoToXYZ50), rec2020ToXYZ50)
    public static let proPhotoToRec2020: [[Double]] = inverse(rec2020ToProPhoto)
    /// `M_P` row 1 (the Y of T10), Float64 and as the lab rounds it (`M[1].astype(np.float32)`).
    public static let yRow: [Double] = proPhotoToXYZ50[1]
    public static let yRowFloat32: [Float] = proPhotoToXYZ50[1].map { Float($0) }

    public static func model(_ control: Control, sign: Int) -> ColourModel {
        switch control {
        case .whites: ColourModel(sign > 0 ? Tables.whitesPositiveModel : Tables.whitesNegativeModel)
        case .blacks: ColourModel(sign > 0 ? Tables.blacksPositiveModel : Tables.blacksNegativeModel)
        }
    }

    static func knots(_ control: Control) -> (knots: [Double], m: [[Double]]) {
        switch control {
        case .whites: (Tables.whitesKnots, Tables.whitesM)
        case .blacks: (Tables.blacksKnots, Tables.blacksM)
        }
    }

    /// `knot_m(tab, s)` (`fit10wb.py:165–177`), Float64, exactly as the lab evaluates it.
    public static func knotM(_ control: Control, _ s: Int) -> [Double] {
        guard s != 0 else { return centres }
        let table = knots(control)
        func get(_ knot: Int) -> [Double] {
            if knot == 0 { return centres }
            guard let index = table.knots.firstIndex(of: Double(knot)) else { preconditionFailure("no T10 knot \(knot)") }
            return table.m[index]
        }
        let ks = (table.knots.map { Int($0) }.filter { $0.signum() == s.signum() } + [0]).sorted()
        if s <= ks[0] { return get(ks[0]) }
        if s >= ks[ks.count - 1] { return get(ks[ks.count - 1]) }
        for (k1, k2) in zip(ks.dropLast(), ks.dropFirst()) where k1 <= s && s <= k2 {
            let w = Double(s - k1) / Double(k2 - k1)
            let m1 = get(k1), m2 = get(k2)
            return (0..<m1.count).map { (1 - w) * m1[$0] + w * m2[$0] }
        }
        preconditionFailure("knot_m found no interval for \(s)")
    }

    /// `off = knot_m(tab, s) − CEN` (Float64).
    public static func offsets(_ control: Control, _ s: Int) -> [Double] {
        let m = knotM(control, s)
        return (0..<m.count).map { m[$0] - centres[$0] }
    }

    /// `np.interp(x, CEN, fp)` (numpy's compiled `arr_interp`): the end values outside the centres, the sample at an
    /// exact centre, else `slope·(x − xp_j) + fp_j` with the precomputed slope.
    public static func interp(_ x: Double, _ fp: [Double]) -> Double {
        let xp = centres
        let last = xp.count - 1
        if x > xp[last] { return fp[last] }
        if x < xp[0] { return fp[0] }
        // Largest j with xp[j] <= x.
        var low = 0, high = last
        while low < high {
            let middle = (low + high + 1) / 2
            if xp[middle] <= x { low = middle } else { high = middle - 1 }
        }
        let j = low
        if j == last { return fp[last] }
        if xp[j] == x { return fp[j] }
        let slope = (fp[j + 1] - fp[j]) / (xp[j + 1] - xp[j])
        return slope * (x - xp[j]) + fp[j]
    }

    /// `F(v) = 2.0 ** (np.log2(v) + np.interp(np.log2(v) − a, CEN, off))`, v > 0.
    public static func f(_ v: Double, anchor a: Double, offsets: [Double]) -> Double {
        let l = log2(v)
        return pow(2.0, l + interp(l - a, offsets))
    }

    /// The lab's Y: `x @ M[1].astype(np.float32)` with x Float32, left to right, each product and sum rounded to
    /// Float32, no FMA (the fixture's `yRounding.rule`).
    public static func yFloat32(_ x: SIMD3<Float>) -> Float {
        let m = yRowFloat32
        let r = x.x * m[0]
        let g = x.y * m[1]
        let b = x.z * m[2]
        let rg = r + g
        return rg + b
    }

    /// One colour model on one pixel `f` (Float64 maths) with its Y (`y`, Float64).
    static func model(_ model: ColourModel, _ f: SIMD3<Double>, y: Double, anchor a: Double, offsets: [Double]) -> SIMD3<Double> {
        func F(_ v: Double) -> Double { self.f(v, anchor: a, offsets: offsets) }
        switch model {
        case .pRGB:
            return SIMD3(f.x > 0 ? F(max(f.x, positiveFloor)) : f.x, f.y > 0 ? F(max(f.y, positiveFloor)) : f.y,
                         f.z > 0 ? F(max(f.z, positiveFloor)) : f.z)
        case .yRatio:
            let yf = max(y, fIdFloor)
            let gain = F(yf) / yf
            return SIMD3(f.x * gain, f.y * gain, f.z * gain)
        case .pHue:
            let mx = max(f.x, f.y, f.z), mn = min(f.x, f.y, f.z)
            let span = max(mx - mn, positiveFloor)
            let t = mx > mn ? SIMD3((f.x - mn) / span, (f.y - mn) / span, (f.z - mn) / span) : SIMD3<Double>(repeating: 0)
            let fmx = mx > 0 ? F(max(mx, positiveFloor)) : mx
            let fmn = mn > 0 ? F(max(mn, positiveFloor)) : mn
            let d = fmx - fmn
            return SIMD3(fmn + t.x * d, fmn + t.y * d, fmn + t.z * d)
        }
    }

    /// `fit10wb.T10` for one pixel of linear ProPhoto (Float32), as the lab rounds it: Y the Float32 dot product,
    /// Float64 maths, the result rounded once to Float32. `amount` 0 returns `x` itself. Blacks ignores `anchor` (a = 0).
    public static func reference(_ x: SIMD3<Float>, control: Control, amount: Int, anchor: Double,
                                 offsets precomputed: [Double]? = nil) -> SIMD3<Float> {
        guard amount != 0 else { return x }
        let offsets = precomputed ?? offsets(control, amount)
        let a = control == .whites ? anchor : 0
        let f = SIMD3(Double(x.x), Double(x.y), Double(x.z))
        let o = model(model(control, sign: amount), f, y: Double(yFloat32(x)), anchor: a, offsets: offsets)
        return SIMD3(Float(o.x), Float(o.y), Float(o.z))
    }

    /// The product's T10 stage on one linear Rec.2020 pixel, Float64 throughout: x = P·rgb, Whites (a = `anchor`)
    /// when `whites ≠ 0`, Blacks (a = 0) when `blacks ≠ 0`, back by inv(P). Both 0: the input itself.
    public static func stage(_ rgb: SIMD3<Double>, whites: Int, blacks: Int, anchor: Double) -> SIMD3<Double> {
        guard whites != 0 || blacks != 0 else { return rgb }
        var x = apply(rec2020ToProPhoto, rgb)
        if whites != 0 {
            x = model(model(.whites, sign: whites), x, y: dot(yRow, x), anchor: anchor, offsets: offsets(.whites, whites))
        }
        if blacks != 0 {
            x = model(model(.blacks, sign: blacks), x, y: dot(yRow, x), anchor: 0, offsets: offsets(.blacks, blacks))
        }
        return apply(proPhotoToRec2020, x)
    }

    // MARK: The lab's analysis_p99 (exact port; the fixture's `semantics`)

    /// `analysis_p99(Y)` (`fit10wb.py:180–183`) on a Float32 Y image (row-major from the top-left): crop to
    /// 8⌊H/8⌋ × 8⌊W/8⌋ from the top-left, Float32 8×8 block means in numpy's summation order, `log2(max(mean, 2⁻¹⁶))`
    /// in Float32, numpy's linear percentile 99 in Float32 (``percentile99Float32(_:)``); per-pixel Y when H or W < 8.
    public static func analysisP99(y: [Float], width: Int, height: Int) -> Double {
        let logs = analysisLogBlocks(y: y, width: width, height: height)
        return Double(percentile99Float32(logs))
    }

    /// The Float32 block means (or the pixels, below 8) of ``analysisP99(y:width:height:)``, row-major.
    public static func analysisBlockMeans(y: [Float], width: Int, height: Int) -> [Float] {
        let h = height / 8, w = width / 8
        guard h > 0, w > 0 else { return y }
        var means = [Float](repeating: 0, count: h * w)
        for by in 0..<h {
            for bx in 0..<w {
                func value(_ row: Int, _ column: Int) -> Float { y[(by * 8 + row) * width + bx * 8 + column] }
                var sum: Float
                if w >= 2 {
                    // Per row: ((a0+a1)+(a2+a3))+((a4+a5)+(a6+a7)), accumulated over the 8 rows in order.
                    sum = 0
                    for row in 0..<8 {
                        let p01 = value(row, 0) + value(row, 1), p23 = value(row, 2) + value(row, 3)
                        let p45 = value(row, 4) + value(row, 5), p67 = value(row, 6) + value(row, 7)
                        let left = p01 + p23, right = p45 + p67
                        sum = sum + (left + right)
                    }
                } else {
                    // The block's 64 contiguous values: 8 strided accumulators, then pairwise.
                    var r = (0..<8).map { value(0, $0) }
                    for i in 1..<8 {
                        for k in 0..<8 { r[k] = r[k] + value(i, k) }
                    }
                    let left = (r[0] + r[1]) + (r[2] + r[3]), right = (r[4] + r[5]) + (r[6] + r[7])
                    sum = left + right
                }
                means[by * w + bx] = sum / 64
            }
        }
        return means
    }

    /// `np.log2(np.maximum(blocks, 2⁻¹⁶))` in Float32 (correctly rounded).
    public static func analysisLogBlocks(y: [Float], width: Int, height: Int) -> [Float] {
        let floor = Float(Tables.anchorFloor)
        return analysisBlockMeans(y: y, width: width, height: height).map { Float(log2(Double(max($0, floor)))) }
    }

    /// `np.percentile(values, 99)` (method "linear") on Float32 values, as numpy 2.5.3 rounds it: the virtual index in
    /// Float64, then `d = fl32(s₁ − s₀)` and `fl32(s₀ + fl32(d·fl32(γ)))` for γ < 0.5, else `fl32(s₁ − fl32(d·fl32(1 − γ)))`.
    public static func percentile99Float32(_ values: [Float]) -> Float {
        precondition(!values.isEmpty, "a percentile needs values")
        let sorted = values.sorted()
        let index = virtualIndex99(sorted.count)
        let previous = min(max(Int(index.rounded(.down)), 0), sorted.count - 1)
        let next = min(previous + 1, sorted.count - 1)
        let gamma = index - Double(previous)
        let s0 = sorted[previous], s1 = sorted[next]
        let d = s1 - s0
        if gamma < 0.5 { return s0 + d * Float(gamma) }
        return s1 - d * Float(1 - gamma)
    }

    /// `np.percentile(values, 99)` (method "linear") on Float64 values (``WhitesAnchorBlocks``).
    public static func percentile99(_ values: [Double]) -> Double {
        precondition(!values.isEmpty, "a percentile needs values")
        let sorted = values.sorted()
        let index = virtualIndex99(sorted.count)
        let previous = min(max(Int(index.rounded(.down)), 0), sorted.count - 1)
        let next = min(previous + 1, sorted.count - 1)
        let gamma = index - Double(previous)
        let s0 = sorted[previous], s1 = sorted[next]
        let d = s1 - s0
        return gamma < 0.5 ? s0 + d * gamma : s1 - d * (1 - gamma)
    }

    /// numpy's linear virtual index for q = 0.99: `n·q + (α + q(1 − α − β)) − 1` with α = β = 1, clipped to the last.
    static func virtualIndex99(_ n: Int) -> Double {
        let q = 0.99
        let index = Double(n) * q + (1 + q * (1 - 1 - 1)) - 1
        return min(max(index, 0), Double(n - 1))
    }

    // MARK: Float64 3 × 3 helpers

    static func dot(_ row: [Double], _ x: SIMD3<Double>) -> Double { row[0] * x.x + row[1] * x.y + row[2] * x.z }

    static func apply(_ m: [[Double]], _ x: SIMD3<Double>) -> SIMD3<Double> { SIMD3(dot(m[0], x), dot(m[1], x), dot(m[2], x)) }

    static func multiply(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
        (0..<3).map { i in
            (0..<3).map { j in
                let first: Double = a[i][0] * b[0][j]
                let second: Double = a[i][1] * b[1][j]
                let third: Double = a[i][2] * b[2][j]
                return first + second + third
            }
        }
    }

    static func inverse(_ m: [[Double]]) -> [[Double]] {
        // The adjugate (cofactor transpose) over the determinant.
        func cofactor(_ r0: Int, _ r1: Int, _ c0: Int, _ c1: Int) -> Double {
            let first: Double = m[r0][c0] * m[r1][c1]
            let second: Double = m[r0][c1] * m[r1][c0]
            return first - second
        }
        let adjugate: [[Double]] = [
            [cofactor(1, 2, 1, 2), cofactor(0, 2, 2, 1), cofactor(0, 1, 1, 2)],
            [cofactor(1, 2, 2, 0), cofactor(0, 2, 0, 2), cofactor(0, 1, 2, 0)],
            [cofactor(1, 2, 0, 1), cofactor(0, 2, 1, 0), cofactor(0, 1, 0, 1)],
        ]
        let d0: Double = m[0][0] * adjugate[0][0]
        let d1: Double = m[0][1] * adjugate[1][0]
        let d2: Double = m[0][2] * adjugate[2][0]
        let determinant: Double = d0 + d1 + d2
        return adjugate.map { row in row.map { $0 / determinant } }
    }

    // MARK: Kernel uniforms

    /// The uniforms and the offset table of `trBasicToneT10` for one (Whites, Blacks) pair (Float32).
    public struct KernelParameters: Sendable {
        public var toProPhoto: [[Float]]
        public var fromProPhoto: [[Float]]
        /// (M_P row 1, 2⁻¹²).
        public var yRow: [Float]
        /// (present, model, anchor, table row y) for Whites and Blacks.
        public var whites: [Float]
        public var blacks: [Float]
        /// (CEN₀, bin width, last index, 1e-12).
        public var axis: [Float]
        /// The Float32 offsets of each control's current table (all zero for an absent stage).
        public var whitesOffsets: [Float]
        public var blacksOffsets: [Float]
    }

    /// The y coordinate of each control's row in the 220 × 2 offset image (`CIImage(bitmapData:)` puts the first
    /// data row at the top, y = 1.5; the Whites row is data row 0).
    public static let whitesRowY: Float = 1.5
    public static let blacksRowY: Float = 0.5

    public static func kernelParameters(whites: Int, blacks: Int, anchor: Double) -> KernelParameters {
        func stage(_ control: Control, _ s: Int, _ a: Double, _ row: Float) -> [Float] {
            s == 0 ? [0, 0, 0, row] : [1, Float(model(control, sign: s).rawValue), Float(a), row]
        }
        func table(_ control: Control, _ s: Int) -> [Float] {
            s == 0 ? [Float](repeating: 0, count: binCount) : offsets(control, s).map { Float($0) }
        }
        return KernelParameters(
            toProPhoto: rec2020ToProPhoto.map { $0.map { Float($0) } },
            fromProPhoto: proPhotoToRec2020.map { $0.map { Float($0) } },
            yRow: yRowFloat32 + [Float(fIdFloor)],
            whites: stage(.whites, whites, anchor, whitesRowY),
            blacks: stage(.blacks, blacks, 0, blacksRowY),
            axis: [Float(centres[0]), Float(Tables.binWidth), Float(binCount - 1), Float(positiveFloor)],
            whitesOffsets: table(.whites, whites),
            blacksOffsets: table(.blacks, blacks)
        )
    }

    /// The offset table as a `220 × 2` image without a color space (data, never color-matched), texel centres
    /// sampled: data row 0 Whites, row 1 Blacks, each texel `(hi, lo, 0, 1)` with `hi` the offset rounded to half
    /// precision and `lo = offset − hi` (no half-float table: a half copy keeps each offset to about 1e-7).
    public static func offsetImage(_ parameters: KernelParameters) -> CIImage {
        var texels = [Float](repeating: 0, count: binCount * 2 * 4)
        for (row, offsets) in [parameters.whitesOffsets, parameters.blacksOffsets].enumerated() {
            for (index, offset) in offsets.enumerated() {
                let high = Float(Float16(offset))
                let base = (row * binCount + index) * 4
                texels[base] = high
                texels[base + 1] = offset - high
                texels[base + 3] = 1
            }
        }
        let data = texels.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: binCount * 4 * MemoryLayout<Float>.size,
                       size: CGSize(width: binCount, height: 2), format: .RGBAf, colorSpace: nil).samplingNearest()
    }
}

extension DevelopGraph {
    /// Kept from the scaffold (P0): no longer thrown by the executor (version 2 renders); the scaffold test reads it.
    static let basicToneV2Unavailable = "basicTone version 2 (T10 Whites and Blacks) is not available in this build"
    static let basicToneT10KernelUnavailable = "the T10 Whites/Blacks kernel (trBasicToneT10) is unavailable"
    static let whitesAnchorMissing = "Whites (basicTone version 2) needs the Whites anchor of the analysis node"
    static let whitesAnchorMismatch = "the Whites anchor was resolved for other Highlights, Shadows, Contrast or Exposure values"

    /// `basicTone` version 2 (ADR-144 item 1(b); PLAN §3.2): v1's Highlights, Shadows and Contrast through the
    /// unchanged `trBasicTone` with the Whites and Blacks uniforms zeroed (exposure fused as version 1 fuses it), or,
    /// when H = S = C = 0, the exposure through its own node path (nothing at EV 0); then `trBasicToneT10` (Whites with
    /// the anchor of `local`, then Blacks with a = 0; both at 0: no T10 kernel). `exposure` is zero when the exposure
    /// node did not directly precede the tone node.
    ///
    /// A Whites value ≠ 0 needs `local.whitesAnchor` (``WhitesAnchor``, resolved by the caller for these values from
    /// the analysis node); without it, or with one resolved for other Highlights/Shadows/Contrast (or, when fused, other
    /// Exposure), it refuses with `invalidInput`: never a guessed anchor.
    static func applyBasicToneV2(
        _ tone: BasicToneValues, exposure: ExposureValue, to image: CIImage, local: LocalFilterContext?, kernels: PhotoImagingKernels?
    ) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Basic tone kernel is unavailable")
        }
        let hsc = try BasicToneValues(contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, version: 1)
        let working = hsc.isIdentity
            ? apply(exposure: exposure, to: image, execution: .kernel, kernels: kernels)
            : try applyBasicTone(hsc, exposure: exposure, to: image, kernels: kernels)
        guard tone.whites != 0 || tone.blacks != 0 else { return working }
        guard let kernel = kernels.basicToneT10 else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: basicToneT10KernelUnavailable)
        }
        var anchor = 0.0
        if tone.whites != 0 {
            guard let resolved = local?.whitesAnchor else {
                throw PhotoError(.invalidInput, safeDiagnostic: whitesAnchorMissing)
            }
            guard resolved.highlights == tone.highlights, resolved.shadows == tone.shadows, resolved.contrast == tone.contrast,
                  exposure.isIdentity || resolved.exposureHundredths == exposure.hundredths
            else {
                throw PhotoError(.invalidInput, safeDiagnostic: whitesAnchorMismatch)
            }
            anchor = resolved.value
        }
        let parameters = BasicToneT10.kernelParameters(whites: tone.whites, blacks: tone.blacks, anchor: anchor)
        return try applyBasicToneT10Kernel(parameters, to: working, kernel: kernel)
    }

    /// `trBasicToneT10` with these uniforms and their offset image (region of interest: the destination rectangle for
    /// the source, the whole table for the offsets).
    static func applyBasicToneT10Kernel(_ p: BasicToneT10.KernelParameters, to image: CIImage, kernel: CIKernel) throws(PhotoError)
        -> CIImage {
        let table = BasicToneT10.offsetImage(p)
        let tableExtent = table.extent
        func vector(_ v: [Float]) -> CIVector {
            CIVector(x: CGFloat(v[0]), y: CGFloat(v[1]), z: CGFloat(v[2]), w: v.count > 3 ? CGFloat(v[3]) : 0)
        }
        let arguments: [Any] = [
            image, table,
            vector(p.toProPhoto[0]), vector(p.toProPhoto[1]), vector(p.toProPhoto[2]),
            vector(p.fromProPhoto[0]), vector(p.fromProPhoto[1]), vector(p.fromProPhoto[2]),
            vector(p.yRow), vector(p.whites), vector(p.blacks), vector(p.axis),
        ]
        guard let output = kernel.apply(extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : tableExtent },
                                        arguments: arguments)
        else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the T10 Whites/Blacks kernel could not be applied")
        }
        return output
    }
}
