import Foundation

/// A continuous point (pixel units, upper-left origin, y down; pixel `(m, n)` has its center at
/// `(m + 0.5, n + 0.5)`; document 20).
public struct GeometryPoint: Sendable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// The lens hooks of the geometry node (S16 brief section 2, steps 4 and 5). **They are the
/// identity in S16.** S16b fills step 4 (the inverse perspective homography) and S17 fills step 5
/// (profile and manual distortion, then the per-channel lateral-CA scales). They stay exactly
/// here, between the straighten rotation and the sampling, so those slices change this type and
/// its two kernel hook points and nothing else of the chain.
///
/// Both lens models map undistorted → distorted coordinates, the direction the inverse-mapped
/// resample needs, so no inversion happens when rendering; only the forward map (source → output,
/// for overlays and pins) inverts step 5, by Newton iteration (``GeometryForwardMap``).
public struct GeometryLensHooks: Sendable, Hashable {
    /// S16b: the homography of step 4, nil without one (identity, or Rotate alone).
    public let perspective: PerspectiveHomography?
    /// S17b: the lens maps of step 5 (profile and manual distortion, lateral CA), defined on the
    /// full-resolution source S; nil when the lens part of the recipe renders nothing.
    public let lens: LensOpticalMap?

    public init(perspective: PerspectiveHomography? = nil, lens: LensOpticalMap? = nil) {
        self.perspective = perspective
        self.lens = (lens?.isGeometryIdentity ?? true) ? nil : lens
    }

    public static let identity = GeometryLensHooks()

    /// True while every hook is the identity: the map is the affine of steps 1–3.
    public var isIdentity: Bool { perspective == nil && lens == nil }

    /// S17b: step 5 is not the identity.
    public var hasLens: Bool { lens != nil }

    /// Whether the channels are sampled at their own positions (S17b's lateral CA): three 4 × 4
    /// passes instead of one.
    public var splitsChannels: Bool { lens?.splitsChannels ?? false }

    /// Step 4 (S16b): `p_u = c + H⁻¹(p_S′ − c)` (``PerspectiveHomography``). Behind the camera
    /// (or beyond the far limit) the point is not finite: such an output pixel is fill.
    public func inversePerspective(_ point: GeometryPoint) -> GeometryPoint {
        guard let perspective else { return point }
        return perspective.sourcePoint(corrected: point) ?? GeometryPoint(x: .nan, y: .nan)
    }

    /// Step 5a (S17b): `x_G = Dist_profile(Dist_manual(p_u))` on full-resolution S pixels.
    public func distorted(_ point: GeometryPoint) -> GeometryPoint {
        guard let lens, point.x.isFinite, point.y.isFinite else { return point }
        return lens.distorted(point)
    }

    /// Step 5a on a surface that holds the whole source at another scale: the point in surface
    /// pixels is taken to S, mapped, and brought back (`scaleX = surfaceWidth / W`).
    public func distorted(_ point: GeometryPoint, scaleX: Double, scaleY: Double) -> GeometryPoint {
        guard lens != nil else { return point }
        if scaleX == 1, scaleY == 1 { return distorted(point) }
        let mapped = distorted(GeometryPoint(x: point.x / scaleX, y: point.y / scaleY))
        return GeometryPoint(x: mapped.x * scaleX, y: mapped.y * scaleY)
    }

    /// Step 5b (S17b): the red and blue sample positions for the green position (TCA, radial about
    /// the optical centre). Identity without lateral CA.
    public func channelPoints(green: GeometryPoint) -> (red: GeometryPoint, green: GeometryPoint, blue: GeometryPoint) {
        guard let lens, green.x.isFinite, green.y.isFinite else { return (green, green, green) }
        return lens.channelPoints(green: green)
    }

    /// Step 5b on a scaled surface (see ``distorted(_:scaleX:scaleY:)``).
    public func channelPoints(green: GeometryPoint, scaleX: Double, scaleY: Double) -> (red: GeometryPoint, green: GeometryPoint, blue: GeometryPoint) {
        guard lens != nil else { return (green, green, green) }
        if scaleX == 1, scaleY == 1 { return channelPoints(green: green) }
        let points = channelPoints(green: GeometryPoint(x: green.x / scaleX, y: green.y / scaleY))
        func back(_ p: GeometryPoint) -> GeometryPoint { GeometryPoint(x: p.x * scaleX, y: p.y * scaleY) }
        return (back(points.red), green, back(points.blue))
    }
}

/// The affine part of the inverse map of one render: output pixel → source-surface pixel,
/// `p = sourceCenter + M · (q − outputCenter)`, in Float64. It folds steps 1–3 of the brief
/// (dihedral, crop placement, straighten rotation) and the scale of the surface being sampled.
public struct GeometryAffine: Sendable, Hashable {
    public let m00: Double
    public let m01: Double
    public let m10: Double
    public let m11: Double
    /// The output frame's center `(w_o / 2, h_o / 2)`.
    public let outputCenter: GeometryPoint
    /// Where the output center lands in the source surface.
    public let sourceCenter: GeometryPoint

    public init(m00: Double, m01: Double, m10: Double, m11: Double, outputCenter: GeometryPoint, sourceCenter: GeometryPoint) {
        self.m00 = m00
        self.m01 = m01
        self.m10 = m10
        self.m11 = m11
        self.outputCenter = outputCenter
        self.sourceCenter = sourceCenter
    }

    public func source(_ output: GeometryPoint) -> GeometryPoint {
        let dx = output.x - outputCenter.x, dy = output.y - outputCenter.y
        return GeometryPoint(x: sourceCenter.x + m00 * dx + m01 * dy, y: sourceCenter.y + m10 * dx + m11 * dy)
    }

    public var determinant: Double { m00 * m11 - m01 * m10 }

    /// The analytic inverse (source → output); nil for a degenerate matrix.
    public func output(_ source: GeometryPoint) -> GeometryPoint? {
        let det = determinant
        guard det != 0, det.isFinite else { return nil }
        let dx = source.x - sourceCenter.x, dy = source.y - sourceCenter.y
        return GeometryPoint(x: outputCenter.x + (m11 * dx - m01 * dy) / det, y: outputCenter.y + (-m10 * dx + m00 * dy) / det)
    }

    /// Source pixels per output pixel across the source's vertical edges (x = const) and
    /// horizontal edges (y = const): the lengths of the matrix rows. The coverage ramp divides
    /// the distance to an edge by them, so it is one **output** pixel wide.
    public var edgeScaleX: Double { (m00 * m00 + m01 * m01).squareRoot() }
    public var edgeScaleY: Double { (m10 * m10 + m11 * m11).squareRoot() }

    /// The same map as a 3 × 3 matrix on absolute coordinates (S16b composes it with the
    /// homography).
    public var matrix: ProjectiveMatrix {
        ProjectiveMatrix([
            m00, m01, sourceCenter.x - m00 * outputCenter.x - m01 * outputCenter.y,
            m10, m11, sourceCenter.y - m10 * outputCenter.x - m11 * outputCenter.y,
            0, 0, 1,
        ])
    }
}

/// The resolved geometry of one recipe on one source (S16 brief sections 1–2): the output size,
/// the inverse map of the single resample with its lens hooks, the coverage rule and the regions
/// a render needs. Pure Float64 value math, shared by the renderer (which mirrors it in a float32
/// kernel), the export tiler, the crop tool, the canvas mapping and the tests.
///
/// **The inverse map** of an output pixel center `q` in O (S16 brief section 2):
/// 1. `q_K = D⁻¹(q)`, an exact permutation of the output grid;
/// 2. `p_T = (left·W + q_K.x·(right − left)·W / W_c, top·H + q_K.y·(bottom − top)·H / H_c)`;
/// 3. `p_S′ = c + R(θ)·(p_T − c)`, `R(θ) = [[cos θ, −sin θ], [sin θ, cos θ]]`, `c = (W/2, H/2)`;
///    S16b: θ is the crop's angle plus the perspective's Rotate;
/// 4. `p_u = c + H⁻¹(p_S′ − c)` (S16b, ``PerspectiveModel``; identity without a homography).
///    Where the homogeneous `w ≤ 1e-6` the output pixel is fill (coverage 0, color 0);
/// 5. `x_G = Dist(p_u)`, and `x_R`, `x_B` from the CA scales (S17; identity);
/// 6. sample each channel at its position with Catmull-Rom; taps outside clamp to the edge texel;
/// 7. coverage `α = clamp(0.5 + d, 0, 1)`, `d` the signed distance from `x_G` to the nearest edge
///    of `[0, W] × [0, H]` (positive inside) **in output pixels**, so the antialiased boundary is
///    one output pixel wide at every render scale and a rectangle the constrain solver found
///    valid is covered exactly (`α = 1` everywhere). At scale 1 this is the distance in source
///    pixels. Outside a corner the distance is the smaller of the two edge distances.
///    S16b: with a homography the map of steps 1–4 is projective, so the preimage of each source
///    edge is a straight line in O and `d` is the exact Euclidean distance to it in output pixels
///    (``projectiveCoverageDistance(output:matrix:surfaceWidth:surfaceHeight:)``); without one
///    the two definitions coincide and S16's affine formula is used unchanged.
///
/// **Sizes.** `W_c = max(1, round((right − left)·W))`, `H_c` likewise, rounding half away from
/// zero. With a locked aspect `w : h` whose `round(W_c·h / w)` is within one pixel of the
/// rectangle's own height, `H_c` is that value, so the file's ratio is as exact as integers
/// allow. O exchanges them for odd quarter turns.
public struct GeometryPlan: Sendable, Hashable {
    public let crop: CropValues
    /// S16b: the perspective values (Rotate joins θ; the rest is the homography in ``hooks``).
    public let perspective: PerspectiveValues
    /// The oriented, uncropped source size (frame S and T).
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// Frame K in full-resolution pixels.
    public let cropWidth: Int
    public let cropHeight: Int
    /// Frame O in full-resolution pixels.
    public let outputWidth: Int
    public let outputHeight: Int
    public let hooks: GeometryLensHooks
    /// S17b: the lens operations the plan was made with (hook 5 when they render geometry).
    public let lens: LensCorrectionValues
    /// Every output pixel is fully covered by the source (no fill, no coverage ramp): the corner
    /// pixel centers lie at least half an output pixel inside (within 1e-7 px). The renderer
    /// then writes α = 1 without evaluating the ramp, and no compose stage runs.
    public let isOpaque: Bool

    /// The tolerance of ``isOpaque`` in output pixels (binary noise of a solved rectangle).
    public static let opaqueTolerance = 1e-7

    /// - `perspective` (S16b): its Rotate adds to the crop angle in step 3 and its other fields
    ///   make the homography of step 4, which this plan puts into ``hooks``. (S16's unused
    ///   `hooks:` parameter is gone: the plan builds its hooks from the operation values, and S17
    ///   adds its own values here the same way.)
    ///
    /// - `lens` (S17b): the recipe's lens operations; their distortion and lateral-CA part becomes
    ///   hook 5 (``GeometryLensHooks/lens``). Their vignetting part is not geometry (it runs before
    ///   tone) and is ignored here.
    public init(
        crop: CropValues, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity, sourceWidth: Int, sourceHeight: Int
    ) {
        self.crop = crop
        self.perspective = perspective
        self.lens = lens
        self.sourceWidth = max(1, sourceWidth)
        self.sourceHeight = max(1, sourceHeight)
        self.hooks = GeometryLensHooks(
            perspective: PerspectiveHomography(perspective, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight)),
            lens: lens.isGeometryIdentity ? nil : LensOpticalMap(lens, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight))
        )
        let size = Self.cropSize(crop, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight))
        cropWidth = size.width
        cropHeight = size.height
        let output = crop.dihedral.outputSize(width: size.width, height: size.height)
        outputWidth = output.width
        outputHeight = output.height
        let affine = Self.affine(
            crop: crop, sourceWidth: Double(max(1, sourceWidth)), sourceHeight: Double(max(1, sourceHeight)),
            surfaceWidth: Double(max(1, sourceWidth)), surfaceHeight: Double(max(1, sourceHeight)),
            outputWidth: Double(output.width), outputHeight: Double(output.height), extraAngleRadians: perspective.rotateRadians
        )
        if self.hooks.hasLens {
            // S17b: with a lens map the boundary is curved: the coverage distance (affine edge
            // scales, at the green position) is sampled along each output edge and at the corners.
            isOpaque = Self.minimumLensCoverageDistance(
                hooks: self.hooks, affine: affine, outputWidth: output.width, outputHeight: output.height,
                sourceWidth: Double(max(1, sourceWidth)), sourceHeight: Double(max(1, sourceHeight))
            ) >= 0.5 - Self.opaqueTolerance
        } else if self.hooks.isIdentity {
            isOpaque = Self.minimumCornerCoverageDistance(
                affine, outputWidth: output.width, outputHeight: output.height,
                surfaceWidth: Double(max(1, sourceWidth)), surfaceHeight: Double(max(1, sourceHeight))
            ) >= 0.5 - Self.opaqueTolerance
        } else if let homography = self.hooks.perspective {
            // S16b: the coverage distance is affine in the output point wherever w > 0 (and w is
            // affine too), so the four corner pixel centers decide for the whole output.
            let matrix = Self.composed(affine: affine, homography: homography, sourceWidth: Double(max(1, sourceWidth)),
                                       sourceHeight: Double(max(1, sourceHeight)), surfaceWidth: Double(max(1, sourceWidth)),
                                       surfaceHeight: Double(max(1, sourceHeight)))
            var minimum = Double.infinity
            for x in [0.5, Double(output.width) - 0.5] {
                for y in [0.5, Double(output.height) - 0.5] {
                    minimum = min(minimum, Self.projectiveCoverageDistance(
                        output: GeometryPoint(x: x, y: y), matrix: matrix, surfaceWidth: Double(max(1, sourceWidth)),
                        surfaceHeight: Double(max(1, sourceHeight))
                    ))
                }
            }
            isOpaque = minimum >= 0.5 - Self.opaqueTolerance
        } else {
            isOpaque = false
        }
    }

    /// No geometry node: no crop, angle, turn or flip (S16), no perspective (S16b) and no lens
    /// distortion or lateral CA (S17b).
    public var isRenderIdentity: Bool { crop.isRenderIdentity && perspective.isIdentity && !hooks.hasLens }

    /// S17b: the plan of every geometry operation of `values` (crop, perspective, the lens
    /// operations' geometry part).
    public init(values: DevelopValues, sourceWidth: Int, sourceHeight: Int) {
        self.init(crop: values.crop, perspective: values.perspective, lens: values.lens, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    /// The full-resolution size of the frame a render of these values shows on a source of
    /// `sourceWidth × sourceHeight`: the source itself without a geometry node, else the output
    /// frame O. Every consumer that sizes a view of the photo (the fast frame, the refined fit
    /// frame of ADR-063, the export) uses this one size.
    public static func shownSize(
        crop: CropValues, perspective: PerspectiveValues = .identity, sourceWidth: Int, sourceHeight: Int
    ) -> (width: Int, height: Int) {
        shownSize(GeometryPlan(crop: crop, perspective: perspective, sourceWidth: sourceWidth, sourceHeight: sourceHeight))
    }

    /// The same for every geometry operation of `values` (S17b, batch B1-H: the lens operations'
    /// distortion and lateral CA are part of the plan; they keep the frame's size, and a caller
    /// that sized a view from the crop and perspective alone would still take the identity path
    /// for a lens-corrected photo).
    public static func shownSize(values: DevelopValues, sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int) {
        shownSize(GeometryPlan(values: values, sourceWidth: sourceWidth, sourceHeight: sourceHeight))
    }

    private static func shownSize(_ plan: GeometryPlan) -> (width: Int, height: Int) {
        plan.isRenderIdentity ? (plan.sourceWidth, plan.sourceHeight) : (plan.outputWidth, plan.outputHeight)
    }

    /// The angle of step 3: the crop's straighten angle plus the perspective's Rotate (radians).
    public var angleRadians: Double { crop.angleRadians + perspective.rotateRadians }

    /// `W_c × H_c` (see the type's documentation).
    public static func cropSize(_ crop: CropValues, sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int) {
        let continuousWidth = (crop.rightFraction - crop.leftFraction) * Double(sourceWidth)
        let continuousHeight = (crop.bottomFraction - crop.topFraction) * Double(sourceHeight)
        let width = max(1, Int(continuousWidth.rounded(.toNearestOrAwayFromZero)))
        var height = max(1, Int(continuousHeight.rounded(.toNearestOrAwayFromZero)))
        if let terms = crop.aspect.terms(sourceWidth: sourceWidth, sourceHeight: sourceHeight) {
            let locked = (Double(width) * Double(terms.height) / Double(terms.width)).rounded(.toNearestOrAwayFromZero)
            if abs(locked - continuousHeight) < 1, locked >= 1 { height = Int(locked) }
        }
        return (width, height)
    }

    /// The affine inverse map of a render that writes an output of `outputWidth × outputHeight`
    /// pixels from a surface of `surfaceWidth × surfaceHeight` pixels holding the whole source
    /// (export: both at full resolution; fit: the fit surface and its own output size).
    /// `extraAngleRadians` (S16b) is the perspective's Rotate, added to the crop's angle in step 3.
    public static func affine(
        crop: CropValues, sourceWidth w: Double, sourceHeight h: Double, surfaceWidth: Double, surfaceHeight: Double,
        outputWidth: Double, outputHeight: Double, extraAngleRadians: Double = 0
    ) -> GeometryAffine {
        // Step 1: q − c_O in units of the output size, then D⁻¹ (the transpose of D's matrix).
        let inverse = crop.dihedral.matrix.transposed
        // Step 2: K's continuous extent in T pixels.
        let extentX = (crop.rightFraction - crop.leftFraction) * w
        let extentY = (crop.bottomFraction - crop.topFraction) * h
        // n_K = inverse · ((q − c_O) / (w_o, h_o)); p_T − c = cropCenter − c + n_K · (extentX, extentY).
        // The ratios are formed first, so a full frame under a pure turn or flip gives exactly 0 and ±1
        // (`(1 / n) · n` is not always 1 in binary64; `n / n` is).
        let kx0 = Double(inverse.a) * (extentX / outputWidth), kx1 = Double(inverse.b) * (extentX / outputHeight)
        let ky0 = Double(inverse.c) * (extentY / outputWidth), ky1 = Double(inverse.d) * (extentY / outputHeight)
        let centerX = (crop.leftFraction + crop.rightFraction) / 2 * w - w / 2
        let centerY = (crop.topFraction + crop.bottomFraction) / 2 * h - h / 2
        // Step 3: R(θ), then the surface scale. Without a Rotate the angle is exactly the crop's
        // (no addition, so S16's numbers are unchanged bit for bit).
        let theta = extraAngleRadians == 0 ? crop.angleRadians : crop.angleRadians + extraAngleRadians
        let cosine = cos(theta), sine = sin(theta)
        let sx = surfaceWidth / w, sy = surfaceHeight / h
        return GeometryAffine(
            m00: sx * (cosine * kx0 - sine * ky0), m01: sx * (cosine * kx1 - sine * ky1),
            m10: sy * (sine * kx0 + cosine * ky0), m11: sy * (sine * kx1 + cosine * ky1),
            outputCenter: GeometryPoint(x: outputWidth / 2, y: outputHeight / 2),
            sourceCenter: GeometryPoint(x: sx * (w / 2 + cosine * centerX - sine * centerY), y: sy * (h / 2 + sine * centerX + cosine * centerY))
        )
    }

    /// The full-resolution affine (output O pixels → source S pixels).
    public var affine: GeometryAffine {
        Self.affine(crop: crop, sourceWidth: Double(sourceWidth), sourceHeight: Double(sourceHeight),
                    surfaceWidth: Double(sourceWidth), surfaceHeight: Double(sourceHeight),
                    outputWidth: Double(outputWidth), outputHeight: Double(outputHeight), extraAngleRadians: perspective.rotateRadians)
    }

    /// The affine for a surface that holds the whole source at another size, with the output at
    /// that surface's scale (``surfaceOutputSize(surfaceWidth:surfaceHeight:)``).
    public func affine(surfaceWidth: Int, surfaceHeight: Int) -> GeometryAffine {
        let output = surfaceOutputSize(surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight)
        return Self.affine(crop: crop, sourceWidth: Double(sourceWidth), sourceHeight: Double(sourceHeight),
                           surfaceWidth: Double(surfaceWidth), surfaceHeight: Double(surfaceHeight),
                           outputWidth: Double(output.width), outputHeight: Double(output.height), extraAngleRadians: perspective.rotateRadians)
    }

    // MARK: S16b: the projective map of steps 1–4

    /// Steps 1–4 as one projective matrix (output pixels at the surface's scale → homogeneous
    /// surface pixels), or nil without a homography (the map is then ``affine(surfaceWidth:surfaceHeight:)``):
    /// `G = Sc · T_c · H⁻¹ · T_−c · Sc⁻¹ · Aff`, with `Sc` the surface scale and `T_±c` the shifts
    /// to and from the full-resolution center. `p = (X / w, Y / w)` for `(X, Y, w) = G · (q, 1)`.
    public func projective(surfaceWidth: Int, surfaceHeight: Int) -> ProjectiveMatrix? {
        guard let homography = hooks.perspective else { return nil }
        return Self.composed(affine: affine(surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight), homography: homography,
                             sourceWidth: Double(sourceWidth), sourceHeight: Double(sourceHeight), surfaceWidth: Double(surfaceWidth),
                             surfaceHeight: Double(surfaceHeight))
    }

    /// The full-resolution projective map (nil without a homography).
    public var projective: ProjectiveMatrix? { projective(surfaceWidth: sourceWidth, surfaceHeight: sourceHeight) }

    static func composed(
        affine: GeometryAffine, homography: PerspectiveHomography, sourceWidth: Double, sourceHeight: Double, surfaceWidth: Double,
        surfaceHeight: Double
    ) -> ProjectiveMatrix {
        let sx = surfaceWidth / sourceWidth, sy = surfaceHeight / sourceHeight
        return ProjectiveMatrix.diagonal(sx, sy)
            .multiplied(by: .translation(homography.center.x, homography.center.y))
            .multiplied(by: homography.inverse)
            .multiplied(by: .translation(-homography.center.x, -homography.center.y))
            .multiplied(by: .diagonal(1 / sx, 1 / sy))
            .multiplied(by: affine.matrix)
    }

    /// Step 7 for a projective map: the signed distance (output pixels, positive inside) from the
    /// output point to the preimage of the nearest source edge. Each preimage is the line where
    /// `X`, `Y`, `W·w − X` or `H·w − Y` is 0 (all affine in the output point), so the distance is
    /// that function over the length of its gradient. Behind the camera (`w ≤ 1e-6`) it is −∞.
    public static func projectiveCoverageDistance(output q: GeometryPoint, matrix g: ProjectiveMatrix, surfaceWidth: Double, surfaceHeight: Double) -> Double {
        let v = g.homogeneous(q)
        guard v.w > PerspectiveModel.behindCameraW else { return -.infinity }
        func length(_ a: Double, _ b: Double) -> Double { max((a * a + b * b).squareRoot(), .leastNormalMagnitude) }
        let left = v.x / length(g[0, 0], g[0, 1])
        let right = (surfaceWidth * v.w - v.x) / length(surfaceWidth * g[2, 0] - g[0, 0], surfaceWidth * g[2, 1] - g[0, 1])
        let top = v.y / length(g[1, 0], g[1, 1])
        let bottom = (surfaceHeight * v.w - v.y) / length(surfaceHeight * g[2, 0] - g[1, 0], surfaceHeight * g[2, 1] - g[1, 1])
        return min(min(left, right), min(top, bottom))
    }

    /// The source position (surface pixels) of an output point under a projective map; nil
    /// where the output is fill by the map alone (behind the camera, or beyond the far limit).
    public static func projectiveSource(output q: GeometryPoint, matrix g: ProjectiveMatrix) -> GeometryPoint? {
        let v = g.homogeneous(q)
        guard v.w > PerspectiveModel.behindCameraW else { return nil }
        let x = v.x / v.w, y = v.y / v.w
        guard x.isFinite, y.isFinite, abs(x) <= PerspectiveModel.farPositionLimit, abs(y) <= PerspectiveModel.farPositionLimit else { return nil }
        return GeometryPoint(x: x, y: y)
    }

    /// The output size when sampling a surface of this size: K at the surface's scale, each side
    /// rounded half away from zero and at least 1, exchanged for odd quarter turns. For the
    /// full-resolution surface this is exactly O.
    public func surfaceOutputSize(surfaceWidth: Int, surfaceHeight: Int) -> (width: Int, height: Int) {
        if surfaceWidth == sourceWidth, surfaceHeight == sourceHeight { return (outputWidth, outputHeight) }
        let kWidth = max(1, Int((Double(cropWidth) * Double(surfaceWidth) / Double(sourceWidth)).rounded(.toNearestOrAwayFromZero)))
        let kHeight = max(1, Int((Double(cropHeight) * Double(surfaceHeight) / Double(sourceHeight)).rounded(.toNearestOrAwayFromZero)))
        return crop.dihedral.outputSize(width: kWidth, height: kHeight)
    }

    // MARK: Points

    /// Steps 1–5 for the green channel: the source position (full-resolution S pixels) of an
    /// output point (full-resolution O pixels).
    public func sourcePoint(output: GeometryPoint) -> GeometryPoint {
        hooks.distorted(hooks.inversePerspective(affine.source(output)))
    }

    /// The forward map: where a source point is shown in O; nil when it cannot be inverted
    /// (a degenerate matrix, or the distortion iteration did not converge) or, with a
    /// homography, when the point is not shown at all. The homography is inverted analytically
    /// (S16b); only S17's distortion will need the Newton iteration.
    public func outputPoint(source: GeometryPoint) -> GeometryPoint? {
        let affine = self.affine
        if hooks.isIdentity { return affine.output(source) }
        if let homography = hooks.perspective, !hooks.hasLens {
            guard let corrected = homography.correctedPoint(source: source) else { return nil }
            return affine.output(corrected)
        }
        guard let start = affine.output(source) else { return nil }
        let hooks = self.hooks
        return GeometryForwardMap.invert(target: source, start: start) { hooks.distorted(hooks.inversePerspective(affine.source($0))) }?.point
    }

    /// Step 7: the coverage of an output point whose green source position is `source`, in a
    /// surface of `surfaceWidth × surfaceHeight` pixels sampled through `affine`.
    public static func coverage(source: GeometryPoint, affine: GeometryAffine, surfaceWidth: Double, surfaceHeight: Double) -> Double {
        let distance = coverageDistance(source: source, affine: affine, surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight)
        return min(max(0.5 + distance, 0), 1)
    }

    /// The signed distance (output pixels, positive inside) from `source` to the nearest edge of
    /// the surface.
    public static func coverageDistance(source: GeometryPoint, affine: GeometryAffine, surfaceWidth: Double, surfaceHeight: Double) -> Double {
        let scaleX = max(affine.edgeScaleX, .leastNormalMagnitude), scaleY = max(affine.edgeScaleY, .leastNormalMagnitude)
        return min(min(source.x, surfaceWidth - source.x) / scaleX, min(source.y, surfaceHeight - source.y) / scaleY)
    }

    /// The smallest coverage distance over the four corner pixel centers of the output (for an
    /// affine map the minimum over the whole output is at a corner).
    static func minimumCornerCoverageDistance(
        _ affine: GeometryAffine, outputWidth: Int, outputHeight: Int, surfaceWidth: Double, surfaceHeight: Double
    ) -> Double {
        var minimum = Double.infinity
        for x in [0.5, Double(outputWidth) - 0.5] {
            for y in [0.5, Double(outputHeight) - 0.5] {
                let source = affine.source(GeometryPoint(x: x, y: y))
                minimum = min(minimum, coverageDistance(source: source, affine: affine, surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight))
            }
        }
        return minimum
    }

    /// The coverage of a full-resolution output pixel center (1 when ``isOpaque``).
    public func coverage(outputX: Int, outputY: Int) -> Double {
        if isOpaque { return 1 }
        if hooks.hasLens {
            // S17b: the distance of the green position to the source edges over the edge scales of
            // the map at the output centre (``lensEdgeScales(surfaceWidth:surfaceHeight:)``).
            let source = sourcePoint(output: GeometryPoint(x: Double(outputX) + 0.5, y: Double(outputY) + 0.5))
            let scales = lensEdgeScales(surfaceWidth: sourceWidth, surfaceHeight: sourceHeight)
            return Self.lensCoverage(source: source, edgeScaleX: scales.x, edgeScaleY: scales.y, surfaceWidth: Double(sourceWidth),
                                     surfaceHeight: Double(sourceHeight))
        }
        if let matrix = projective {
            let distance = Self.projectiveCoverageDistance(
                output: GeometryPoint(x: Double(outputX) + 0.5, y: Double(outputY) + 0.5), matrix: matrix,
                surfaceWidth: Double(sourceWidth), surfaceHeight: Double(sourceHeight)
            )
            return min(max(0.5 + distance, 0), 1)
        }
        let affine = self.affine
        let source = sourcePoint(output: GeometryPoint(x: Double(outputX) + 0.5, y: Double(outputY) + 0.5))
        return Self.coverage(source: source, affine: affine, surfaceWidth: Double(sourceWidth), surfaceHeight: Double(sourceHeight))
    }

    // MARK: S17b: coverage with a lens map

    /// The edge scales of the coverage ramp with a lens map (output pixels per surface pixel across
    /// each source edge): the row lengths of the steps 1–4 map at the output centre (the affine's
    /// rows without a homography; the projective Jacobian there with one). The lens map's own local
    /// scale (1.000–1.107 at the 17-40's corners) is not part of the ramp: the ramp stays about one
    /// output pixel wide, which is all it is for.
    public func lensEdgeScales(surfaceWidth: Int, surfaceHeight: Int) -> (x: Double, y: Double) {
        let affine = affine(surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight)
        guard let matrix = projective(surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight) else {
            return (max(affine.edgeScaleX, 1e-6), max(affine.edgeScaleY, 1e-6))
        }
        let size = surfaceOutputSize(surfaceWidth: surfaceWidth, surfaceHeight: surfaceHeight)
        let q = GeometryPoint(x: Double(size.width) / 2, y: Double(size.height) / 2)
        let v = matrix.homogeneous(q)
        guard v.w > PerspectiveModel.behindCameraW else { return (max(affine.edgeScaleX, 1e-6), max(affine.edgeScaleY, 1e-6)) }
        let px = v.x / v.w, py = v.y / v.w
        let m00 = (matrix[0, 0] - px * matrix[2, 0]) / v.w, m01 = (matrix[0, 1] - px * matrix[2, 1]) / v.w
        let m10 = (matrix[1, 0] - py * matrix[2, 0]) / v.w, m11 = (matrix[1, 1] - py * matrix[2, 1]) / v.w
        return (max((m00 * m00 + m01 * m01).squareRoot(), 1e-6), max((m10 * m10 + m11 * m11).squareRoot(), 1e-6))
    }

    /// Step 7 with a lens map: `α = clamp(0.5 + d, 0, 1)` with `d` the distance of the green source
    /// position to the nearest surface edge over the edge scales (−∞ for a non-finite position).
    public static func lensCoverage(source: GeometryPoint, edgeScaleX: Double, edgeScaleY: Double, surfaceWidth: Double, surfaceHeight: Double) -> Double {
        min(max(0.5 + lensCoverageDistance(source: source, edgeScaleX: edgeScaleX, edgeScaleY: edgeScaleY, surfaceWidth: surfaceWidth,
                                           surfaceHeight: surfaceHeight), 0), 1)
    }

    public static func lensCoverageDistance(source: GeometryPoint, edgeScaleX: Double, edgeScaleY: Double, surfaceWidth: Double, surfaceHeight: Double) -> Double {
        guard source.x.isFinite, source.y.isFinite else { return -.infinity }
        return min(min(source.x, surfaceWidth - source.x) / edgeScaleX, min(source.y, surfaceHeight - source.y) / edgeScaleY)
    }

    /// The number of samples per output edge of the lens opacity test (plus the four corners).
    public static let lensBoundarySamples = 257

    /// The smallest lens coverage distance on the output boundary (full resolution): 257 pixel
    /// centres per edge, from 0.5 to size − 0.5, and the four corners.
    static func minimumLensCoverageDistance(
        hooks: GeometryLensHooks, affine: GeometryAffine, outputWidth: Int, outputHeight: Int, sourceWidth: Double, sourceHeight: Double
    ) -> Double {
        let scales: (x: Double, y: Double)
        if let homography = hooks.perspective {
            let matrix = composed(affine: affine, homography: homography, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                  surfaceWidth: sourceWidth, surfaceHeight: sourceHeight)
            let q = GeometryPoint(x: Double(outputWidth) / 2, y: Double(outputHeight) / 2)
            let v = matrix.homogeneous(q)
            if v.w > PerspectiveModel.behindCameraW {
                let px = v.x / v.w, py = v.y / v.w
                let m00 = (matrix[0, 0] - px * matrix[2, 0]) / v.w, m01 = (matrix[0, 1] - px * matrix[2, 1]) / v.w
                let m10 = (matrix[1, 0] - py * matrix[2, 0]) / v.w, m11 = (matrix[1, 1] - py * matrix[2, 1]) / v.w
                scales = (max((m00 * m00 + m01 * m01).squareRoot(), 1e-6), max((m10 * m10 + m11 * m11).squareRoot(), 1e-6))
            } else {
                return -.infinity
            }
        } else {
            scales = (max(affine.edgeScaleX, 1e-6), max(affine.edgeScaleY, 1e-6))
        }
        let w = Double(outputWidth), h = Double(outputHeight)
        var points: [GeometryPoint] = [GeometryPoint(x: 0.5, y: 0.5), GeometryPoint(x: w - 0.5, y: 0.5), GeometryPoint(x: 0.5, y: h - 0.5),
                                       GeometryPoint(x: w - 0.5, y: h - 0.5)]
        let n = lensBoundarySamples
        for index in 0..<n {
            let t = Double(index) / Double(n - 1)
            let x = 0.5 + (w - 1) * t, y = 0.5 + (h - 1) * t
            points += [GeometryPoint(x: x, y: 0.5), GeometryPoint(x: x, y: h - 0.5), GeometryPoint(x: 0.5, y: y), GeometryPoint(x: w - 0.5, y: y)]
        }
        var minimum = Double.infinity
        for q in points {
            let source = hooks.distorted(hooks.inversePerspective(affine.source(q)))
            minimum = min(minimum, lensCoverageDistance(source: source, edgeScaleX: scales.x, edgeScaleY: scales.y, surfaceWidth: sourceWidth,
                                                         surfaceHeight: sourceHeight))
        }
        return minimum
    }

    // MARK: Regions

    /// The source pixels (full resolution, clamped to S) that the Catmull-Rom taps of the output
    /// pixels in `output` read: the bounding box of the mapped corner pixel centers, two taps on
    /// each side (taps beyond S read its edge texels, which are therefore in the box), plus
    /// `halo` pixels for upstream neighborhood operators. Never empty for a non-empty `output`. With lens hooks the
    /// box is taken over 33 samples per edge (the map is no longer affine).
    public func sourceBounds(ofOutput output: PixelRect, halo: Int = 0) -> PixelRect {
        guard !output.isEmpty else { return PixelRect(x: 0, y: 0, width: 0, height: 0) }
        let whole = PixelRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight)
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        let samples = hooks.isIdentity ? 1 : 32
        let x0 = Double(output.x) + 0.5, x1 = Double(output.maxX) - 0.5
        let y0 = Double(output.y) + 0.5, y1 = Double(output.maxY) - 0.5
        // S16b: where part of the rectangle lies behind the camera (or maps beyond the far limit),
        // its image is unbounded: every source pixel may be read.
        if let matrix = projective {
            for (x, y) in [(x0, y0), (x1, y0), (x0, y1), (x1, y1)] where Self.projectiveSource(output: GeometryPoint(x: x, y: y), matrix: matrix) == nil {
                return whole
            }
        }
        for index in 0...samples {
            let t = Double(index) / Double(samples)
            let edgePoints = [
                GeometryPoint(x: x0 + (x1 - x0) * t, y: y0), GeometryPoint(x: x0 + (x1 - x0) * t, y: y1),
                GeometryPoint(x: x0, y: y0 + (y1 - y0) * t), GeometryPoint(x: x1, y: y0 + (y1 - y0) * t),
            ]
            for point in edgePoints {
                let green = sourcePoint(output: point)
                guard green.x.isFinite, green.y.isFinite else { return whole }
                let channels = hooks.channelPoints(green: green)
                for source in [channels.red, channels.green, channels.blue] {
                    minX = min(minX, source.x); maxX = max(maxX, source.x)
                    minY = min(minY, source.y); maxY = max(maxY, source.y)
                }
            }
        }
        // A sample at p reads texels ⌊p − 0.5⌋ − 1 … ⌊p − 0.5⌋ + 2, and a tap outside S reads the
        // nearest edge texel (the kernel clamps; `geometryROI` and `projectiveROI` clamp each bound
        // the same way). So each bound is clamped to S on its own: a rectangle whose preimage lies
        // wholly beyond one side of S still reads that side's edge row or column. An intersection
        // with S would drop it (batch B1-C, S16b tile 1792,0,208×512 at −13° / vertical 45 /
        // horizontal −30: taps above the image read row 0). The halo of upstream neighborhood
        // operators is added around the texels that are read, then cut to S.
        func clamped(_ value: Double, _ limit: Int) -> Int {
            Int(min(max(value, 0), Double(limit - 1)))
        }
        let left = clamped((minX - 0.5).rounded(.down) - 1, sourceWidth) - halo
        let top = clamped((minY - 0.5).rounded(.down) - 1, sourceHeight) - halo
        let right = clamped((maxX - 0.5).rounded(.down) + 2, sourceWidth) + halo
        let bottom = clamped((maxY - 0.5).rounded(.down) + 2, sourceHeight) + halo
        return PixelRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
            .intersection(PixelRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight))
    }

    /// S17d: the source pixels (full resolution, clamped to S) a 100 % frame of the shown region
    /// `shown` needs: the region widened by `outputHalo` shown pixels for the neighbourhood operators
    /// after the geometry node (``ViewGeometry/outputOperatorHalo``; clipped to the output frame), then
    /// the source its resample taps read (the widened region itself without a geometry node). The
    /// canvas (what it asks to be materialized, and whether a surface is enough for a frame) and the
    /// renderer (whether it may render a frame from a surface) both use this one rule.
    public func sourceRegion(forFrame shown: PixelRect, outputHalo: Int = ViewGeometry.outputOperatorHalo) -> PixelRect {
        if isRenderIdentity {
            return ViewGeometry.regionWithOperatorHalo(shown, frameWidth: sourceWidth, frameHeight: sourceHeight, halo: outputHalo)
        }
        return sourceBounds(ofOutput: ViewGeometry.regionWithOperatorHalo(shown, frameWidth: outputWidth, frameHeight: outputHeight, halo: outputHalo))
    }
}

/// The forward map's inversion of the lens hooks (S16 brief section 3): Newton iteration on the
/// output point, with a finite-difference Jacobian, at most 30 iterations, stopping when the
/// source residual is below 1e-6 px. With identity hooks ``GeometryPlan/outputPoint(source:)``
/// uses the analytic inverse and never comes here.
public enum GeometryForwardMap {
    public static let maximumIterations = 30
    public static let tolerance = 1e-6

    /// The point `q` with `map(q) = target`, started at `start`, and the iterations used; nil
    /// when it does not converge.
    public static func invert(
        target: GeometryPoint, start: GeometryPoint, map: (GeometryPoint) -> GeometryPoint
    ) -> (point: GeometryPoint, iterations: Int)? {
        var q = start
        let step = 1e-3
        for iteration in 0...maximumIterations {
            let value = map(q)
            let rx = value.x - target.x, ry = value.y - target.y
            guard rx.isFinite, ry.isFinite else { return nil }
            if (rx * rx + ry * ry).squareRoot() <= tolerance { return (q, iteration) }
            if iteration == maximumIterations { break }
            let dx = map(GeometryPoint(x: q.x + step, y: q.y)), dy = map(GeometryPoint(x: q.x, y: q.y + step))
            let j00 = (dx.x - value.x) / step, j10 = (dx.y - value.y) / step
            let j01 = (dy.x - value.x) / step, j11 = (dy.y - value.y) / step
            let det = j00 * j11 - j01 * j10
            guard det != 0, det.isFinite else { return nil }
            q = GeometryPoint(x: q.x - (j11 * rx - j01 * ry) / det, y: q.y - (-j10 * rx + j00 * ry) / det)
        }
        return nil
    }
}
