import CoreImage
import Foundation
import PhotoDomain

/// S16b: the geometry node's hook 4 (the perspective homography) on the GPU side. The homography
/// is composed into the **one** inverse-mapped resample (S16 brief section 2 step 4, section 7):
/// there is no second resample. PhotoDomain's ``GeometryPlan`` folds steps 1–4 into one projective
/// matrix `G` (output pixels → homogeneous surface pixels); this file turns `G` into the float32
/// uniforms of `trGeometryResample` and the kernel's region of interest.
///
/// **Precision (the S16 anchor scheme, extended).** For an anchor output pixel `a` the CPU
/// evaluates, in Float64, `(X_a, Y_a, w_a) = G·(a, 1)` and `p_a = (X_a, Y_a) / w_a`, split into an
/// integer texel and a fraction exactly as S16 does. For `δ = q − a`,
///
///     p(q) − p_a = (M′ · δ) / (1 + h · δ),
///     M′ row i = (G[i][0..1] − p_a[i] · G[2][0..1]) / w_a,   h = G[2][0..1] / w_a,
///
/// so float32 only carries the short offset δ, `1 + h·δ` stays near 1, and the result is added
/// to the fraction: the same magnitudes as the affine path. With `h = 0` this is S16's affine map,
/// but the kernel keeps S16's own statements for that case (`persp.w = 0`), so a recipe without a
/// homography renders exactly as before.
///
/// **Fill.** The homogeneous `w` at `q` is `w_a · (1 + h·δ)`; where it is `≤ 1e-6` (behind the
/// camera), or the position is farther than 10⁷ texels from the anchor's, the kernel writes
/// `(0, 0, 0, 0)`: coverage 0, never a NaN. The CPU reference (``GeometryReference``) writes the
/// same fill with its own Float64 test on `w` and the absolute position; where the two tests
/// differ (positions near 10⁷ texels) the coverage is 0 for both, and RGB under coverage 0 is never
/// read (G-7).
///
/// **Coverage.** The four edge functions `X`, `W·w − X`, `Y`, `H·w − Y` are affine in `q`; in the
/// kernel's normalized form they are `den · p_x`, `den · (W − p_x)`, … with `den = 1 + h·δ`, and
/// their gradient lengths (constants of the render, ``GeometryKernelUniforms/edges``) turn them
/// into exact distances in output pixels to the preimage of each source edge.
extension GeometryKernelUniforms {
    /// The anchor's `w` below which another anchor is chosen (precision, not correctness).
    static let anchorMinimumW = 1e-3

    /// The uniforms of a render whose steps 1–4 are the projective matrix `matrix` (output
    /// pixels → homogeneous surface pixels; ``GeometryPlan/projective(surfaceWidth:surfaceHeight:)``).
    /// `anchor` is the requested anchor (a tile or view center). If the output there is behind
    /// or near the camera's horizon, the output pixel with the largest `w` on a 17 × 17 grid is
    /// used instead; if none is in front, the whole output is fill (`extra.w = 1`).
    public init(
        projective matrix: ProjectiveMatrix, anchor requested: GeometryPoint, outputWidth: Int, outputHeight: Int, surfaceWidth: Int,
        surfaceHeight: Int, imageOriginX: Int, imageOriginY: Int, imageHeight: Int, opaque: Bool
    ) {
        var anchor = GeometryPoint(x: requested.x.rounded(), y: requested.y.rounded())
        var front = matrix.homogeneous(anchor).w
        if !(front > Self.anchorMinimumW) {
            for j in 0...16 {
                for i in 0...16 {
                    let candidate = GeometryPoint(x: (Double(outputWidth) * Double(i) / 16).rounded(), y: (Double(outputHeight) * Double(j) / 16).rounded())
                    let w = matrix.homogeneous(candidate).w
                    if w > front || !front.isFinite { (anchor, front) = (candidate, w) }
                }
            }
        }
        let allFill = !(front > PerspectiveModel.behindCameraW)
        let v = matrix.homogeneous(anchor)
        let wa = allFill ? 1 : v.w
        let px = allFill ? 0.5 : v.x / wa, py = allFill ? 0.5 : v.y / wa
        let u = px - 0.5, vv = py - 0.5
        let baseX = u.rounded(.down), baseY = vv.rounded(.down)
        let m00 = (matrix[0, 0] - px * matrix[2, 0]) / wa, m01 = (matrix[0, 1] - px * matrix[2, 1]) / wa
        let m10 = (matrix[1, 0] - py * matrix[2, 0]) / wa, m11 = (matrix[1, 1] - py * matrix[2, 1]) / wa
        let sw = Double(surfaceWidth), sh = Double(surfaceHeight)
        func length(_ a: Double, _ b: Double) -> Float { Float(max((a * a + b * b).squareRoot() / wa, 1e-12)) }
        // Double-float uniforms (batch B1-C, G-5 review): each element as its float32 rounding plus
        // the remainder, so the kernel's M′ · δ and 1 + h · δ keep about 48 bits (see the kernel).
        func high(_ value: Double) -> Float { Float(value) }
        func low(_ value: Double) -> Float { Float(value - Double(Float(value))) }
        let hx = matrix[2, 0] / wa, hy = matrix[2, 1] / wa
        self.init(
            m: [high(m00), high(m01), high(m10), high(m11)],
            anchor: [Float(anchor.x), Float(anchor.y), Float(baseX), Float(baseY)],
            frac: [Float(u - baseX), Float(vv - baseY), Float(outputHeight), opaque ? 1 : 0],
            bounds: [Float(sw), Float(sh), Float(imageOriginX), Float(imageOriginY)],
            extra: [Float(imageHeight), 1, 1, allFill ? 1 : 0],
            persp: [high(hx), high(hy), Float(wa), 1],
            edges: [
                length(matrix[0, 0], matrix[0, 1]),
                length(sw * matrix[2, 0] - matrix[0, 0], sw * matrix[2, 1] - matrix[0, 1]),
                length(matrix[1, 0], matrix[1, 1]),
                length(sh * matrix[2, 0] - matrix[1, 0], sh * matrix[2, 1] - matrix[1, 1]),
            ],
            mlo: [low(m00), low(m01), low(m10), low(m11)],
            hlo: [low(hx), low(hy), 0, 0]
        )
    }

    /// What the kernel computes for an output pixel center under a homography, in float32,
    /// statement for statement: nil where it writes fill, else the tap, the fraction and the
    /// coverage. Tests bound its distance from the Float64 map (G-5 precision argument, S16b).
    public func projectiveKernelSample(outputX: Float, outputY: Float) -> (tapX: Float, tapY: Float, fx: Float, fy: Float, alpha: Float)? {
        guard persp[3] > 0.5, extra[3] < 0.5 else { return nil }
        let dx = outputX - anchor[0], dy = outputY - anchor[1]
        // Double-float, statement for statement as trGeometryResample (fused multiply-adds included).
        let d = Self.dotDF(persp[0], hlo[0], persp[1], hlo[1], dx, dy)
        let one = Self.twoSum(1, d.hi)
        let den = one.hi, denLow = one.lo + d.lo
        guard persp[2] * den > 1e-6 else { return nil }
        let nx = Self.dotDF(m[0], mlo[0], m[1], mlo[1], dx, dy), ny = Self.dotDF(m[2], mlo[2], m[3], mlo[3], dx, dy)
        let qx = nx.hi / den, qy = ny.hi / den
        guard abs(qx) <= 1e7, abs(qy) <= 1e7 else { return nil }
        // The quotient's correction: the exact remainder of hi / den (one fused operation), the low parts.
        let cx = (nx.hi.addingProduct(-qx, den) + nx.lo).addingProduct(-qx, denLow) / den
        let cy = (ny.hi.addingProduct(-qy, den) + ny.lo).addingProduct(-qy, denLow) / den
        let qcx = qx.rounded(.down), qcy = qy.rounded(.down)
        let restX = ((qx - qcx) + cx) + frac[0], restY = ((qy - qcy) + cy) + frac[1]
        let restCellX = restX.rounded(.down), restCellY = restY.rounded(.down)
        let tapX = anchor[2] + (qcx + restCellX), tapY = anchor[3] + (qcy + restCellY)
        let fx = restX - restCellX, fy = restY - restCellY
        var alpha: Float = 1
        if frac[3] < 0.5 {
            let px = tapX + fx + 0.5, py = tapY + fy + 0.5
            let left = den * px / edges[0], right = den * (bounds[0] - px) / edges[1]
            let top = den * py / edges[2], bottom = den * (bounds[1] - py) / edges[3]
            alpha = min(max(0.5 + min(min(left, right), min(top, bottom)), 0), 1)
        }
        return (tapX, tapY, fx, fy, alpha)
    }

    /// `a · b` as an unevaluated sum (hi, lo), exact: the product and its fused remainder.
    @inline(__always) static func twoProduct(_ a: Float, _ b: Float) -> (hi: Float, lo: Float) {
        let p = a * b
        return (p, (-p).addingProduct(a, b))
    }

    /// `a + b` as an unevaluated sum (hi, lo), exact (Knuth's two-sum; no reassociation).
    @inline(__always) static func twoSum(_ a: Float, _ b: Float) -> (hi: Float, lo: Float) {
        let s = a + b
        let bb = s - a
        return (s, (a - (s - bb)) + (b - bb))
    }

    /// `(ah + al) · x + (bh + bl) · y` for exact `x`, `y`, as (hi, lo) with about 48 bits.
    @inline(__always) static func dotDF(_ ah: Float, _ al: Float, _ bh: Float, _ bl: Float, _ x: Float, _ y: Float) -> (hi: Float, lo: Float) {
        let p = twoProduct(ah, x), q = twoProduct(bh, y)
        let s = twoSum(p.hi, q.hi)
        return (s.hi, ((s.lo + p.lo) + q.lo) + (al * x).addingProduct(bl, y))
    }
}

extension DevelopGraph {
    /// The input region the taps of an output rectangle read under a projective map: the
    /// mapped corners' bounding box (a convex quadrilateral's, where every corner is in front of
    /// the camera), two taps and one more texel on each side, clamped to the source; the whole
    /// image when a corner is behind the camera or beyond the far limit (its image is unbounded).
    static func projectiveROI(matrix: ProjectiveMatrix, outputHeight: Int, surface: GeometrySurface) -> CIKernelROICallback {
        let height = Double(outputHeight)
        let surfaceWidth = Double(surface.surfaceWidth), surfaceHeight = Double(surface.surfaceHeight)
        let originX = Double(surface.originX), originY = Double(surface.originY), imageHeight = Double(surface.imageHeight)
        let imageWidth = Double(surface.imageWidth)
        return { _, rect in
            let top = height - Double(rect.maxY), bottom = height - Double(rect.minY)
            var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
            for (x, y) in [(Double(rect.minX), top), (Double(rect.maxX), top), (Double(rect.minX), bottom), (Double(rect.maxX), bottom)] {
                guard let source = GeometryPlan.projectiveSource(output: GeometryPoint(x: x, y: y), matrix: matrix) else {
                    return CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
                }
                minX = min(minX, source.x); maxX = max(maxX, source.x)
                minY = min(minY, source.y); maxY = max(maxY, source.y)
            }
            let left = min(max((minX - 0.5).rounded(.down) - 2, 0), surfaceWidth - 1)
            let right = min(max((maxX - 0.5).rounded(.down) + 3, 0), surfaceWidth - 1)
            let upper = min(max((minY - 0.5).rounded(.down) - 2, 0), surfaceHeight - 1)
            let lower = min(max((maxY - 0.5).rounded(.down) + 3, 0), surfaceHeight - 1)
            return CGRect(x: left - originX, y: imageHeight - (lower - originY) - 1, width: right - left + 1, height: lower - upper + 1)
        }
    }
}
