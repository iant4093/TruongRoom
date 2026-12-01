import CoreImage
import Foundation
import os
import PhotoDomain

/// ADR-140 packet P3c: the forward map of the scene stage (plan §3.1). The scene stage runs before the geometry node, on the
/// source frame S, but VG-1's weight is defined on the output frame O. So each stage pixel is mapped S → O by the inverse of
/// the geometry node's whole map: crop, straighten and the perspective's Rotate, the dihedral element, the perspective
/// homography (steps 1–4, ``GeometryPlan/projective`` or ``GeometryPlan/affine``) **and the lens distortion** (step 5).
///
/// **Lens distortion (orchestrator ruling on A-U8, 2026-11-15; deviation from PLAN §5.2 and DESIGN §2.4, which ignored it).**
/// Lightroom's post-crop vignette follows the corrected output frame. Ignoring the distortion moved w by 0.012–0.074 on the
/// lens fixtures, so the map now undistorts first: a displacement grid Δ(p) = G₁₋₄(O(p)) − p over S (``DisplacementGrid``,
/// about 129 points on the long edge, each from the exact `GeometryPlan.outputPoint(source:)`, a Newton inversion) is read
/// bilinearly, and the projective map of steps 1–4 is applied to p + Δ(p). The field is smooth, so the residual against the
/// exact map is a small fraction of a pixel (measured in `ADR140ForwardMapTests`). Without a lens geometry there is no grid.
/// The grid depends on the lens map and the source size only (not on the crop or the perspective), so it is cached per lens.
///
/// For precision the source position is carried relative to the source centre c (no large constant cancels in float32):
/// `p − c = A · (x, y, 1)` for a Core Image destination coordinate (origin bottom-left, the image's extent), then
/// `(U, V, W) = N · (p − c + Δ, 1)`, `u_O = U/W`, `v_O = V/W`, with `u_O = 2 q_x / W_O − 1` on the full-resolution output frame
/// (DESIGN §5.2: a pixel centre is m + 0.5).
public struct SceneForwardMap: Sendable, Hashable {
    /// Destination coordinate → source position relative to the centre (two affine rows).
    public let toSource: [[Double]]
    /// Source position relative to the centre → homogeneous (u_O, v_O).
    public let toOutput: ProjectiveMatrix
    /// The full-resolution source frame S and output frame O (the vignette's W × H).
    public let sourceWidth: Int
    public let sourceHeight: Int
    public let outputWidth: Int
    public let outputHeight: Int
    /// The undistortion displacement over S; nil without a lens geometry.
    public let displacement: DisplacementGrid?

    /// The map for a stage image of `extent` whose pixel space `frame` describes (a frame before the geometry node: the
    /// whole source at the image's scale, or a full-resolution region), for these crop, perspective and lens values.
    public init?(crop: CropValues, perspective: PerspectiveValues, lens: LensCorrectionValues = .identity, frame: EffectsFrame, extent: CGRect) {
        let plan = GeometryPlan(crop: crop, perspective: perspective, lens: lens, sourceWidth: frame.sourceWidth, sourceHeight: frame.sourceHeight)
        let outputToSource = plan.projective ?? plan.affine.matrix
        guard let sourceToOutput = outputToSource.inverse, plan.outputWidth > 0, plan.outputHeight > 0 else { return nil }
        let cx = Double(frame.sourceWidth) / 2, cy = Double(frame.sourceHeight) / 2
        // Destination (x, y up) → image pixel (top-down) → surface pixel (the region's origin) → full-resolution S − c.
        let sx = Double(frame.sourceWidth) / Double(frame.outputWidth), sy = Double(frame.sourceHeight) / Double(frame.outputHeight)
        toSource = [[sx, 0, sx * (Double(frame.originX) - Double(extent.minX)) - cx],
                    [0, -sy, sy * (Double(frame.originY) + Double(extent.maxY)) - cy]]
        let normalize = ProjectiveMatrix([2 / Double(plan.outputWidth), 0, -1, 0, 2 / Double(plan.outputHeight), -1, 0, 0, 1])
        toOutput = normalize.multiplied(by: sourceToOutput).multiplied(by: .translation(cx, cy))
        sourceWidth = frame.sourceWidth
        sourceHeight = frame.sourceHeight
        outputWidth = plan.outputWidth
        outputHeight = plan.outputHeight
        displacement = plan.hooks.hasLens ? DisplacementGrid.cached(hooks: plan.hooks, sourceWidth: plan.sourceWidth, sourceHeight: plan.sourceHeight) : nil
    }

    /// The full-resolution source position of a destination coordinate (no undistortion).
    public func sourcePoint(x: Double, y: Double) -> GeometryPoint {
        GeometryPoint(x: toSource[0][0] * x + toSource[0][1] * y + toSource[0][2] + Double(sourceWidth) / 2,
                      y: toSource[1][0] * x + toSource[1][1] * y + toSource[1][2] + Double(sourceHeight) / 2)
    }

    /// (u_O, v_O) of a destination coordinate, as the kernel computes it (in Float64); points behind the camera of a
    /// homography (W ≤ 0) are taken to the frame's corner (w = 1 there, as any point outside O).
    public func normalized(x: Double, y: Double) -> (u: Double, v: Double) {
        var px = toSource[0][0] * x + toSource[0][1] * y + toSource[0][2]
        var py = toSource[1][0] * x + toSource[1][1] * y + toSource[1][2]
        if let displacement {
            let d = displacement.value(x: px + Double(sourceWidth) / 2, y: py + Double(sourceHeight) / 2)
            px += d.x
            py += d.y
        }
        let h = toOutput.homogeneous(GeometryPoint(x: px, y: py))
        guard h.w > 1e-12 else { return (1, 1) }
        return (h.x / h.w, h.y / h.w)
    }

    /// The kernel's Float32 uniforms: the two source rows, the three output rows, the grid's scale and offset
    /// ((n_x − 1)/W_S, (n_y − 1)/H_S, c_x (n_x − 1)/W_S, c_y (n_y − 1)/H_S) and its size (n_x − 1, n_y − 1, on, 0).
    var rows: (source: [[Float]], output: [[Float]], gridScale: [Float], gridSize: [Float]) {
        let source = toSource.map { [Float($0[0]), Float($0[1]), Float($0[2]), 0] }
        let output = (0..<3).map { r in [Float(toOutput[r, 0]), Float(toOutput[r, 1]), Float(toOutput[r, 2]), 0] }
        guard let displacement else { return (source, output, [0, 0, 0, 0], [1, 1, 0, 0]) }
        let gx = Double(displacement.columns - 1) / Double(sourceWidth), gy = Double(displacement.rows - 1) / Double(sourceHeight)
        return (source, output, [Float(gx), Float(gy), Float(gx * Double(sourceWidth) / 2), Float(gy * Double(sourceHeight) / 2)],
                [Float(displacement.columns - 1), Float(displacement.rows - 1), 1, 0])
    }
}

/// The undistortion displacement Δ(p) over the full-resolution source frame S on a regular grid (corners included):
/// Δ = D⁻¹(p) − p, where D is the geometry node's lens distortion of step 5 (`GeometryLensHooks.distorted`, the green
/// channel's position) and D⁻¹ its Newton inversion (`GeometryForwardMap.invert`). Applying steps 1–4 backwards to p + Δ
/// is then the node's whole inverse map. A grid point that cannot be inverted takes its nearest valid neighbour's value.
/// It depends on the lens map and the source size only, so it is built once per lens (``cached(hooks:sourceWidth:sourceHeight:)``).
public struct DisplacementGrid: Sendable, Hashable {
    public let columns: Int
    public let rows: Int
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// Row-major (row 0 at the top of S), (Δx, Δy) per point.
    public let dx: [Double]
    public let dy: [Double]

    /// Grid points along the long edge (orchestrator ruling on A-U8, 2026-11-15: 257, cached per lens).
    public static let longEdgePoints = 257
    /// The most lens maps kept (a reconstructible cache of a few hundred kilobytes each).
    static let cacheCapacity = 8

    struct Key: Hashable {
        let hooks: GeometryLensHooks
        let width: Int
        let height: Int
    }

    // An os lock (the module's allowed imports, Scripts/verify-dependencies.sh), not Synchronization's Mutex.
    static let cache = OSAllocatedUnfairLock<[Key: DisplacementGrid]>(initialState: [:])

    /// The grid of this lens map on a `sourceWidth × sourceHeight` source, from the cache or built now.
    public static func cached(hooks: GeometryLensHooks, sourceWidth: Int, sourceHeight: Int) -> DisplacementGrid {
        let key = Key(hooks: hooks, width: sourceWidth, height: sourceHeight)
        if let grid = cache.withLock({ $0[key] }) { return grid }
        let grid = DisplacementGrid(hooks: hooks, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        cache.withLock { table in
            if table.count >= cacheCapacity { table.removeAll() }
            table[key] = grid
        }
        return grid
    }

    init(hooks: GeometryLensHooks, sourceWidth: Int, sourceHeight: Int) {
        let long = max(sourceWidth, sourceHeight)
        let columns = max(2, Int((Double(Self.longEdgePoints - 1) * Double(sourceWidth) / Double(long)).rounded()) + 1)
        let rows = max(2, Int((Double(Self.longEdgePoints - 1) * Double(sourceHeight) / Double(long)).rounded()) + 1)
        self.columns = columns
        self.rows = rows
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        var gridX = [Double?](repeating: nil, count: columns * rows), gridY = [Double?](repeating: nil, count: columns * rows)
        for j in 0..<rows {
            for i in 0..<columns {
                let p = GeometryPoint(x: Double(i) * Double(sourceWidth) / Double(columns - 1), y: Double(j) * Double(sourceHeight) / Double(rows - 1))
                guard let undistorted = GeometryForwardMap.invert(target: p, start: p, map: { hooks.distorted($0) })?.point else { continue }
                gridX[j * columns + i] = undistorted.x - p.x
                gridY[j * columns + i] = undistorted.y - p.y
            }
        }
        dx = Self.filled(gridX, columns: columns)
        dy = Self.filled(gridY, columns: columns)
    }

    /// Points that could not be inverted take the nearest valid point's value (none in practice inside S).
    static func filled(_ values: [Double?], columns: Int) -> [Double] {
        let valid = values.indices.filter { values[$0] != nil }
        return values.enumerated().map { index, value in
            if let value { return value }
            let i = index % columns, j = index / columns
            guard let nearest = valid.min(by: { abs($0 % columns - i) + abs($0 / columns - j) < abs($1 % columns - i) + abs($1 / columns - j) })
            else { return 0 }
            return values[nearest] ?? 0
        }
    }

    /// Bilinear Δ at a full-resolution source position (clamped to the grid).
    public func value(x: Double, y: Double) -> (x: Double, y: Double) {
        let gx = min(max(x * Double(columns - 1) / Double(sourceWidth), 0), Double(columns - 1))
        let gy = min(max(y * Double(rows - 1) / Double(sourceHeight), 0), Double(rows - 1))
        let i = min(Int(gx.rounded(.down)), columns - 2), j = min(Int(gy.rounded(.down)), rows - 2)
        let fx = gx - Double(i), fy = gy - Double(j)
        func at(_ values: [Double]) -> Double {
            let a = values[j * columns + i], b = values[j * columns + i + 1]
            let c = values[(j + 1) * columns + i], d = values[(j + 1) * columns + i + 1]
            return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
        }
        return (at(dx), at(dy))
    }

    /// The kernel texture: `columns × rows` texels (Δx hi, Δx lo, Δy hi, Δy lo), hi rounded to half precision and lo the
    /// Float32 rest. Grid row j is stored at bitmap row `rows − 1 − j`, so the kernel fetches it at Core Image y = j + 0.5.
    var texels: [Float] {
        var out = [Float](repeating: 0, count: columns * rows * 4)
        for j in 0..<rows {
            for i in 0..<columns {
                let source = j * columns + i, target = ((rows - 1 - j) * columns + i) * 4
                let x = Float(dx[source]), y = Float(dy[source])
                let xh = Float(Float16(x)), yh = Float(Float16(y))
                out[target] = xh
                out[target + 1] = x - xh
                out[target + 2] = yh
                out[target + 3] = y - yh
            }
        }
        return out
    }
}
