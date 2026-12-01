import Foundation

/// Lightroom's crop fields as an importer read them from XMP (`crs:` namespace; Q05 field table
/// FT-152…164), already parsed into numbers. Absent fields are nil. The inert `CropWidth`,
/// `CropHeight` and `CropUnit(s)` (FT-160…163) are not part of it: they are derived and ignored.
public struct LightroomCropFields: Sendable, Hashable {
    /// `crs:HasCrop` (FT-152).
    public var hasCrop: Bool?
    /// `crs:CropLeft/Top/Right/Bottom` (FT-153…156), fractions.
    public var left: Double?
    public var top: Double?
    public var right: Double?
    public var bottom: Double?
    /// `crs:CropAngle` (FT-157), degrees.
    public var angle: Double?
    /// `crs:CropConstrainToWarp` (FT-159).
    public var constrainToWarp: Bool?
    /// `crs:CropConstrainAspectRatio` (FT-158).
    public var constrainAspectRatio: Bool?
    /// `tiff:Orientation` of the sidecar (FT-164), 1…8.
    public var tiffOrientation: Int?

    public init(
        hasCrop: Bool? = nil, left: Double? = nil, top: Double? = nil, right: Double? = nil, bottom: Double? = nil, angle: Double? = nil,
        constrainToWarp: Bool? = nil, constrainAspectRatio: Bool? = nil, tiffOrientation: Int? = nil
    ) {
        self.hasCrop = hasCrop
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
        self.angle = angle
        self.constrainToWarp = constrainToWarp
        self.constrainAspectRatio = constrainAspectRatio
        self.tiffOrientation = tiffOrientation
    }

    /// The edges are read when `HasCrop` is true or when any Crop edge or angle is present;
    /// `HasCrop` false means no crop (FT-152).
    public var readsCrop: Bool {
        if hasCrop == false { return false }
        return hasCrop == true || left != nil || top != nil || right != nil || bottom != nil || angle != nil
    }
}

/// What Lightroom's crop numbers may mean (S16 brief section 6; Q05 OQ-13). H1–H3 were the
/// candidates before any measurement; **H4 is what E-LRP batch 1 measured** (ADR-099.2a) on a
/// landscape file: Lightroom's exports of A-213 (0.1…0.9 at +5°), A-214 (0.15…0.85 at −10°) and A-215
/// (0…1 at +5°) have exactly the sizes H4 predicts (5,870 × 3,212; 4,164 × 3,978; 6,667 × 3,649 on
/// a 6,960 × 4,640 frame), and their angle has our sign. **H5, the default since crs-map/7, is H4 in
/// the unrotated sensor frame** (E-LRP batch 2, F4): on portrait files the same full-frame +7.5° crop
/// was 3,243 × 6,593 (V1, orientation 8) and 2,796 × 5,684 (V2), which only the sensor frame gives.
public enum CropXMPHypothesis: String, Sendable, Hashable, CaseIterable, Codable {
    /// H1: the edges are fractions of the frame rotated about its center (our T), in the
    /// **displayed** orientation (after the sidecar's orientation).
    case rotatedFrameDisplayed = "H1"
    /// H2: the same, in the **unrotated sensor** frame (before any EXIF orientation).
    case rotatedFrameSensor = "H2"
    /// H3: the edges are the axis-aligned **bounding box** of the rotated rectangle in the
    /// displayed, unrotated frame.
    case boundingBox = "H3"
    /// H4 (measured, E-LRP batch 1): `(CropLeft, CropTop)` and `(CropRight, CropBottom)` are the
    /// rotated rectangle's **top-left and bottom-right corners**, as fractions of the displayed,
    /// unrotated frame, and its sides are turned by `CropAngle` (our sign). A rectangle that would
    /// leave the photo is shrunk about its centre until it fits, as Lightroom renders it (observed
    /// for centred rectangles only; ``CropXMPMapping/rectangle(fromCorners:angleDegrees:frameWidth:frameHeight:)``).
    case cornersDisplayed = "H4"
    /// H5 (measured, E-LRP batch 2; the default): H4's corners, angle and shrink-to-fit in the photo's
    /// **unrotated sensor frame** (before its EXIF orientation), then taken into S through the
    /// orientation like H2 (a flip reverses the angle). On a file shown as stored (EXIF 1) and without
    /// a sidecar orientation it is H4.
    /// Lightroom keeps radial masks (ADR-098 results item 7) and the Transform
    /// (``PerspectiveXMPMapping/displayed(_:orientation:)``) in the same frame.
    case cornersSensor = "H5"
}

/// The result of mapping Lightroom crop fields. It is always labeled unverified.
public struct CropXMPImport: Sendable, Hashable {
    public let crop: CropValues
    public let hypothesis: CropXMPHypothesis
    /// "crop mapping unverified": shown in the import report of every imported crop.
    public let label: String
    /// What was assumed or adjusted for this photo (plain sentences for the report).
    public let notes: [String]
}

/// Lightroom crop → `crop` v1 (**import only, structural, unverified**; S16 brief section 6).
///
/// S16 supplies the mapping; the XMP readers of S22 (presets and sidecars) and S23 (catalogs)
/// consume it. It lives in PhotoDomain because it is pure value math on already parsed fields
/// and S22a's `PhotoInterchange` target does not exist in this slice's base: S22a can call it
/// from, or move it to, `PhotoInterchange/XMP/CropXMPMapping.swift` unchanged.
///
/// **Export:** nothing writes `Crop*` until E-XMP-CROP passes (``exportStatus``).
///
/// INT-3: S22a's preset classifier consumes it through ``presetCrop(_:)`` and
/// ``applyingPresetCrop(_:onto:)`` (a preset has no orientation, so the mapping is photo-free).
public enum CropXMPMapping {
    public static let unverifiedLabel = "crop mapping unverified"
    /// E-LRP batch 2 (crs-map/7): H5, H4 in the sensor frame (was H4, measured in E-LRP batch 1 on
    /// landscape files only; before that H1, unmeasured).
    public static let defaultHypothesis = CropXMPHypothesis.cornersSensor
    public static let exportStatus = "not written: the crop mapping is unverified (E-XMP-CROP)"
    /// Our positive angle turns the content counterclockwise. Lightroom's `CropAngle` has the same
    /// sign (E-LRP batch 1, A-213…A-215: the rectangle's top side runs along `(cos θ, sin θ)` in the
    /// displayed frame, y down, as our T's x axis does).
    public static let defaultAngleSign = 1.0
    /// The note of an H4 rectangle that left the photo and was shrunk about its centre.
    public static let shrunkNote = "The rotated crop reached outside the photo and was shrunk about its centre, as Lightroom shows it."

    /// Maps the fields onto a photo whose file has EXIF orientation `exifOrientation` and whose
    /// oriented source (our frame S) is `sourceWidth × sourceHeight`.
    ///
    /// - The quarter turns and flip are `D = tiffOrientation ∘ exifOrientation⁻¹` (FT-164,
    ///   unverified); without a sidecar orientation there is none.
    /// - The angle is clamped to ±45° and rounded to 0.01°; a flip in the frame change of a
    ///   hypothesis reverses its sign.
    /// - Edges are clamped into the frame and stored as given (rounded to millionths): the
    ///   constrain solver is **not** run, so an import never changes Lightroom's rectangle.
    /// - `CropConstrainAspectRatio` true locks the aspect to the rectangle's own ratio.
    /// Returns nil when the fields describe no crop and no orientation change.
    public static func importCrop(
        _ fields: LightroomCropFields, exifOrientation: ExifOrientation, sourceWidth: Int, sourceHeight: Int,
        hypothesis: CropXMPHypothesis = defaultHypothesis, angleSign: Double = defaultAngleSign
    ) -> CropXMPImport? {
        var notes: [String] = ["Lightroom's crop convention is unverified (hypothesis \(hypothesis.rawValue))."]
        var dihedral = DihedralTransform.identity
        if let tiff = fields.tiffOrientation {
            let displayed = ExifOrientation(normalizing: tiff)
            dihedral = DihedralTransform(exifOrientation).inverse.followed(by: DihedralTransform(displayed))
            if !dihedral.isIdentity { notes.append("The sidecar orientation differs from the file's: imported as a rotation or flip (unverified).") }
        }
        guard fields.readsCrop else {
            guard !dihedral.isIdentity, let crop = try? CropValues(dihedral: dihedral, constrain: fields.constrainToWarp ?? false) else { return nil }
            return CropXMPImport(crop: crop, hypothesis: hypothesis, label: unverifiedLabel, notes: notes)
        }
        var rect = CropRect(left: fields.left ?? 0, top: fields.top ?? 0, right: fields.right ?? 1, bottom: fields.bottom ?? 1)
        var angle = (fields.angle ?? 0) * angleSign
        guard rect.left.isFinite, rect.top.isFinite, rect.right.isFinite, rect.bottom.isFinite, angle.isFinite else { return nil }
        switch hypothesis {
        case .rotatedFrameDisplayed:
            // Displayed frame → T: undo our D (the rectangle is stored before the turns).
            (rect, angle) = mapped(rect, angle: angle, through: dihedral.inverse)
        case .rotatedFrameSensor:
            // Sensor frame → S: apply the file's EXIF orientation.
            (rect, angle) = mapped(rect, angle: angle, through: DihedralTransform(exifOrientation))
        case .boundingBox:
            (rect, angle) = mapped(rect, angle: angle, through: dihedral.inverse)
            if let inner = rectangle(fromBoundingBox: rect, angleDegrees: angle, sourceWidth: Double(sourceWidth), sourceHeight: Double(sourceHeight)) {
                rect = inner
            } else {
                notes.append("The bounding-box hypothesis has no unique rectangle at this angle; the edges were kept as given.")
            }
        case .cornersDisplayed:
            // The corners are converted in the displayed frame (D(S): its sides exchanged for odd
            // quarter turns), then taken back to T through D like H1.
            let frame = dihedral.outputSize(width: sourceWidth, height: sourceHeight)
            let clampedAngle = min(max(angle, -45), 45)
            if let converted = rectangle(fromCorners: rect, angleDegrees: clampedAngle, frameWidth: Double(frame.width), frameHeight: Double(frame.height)) {
                rect = converted.rect
                if converted.shrunk { notes.append(shrunkNote) }
            } else {
                notes.append("The corner hypothesis has no rectangle for these edges at this angle; the edges were kept as given.")
            }
            (rect, angle) = mapped(rect, angle: angle, through: dihedral.inverse)
        case .cornersSensor:
            // The corners are converted in the sensor frame (S before the file's orientation: its sides
            // exchanged for EXIF 5…8), then taken into S through the orientation like H2.
            let element = DihedralTransform(exifOrientation)
            let frame = element.inverse.outputSize(width: sourceWidth, height: sourceHeight)
            if let converted = rectangle(fromCorners: rect, angleDegrees: min(max(angle, -45), 45), frameWidth: Double(frame.width),
                                         frameHeight: Double(frame.height)) {
                rect = converted.rect
                if converted.shrunk { notes.append(shrunkNote) }
            } else {
                notes.append("The corner hypothesis has no rectangle for these edges at this angle; the edges were kept as given.")
            }
            (rect, angle) = mapped(rect, angle: angle, through: element)
        }
        if abs(angle) > 45 { notes.append("The crop angle was outside ±45° and was clamped.") }
        let hundredths = CropValues.clampAngle(Int((angle * 100).rounded(.toNearestOrAwayFromZero)))
        let ordered = CropRect(left: min(rect.left, rect.right), top: min(rect.top, rect.bottom), right: max(rect.left, rect.right),
                               bottom: max(rect.top, rect.bottom))
        if ordered.left < 0 || ordered.top < 0 || ordered.right > 1 || ordered.bottom > 1 {
            notes.append("The crop edges were outside the frame and were clamped.")
        }
        // ADR-067: CropConstrainToWarp maps to the one per-photo flag; absent means off (Lightroom's default).
        let constrain = fields.constrainToWarp ?? false
        guard let base = try? CropValues(angleHundredths: hundredths, aspect: .free, dihedral: dihedral, constrain: constrain) else { return nil }
        var crop = base.with(rect: ordered, roundingInward: false)
        if fields.constrainAspectRatio == true {
            crop = CropEditing.toggleLock(in: crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        }
        if crop.isIdentity { return nil }
        return CropXMPImport(crop: crop, hypothesis: hypothesis, label: unverifiedLabel, notes: notes)
    }

    // MARK: Presets (INT-3)

    /// A develop preset's crop as `crop` values: Lightroom's own numbers (the corners and the angle,
    /// H4/H5, which take them in the displayed or the sensor frame), kept photo-free because a preset
    /// carries no `tiff:Orientation` and no frame size; ``applyingPresetCrop(_:onto:source:)``
    /// converts them on the photo. Structural and **unverified** like every crop import (E-XMP-CROP).
    /// `HasCrop` false is "no crop": the full frame at 0°. Nil when the fields describe no crop
    /// (only `CropConstrainToWarp` present, for example). `CropConstrainAspectRatio` is metadata
    /// in the field table and is not used; the Constrain flag is a setting of its own.
    public static func presetCrop(_ fields: LightroomCropFields) -> CropValues? {
        if fields.hasCrop == false { return .identity }
        guard fields.readsCrop else { return nil }
        let photoIndependent = LightroomCropFields(
            hasCrop: fields.hasCrop, left: fields.left, top: fields.top, right: fields.right, bottom: fields.bottom, angle: fields.angle
        )
        // Without an orientation, H1 and a 1 × 1 frame keep Lightroom's numbers as given (independent of the
        // photo); the H4/H5 conversion needs the photo's frame and happens when the crop is applied.
        return importCrop(photoIndependent, exifOrientation: .up, sourceWidth: 1, sourceHeight: 1, hypothesis: .rotatedFrameDisplayed)?.crop
            ?? .identity
    }

    /// A preset crop (``presetCrop(_:)``) applied to a photo whose crop is `destination`: the
    /// rectangle and angle are taken from the displayed frame into T through the photo's own
    /// quarter turns and flip (as H1 does for a sidecar orientation), which are kept, as is its
    /// Constrain flag. The full frame at 0° clears the crop and keeps the turns.
    ///
    /// ADR-099.2a: with the photo's oriented source size (`source`) a turned rectangle is first
    /// converted from Lightroom's corners (H4, measured) in the displayed frame; without it the
    /// numbers are taken as H1 (unchanged behaviour, wrong size for a turned rectangle). At 0° both
    /// are the same rectangle.
    ///
    /// E-LRP batch 2 (F4, crs-map/7): when `source` also names the orientation that shows the sensor
    /// frame as S (``GeometrySourceSize/sensorOrientation``), the corners are Lightroom's in the
    /// **unrotated sensor frame** (H5): converted there and taken into S through that orientation; the
    /// photo's own turns and flip are kept and applied after the crop, as Lightroom applies its
    /// orientation after its crop. With orientation 1 and no turns this is the H4 rectangle bit for bit.
    public static func applyingPresetCrop(_ preset: CropValues, onto destination: CropValues, source: GeometrySourceSize? = nil) -> CropValues {
        let dihedral = destination.dihedral
        if preset.isFullFrame, preset.angleHundredths == 0 {
            return CropValues.identity.with(dihedral: dihedral).with(constrain: destination.constrain)
        }
        let rect: CropRect, angle: Double
        if let source, let orientation = source.sensorOrientation {
            let element = DihedralTransform(orientation)
            var corners = preset.rect
            if preset.angleHundredths != 0 {
                let frame = element.inverse.outputSize(width: source.width, height: source.height)
                if let converted = rectangle(fromCorners: corners, angleDegrees: preset.angleDegrees, frameWidth: Double(frame.width),
                                             frameHeight: Double(frame.height)) {
                    corners = converted.rect
                }
            }
            (rect, angle) = mapped(corners, angle: preset.angleDegrees, through: element)
        } else {
            var corners = preset.rect
            if let source, preset.angleHundredths != 0 {
                let frame = dihedral.outputSize(width: source.width, height: source.height)
                if let converted = rectangle(fromCorners: corners, angleDegrees: preset.angleDegrees, frameWidth: Double(frame.width),
                                             frameHeight: Double(frame.height)) {
                    corners = converted.rect
                }
            }
            (rect, angle) = mapped(corners, angle: preset.angleDegrees, through: dihedral.inverse)
        }
        let hundredths = CropValues.clampAngle(Int((angle * 100).rounded(.toNearestOrAwayFromZero)))
        guard let base = try? CropValues(angleHundredths: hundredths, aspect: .free, dihedral: dihedral, constrain: destination.constrain) else {
            return destination
        }
        return base.with(rect: rect, roundingInward: false)
    }

    /// A rectangle and angle given in a frame that is `element` away from ours: the rectangle's
    /// centered coordinates go through the element's matrix (an axis-aligned rectangle stays one)
    /// and a flip reverses the angle's sign.
    static func mapped(_ rect: CropRect, angle: Double, through element: DihedralTransform) -> (CropRect, Double) {
        let matrix = element.matrix
        let a = matrix.applied(toX: rect.left - 0.5, y: rect.top - 0.5), b = matrix.applied(toX: rect.right - 0.5, y: rect.bottom - 0.5)
        let mapped = CropRect(left: min(a.x, b.x) + 0.5, top: min(a.y, b.y) + 0.5, right: max(a.x, b.x) + 0.5, bottom: max(a.y, b.y) + 0.5)
        return (mapped, element.flipH ? -angle : angle)
    }

    /// H4: the T rectangle (fractions of the frame, centred coordinates turned back by −θ) of
    /// Lightroom's corners. With `P₁ = (left·W, top·H)`, `P₂ = (right·W, bottom·H)` (pixels of the
    /// displayed frame, y down), `d = P₂ − P₁`, `u = (cos θ, sin θ)` and `v = (−sin θ, cos θ)`, the
    /// rectangle is `w = d·u` wide and `h = d·v` high about `C = (P₁ + P₂)/2`. When a corner
    /// `C ± (w/2)·u ± (h/2)·v` leaves `[0, W] × [0, H]`, `w` and `h` are scaled by the largest
    /// `s < 1` that brings every corner inside (Lightroom's render of A-214/A-215: shrunk about the
    /// centre; only centred rectangles were observed, so the rule for others is unverified). Its
    /// centre in T is `c + R(−θ)(C − c)`. Nil when `w` or `h` is not positive, or the centre is
    /// outside the frame. At θ = 0 the rectangle is returned unchanged (bit for bit).
    public static func rectangle(fromCorners corners: CropRect, angleDegrees: Double, frameWidth w: Double, frameHeight h: Double)
        -> (rect: CropRect, shrunk: Bool)? {
        guard angleDegrees != 0 else { return (corners, false) }
        let theta = angleDegrees * .pi / 180
        let cosine = cos(theta), sine = sin(theta)
        let dx = (corners.right - corners.left) * w, dy = (corners.bottom - corners.top) * h
        var width = dx * cosine + dy * sine
        var height = -dx * sine + dy * cosine
        let centerX = (corners.left + corners.right) / 2 * w, centerY = (corners.top + corners.bottom) / 2 * h
        guard width > 0, height > 0, centerX > 0, centerX < w, centerY > 0, centerY < h, width.isFinite, height.isFinite else { return nil }
        // Every corner's offset from C, and the largest scale that keeps all four inside the frame.
        var scale = 1.0
        for (a, b) in [(1.0, 1.0), (1.0, -1.0), (-1.0, 1.0), (-1.0, -1.0)] {
            let ox = a * width / 2 * cosine - b * height / 2 * sine
            let oy = a * width / 2 * sine + b * height / 2 * cosine
            if ox > 0 { scale = min(scale, (w - centerX) / ox) } else if ox < 0 { scale = min(scale, -centerX / ox) }
            if oy > 0 { scale = min(scale, (h - centerY) / oy) } else if oy < 0 { scale = min(scale, -centerY / oy) }
        }
        let shrunk = scale < 1
        if shrunk {
            width *= scale
            height *= scale
        }
        // The centre in T: c + R(−θ)(C − c).
        let ex = centerX - w / 2, ey = centerY - h / 2
        let tx = w / 2 + cosine * ex + sine * ey, ty = h / 2 - sine * ex + cosine * ey
        let rect = CropRect(left: (tx - width / 2) / w, top: (ty - height / 2) / h, right: (tx + width / 2) / w, bottom: (ty + height / 2) / h)
        return (rect, shrunk)
    }

    /// H3: the T rectangle whose rotation by the angle has this bounding box in S. With
    /// `B_w = w|cos θ| + h|sin θ|` and `B_h = w|sin θ| + h|cos θ|` (pixels), `w` and `h` follow
    /// unless `cos²θ = sin²θ` (45°), where the box does not determine them. The rectangle's
    /// center is the box's center, taken back into T. Nil when there is no positive solution.
    static func rectangle(fromBoundingBox box: CropRect, angleDegrees: Double, sourceWidth w: Double, sourceHeight h: Double) -> CropRect? {
        let theta = angleDegrees * .pi / 180
        let cosine = abs(cos(theta)), sine = abs(sin(theta))
        let denominator = cosine * cosine - sine * sine
        guard abs(denominator) > 1e-6 else { return nil }
        let boxWidth = box.width * w, boxHeight = box.height * h
        let width = (boxWidth * cosine - boxHeight * sine) / denominator
        let height = (boxHeight * cosine - boxWidth * sine) / denominator
        guard width > 0, height > 0 else { return nil }
        // The box center in S pixels relative to the center, rotated back by −θ into T.
        let dx = (box.centerX - 0.5) * w, dy = (box.centerY - 0.5) * h
        let tx = cos(theta) * dx + sin(theta) * dy, ty = -sin(theta) * dx + cos(theta) * dy
        let cx = 0.5 + tx / w, cy = 0.5 + ty / h
        return CropRect(left: cx - width / w / 2, top: cy - height / h / 2, right: cx + width / w / 2, bottom: cy + height / h / 2)
    }
}
