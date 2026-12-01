import CoreImage
import Foundation
import PhotoDomain

/// S17b: hook 5 of the geometry node on the GPU side — lens distortion (profile and manual) and
/// lateral chromatic aberration inside the **one** inverse-mapped resample (S16 brief section 2
/// step 5; S17 brief section 4). PhotoDomain's ``LensOpticalMap`` is the Float64 definition on the
/// full-resolution source S; this file turns it into the float32 uniforms of `trGeometryResample`
/// and the kernel's region of interest.
///
/// **Precision (the S16 anchor scheme, extended; lens-df follow-up of batch B1-H).** The kernel keeps
/// B1-C's sample position, the split `(cell, f)` from the anchor's integer texel (an exact integer and a
/// fraction in [0, 1)), on both the affine and the projective branch, and never collapses it to one
/// float32. The lens maps need positions relative to the optical centre `C` and the image centre `M`; the
/// CPU folds the anchor's texel into them in Float64 (`A = base + 0.5 − C`, `Am = base + 0.5 − M`) and
/// splits each into a float32 high part and its remainder, so the kernel forms `q0 = A + cell + f` and
/// `dm = Am + cell + f` as double-float pairs (hi, lo) exactly. Every lens quantity after that is
/// double-float as well (two-product and two-sum with `fma`, a Newton-corrected root for `r`): a strong
/// lens moves a corner some 240 px (the 17-40 at 40 mm on an R7 frame) and 627 px (manual +100), so plain
/// float32 (relative 6e-8) could not reach the line. Only the **displacements** are formed, in
/// cancellation-free form — for a polynomial `n′ = s (n f(r) + 2 (t·n) n + r² t)` on `n = q ⊙ N`
///
///     (n′ − n) / N = q (k0 + k1 r + k2 r² + k3 r³ + k4 r⁴ + k6 r⁶ + 2 (t′·n)) + r² t′ ⊘ N,
///     k0 = s c0 − 1 (Float64 on the CPU), kᵢ = s cᵢ, t′ = s t,
///
/// times the amount — and added to `(cell, f)` as B1-C adds its remainder: the integer part of the
/// displacement's high word is exact, and only two additions below 3 round. The sample positions of every
/// channel are within about 2e-7 px of the Float64 map, B1-C's precision (the G-5 line is 1e-6 px;
/// before this follow-up the merged hook formed `u = cell + f` and `q_G − q0` in float32: up to 1.3e-3 px).
/// Without a lens map (`mode` 0) the kernel runs S16/S16b/B1-C's statements unchanged.
///
/// Uniforms (`GeometryKernelUniforms.lens`, ten float4 high parts, then `lensLow`, nine float4):
///
///     lensA = (A.x, A.y, Am.x, Am.y) hi                      surface px
///     lensN = (N.x, N.y, 0, mode) hi  N = normalization scale / surface scale; mode = manual 1 + distortion 2
///                                     + lateral CA 4 + automatic CA 8 (4 and 8 never together: one source, S17c)
///     lensC = (1/sx, 1/sy, σ_d, σ_t) hi                      surface → full-resolution scale; the two amounts
///     D0, D1 = (k0, k1, k2, k3), (k4, k6, t′x, t′y) hi       the distortion polynomial in displacement form
///     R0, R1, B0, B1                                         the red and blue polynomials (their scale folded in)
///     S     = (1/N.x hi, lo, 1/N.y hi, lo)
///     lensAL = (A, Am) lo;  lensNL = (N.x, N.y, σ_d, σ_t) lo;  lensK = (Kx hi, lo, Ky hi, lo), Kx = K / sx²
///     (manual: displacement dm (Kx dm.x² + Ky dm.y²));  DL0, DL1, RL0, RL1, BL0, BL1 the low parts
///
/// **S17c (mode 8, OP-CA-AUTO-1):** the photo's estimate about the image centre M instead of the
/// profile polynomials, which are then unused, so their slots carry it:
///
///     R0 = (c1R, c3R, c1B, c3B)      R1 = (Hx, Hy, tR.x, tR.y), Hx = 1 / (h² sx²)  (h: the full-resolution half-diagonal)
///     B0 = (tB.x, tB.y, 0, 0)        t = (tx sx, ty sy): v2's translations in surface px (0 for a v1 estimate)
///
/// `e = dm + D_G` (surface px from M), `ρ² = Hx e.x² + Hy e.y²`, and the red and blue displacements are
/// `D_G + e (c1 + c3 ρ²)`; with a translation (ADR-131, OP-CA-AUTO-1 v2) `D_G + (e (c1 + c3 ρ²) + t)`. A
/// model without a translation runs exactly the v1 statements, so v1 renders are unchanged bit for bit.
extension GeometryKernelUniforms {
    /// These uniforms with hook 5 for `plan`'s lens map on a surface of `surfaceWidth × surfaceHeight`
    /// (the whole source at that scale). The coverage of a lens render uses the edge scales of the
    /// plan (``GeometryPlan/lensEdgeScales(surfaceWidth:surfaceHeight:)``) in `extra.y`, `extra.z`.
    public func withLens(plan: GeometryPlan, surfaceWidth: Int, surfaceHeight: Int) -> GeometryKernelUniforms {
        guard let map = plan.hooks.lens else { return self }
        let sx = Double(surfaceWidth) / Double(plan.sourceWidth), sy = Double(surfaceHeight) / Double(plan.sourceHeight)
        let baseX = Double(anchor[2]) + 0.5, baseY = Double(anchor[3]) + 0.5
        let norm = map.geometryNormalization
        let center = norm?.center ?? map.imageCenter
        var mode: Float = 0
        if map.manualK != 0 { mode += 1 }
        if map.distortion != nil { mode += 2 }
        if map.red != nil { mode += 4 }
        // S17c: the estimate (never with a profile TCA: LensOpticalMap holds exactly one source).
        if map.autoCA != nil { mode += 8 }
        // A polynomial in displacement form (see the type's comment): the scale folded in, c0 − 1 in Float64.
        func displacementForm(_ p: LensPolynomial?) -> [Double] {
            guard let p else { return [Double](repeating: 0, count: 8) }
            return [p.scale * p.c0 - 1, p.scale * p.c1, p.scale * p.c2, p.scale * p.c3, p.scale * p.c4, p.scale * p.c6, p.scale * p.tx, p.scale * p.ty]
        }
        let polynomials: [Double]
        if let auto = map.autoCA {
            let h2 = auto.inverseHalfDiagonalSquared
            polynomials = displacementForm(map.distortion)
                + [auto.c1R, auto.c3R, auto.c1B, auto.c3B, h2 / (sx * sx), h2 / (sy * sy), auto.txR * sx, auto.tyR * sy]
                + [auto.txB * sx, auto.tyB * sy, 0, 0, 0, 0, 0, 0]
        } else {
            polynomials = displacementForm(map.distortion) + displacementForm(map.red) + displacementForm(map.blue)
        }
        let nX = (norm?.scaleX ?? 1) / sx, nY = (norm?.scaleY ?? 1) / sy
        let positions = [baseX - center.x * sx, baseY - center.y * sy, baseX - map.imageCenter.x * sx, baseY - map.imageCenter.y * sy]
        let kx = map.manualK / (sx * sx), ky = map.manualK / (sy * sy)
        func high(_ value: Double) -> Float { Float(value) }
        func low(_ value: Double) -> Float { Float(value - Double(Float(value))) }
        var copy = self
        copy.lens = positions.map(high) + [high(nX), high(nY), 0, mode] + [Float(1 / sx), Float(1 / sy), high(map.distortionStrength), high(map.tcaStrength)]
            + polynomials.map(high) + [high(1 / nX), low(1 / nX), high(1 / nY), low(1 / nY)]
        copy.lensLow = positions.map(low) + [low(nX), low(nY), low(map.distortionStrength), low(map.tcaStrength)]
            + [high(kx), low(kx), high(ky), low(ky)] + polynomials.map(low)
        let scales = plan.lensEdgeScales(surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight)
        copy.lensEdgeScales = [Float(scales.x), Float(scales.y)]
        return copy
    }

    static func vectors(_ values: [Float]) -> [CIVector] {
        stride(from: 0, to: values.count, by: 4).map { (i: Int) -> CIVector in
            CIVector(x: CGFloat(values[i]), y: CGFloat(values[i + 1]), z: CGFloat(values[i + 2]), w: CGFloat(values[i + 3]))
        }
    }

    /// Hook 5's ten high-part vectors in the kernel's argument order.
    var lensVectors: [CIVector] { Self.vectors(lens) }

    /// Hook 5's nine low-part vectors (`lensAL` … `lensBL1`), after ``lensVectors``.
    var lensLowVectors: [CIVector] { Self.vectors(lensLow) }

    /// `extra` with the lens edge scales when a lens map is active (S16/S16b's `extra` otherwise).
    var effectiveExtra: [Float] {
        guard lens[7] > 0.5, lensEdgeScales.count == 2 else { return extra }
        return [extra[0], lensEdgeScales[0], lensEdgeScales[1], extra[3]]
    }

    // MARK: The kernel's statements (float32 model)

    /// A double-float number (hi, lo): the unevaluated sum of two float32 values.
    typealias DF = (hi: Float, lo: Float)
    /// A double-float 2-vector, the kernel's `float4` (x hi, x lo, y hi, y lo).
    typealias DF2 = (x: DF, y: DF)

    /// `trQuickTwoSum`: `a + b` exactly as (hi, lo) when |a| ≥ |b| (or a = 0).
    @inline(__always) static func quickTwoSum(_ a: Float, _ b: Float) -> DF {
        let s = a + b
        return (s, b - (s - a))
    }

    @inline(__always) static func dfAdd(_ a: DF, _ b: DF) -> DF {
        let s = twoSum(a.hi, b.hi)
        return quickTwoSum(s.hi, s.lo + (a.lo + b.lo))
    }

    @inline(__always) static func dfAdd(_ a: DF, _ b: Float) -> DF {
        let s = twoSum(a.hi, b)
        return quickTwoSum(s.hi, s.lo + a.lo)
    }

    /// `trDFMul`: `fma(a.x, b.y, a.y * b.x)` is `(a.lo * b.hi).addingProduct(a.hi, b.lo)`.
    @inline(__always) static func dfMul(_ a: DF, _ b: DF) -> DF {
        let p = twoProduct(a.hi, b.hi)
        return quickTwoSum(p.hi, p.lo + (a.lo * b.hi).addingProduct(a.hi, b.lo))
    }

    @inline(__always) static func dfSqrt(_ a: DF) -> DF {
        if a.hi <= 0 { return (0, 0) }
        let s = a.hi.squareRoot()
        let p = twoProduct(s, s)
        return quickTwoSum(s, (((a.hi - p.hi) - p.lo) + a.lo) / (2 * s))
    }

    @inline(__always) static func dfAdd2(_ a: DF2, _ b: DF2) -> DF2 { (dfAdd(a.x, b.x), dfAdd(a.y, b.y)) }

    @inline(__always) static func dfMul2(_ a: DF2, _ b: DF) -> DF2 { (dfMul(a.x, b), dfMul(a.y, b)) }

    /// `trLensDisplacement`: σ (q g(n) + r² t′ ⊘ N) of the polynomial whose high parts start at `lens[hi]`
    /// and low parts at `lensLow[lo]`.
    func lensDisplacement(q: DF2, n: DF2, hi: Int, lo: Int, sigma: DF) -> DF2 {
        func c(_ i: Int) -> DF { (lens[hi + i], lensLow[lo + i]) }
        let invNX: DF = (lens[36], lens[37]), invNY: DF = (lens[38], lens[39])
        let r2 = Self.dfAdd(Self.dfMul(n.x, n.x), Self.dfMul(n.y, n.y))
        let r = Self.dfSqrt(r2)
        var h = Self.dfAdd(c(3), Self.dfMul(r, c(4)))
        h = Self.dfAdd(c(2), Self.dfMul(r, h))
        h = Self.dfAdd(c(1), Self.dfMul(r, h))
        var g = Self.dfAdd(c(0), Self.dfMul(r, h))
        g = Self.dfAdd(g, Self.dfMul(c(5), Self.dfMul(Self.dfMul(r2, r2), r2)))
        let tn = Self.dfAdd(Self.dfMul(c(6), n.x), Self.dfMul(c(7), n.y))
        g = Self.dfAdd(g, (2 * tn.hi, 2 * tn.lo))
        let dx = Self.dfAdd(Self.dfMul(q.x, g), Self.dfMul(r2, Self.dfMul(c(6), invNX)))
        let dy = Self.dfAdd(Self.dfMul(q.y, g), Self.dfMul(r2, Self.dfMul(c(7), invNY)))
        return (Self.dfMul(dx, sigma), Self.dfMul(dy, sigma))
    }

    /// `trShiftSplit`: the split position (cell, f) plus a double-float displacement as a new (cell, f).
    static func shiftSplit(cell: (x: Float, y: Float), f: (x: Float, y: Float), _ d: DF2) -> (cellX: Float, cellY: Float, fx: Float, fy: Float) {
        let hiCellX = d.x.hi.rounded(.down), hiCellY = d.y.hi.rounded(.down)
        let restX = ((d.x.hi - hiCellX) + d.x.lo) + f.x, restY = ((d.y.hi - hiCellY) + d.y.lo) + f.y
        let restCellX = restX.rounded(.down), restCellY = restY.rounded(.down)
        return (cell.x + (hiCellX + restCellX), cell.y + (hiCellY + restCellY), restX - restCellX, restY - restCellY)
    }

    /// Hook 5's mode (`lensN.w`; 0 without a lens map).
    var lensMode: Int { Int((lens[7] + 0.5).rounded(.down)) }

    /// What the `[hook 5]` block of `trGeometryResample` computes for B1-C's split position `(cell, f)` (the
    /// affine or projective part, before hook 5), in float32, statement for statement: the green, red and blue
    /// positions, each as a cell (texel offset from the anchor's base texel) and a fraction in [0, 1).
    public func lensSample(cell: (x: Float, y: Float), f: (x: Float, y: Float))
        -> (green: (cellX: Float, cellY: Float, fx: Float, fy: Float), red: (cellX: Float, cellY: Float, fx: Float, fy: Float),
            blue: (cellX: Float, cellY: Float, fx: Float, fy: Float)) {
        let mode = lensMode
        let unchanged = (cellX: cell.x, cellY: cell.y, fx: f.x, fy: f.y)
        guard mode > 0 else { return (unchanged, unchanged, unchanged) }
        let q0: DF2 = (Self.dfAdd(Self.dfAdd((lens[0], lensLow[0]), cell.x), f.x), Self.dfAdd(Self.dfAdd((lens[1], lensLow[1]), cell.y), f.y))
        let dm: DF2 = (Self.dfAdd(Self.dfAdd((lens[2], lensLow[2]), cell.x), f.x), Self.dfAdd(Self.dfAdd((lens[3], lensLow[3]), cell.y), f.y))
        var dG: DF2 = ((0, 0), (0, 0))
        var q1 = q0
        if mode & 1 != 0 {
            let fm = Self.dfAdd(Self.dfMul((lensLow[8], lensLow[9]), Self.dfMul(dm.x, dm.x)), Self.dfMul((lensLow[10], lensLow[11]), Self.dfMul(dm.y, dm.y)))
            dG = Self.dfMul2(dm, fm)
            q1 = Self.dfAdd2(q0, dG)
        }
        var qg = q1
        if mode & 2 != 0 {
            let n: DF2 = (Self.dfMul(q1.x, (lens[4], lensLow[4])), Self.dfMul(q1.y, (lens[5], lensLow[5])))
            let dd = lensDisplacement(q: q1, n: n, hi: 12, lo: 12, sigma: (lens[10], lensLow[6]))
            dG = Self.dfAdd2(dG, dd)
            qg = Self.dfAdd2(q1, dd)
        }
        var dR = dG, dB = dG
        if mode & 4 != 0 {
            let ng: DF2 = (Self.dfMul(qg.x, (lens[4], lensLow[4])), Self.dfMul(qg.y, (lens[5], lensLow[5])))
            let sigma: DF = (lens[11], lensLow[7])
            dR = Self.dfAdd2(dG, lensDisplacement(q: qg, n: ng, hi: 20, lo: 20, sigma: sigma))
            dB = Self.dfAdd2(dG, lensDisplacement(q: qg, n: ng, hi: 28, lo: 28, sigma: sigma))
        }
        if mode & 8 != 0 {
            // S17c: e = q_G relative to M; ρ² = Hx e.x² + Hy e.y²; displacements e (c1 + c3 ρ²).
            let e = Self.dfAdd2(dm, dG)
            let rho2 = Self.dfAdd(Self.dfMul((lens[24], lensLow[24]), Self.dfMul(e.x, e.x)), Self.dfMul((lens[25], lensLow[25]), Self.dfMul(e.y, e.y)))
            let fr = Self.dfAdd((lens[20], lensLow[20]), Self.dfMul((lens[21], lensLow[21]), rho2))
            let fb = Self.dfAdd((lens[22], lensLow[22]), Self.dfMul((lens[23], lensLow[23]), rho2))
            if lens[26] != 0 || lens[27] != 0 || lens[28] != 0 || lens[29] != 0 {
                // ADR-131 (v2): the channel translations, added to the radial displacement.
                let tR: DF2 = ((lens[26], lensLow[26]), (lens[27], lensLow[27]))
                let tB: DF2 = ((lens[28], lensLow[28]), (lens[29], lensLow[29]))
                dR = Self.dfAdd2(dG, Self.dfAdd2(Self.dfMul2(e, fr), tR))
                dB = Self.dfAdd2(dG, Self.dfAdd2(Self.dfMul2(e, fb), tB))
            } else {
                dR = Self.dfAdd2(dG, Self.dfMul2(e, fr))
                dB = Self.dfAdd2(dG, Self.dfMul2(e, fb))
            }
        }
        return (Self.shiftSplit(cell: cell, f: f, dG), Self.shiftSplit(cell: cell, f: f, dR), Self.shiftSplit(cell: cell, f: f, dB))
    }

    /// The same for a single float offset `u` from the anchor's base texel (split as `floor(u)`, `u − floor(u)`),
    /// the result as float offsets `cell + f` (S17b's form; exact to float32 of the offset, for the 2e-3 px tests).
    public func lensOffsets(u: (x: Float, y: Float)) -> (green: (x: Float, y: Float), red: (x: Float, y: Float), blue: (x: Float, y: Float)) {
        guard lensMode > 0 else { return (u, u, u) }
        let cell = (x: u.x.rounded(.down), y: u.y.rounded(.down))
        let sample = lensSample(cell: cell, f: (u.x - cell.x, u.y - cell.y))
        func offset(_ s: (cellX: Float, cellY: Float, fx: Float, fy: Float)) -> (x: Float, y: Float) { (s.cellX + s.fx, s.cellY + s.fy) }
        return (offset(sample.green), offset(sample.red), offset(sample.blue))
    }

    /// One channel's tap (the texel at or before the sample) and fraction.
    public typealias KernelTap = (tapX: Float, tapY: Float, fx: Float, fy: Float)

    /// What `trGeometryResample` computes for an output pixel centre, in float32, statement for statement:
    /// nil where it writes fill (behind the camera), else the red, green and blue taps and fractions and the
    /// coverage. Without a lens map every channel has the affine (``kernelSample(outputX:outputY:)``) or
    /// projective (``projectiveKernelSample(outputX:outputY:)``) tap; with one, hook 5 (``lensSample(cell:f:)``)
    /// moves each channel from there and the coverage is the green position's lens rule.
    public func resampleModel(outputX: Float, outputY: Float) -> (red: KernelTap, green: KernelTap, blue: KernelTap, alpha: Float)? {
        let base: KernelTap
        var alpha: Float = 1
        if persp[3] > 0.5 {
            guard let sample = projectiveKernelSample(outputX: outputX, outputY: outputY) else { return nil }
            base = (sample.tapX, sample.tapY, sample.fx, sample.fy)
            alpha = sample.alpha
        } else {
            base = kernelSample(outputX: outputX, outputY: outputY)
            if frac[3] < 0.5 {
                let px = (base.tapX + base.fx) + 0.5, py = (base.tapY + base.fy) + 0.5
                let dx = min(px, bounds[0] - px) / extra[1], dy = min(py, bounds[1] - py) / extra[2]
                alpha = min(max(0.5 + min(dx, dy), 0), 1)
            }
        }
        guard lensMode > 0 else { return (base, base, base, alpha) }
        // The cell is exact: the taps are integers below 2^24.
        let sample = lensSample(cell: (base.tapX - anchor[2], base.tapY - anchor[3]), f: (base.fx, base.fy))
        func tap(_ s: (cellX: Float, cellY: Float, fx: Float, fy: Float)) -> KernelTap { (anchor[2] + s.cellX, anchor[3] + s.cellY, s.fx, s.fy) }
        let green = tap(sample.green)
        alpha = 1
        if frac[3] < 0.5 {
            let px = (green.tapX + green.fx) + 0.5, py = (green.tapY + green.fy) + 0.5
            let edges = effectiveExtra
            let dx = min(px, bounds[0] - px) / edges[1], dy = min(py, bounds[1] - py) / edges[2]
            alpha = min(max(0.5 + min(dx, dy), 0), 1)
        }
        return (tap(sample.red), green, tap(sample.blue), alpha)
    }
}

extension DevelopGraph {
    /// The input region a lens render's output rectangle reads: the green, red and blue source
    /// positions of 33 points per edge of the rectangle (the map is no longer affine), two taps and
    /// one more texel on each side, clamped to the source; the whole image when a point is not
    /// finite (behind the camera under a homography).
    static func lensROI(plan: GeometryPlan, outputHeight: Int, surface: GeometrySurface) -> CIKernelROICallback {
        let height = Double(outputHeight)
        let surfaceWidth = Double(surface.surfaceWidth), surfaceHeight = Double(surface.surfaceHeight)
        let originX = Double(surface.originX), originY = Double(surface.originY), imageHeight = Double(surface.imageHeight)
        let imageWidth = Double(surface.imageWidth)
        let affine = plan.affine(surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight)
        let matrix = plan.projective(surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight)
        let hooks = plan.hooks
        let scaleX = surfaceWidth / Double(plan.sourceWidth), scaleY = surfaceHeight / Double(plan.sourceHeight)
        return { _, rect in
            let top = height - Double(rect.maxY), bottom = height - Double(rect.minY)
            var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
            let samples = 32
            for index in 0...samples {
                let t = Double(index) / Double(samples)
                let x = Double(rect.minX) + (Double(rect.maxX) - Double(rect.minX)) * t
                let y = top + (bottom - top) * t
                for q in [GeometryPoint(x: x, y: top), GeometryPoint(x: x, y: bottom), GeometryPoint(x: Double(rect.minX), y: y),
                          GeometryPoint(x: Double(rect.maxX), y: y)] {
                    let undistorted: GeometryPoint
                    if let matrix {
                        guard let point = GeometryPlan.projectiveSource(output: q, matrix: matrix) else {
                            return CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
                        }
                        undistorted = point
                    } else {
                        undistorted = affine.source(q)
                    }
                    let green = hooks.distorted(undistorted, scaleX: scaleX, scaleY: scaleY)
                    let channels = hooks.channelPoints(green: green, scaleX: scaleX, scaleY: scaleY)
                    for p in [channels.red, channels.green, channels.blue] {
                        guard p.x.isFinite, p.y.isFinite else { return CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight) }
                        minX = min(minX, p.x); maxX = max(maxX, p.x)
                        minY = min(minY, p.y); maxY = max(maxY, p.y)
                    }
                }
            }
            let left = min(max((minX - 0.5).rounded(.down) - 2, 0), surfaceWidth - 1)
            let right = min(max((maxX - 0.5).rounded(.down) + 3, 0), surfaceWidth - 1)
            let upper = min(max((minY - 0.5).rounded(.down) - 2, 0), surfaceHeight - 1)
            let lower = min(max((maxY - 0.5).rounded(.down) + 3, 0), surfaceHeight - 1)
            return CGRect(x: left - originX, y: imageHeight - (lower - originY) - 1, width: right - left + 1, height: lower - upper + 1)
        }
    }
}
