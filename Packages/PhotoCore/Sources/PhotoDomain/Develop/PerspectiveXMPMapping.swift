import Foundation

/// Lightroom's manual Transform fields as an importer read them from XMP (`crs:` namespace; Q05
/// field table FT-192…199), already parsed into numbers. Absent fields are nil. The `Upright*`
/// bookkeeping fields (FT-200…210) are inert while `PerspectiveUpright` is 0 and are not part of
/// it.
public struct LightroomPerspectiveFields: Sendable, Hashable {
    /// `crs:PerspectiveVertical` (FT-192), −100…100.
    public var vertical: Double?
    /// `crs:PerspectiveHorizontal` (FT-193), −100…100.
    public var horizontal: Double?
    /// `crs:PerspectiveRotate` (FT-194), degrees −10…10.
    public var rotate: Double?
    /// `crs:PerspectiveScale` (FT-195), 50…150 (default 100).
    public var scale: Double?
    /// `crs:PerspectiveAspect` (FT-196), −100…100.
    public var aspect: Double?
    /// `crs:PerspectiveX` / `crs:PerspectiveY` (FT-197, FT-198), −100…100.
    public var x: Double?
    public var y: Double?
    /// `crs:PerspectiveUpright` (FT-199): 0 or absent is off; anything else is an automatic or
    /// guided Upright mode this build does not have (DV-L07).
    public var upright: Int?

    public init(
        vertical: Double? = nil, horizontal: Double? = nil, rotate: Double? = nil, scale: Double? = nil, aspect: Double? = nil, x: Double? = nil,
        y: Double? = nil, upright: Int? = nil
    ) {
        self.vertical = vertical
        self.horizontal = horizontal
        self.rotate = rotate
        self.scale = scale
        self.aspect = aspect
        self.x = x
        self.y = y
        self.upright = upright
    }
}

/// The result of mapping Lightroom Transform fields. It is always labeled unverified.
public struct PerspectiveXMPImport: Sendable, Hashable {
    /// The manual sliders as `perspective` v1 (identity when every field was at its default).
    public let perspective: PerspectiveValues
    /// "perspective mapping unverified": shown in the import report of every imported Transform.
    public let label: String
    /// True when the source used an Upright mode: the photo imports, but its Transform is
    /// reported as **unsupported** (the manual values alone would not reproduce it).
    public let uprightUnsupported: Bool
    /// What was assumed or adjusted for this photo (plain sentences for the report).
    public let notes: [String]
}

/// Lightroom Transform → `perspective` v1 (**import only, structural, unverified**; S16 brief
/// section 7, FT-192…199). It sits next to ``CropXMPMapping`` for the same reason: pure value math
/// on already parsed fields, consumed by S22 (presets, sidecars) and S23 (catalogs).
///
/// - Every number is taken in Lightroom's slider units and rounded to ours
///   (``PerspectiveField``): whole units for Vertical, Horizontal, Aspect and Scale, tenths for
///   Rotate and the offsets. A value outside its range is clamped, with a note.
/// - The values become `perspective` **version 2** (ADR-099.2a/099.3): Rotate, Aspect and the X/Y
///   offsets render with Lightroom's response measured in E-LRP batch 1 (``PerspectiveModel``).
///   Vertical and Horizontal keep the candidate keystone, whose centring and scale differ from
///   Lightroom's (a card, ADR-099.2c), so equal numbers still do not mean equal pixels for them.
///   Every import carries the label.
/// - A non-zero `PerspectiveUpright` makes the import **unsupported** (never silently dropped).
///
/// **Export:** nothing writes `Perspective*` until E-PERSP has settled the signs (``exportStatus``).
public enum PerspectiveXMPMapping {
    public static let unverifiedLabel = "perspective mapping unverified"
    public static let exportStatus = "not written: the Transform mapping is unverified (E-PERSP)"
    public static let uprightNote = "Lightroom's Upright (automatic or guided) is not available in this build; the Transform was not applied."

    /// Maps the fields; nil when no field is present.
    public static func importPerspective(_ fields: LightroomPerspectiveFields) -> PerspectiveXMPImport? {
        let present: [Double?] = [fields.vertical, fields.horizontal, fields.rotate, fields.scale, fields.aspect, fields.x, fields.y]
        guard present.contains(where: { $0 != nil }) || fields.upright != nil else { return nil }
        var notes = ["Lightroom's Transform maps onto OP-PERSPECTIVE-2: Rotate, Aspect and X/Y offsets as measured against Lightroom (E-LRP batch 1); the Vertical/Horizontal keystone is unverified."]
        if let upright = fields.upright, upright != 0 {
            notes.append(uprightNote)
            return PerspectiveXMPImport(perspective: .identity, label: unverifiedLabel, uprightUnsupported: true, notes: notes)
        }
        var values = PerspectiveValues.identity
        let mapped: [(PerspectiveField, Double?)] = [
            (.vertical, fields.vertical), (.horizontal, fields.horizontal), (.rotate, fields.rotate), (.scale, fields.scale),
            (.aspect, fields.aspect), (.x, fields.x), (.y, fields.y),
        ]
        for (field, number) in mapped {
            guard let number else { continue }
            guard number.isFinite else {
                notes.append("\(field.label) was not a finite number and was ignored.")
                continue
            }
            let scaled = (number * Double(field.unitsPerDisplayUnit)).rounded(.toNearestOrAwayFromZero)
            if abs(scaled - number * Double(field.unitsPerDisplayUnit)) > 1e-9 {
                notes.append("\(field.label) was rounded to \(field.unitsPerDisplayUnit == 10 ? "0.1" : "1").")
            }
            let stored = Int(max(min(scaled, 1e6), -1e6))
            if stored != field.clamp(stored) { notes.append("\(field.label) was outside its range and was clamped.") }
            values = values.with(field, stored)
        }
        return PerspectiveXMPImport(perspective: values, label: unverifiedLabel, uprightUnsupported: false, notes: notes)
    }

    // MARK: Lightroom's frame (E-LRP batch 2, F3)

    /// Lightroom's Transform numbers on a photo whose file is shown with EXIF orientation `orientation`, as values
    /// of our frame S (the oriented source).
    ///
    /// **Lightroom stores the Transform in the unrotated sensor frame** (E-LRP batch 2, source K2: an orientation-8
    /// R7 file; Lightroom 15.5, installation): `PerspectiveAspect` −50 narrowed the *displayed* width and
    /// stretched its height (the sensor's x became the displayed y), `PerspectiveVertical` +50 enlarged the displayed
    /// **right** side (the sensor's bottom), and `PerspectiveRotate` +5 turned the content as on a landscape file.
    /// The same holds for radial masks (ADR-098 results item 7) and crops (``CropXMPMapping``).
    ///
    /// The map is the conjugation `H_S = M · H_sensor · M⁻¹` by the orientation's signed permutation `M` (centred
    /// coordinates, y down), written on the slider values, so the operator itself is unchanged:
    /// - Vertical and Horizontal are tilts about the sensor's x and y axes; they become tilts about `M·x` and `M·y`,
    ///   by the same angle for a turn and the opposite angle for a flip (`det M = −1`). A quarter turn exchanges them.
    /// - Rotate keeps its value under a turn and changes sign under a flip.
    /// - Aspect keeps its value when the axes stay, and changes sign when a quarter turn exchanges them.
    /// - The X/Y offset vector goes through `M` (version 2: X right, Y up; version 1: X right, Y down); each is a
    ///   fraction of its own axis, and the axes exchange with the offsets.
    /// - Scale is unchanged.
    ///
    /// Exact (an integer permutation of the values) except for two documented approximations: a quarter turn with
    /// both Vertical and Horizontal non-zero reverses the order of the two tilts (the model's product is
    /// `R_x(Vertical) · R_y(Horizontal)`), and version 2's Aspect scales are not exactly odd in Aspect (E-LRP batch 1's two points), so a quarter
    /// turn moves the corners of a 6,960 × 4,640 frame by up to 1.5 px at Aspect ±50 (6 px at ±100).
    /// `orientation` `.up` returns the values unchanged.
    public static func displayed(_ sensor: PerspectiveValues, orientation: ExifOrientation) -> PerspectiveValues {
        conjugated(sensor, by: DihedralTransform(orientation))
    }

    /// The inverse of ``displayed(_:orientation:)``: values of our frame S as Lightroom's sensor-frame numbers.
    public static func sensor(_ displayed: PerspectiveValues, orientation: ExifOrientation) -> PerspectiveValues {
        conjugated(displayed, by: DihedralTransform(orientation).inverse)
    }

    /// The values that render, in the frame `element` takes a frame F to, what `values` render in F (see
    /// ``displayed(_:orientation:)``). The recorded version is kept.
    static func conjugated(_ values: PerspectiveValues, by element: DihedralTransform) -> PerspectiveValues {
        guard !element.isIdentity, !values.isIdentity else { return values }
        let m = element.matrix
        let det = m.determinant
        // Tilt "angles" in slider units: alpha about x (Vertical), beta about y (Horizontal).
        let verticalSign = PerspectiveModel.verticalSign < 0 ? -1 : 1, horizontalSign = PerspectiveModel.horizontalSign < 0 ? -1 : 1
        let alpha = verticalSign * values.vertical, beta = horizontalSign * values.horizontal
        // A tilt about axis n by angle t becomes a tilt about M·n by det·t; M·x = (a, c), M·y = (b, d).
        let newAlpha: Int, newBeta: Int, aspect: Int
        if m.a != 0 {
            newAlpha = m.a * det * alpha
            newBeta = m.d * det * beta
            aspect = values.aspect
        } else {
            newBeta = m.c * det * alpha
            newAlpha = m.b * det * beta
            aspect = -values.aspect
        }
        // The offset vector in each axis's own units (version 2's Y is up).
        let ySign = values.version == 1 ? 1 : -1
        let offset = m.applied(toX: Double(values.xTenths), y: Double(ySign * values.yTenths))
        // Every field is a sign change or exchange of a value in a symmetric range, so the result is always valid.
        return (try? PerspectiveValues(
            vertical: verticalSign * newAlpha, horizontal: horizontalSign * newBeta, rotateTenths: det * values.rotateTenths, aspect: aspect,
            scale: values.scale, xTenths: Int(offset.x), yTenths: ySign * Int(offset.y), version: values.version
        )) ?? values
    }
}
