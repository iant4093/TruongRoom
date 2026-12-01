import Foundation

/// The frame T of one photo at one straighten angle (S16 brief section 1): S rotated by θ about
/// its center, keeping W × H. Rectangles are given in T fractions; "valid" means that every point
/// of the rectangle shows source pixels (no fill).
///
/// S16b: with a perspective, θ is the crop angle plus the perspective's Rotate and the map from T
/// to the source ends with the homography's step 4 (``homography``). That map is projective, so
/// the valid region is still convex (the source rectangle's four half-planes and `w > 0`, all
/// linear in T) and the four corners of a rectangle still decide its validity.
public struct CropFrame: Sendable, Hashable {
    public let sourceWidth: Double
    public let sourceHeight: Double
    public let angleRadians: Double
    /// S16b: the homography of step 4, nil without one.
    public let homography: PerspectiveHomography?
    /// S17b: the lens map of step 5 (distortion, green channel), nil without one. With a lens map
    /// the valid region is no longer convex in general: validity samples 33 points per edge and
    /// Constrain uses the general-warp solver (S16 brief section 2, "general warp").
    public let lens: LensOpticalMap?

    public init(
        sourceWidth: Int, sourceHeight: Int, angleHundredths: Int, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity
    ) {
        self.sourceWidth = Double(max(1, sourceWidth))
        self.sourceHeight = Double(max(1, sourceHeight))
        angleRadians = Double(angleHundredths + perspective.rotateHundredths) / 100 * .pi / 180
        homography = PerspectiveHomography(perspective, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight))
        self.lens = lens.isGeometryIdentity ? nil : LensOpticalMap(lens, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight))
    }

    public init(_ crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity) {
        self.init(sourceWidth: sourceWidth, sourceHeight: sourceHeight, angleHundredths: crop.angleHundredths, perspective: perspective, lens: lens)
    }

    /// S17b: points sampled per rectangle edge by ``isValid(_:)`` under a lens map.
    public static let lensEdgeSamples = 33

    /// Slack of the validity test in source pixels (binary noise of a solved rectangle).
    public static let tolerance = 1e-7

    /// `p_S′ = c + R(θ)·(p_T − c)` for a T point in fractions, then (S16b) step 4. A point behind
    /// the camera has no source position (not finite).
    public func sourcePoint(x: Double, y: Double) -> GeometryPoint {
        let rotated = rotatedPoint(x: x, y: y)
        var point = rotated
        if let homography {
            guard let corrected = homography.sourcePoint(corrected: rotated) else { return GeometryPoint(x: .nan, y: .nan) }
            point = corrected
        }
        // S17b: step 5 (the green channel's distortion; lateral CA moves red and blue by at most a
        // few pixels and is not part of the validity test).
        guard let lens else { return point }
        return lens.distorted(point)
    }

    /// Step 3 alone: the point of S′ (S without a homography) for a T point in fractions.
    public func rotatedPoint(x: Double, y: Double) -> GeometryPoint {
        let dx = (x - 0.5) * sourceWidth, dy = (y - 0.5) * sourceHeight
        let cosine = cos(angleRadians), sine = sin(angleRadians)
        return GeometryPoint(x: sourceWidth / 2 + cosine * dx - sine * dy, y: sourceHeight / 2 + sine * dx + cosine * dy)
    }

    /// The T point (fractions) that shows a source point: the inverse of ``sourcePoint(x:y:)``
    /// (T → R → H⁻¹ → lens), so the lens map inverted first, then the forward homography **on the
    /// undistorted point**, then the inverse rotation; not finite for a point the warp does not show.
    public func framePoint(source: GeometryPoint) -> (x: Double, y: Double) {
        var point = source
        // S17b: the lens map inverted by Newton iteration (``GeometryForwardMap``).
        if let lens {
            guard let undistorted = GeometryForwardMap.invert(target: source, start: source, map: { lens.distorted($0) })?.point else {
                return (.nan, .nan)
            }
            point = undistorted
        }
        if let homography {
            // B1 review F3: H acts on the point the lens inversion gave, not on the raw source point.
            guard let corrected = homography.correctedPoint(source: point) else { return (.nan, .nan) }
            point = corrected
        }
        let dx = point.x - sourceWidth / 2, dy = point.y - sourceHeight / 2
        let cosine = cos(angleRadians), sine = sin(angleRadians)
        return ((cosine * dx + sine * dy) / sourceWidth + 0.5, (-sine * dx + cosine * dy) / sourceHeight + 0.5)
    }

    public func isInsideSource(_ point: GeometryPoint) -> Bool {
        point.x >= -Self.tolerance && point.x <= sourceWidth + Self.tolerance
            && point.y >= -Self.tolerance && point.y <= sourceHeight + Self.tolerance
    }

    /// Inside the T window: every edge within [0, 1] (a rectangle can never leave it).
    public func isInsideWindow(_ rect: CropRect) -> Bool {
        let slack = Self.tolerance / max(sourceWidth, sourceHeight)
        return rect.left >= -slack && rect.top >= -slack && rect.right <= 1 + slack && rect.bottom <= 1 + slack
            && rect.right > rect.left && rect.bottom > rect.top
    }

    /// Inside the window and every corner on source pixels. The source is convex and the map is
    /// affine (S16) or projective with `w > 0` at every valid corner (S16b), so the four corners
    /// decide for the whole rectangle.
    public func isValid(_ rect: CropRect) -> Bool {
        guard isInsideWindow(rect) else { return false }
        if lens != nil {
            let n = Self.lensEdgeSamples
            for index in 0..<n {
                let t = Double(index) / Double(n - 1)
                let x = rect.left + rect.width * t, y = rect.top + rect.height * t
                for (px, py) in [(x, rect.top), (x, rect.bottom), (rect.left, y), (rect.right, y)] where !isInsideSource(sourcePoint(x: px, y: py)) {
                    return false
                }
            }
            return true
        }
        for (x, y) in [(rect.left, rect.top), (rect.right, rect.top), (rect.left, rect.bottom), (rect.right, rect.bottom)] {
            if !isInsideSource(sourcePoint(x: x, y: y)) { return false }
        }
        return true
    }

    /// The width ÷ height of a rectangle in pixels.
    public func pixelAspect(_ rect: CropRect) -> Double {
        (rect.width * sourceWidth) / max(rect.height * sourceHeight, .leastNormalMagnitude)
    }

    /// The smallest side as fractions of W and H: max(16 px, 1 % of the short side).
    public var minimumSize: (width: Double, height: Double) {
        let pixels = max(Double(CropValues.minimumSidePixels), CropValues.minimumSideFraction * min(sourceWidth, sourceHeight))
        return (min(1, pixels / sourceWidth), min(1, pixels / sourceHeight))
    }
}

/// Constrain-to-image (S16 brief section 2): the largest axis-aligned crop inside the valid
/// region, and the edit-time behavior with Constrain on.
public enum CropConstraint {
    /// **Rotation only, closed form.** The largest half height `k` (pixels) of a rectangle of
    /// pixel aspect `a` centered at the T offset `(dx, dy)` from the center (pixels):
    /// `k = min((W/2 − |Rd.x|) / (a|cos θ| + |sin θ|), (H/2 − |Rd.y|) / (a|sin θ| + |cos θ|),
    ///          (W/2 − |dx|) / a, H/2 − |dy|)`.
    /// The first two keep the corners on source pixels; the last two keep the rectangle inside
    /// the T window. Centered, with θ ≠ 0, the first two decide and this is the brief's formula.
    /// A value ≤ 0 means the center itself is not valid.
    public static func largestHalfHeight(aspect a: Double, offsetX dx: Double, offsetY dy: Double, frame: CropFrame) -> Double {
        let cosine = abs(cos(frame.angleRadians)), sine = abs(sin(frame.angleRadians))
        let rx = abs(cos(frame.angleRadians) * dx - sin(frame.angleRadians) * dy)
        let ry = abs(sin(frame.angleRadians) * dx + cos(frame.angleRadians) * dy)
        let halfWidth = frame.sourceWidth / 2, halfHeight = frame.sourceHeight / 2
        return min(
            min((halfWidth - rx) / (a * cosine + sine), (halfHeight - ry) / (a * sine + cosine)),
            min((halfWidth - abs(dx)) / a, halfHeight - abs(dy))
        )
    }

    /// The largest rectangle of pixel aspect `a` centered on the frame (the brief's fixtures:
    /// R7 6960 × 4640, a = 3/2, θ = 1.72° → 6663.015 × 4442.010).
    public static func largestCentered(aspect a: Double, frame: CropFrame) -> CropRect {
        rect(aspect: a, halfHeight: largestHalfHeight(aspect: a, offsetX: 0, offsetY: 0, frame: frame), offsetX: 0, offsetY: 0, frame: frame)
    }

    static func rect(aspect a: Double, halfHeight k: Double, offsetX dx: Double, offsetY dy: Double, frame: CropFrame) -> CropRect {
        let cx = 0.5 + dx / frame.sourceWidth, cy = 0.5 + dy / frame.sourceHeight
        let halfX = a * k / frame.sourceWidth, halfY = k / frame.sourceHeight
        return CropRect(left: cx - halfX, top: cy - halfY, right: cx + halfX, bottom: cy + halfY)
    }

    /// Constrain on (entering the tool, rotating, switching Constrain on): the rectangle shrinks
    /// about its center, keeping its aspect, until it is valid. If its center cannot hold even the
    /// minimum size, the center first moves toward the frame's center (the largest remaining
    /// offset is found by bisection; the bound decreases with the offset). A valid rectangle is
    /// returned unchanged.
    public static func fitted(_ rect: CropRect, frame: CropFrame) -> CropRect {
        if frame.isValid(rect) { return rect }
        // S16b: a homography has no closed form; the general-warp solver decides. S17b: a lens map too.
        if frame.homography != nil || frame.lens != nil { return fittedGeneral(rect, frame: frame) }
        let a = max(frame.pixelAspect(rect), 1e-6)
        let dx = (rect.centerX - 0.5) * frame.sourceWidth, dy = (rect.centerY - 0.5) * frame.sourceHeight
        let current = rect.height * frame.sourceHeight / 2
        let minimum = frame.minimumSize
        // The smallest allowed half height for this aspect (both sides at least the minimum).
        let floor = max(minimum.height * frame.sourceHeight, minimum.width * frame.sourceWidth / a) / 2
        var scale = 1.0
        if largestHalfHeight(aspect: a, offsetX: dx, offsetY: dy, frame: frame) < floor {
            var low = 0.0, high = 1.0
            for _ in 0..<50 {
                let middle = (low + high) / 2
                if largestHalfHeight(aspect: a, offsetX: dx * middle, offsetY: dy * middle, frame: frame) >= floor { low = middle } else { high = middle }
            }
            scale = low
        }
        let available = largestHalfHeight(aspect: a, offsetX: dx * scale, offsetY: dy * scale, frame: frame)
        // A frame too small for the minimum size keeps whatever fits.
        let k = max(min(current, available), min(floor, available))
        return Self.rect(aspect: a, halfHeight: max(k, 0), offsetX: dx * scale, offsetY: dy * scale, frame: frame)
    }

    /// ``fitted(_:frame:)`` under a homography (S16b brief section 7: "Constrain uses the
    /// general-warp solver"): the rectangle shrinks about its center, keeping its aspect, to the
    /// largest valid one ``largestGeneral(aspect:centerX:centerY:sourceWidth:sourceHeight:map:)``
    /// finds. If its center cannot hold even the minimum size, the center first moves toward the
    /// **valid anchor** (``validAnchor(frame:)``: the centroid of the part of the T window the
    /// warped photo covers; the frame's center may be fill under an offset or a small Scale), by
    /// bisection on the offset. When no part of the window is covered, or the solver reports a
    /// region that is not star-shaped, the rectangle is returned **unchanged** (fill stays
    /// visible; a crop is never guessed).
    public static func fittedGeneral(_ rect: CropRect, frame: CropFrame) -> CropRect {
        if frame.isValid(rect) { return rect }
        guard let anchor = validAnchor(frame: frame) else { return rect }
        let a = max(frame.pixelAspect(rect), 1e-6)
        let w = frame.sourceWidth, h = frame.sourceHeight
        let map: (GeometryPoint) -> GeometryPoint = { frame.sourcePoint(x: $0.x / w, y: $0.y / h) }
        func bound(_ cx: Double, _ cy: Double) -> Double {
            (try? largestGeneral(aspect: a, centerX: cx * w, centerY: cy * h, sourceWidth: w, sourceHeight: h, map: map))?.halfHeight ?? 0
        }
        let minimum = frame.minimumSize
        let floor = max(minimum.height * h, minimum.width * w / a) / 2
        func center(_ t: Double) -> (Double, Double) {
            (anchor.x + (rect.centerX - anchor.x) * t, anchor.y + (rect.centerY - anchor.y) * t)
        }
        var t = 1.0
        if bound(rect.centerX, rect.centerY) < floor {
            var low = 0.0, high = 1.0
            for _ in 0..<40 {
                let middle = (low + high) / 2
                let c = center(middle)
                if bound(c.0, c.1) >= floor { low = middle } else { high = middle }
            }
            t = low
        }
        let chosen = center(t)
        let available = bound(chosen.0, chosen.1)
        guard available > 0 else { return rect }
        let current = rect.height * h / 2
        let k = max(min(current, available), min(floor, available))
        let halfX = a * k / w, halfY = k / h
        return CropRect(left: chosen.0 - halfX, top: chosen.1 - halfY, right: chosen.0 + halfX, bottom: chosen.1 + halfY)
    }

    /// The centroid (T fractions) of the part of the T window `[0, 1]²` that shows the photo: the
    /// source rectangle's corners mapped forward (homography, then the inverse rotation) form a
    /// convex quadrilateral, which is clipped by the window (Sutherland–Hodgman); nil when the
    /// clipped polygon has no area or a corner is not shown.
    public static func validAnchor(frame: CropFrame) -> (x: Double, y: Double)? {
        let corners = [GeometryPoint(x: 0, y: 0), GeometryPoint(x: frame.sourceWidth, y: 0),
                       GeometryPoint(x: frame.sourceWidth, y: frame.sourceHeight), GeometryPoint(x: 0, y: frame.sourceHeight)]
        var polygon: [(x: Double, y: Double)] = corners.map { frame.framePoint(source: $0) }
        guard polygon.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        // Each window edge as "inside when value(point) >= 0" with the crossing on that edge.
        let edges: [((x: Double, y: Double)) -> Double] = [{ $0.x }, { 1 - $0.x }, { $0.y }, { 1 - $0.y }]
        for inside in edges {
            guard !polygon.isEmpty else { return nil }
            var clipped: [(x: Double, y: Double)] = []
            for index in polygon.indices {
                let current = polygon[index], next = polygon[(index + 1) % polygon.count]
                let a = inside(current), b = inside(next)
                if a >= 0 { clipped.append(current) }
                if (a >= 0) != (b >= 0) {
                    let t = a / (a - b)
                    clipped.append((x: current.x + (next.x - current.x) * t, y: current.y + (next.y - current.y) * t))
                }
            }
            polygon = clipped
        }
        // The area-weighted centroid (shoelace).
        var area = 0.0, cx = 0.0, cy = 0.0
        for index in polygon.indices {
            let p = polygon[index], q = polygon[(index + 1) % polygon.count]
            let cross = p.x * q.y - q.x * p.y
            area += cross
            cx += (p.x + q.x) * cross
            cy += (p.y + q.y) * cross
        }
        guard abs(area) > 1e-12 else { return nil }
        return (cx / (3 * area), cy / (3 * area))
    }

    /// Constrain off: the rectangle only has to stay inside the T window. It shrinks about its
    /// center, keeping its aspect.
    public static func fittedToWindow(_ rect: CropRect, frame: CropFrame) -> CropRect {
        if frame.isInsideWindow(rect) { return rect }
        let cx = min(max(rect.centerX, 0), 1), cy = min(max(rect.centerY, 0), 1)
        let halfX = rect.width / 2, halfY = rect.height / 2
        let room = min(min(cx, 1 - cx) / max(halfX, .leastNormalMagnitude), min(cy, 1 - cy) / max(halfY, .leastNormalMagnitude))
        let factor = min(1, max(room, 0))
        return CropRect(left: cx - halfX * factor, top: cy - halfY * factor, right: cx + halfX * factor, bottom: cy + halfY * factor)
    }

    /// The valid part of a change (a handle drag clamps at the valid boundary): the rectangle
    /// furthest along the straight path from `start` to `candidate` that `isValid` accepts.
    /// The valid rectangles form a convex set, so the valid part of the path is one interval.
    /// `start` must be valid; otherwise nil.
    public static func clamped(from start: CropRect, to candidate: CropRect, isValid: (CropRect) -> Bool) -> CropRect? {
        if isValid(candidate) { return candidate }
        guard isValid(start) else { return nil }
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let middle = (low + high) / 2
            if isValid(start.interpolated(to: candidate, middle)) { low = middle } else { high = middle }
        }
        return start.interpolated(to: candidate, low)
    }

    /// **General warp** (S16b perspective, S17 lens maps): the largest rectangle of pixel aspect
    /// `a` with a fixed center, by binary search on its half height (50 iterations). The
    /// containment test maps 257 samples per edge plus the corners in the direct direction
    /// (`map`: T pixels → source pixels) and requires every one inside `[0, W] × [0, H]`.
    ///
    /// The search assumes the valid region is star-shaped about the center. That is checked: the
    /// center must be valid, and 16 smaller rectangles must be valid too. A failure throws
    /// `invalidInput`; a guessed crop is never returned.
    public static func largestGeneral(
        aspect a: Double, centerX: Double, centerY: Double, sourceWidth: Double, sourceHeight: Double,
        map: (GeometryPoint) -> GeometryPoint
    ) throws(PhotoError) -> (halfWidth: Double, halfHeight: Double) {
        guard a.isFinite, a > 0, sourceWidth > 0, sourceHeight > 0 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "constrain: the aspect or the frame is not positive")
        }
        func inside(_ point: GeometryPoint) -> Bool {
            let source = map(point)
            return source.x.isFinite && source.y.isFinite && source.x >= -CropFrame.tolerance && source.x <= sourceWidth + CropFrame.tolerance
                && source.y >= -CropFrame.tolerance && source.y <= sourceHeight + CropFrame.tolerance
        }
        func contained(_ k: Double) -> Bool {
            let halfX = a * k, halfY = k
            guard centerX - halfX >= -CropFrame.tolerance, centerX + halfX <= sourceWidth + CropFrame.tolerance,
                  centerY - halfY >= -CropFrame.tolerance, centerY + halfY <= sourceHeight + CropFrame.tolerance
            else { return false }
            for index in 0...256 {
                let t = Double(index) / 256 * 2 - 1
                let points = [
                    GeometryPoint(x: centerX + t * halfX, y: centerY - halfY), GeometryPoint(x: centerX + t * halfX, y: centerY + halfY),
                    GeometryPoint(x: centerX - halfX, y: centerY + t * halfY), GeometryPoint(x: centerX + halfX, y: centerY + t * halfY),
                ]
                for point in points where !inside(point) { return false }
            }
            return true
        }
        guard inside(GeometryPoint(x: centerX, y: centerY)) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "constrain: the crop center is outside the valid region")
        }
        var low = 0.0
        var high = min(sourceWidth / a, sourceHeight)
        for _ in 0..<50 {
            let middle = (low + high) / 2
            if contained(middle) { low = middle } else { high = middle }
        }
        for step in 1...16 where !contained(low * Double(step) / 17) {
            throw PhotoError(.invalidInput, safeDiagnostic: "constrain: the valid region is not star-shaped about the crop center")
        }
        return (a * low, low)
    }
}

/// The crop handles (S16 brief section 4): corners and edge midpoints, named as their
/// accessibility identifiers `develop.crop.handle.<raw value>`.
public enum CropHandle: String, Sendable, Hashable, CaseIterable {
    case topLeft = "tl"
    case top = "t"
    case topRight = "tr"
    case right = "r"
    case bottomRight = "br"
    case bottom = "b"
    case bottomLeft = "bl"
    case left = "l"

    /// −1 (the left or top edge moves), +1 (right or bottom) or 0 (that axis is not dragged).
    public var horizontal: Int {
        switch self {
        case .topLeft, .left, .bottomLeft: -1
        case .topRight, .right, .bottomRight: 1
        case .top, .bottom: 0
        }
    }

    public var vertical: Int {
        switch self {
        case .topLeft, .top, .topRight: -1
        case .bottomLeft, .bottom, .bottomRight: 1
        case .left, .right: 0
        }
    }

    public var isCorner: Bool { horizontal != 0 && vertical != 0 }

    /// The handle's position on a rectangle (T fractions).
    public func point(on rect: CropRect) -> (x: Double, y: Double) {
        (horizontal < 0 ? rect.left : (horizontal > 0 ? rect.right : rect.centerX),
         vertical < 0 ? rect.top : (vertical > 0 ? rect.bottom : rect.centerY))
    }

    public static func handle(horizontal: Int, vertical: Int) -> CropHandle? {
        allCases.first { $0.horizontal == horizontal.signum() && $0.vertical == vertical.signum() && !(horizontal == 0 && vertical == 0) }
    }

    /// The T handle shown at this **screen** handle's place when the canvas shows T with the turns
    /// and flip `dihedral` (the crop tool): the screen direction mapped back through `D⁻¹`. The
    /// handles keep their screen meaning (the top handle is always the one at the top).
    public func frameHandle(for dihedral: DihedralTransform) -> CropHandle {
        let inverse = dihedral.matrix.transposed
        let h = inverse.a * horizontal + inverse.b * vertical, v = inverse.c * horizontal + inverse.d * vertical
        return Self.handle(horizontal: h, vertical: v) ?? self
    }

    /// "Top left crop handle" (accessibility label).
    public var label: String {
        switch self {
        case .topLeft: "Top left crop handle"
        case .top: "Top crop handle"
        case .topRight: "Top right crop handle"
        case .right: "Right crop handle"
        case .bottomRight: "Bottom right crop handle"
        case .bottom: "Bottom crop handle"
        case .bottomLeft: "Bottom left crop handle"
        case .left: "Left crop handle"
        }
    }
}

/// The crop tool's edits as pure functions on ``CropValues`` (S16 brief sections 2 and 4). Each
/// returns valid values with the rectangle already resolved: Constrain on never leaves fill
/// inside the rectangle (edges are rounded inward), Constrain off only keeps it inside T.
public enum CropEditing {
    /// The rectangle a handle drag asks for and then gets.
    /// - `point`: the pointer in T fractions.
    /// - `symmetric` (Option): resize about the rectangle's center.
    /// - `toggleLock` (Shift on a corner): the aspect lock is the opposite of the stored one
    ///   for this drag.
    /// With a locked aspect a corner follows the pointer on its dominant axis and an edge drag
    /// keeps the other axis centered. `start` is the rectangle when the drag began (the
    /// reference of the constrain clamp).
    public static func drag(
        _ handle: CropHandle, from start: CropRect, to point: (x: Double, y: Double), crop: CropValues, sourceWidth: Int, sourceHeight: Int,
        symmetric: Bool = false, toggleLock: Bool = false, perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity
    ) -> CropRect {
        let frame = CropFrame(crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
        let minimum = frame.minimumSize
        let locked = crop.aspect.isLocked != (toggleLock && handle.isCorner)
        let px = min(max(point.x, 0), 1), py = min(max(point.y, 0), 1)
        var candidate = start
        if locked {
            let a = max(frame.pixelAspect(start), 1e-6)
            let w = frame.sourceWidth, h = frame.sourceHeight
            // The fixed point: the opposite corner or edge midpoint, or the center (Option).
            let anchorX = symmetric || handle.horizontal == 0 ? start.centerX : (handle.horizontal < 0 ? start.right : start.left)
            let anchorY = symmetric || handle.vertical == 0 ? start.centerY : (handle.vertical < 0 ? start.bottom : start.top)
            // Pixel extents the pointer asks for, measured from the anchor (half extents when the
            // anchor is the center of that axis).
            let spanX = abs(px - anchorX) * w * (symmetric || handle.horizontal == 0 ? 2 : 1)
            let spanY = abs(py - anchorY) * h * (symmetric || handle.vertical == 0 ? 2 : 1)
            var height: Double
            switch (handle.horizontal != 0, handle.vertical != 0) {
            case (true, true): height = max(spanX / a, spanY)
            case (true, false): height = spanX / a
            default: height = spanY
            }
            height = max(height, max(minimum.height * h, minimum.width * w / a))
            let width = height * a
            let fx = width / w, fy = height / h
            let left = symmetric || handle.horizontal == 0 ? anchorX - fx / 2 : (handle.horizontal < 0 ? anchorX - fx : anchorX)
            let top = symmetric || handle.vertical == 0 ? anchorY - fy / 2 : (handle.vertical < 0 ? anchorY - fy : anchorY)
            candidate = CropRect(left: left, top: top, right: left + fx, bottom: top + fy)
            let constrain = crop.constrain
            let isValid: (CropRect) -> Bool = { constrain ? frame.isValid($0) : frame.isInsideWindow($0) }
            return CropConstraint.clamped(from: start, to: candidate, isValid: isValid)
                ?? (crop.constrain ? CropConstraint.fitted(candidate, frame: frame) : CropConstraint.fittedToWindow(candidate, frame: frame))
        }
        if handle.horizontal < 0 {
            candidate.left = min(px, start.right - minimum.width)
            if symmetric { candidate.right = 2 * start.centerX - candidate.left }
        } else if handle.horizontal > 0 {
            candidate.right = max(px, start.left + minimum.width)
            if symmetric { candidate.left = 2 * start.centerX - candidate.right }
        }
        if handle.vertical < 0 {
            candidate.top = min(py, start.bottom - minimum.height)
            if symmetric { candidate.bottom = 2 * start.centerY - candidate.top }
        } else if handle.vertical > 0 {
            candidate.bottom = max(py, start.top + minimum.height)
            if symmetric { candidate.top = 2 * start.centerY - candidate.bottom }
        }
        return clampedPerAxis(from: start, to: candidate, crop: crop, frame: frame)
    }

    /// Dragging inside the rectangle moves the frame over the still photo (ADR-054 item 3).
    public static func move(
        _ start: CropRect, byX dx: Double, y dy: Double, crop: CropValues, sourceWidth: Int, sourceHeight: Int,
        perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity
    ) -> CropRect {
        let frame = CropFrame(crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
        // Inside the window first (a move never changes the size).
        let moveX = min(max(dx, -start.left), 1 - start.right), moveY = min(max(dy, -start.top), 1 - start.bottom)
        return clampedPerAxis(from: start, to: start.offsetBy(dx: moveX, dy: moveY), crop: crop, frame: frame)
    }

    /// Horizontal change first, then vertical, each clamped on its own, so a drag slides along a
    /// boundary instead of stopping at the first contact.
    static func clampedPerAxis(from start: CropRect, to candidate: CropRect, crop: CropValues, frame: CropFrame) -> CropRect {
        let constrain = crop.constrain
        let isValid: (CropRect) -> Bool = { constrain ? frame.isValid($0) : frame.isInsideWindow($0) }
        guard isValid(start) else {
            return crop.constrain ? CropConstraint.fitted(candidate, frame: frame) : CropConstraint.fittedToWindow(candidate, frame: frame)
        }
        let horizontal = CropRect(left: candidate.left, top: start.top, right: candidate.right, bottom: start.bottom)
        let first = CropConstraint.clamped(from: start, to: horizontal, isValid: isValid) ?? start
        let both = CropRect(left: first.left, top: candidate.top, right: first.right, bottom: candidate.bottom)
        return CropConstraint.clamped(from: first, to: both, isValid: isValid) ?? first
    }

    /// Stores an edited rectangle: rounded inward with Constrain on (a valid rectangle stays
    /// valid), to the nearest millionth otherwise.
    public static func setRect(_ rect: CropRect, in crop: CropValues) -> CropValues {
        crop.with(rect: rect, roundingInward: crop.constrain)
    }

    /// With Constrain on, the stored rectangle refitted to the frame (entering the tool, a new
    /// angle); with Constrain off, unchanged.
    /// S16b: `perspective` is the warp the rectangle must be valid under (the general-warp rule).
    public static func resolved(_ crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity) -> CropValues {
        guard crop.constrain else { return crop }
        let frame = CropFrame(crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
        let rect = crop.rect
        if frame.isValid(rect) { return crop }
        return crop.with(rect: CropConstraint.fitted(rect, frame: frame), roundingInward: true)
    }

    /// Reset Crop (⌥⌘R, the crop tool's Reset; ADR-098 results item 3, Lightroom Classic): the whole
    /// frame at angle 0 and the Original aspect, keeping the turns, the flip and Constrain
    /// (``CropValues/frameReset``); with Constrain on under a warp, refitted so no fill appears (S16b).
    /// B1 review F1: the warp is the perspective **and** the lens geometry (S17b); `lens` has no
    /// default so no caller can leave the lens warp out by accident.
    public static func resetFrame(
        _ crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues
    ) -> CropValues {
        resolved(crop.frameReset, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
    }

    /// The angle slider, field, arrows, level tool or a rotate drag: a new angle, clamped to
    /// ±45°. The photo turns **about the crop's center**: the rectangle keeps its size and moves
    /// so that the same source point stays at its center (`d′ = R(θ − θ′)·d` for the center's
    /// offset `d` from the frame center, in pixels; a centered crop does not move). Then the
    /// constrain rule, or with Constrain off the window rule, shrinks it if it must.
    public static func setAngle(
        _ hundredths: Int, in crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity
    ) -> CropValues {
        let updated = crop.with(angleHundredths: hundredths)
        guard updated.angleHundredths != crop.angleHundredths else { return crop }
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let rect = crop.rect
        let dx = (rect.centerX - 0.5) * w, dy = (rect.centerY - 0.5) * h
        let delta = crop.angleRadians - updated.angleRadians
        let movedX = cos(delta) * dx - sin(delta) * dy, movedY = sin(delta) * dx + cos(delta) * dy
        let moved = rect.offsetBy(dx: (movedX - dx) / w, dy: (movedY - dy) / h)
        let frame = CropFrame(updated, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
        return finish(moved, in: updated, frame: frame)
    }

    /// The straighten angle (hundredths of a degree) that levels a reference line drawn from
    /// `start` to `end` in **source** pixels: `φ = atan2(Δy, Δx)` folded into (−90°, 90°]; the
    /// line is taken as a horizontal reference when |φ| ≤ 45° (θ = φ) and as a vertical one
    /// otherwise (θ = φ ∓ 90°); clamped to ±45°. Nil for a line shorter than 2 px.
    /// Fixtures: (0,0)→(1000,30) gives 1.72 (1.71836°); (0,0)→(20,1000) gives −1.15 (−1.14576°).
    public static func straightenAngle(from start: GeometryPoint, to end: GeometryPoint) -> Int? {
        let dx = end.x - start.x, dy = end.y - start.y
        guard (dx * dx + dy * dy).squareRoot() >= 2 else { return nil }
        var phi = atan2(dy, dx) * 180 / .pi
        if phi > 90 { phi -= 180 }
        if phi <= -90 { phi += 180 }
        let theta = abs(phi) <= 45 ? phi : (phi > 0 ? phi - 90 : phi + 90)
        return CropValues.clampAngle(Int((theta * 100).rounded(.toNearestOrAwayFromZero)))
    }

    /// The level tool or ⌘-drag: the angle of ``straightenAngle(from:to:)``, then the constrain
    /// rule. A line that is too short changes nothing.
    ///
    /// S16b: with a perspective the line is given in S′ (the frame after the homography and before
    /// the rotation; S itself without a homography), and the total angle of step 3 it levels
    /// includes the perspective's Rotate, so the crop angle stored is that total minus Rotate
    /// (then clamped to ±45°).
    public static func straighten(
        from start: GeometryPoint, to end: GeometryPoint, in crop: CropValues, sourceWidth: Int, sourceHeight: Int,
        perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity
    ) -> CropValues {
        guard let angle = straightenAngle(from: start, to: end) else { return crop }
        return setAngle(CropValues.clampAngle(angle - perspective.rotateHundredths), in: crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                        perspective: perspective, lens: lens)
    }

    /// The aspect menu: stores the aspect; a locked aspect gives the largest rectangle of that
    /// aspect inside the current one, about its center (it never grows, so a valid rectangle
    /// stays valid).
    public static func setAspect(
        _ aspect: CropAspect, in crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity
    ) -> CropValues {
        let updated = crop.with(aspect: aspect)
        guard let a = updated.aspect.value(sourceWidth: sourceWidth, sourceHeight: sourceHeight) else { return updated }
        let frame = CropFrame(updated, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
        let rect = updated.rect
        var width = rect.width * frame.sourceWidth, height = rect.height * frame.sourceHeight
        if width / height > a { width = height * a } else { height = width / a }
        return finish(centered(rect, width: width, height: height, frame: frame), in: updated, frame: frame)
    }

    /// `X`: the aspect turned by 90° and the rectangle's pixel sides exchanged about its center,
    /// then shrunk to fit.
    public static func swapAspect(in crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity) -> CropValues {
        let updated = crop.with(aspect: crop.aspect.swapped(sourceWidth: sourceWidth, sourceHeight: sourceHeight))
        let frame = CropFrame(updated, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
        let rect = updated.rect
        let swapped = centered(rect, width: rect.height * frame.sourceHeight, height: rect.width * frame.sourceWidth, frame: frame)
        return finish(swapped, in: updated, frame: frame)
    }

    /// `A`: lock off (`free`), or lock to the rectangle's own pixel ratio (`original` when that is
    /// the photo's ratio).
    public static func toggleLock(in crop: CropValues, sourceWidth: Int, sourceHeight: Int) -> CropValues {
        if crop.aspect.isLocked { return crop.with(aspect: .free) }
        let size = GeometryPlan.cropSize(crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let ratio = CropAspect.reduced(width: size.width, height: size.height) ?? nearestRatio(width: size.width, height: size.height)
        if ratio == CropAspect.reduced(width: sourceWidth, height: sourceHeight) { return crop.with(aspect: .original) }
        return crop.with(aspect: ratio)
    }

    /// The Constrain to Image checkbox: on refits the rectangle, off changes nothing else.
    public static func setConstrain(_ on: Bool, in crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity,
        lens: LensCorrectionValues = .identity) -> CropValues {
        resolved(crop.with(constrain: on), sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens)
    }

    /// The closest ratio with both terms ≤ 9999 (continued fractions), for a pixel size whose
    /// own reduced terms are larger.
    static func nearestRatio(width: Int, height: Int) -> CropAspect {
        var x = Double(max(1, width)) / Double(max(1, height))
        var (p0, q0, p1, q1) = (0, 1, 1, 0)
        for _ in 0..<32 {
            let whole = Int(x.rounded(.down))
            let p2 = whole * p1 + p0, q2 = whole * q1 + q0
            if p2 > CropAspect.maximumTerm || q2 > CropAspect.maximumTerm { break }
            (p0, q0, p1, q1) = (p1, q1, p2, q2)
            let fraction = x - Double(whole)
            if fraction < 1e-12 { break }
            x = 1 / fraction
        }
        return CropAspect.reduced(width: max(1, p1), height: max(1, q1)) ?? .free
    }

    static func centered(_ rect: CropRect, width: Double, height: Double, frame: CropFrame) -> CropRect {
        let minimum = frame.minimumSize
        // Both sides at least the minimum, keeping the aspect.
        let grow = max(1, max(minimum.width * frame.sourceWidth / max(width, .leastNormalMagnitude),
                              minimum.height * frame.sourceHeight / max(height, .leastNormalMagnitude)))
        let fx = width * grow / frame.sourceWidth, fy = height * grow / frame.sourceHeight
        return CropRect(left: rect.centerX - fx / 2, top: rect.centerY - fy / 2, right: rect.centerX + fx / 2, bottom: rect.centerY + fy / 2)
    }

    static func finish(_ rect: CropRect, in crop: CropValues, frame: CropFrame) -> CropValues {
        let fitted = crop.constrain ? CropConstraint.fitted(rect, frame: frame) : CropConstraint.fittedToWindow(rect, frame: frame)
        return crop.with(rect: fitted, roundingInward: crop.constrain)
    }
}
