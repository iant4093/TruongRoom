import Foundation

/// One slider of the Transform panel (S16b; Lightroom's manual Transform, Q05 field table
/// FT-192…198): Vertical, Horizontal, Rotate, Aspect, Scale, X Offset, Y Offset.
///
/// **Units.** Vertical, Horizontal and Aspect are integers −100…100, Scale an integer 50…150
/// (default 100). Rotate is held in **tenths of a degree** (−100…100, i.e. −10.0…+10.0°) and the
/// two offsets in **tenths** of their slider unit (−1000…1000, i.e. −100.0…+100.0), so the one
/// decimal Lightroom shows on those three rows is exact. These units are an S16b choice (listed
/// in ``PerspectiveModel/openChoices``); Lightroom's own step sizes are unverified.
public enum PerspectiveField: String, Sendable, Hashable, CaseIterable, Codable {
    case vertical
    case horizontal
    case rotate
    case aspect
    case scale
    case x
    case y

    /// Lightroom's row order (document 33: the Transform panel after Lens Corrections).
    public static let displayOrder: [PerspectiveField] = [.vertical, .horizontal, .rotate, .aspect, .scale, .x, .y]

    /// The row title ("Vertical", "X Offset").
    public var label: String {
        switch self {
        case .vertical: "Vertical"
        case .horizontal: "Horizontal"
        case .rotate: "Rotate"
        case .aspect: "Aspect"
        case .scale: "Scale"
        case .x: "X Offset"
        case .y: "Y Offset"
        }
    }

    /// The history label of one gesture on the row ("Transform Vertical"; menus read
    /// "Undo Transform Vertical"). The prefix keeps "Rotate" apart from Rotate Left/Right.
    public var historyLabel: String { "Transform \(label)" }

    /// The slider row's control identifier (`transform.vertical`; accessibility id
    /// `develop.transform.vertical`).
    public var controlID: String { "transform.\(rawValue)" }

    /// Stored units per displayed unit: 10 for the rows shown with one decimal.
    public var unitsPerDisplayUnit: Int {
        switch self {
        case .rotate, .x, .y: 10
        case .vertical, .horizontal, .aspect, .scale: 1
        }
    }

    public var minimum: Int {
        switch self {
        case .vertical, .horizontal, .aspect, .rotate: -100
        case .scale: 50
        case .x, .y: -1000
        }
    }

    public var maximum: Int {
        switch self {
        case .vertical, .horizontal, .aspect, .rotate: 100
        case .scale: 150
        case .x, .y: 1000
        }
    }

    public var defaultValue: Int { self == .scale ? 100 : 0 }

    /// Arrow-key step and Shift+arrow fine step in stored units (the app's convention: Shift is
    /// the fine step; ADR-039). Integer rows 5 and 1; Rotate 0.5° and 0.1°; offsets 5.0 and 0.1.
    public var keyboardStep: Int {
        switch self {
        case .vertical, .horizontal, .aspect, .scale, .rotate: 5
        case .x, .y: 50
        }
    }

    public var fineStep: Int { 1 }

    /// The Shift step of a selected row (ADR-085; ADR-098 results item 1): Lightroom's 4× on the rows whose
    /// step is 5 shown units (Vertical, Horizontal, Aspect, Scale 5 → 20; X/Y Offset 5.0 → 20.0); Rotate,
    /// whose step is 0.5°, keeps its documented 5× (2.5°). Not observed on Transform rows: unverified.
    public var largeKeyboardStep: Int {
        self == .rotate ? 5 * keyboardStep : SliderKeySteps.large(keyboardStep)
    }

    public func clamp(_ value: Int) -> Int { min(max(value, minimum), maximum) }

    /// "+12", "-3", "0", "100" (Scale has no sign), "+1.5°", "-0.3°", "+12.5" (ASCII sign).
    public func displayText(_ value: Int) -> String {
        let body: String
        if unitsPerDisplayUnit == 10 {
            let magnitude = abs(value)
            body = "\(magnitude / 10).\(magnitude % 10)"
        } else {
            body = "\(abs(value))"
        }
        let unit = self == .rotate ? "°" : ""
        if self == .scale { return "\(value)" }
        return (value > 0 ? "+" : (value < 0 ? "-" : "")) + body + unit
    }

    /// Typed text: an optional sign, digits, for the decimal rows an optional one-digit fraction,
    /// and for Rotate an optional "°". Out-of-range values clamp; anything else is nil.
    public func parse(_ text: String) -> Int? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "°", with: "")
        body = body.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{2212}", with: "-")
        var negative = false
        if let first = body.first, first == "+" || first == "-" {
            negative = first == "-"
            body.removeFirst()
        }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2 else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        let digits = CharacterSet(charactersIn: "0123456789")
        let maximumFraction = unitsPerDisplayUnit == 10 ? 1 : 0
        guard !whole.isEmpty || !fraction.isEmpty, whole.count <= 4, whole.unicodeScalars.allSatisfy(digits.contains),
              fraction.count <= maximumFraction, fraction.unicodeScalars.allSatisfy(digits.contains), !(parts.count == 2 && fraction.isEmpty)
        else { return nil }
        var value = (Int(whole) ?? 0) * unitsPerDisplayUnit + (Int(fraction) ?? 0)
        if negative { value = -value }
        return clamp(value)
    }
}

/// The parameters of the `perspective` operation (S16 brief section 7, S16b): Lightroom's manual
/// Transform sliders, in the units of ``PerspectiveField``, and the operation version that renders
/// them.
///
/// **Identity.** The operation is absent from a recipe iff every field has its default
/// (``isIdentity``); then the geometry node does not exist for it either. Rotate alone is a pure
/// rotation (it adds to the crop's straighten angle in step 3 of the inverse map); every other
/// non-default field makes the homography of step 4 (``hasHomography``).
///
/// **Versions (ADR-099.3).** Version 1 is the candidate OP-PERSPECTIVE-1 as the card wrote it.
/// Version 2 (OP-PERSPECTIVE-2) takes Lightroom Classic's measured response for the rows E-LRP
/// batch 1 measured (``PerspectiveModel``): Rotate turns the other way, Aspect has Lightroom's
/// sign and strength, and the X and Y offsets have Lightroom's units, with Y > 0 moving the photo
/// up. Vertical, Horizontal and Scale render as in version 1 (keystone centring is a card of its
/// own, ADR-099.2c). **The recorded version is kept**, as ADR-095.3's decision for `detailBand`:
/// decoded values carry their version and ``with(_:_:)`` (an edit) keeps it, so a version-1
/// Transform never changes its look silently; only new values record ``algorithmVersion``, and
/// values at identity carry it whatever they were built from (there is no operation to version).
///
/// **Status: candidate.** No match with Lightroom's pixels is claimed beyond E-LRP's measured rows.
public struct PerspectiveValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "perspective"
    /// The version new values record (ADR-099.3): 2, OP-PERSPECTIVE-2.
    public static let algorithmVersion = 2
    /// The versions this build renders: 1 (recipes that recorded it) and 2.
    public static let renderableVersions: Set<Int> = [1, 2]

    public static let identity = PerspectiveValues(unchecked: 0, 0, 0, 0, 100, 0, 0, version: algorithmVersion)

    /// −100…100.
    public let vertical: Int
    /// −100…100.
    public let horizontal: Int
    /// Tenths of a degree, −100…100.
    public let rotateTenths: Int
    /// −100…100.
    public let aspect: Int
    /// 50…150 (percent).
    public let scale: Int
    /// Tenths of the X Offset slider unit, −1000…1000.
    public let xTenths: Int
    /// Tenths of the Y Offset slider unit, −1000…1000.
    public let yTenths: Int
    /// The operation version that renders these values (1 or 2; ``algorithmVersion`` at identity).
    public let version: Int

    private init(
        unchecked vertical: Int, _ horizontal: Int, _ rotateTenths: Int, _ aspect: Int, _ scale: Int, _ xTenths: Int, _ yTenths: Int, version: Int
    ) {
        self.vertical = vertical
        self.horizontal = horizontal
        self.rotateTenths = rotateTenths
        self.aspect = aspect
        self.scale = scale
        self.xTenths = xTenths
        self.yTenths = yTenths
        let isDefault = vertical == 0 && horizontal == 0 && rotateTenths == 0 && aspect == 0 && scale == 100 && xTenths == 0 && yTenths == 0
        self.version = isDefault ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: every field within its range (``PerspectiveField``)
    /// and a version this build renders. Anything else is `invalidInput`.
    public init(
        vertical: Int = 0, horizontal: Int = 0, rotateTenths: Int = 0, aspect: Int = 0, scale: Int = 100, xTenths: Int = 0, yTenths: Int = 0,
        version: Int = PerspectiveValues.algorithmVersion
    ) throws(PhotoError) {
        let values: [(PerspectiveField, Int)] = [
            (.vertical, vertical), (.horizontal, horizontal), (.rotate, rotateTenths), (.aspect, aspect), (.scale, scale), (.x, xTenths),
            (.y, yTenths),
        ]
        for (field, value) in values where !(field.minimum...field.maximum).contains(value) {
            throw PhotoError(.invalidInput, safeDiagnostic: "perspective \(field.rawValue) \(value) is outside \(field.minimum)...\(field.maximum)")
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "perspective version \(version) is not rendered by this build")
        }
        self.init(unchecked: vertical, horizontal, rotateTenths, aspect, scale, xTenths, yTenths, version: version)
    }

    public subscript(field: PerspectiveField) -> Int {
        switch field {
        case .vertical: vertical
        case .horizontal: horizontal
        case .rotate: rotateTenths
        case .aspect: aspect
        case .scale: scale
        case .x: xTenths
        case .y: yTenths
        }
    }

    /// The same values with one field changed (clamped to its range), **at `self`'s version**: an
    /// edit never changes the operator. From identity (no operation) the result is at
    /// ``algorithmVersion``.
    public func with(_ field: PerspectiveField, _ value: Int) -> PerspectiveValues {
        let v = field.clamp(value)
        return PerspectiveValues(
            unchecked: field == .vertical ? v : vertical, field == .horizontal ? v : horizontal, field == .rotate ? v : rotateTenths,
            field == .aspect ? v : aspect, field == .scale ? v : scale, field == .x ? v : xTenths, field == .y ? v : yTenths,
            version: version
        )
    }

    /// Copy / Paste / Sync / Reset of one field (ADR-115 area review EF finding 11): `field` taken from `source`.
    /// Between equal versions only that field is assigned. Between different versions the numbers do not mean
    /// the same (Rotate's sign, the Aspect and X/Y units, ADR-099.2a), so they are never read under the other
    /// version's meaning: the source's Transform is taken whole, at its own version. The Transform row always
    /// copies every field, so both give exactly the source's Transform.
    public func assigning(_ field: PerspectiveField, from source: PerspectiveValues) -> PerspectiveValues {
        source.version == version ? with(field, source[field]) : source
    }

    /// The values a field of operation version `fieldVersion` is set on (a preset's Lightroom numbers are
    /// version ``algorithmVersion``): these values when they are at that version (identity always is), otherwise
    /// identity, so a preset's numbers never take another version's meaning (ADR-115 area review EF finding 11).
    /// A preset with Transform checked states all seven fields, so the result is the preset's Transform; a
    /// preset that states only some sets the others to their defaults on such a photo.
    public func base(forFieldVersion fieldVersion: Int) -> PerspectiveValues {
        version == fieldVersion ? self : .identity
    }

    /// Every field at its default: the operation is not written and has no node.
    public var isIdentity: Bool { self == .identity }

    /// A field other than Rotate differs from its default: step 4 of the inverse map is a
    /// homography (Rotate alone only adds to the angle of step 3).
    public var hasHomography: Bool {
        vertical != 0 || horizontal != 0 || aspect != 0 || scale != 100 || xTenths != 0 || yTenths != 0
    }

    /// Rotate as the angle of step 3, in tenths of a degree in the crop angle's convention
    /// (positive turns the content counterclockwise). Version 1 adds the slider value as is;
    /// version 2 negates it: Lightroom's Rotate > 0 turns the content **clockwise** (E-LRP
    /// A-203/A-204: ±5.0 turns the photo by ∓5° in the crop angle's sense).
    public var angleTenths: Int { version == 1 ? rotateTenths : -rotateTenths }
    /// Rotate in hundredths of a degree (the crop angle's unit), added to the straighten angle.
    public var rotateHundredths: Int { angleTenths * 10 }
    public var rotateRadians: Double { Double(angleTenths) / 10 * .pi / 180 }

    /// `vertical,horizontal,rotate,aspect,scale,x,y` in stored units, or `none` at identity: the
    /// canvas accessibility value and the ledgers carry it.
    public var summary: String {
        isIdentity ? "none" : "\(vertical),\(horizontal),\(rotateTenths),\(aspect),\(scale),\(xTenths),\(yTenths)"
    }

    public var description: String { "perspective \(summary) (v\(version))" }
}

/// The encoder element of one `perspective` operation, at the values' own version:
/// `{"id":"perspective","params":{"aspect":0,"horizontal":0,"rotate":1.5,"scale":100,"vertical":-24,"x":0,"y":12.5},"version":2}`
/// (a version-1 recipe re-encodes as version 1).
/// All seven keys are always present (the strict decoder requires exactly them; the key set is
/// G3's reserved sample's). Vertical, Horizontal, Aspect and Scale are integers; Rotate, X and Y
/// are written as the binary64 nearest the exact tenth (whole values print without a fraction,
/// as `JSONEncoder` writes them).
public struct PerspectiveOperationElement: Sendable, Hashable, Encodable {
    public let perspective: PerspectiveValues

    public init(_ perspective: PerspectiveValues) {
        self.perspective = perspective
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    public struct Parameters: Encodable, Sendable {
        let perspective: PerspectiveValues

        public init(_ perspective: PerspectiveValues) {
            self.perspective = perspective
        }

        enum CodingKeys: String, CodingKey {
            case aspect, horizontal, rotate, scale, vertical, x, y
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(perspective.aspect, forKey: .aspect)
            try container.encode(perspective.horizontal, forKey: .horizontal)
            try container.encode(Double(perspective.rotateTenths) / 10, forKey: .rotate)
            try container.encode(perspective.scale, forKey: .scale)
            try container.encode(perspective.vertical, forKey: .vertical)
            try container.encode(Double(perspective.xTenths) / 10, forKey: .x)
            try container.encode(Double(perspective.yTenths) / 10, forKey: .y)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(PerspectiveValues.operationID, forKey: .id)
        try container.encode(Parameters(perspective), forKey: .params)
        try container.encode(perspective.version, forKey: .version)
    }
}

/// The oriented, uncropped source size (frame S) a Transform edit was made on. A perspective
/// patch carries it so the command can refit the crop (Constrain on) from the recipe alone:
/// constrain is resolved at edit time and rendering never runs the solver (S16 brief section 1).
public struct GeometrySourceSize: Sendable, Hashable, Codable {
    public let width: Int
    public let height: Int
    /// The orientation that shows the photo's unrotated sensor frame as S: the file's EXIF orientation for a sidecar,
    /// Lightroom's own orientation for a catalog photo. Lightroom stores crops and the Transform in that sensor frame
    /// (E-LRP batch 2, F3/F4; crs-map/7), so applying Lightroom's numbers needs it. Nil: unknown, and Lightroom's
    /// numbers are taken in S as before (crs-map/6). Not encoded: a stored size never carries it.
    public var sensorOrientation: ExifOrientation? = nil

    public init(width: Int, height: Int, sensorOrientation: ExifOrientation? = nil) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.sensorOrientation = sensorOrientation
    }

    enum CodingKeys: String, CodingKey {
        case width = "w"
        case height = "h"
    }
}

/// The candidate model OP-PERSPECTIVE-1 (S16 brief section 7) **with the card's constants as
/// written**, its version-2 changes (OP-PERSPECTIVE-2, ADR-099.2a from E-LRP batch 1), and the
/// open choices in one place. A change is a new `perspective` algorithm version, never a silent
/// edit of an existing one.
///
/// The homography, in coordinates centered at `c = (W/2, H/2)` (y down):
/// `H = A · K · R_x(α) · R_y(β) · K⁻¹`, mapping the undistorted source to the corrected frame
/// S′ (before the straighten rotation), so step 4 of the inverse map is `p_u = c + H⁻¹(p_S′ − c)`.
/// - `K = diag(f, f, 1)`, `f` from ``focalPixels(sourceWidth:sourceHeight:)``;
/// - `α = verticalSign · (vertical / 100) · 25°`, `β = horizontalSign · (horizontal / 100) · 25°`;
/// - `R_x(α) = [[1, 0, 0], [0, cos α, −sin α], [0, sin α, cos α]]`,
///   `R_y(β) = [[cos β, 0, sin β], [0, 1, 0], [−sin β, 0, cos β]]`;
/// - version 1: `A = translate(x·W/200, y·H/200) · scale(scale/100) · diag(2^(aspect/200), 2^(−aspect/200))`
///   (x, y in slider units, so ±100 moves by half the frame); Rotate adds to the crop angle θ in step 3;
/// - version 2: `A = translate(x·k·W, −y·k·H) · scale(scale/100) · diag(s_x(aspect), s_y(aspect))`
///   with ``offsetPerUnit`` `k` and ``aspectScales(_:)``; Rotate
///   **subtracts** from θ (``PerspectiveValues/angleTenths``).
/// The homogeneous `w` of `H⁻¹·(p_S′ − c, 1)` with `H` exactly this product is the depth of the
/// ray in the source camera for a unit depth in the corrected one; where `w ≤ 1e-6` (behind the
/// camera) the output is fill (coverage 0, color 0), never a NaN.
///
/// **Version 2's constants are measured, not designed** (E-LRP batch 1, source A, Lightroom Classic
/// 15.5 installation, the private feasibility lab;
/// each app's map fitted from its own baseline): Rotate ±5.0 turns Lightroom's content by ∓5.00°
/// in the crop angle's sense (clockwise for +5); Aspect −50 scales x by 1.048935 and y by 0.953909,
/// +50 x by 0.953585 and y by 1.049302 (about the center; the first estimates from each app's own
/// baseline, 1.04987/0.95519 and 0.95274/1.04791, were refined after the E-LRP re-run by the direct
/// Lightroom-to-TruongRoom correspondence of A-205/A-206, 700 tiles, residual 0.12 px); X +10 moves the content right by 564.8 px
/// of 6,960 (8.115 %), Y +10 moves it **up** by 376.3 px of 4,640 (8.110 %). Only ±50 (Aspect) and
/// +10 (X, Y) were measured, so the exponential and linear forms between and beyond them are
/// assumptions (unverified).
public enum PerspectiveModel {
    /// α and β at ±100, degrees. Card: 25 (tune).
    public static let maximumTiltDegrees = 25.0
    /// The sign of α per Vertical unit: **Vertical < 0 widens the top** of the frame (the usual
    /// fix for converging verticals shot upward), as we recall Lightroom's slider. Unverified:
    /// user checklist item and E-PERSP.
    public static let verticalSign = -1.0
    /// The sign of β per Horizontal unit: **Horizontal > 0 enlarges the right side**. Unverified.
    public static let horizontalSign = 1.0
    /// Version 2: Lightroom's measured Aspect scales at −50 and +50 (x, y), refined (see above).
    public static let aspectScalesAtMinus50 = (x: 1.048935, y: 0.953909)
    public static let aspectScalesAtPlus50 = (x: 0.953585, y: 1.049302)
    /// Version 2: `ln(scale) = linear·aspect + quadratic·aspect²` per axis, through the two measured
    /// points (both scales hold a common area factor of about 1.0006 at ±50, so the logarithms are not
    /// odd in Aspect). Between and beyond ±50 the form is an assumption (unverified).
    public static let aspectLinearX = (log(aspectScalesAtPlus50.x) - log(aspectScalesAtMinus50.x)) / 100
    public static let aspectQuadraticX = (log(aspectScalesAtPlus50.x) + log(aspectScalesAtMinus50.x)) / 5000
    public static let aspectLinearY = (log(aspectScalesAtPlus50.y) - log(aspectScalesAtMinus50.y)) / 100
    public static let aspectQuadraticY = (log(aspectScalesAtPlus50.y) + log(aspectScalesAtMinus50.y)) / 5000

    /// Version 2: the horizontal and vertical scales of an Aspect value.
    public static func aspectScales(_ aspect: Int) -> (x: Double, y: Double) {
        let a = Double(aspect)
        return (exp(aspectLinearX * a + aspectQuadraticX * a * a), exp(aspectLinearY * a + aspectQuadraticY * a * a))
    }
    /// Version 2: the X and Y offsets per slider unit, as a fraction of the frame's width (X) or
    /// height (Y): the mean of 564.83 / 6,960 / 10 and 376.30 / 4,640 / 10 (E-LRP A-209/A-210).
    public static let offsetPerUnit = (564.83 / 6960 / 10 + 376.30 / 4640 / 10) / 2
    /// Fill below this homogeneous `w` (card: 1e-6).
    public static let behindCameraW = 1e-6
    /// A source position farther than this (surface pixels) from the origin is fill as well (it
    /// can only occur next to the horizon, where coverage is 0 anyway); it keeps float32 finite.
    public static let farPositionLimit = 1e7

    /// The focal length in source pixels. **Card: "EXIF focal × W / sensor width, or the assigned
    /// lens focal (S17); with no focal, f = the half-diagonal (≈ 46° diagonal field of view)
    /// (tune)".** This build always uses the no-focal rule: the half-diagonal (open choices O-1
    /// and O-2 below).
    public static func focalPixels(sourceWidth: Int, sourceHeight: Int) -> Double {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        return (w * w + h * h).squareRoot() / 2
    }

    /// The choices the card leaves open, as implemented here (listed in the phase-1 report).
    public static let openChoices: [String] = [
        "O-1 focal source: the half-diagonal for every photo. EXIF focal × W / sensor width needs a sensor width our metadata does not carry and would make pixels depend on metadata outside the recipe; S17's assigned focal does not exist yet.",
        "O-2 the card's 'half-diagonal (≈ 46° diagonal field of view)' is inconsistent: f = half-diagonal gives a 90° diagonal field of view (46° needs f ≈ 1.18 × the diagonal). The constant as written (half-diagonal) is implemented.",
        "O-3 tilt at ±100: 25° (tune).",
        "O-4 signs: Vertical < 0 widens the top; Horizontal > 0 enlarges the right side (both as Lightroom, E-LRP A-197…A-202). Version 1: Rotate > 0 turns the content counterclockwise (the crop angle's sign); Aspect > 0 stretches horizontally; X > 0 moves the photo right, Y > 0 down. Version 2 (Lightroom, E-LRP): Rotate > 0 turns it clockwise; Aspect > 0 narrows it and makes it taller; X > 0 moves it right, Y > 0 up.",
        "O-7 keystone centring (Vertical/Horizontal): Lightroom's keystone keeps a different centre and scale than this model (E-LRP A-198: 927 px shift, 230 white rows against our 1,079). That is a design change (ADR-099.2c card), not part of version 2.",
        "O-5 units: Rotate and the offsets in tenths, the other rows in whole units.",
        "O-6 Constrain: the crop's one per-photo flag, shared by the crop tool and Transform's Constrain Crop, off by default as in Lightroom (ADR-067). Off, a Transform change keeps the crop (the fill shows); on, it refits the crop after every Transform gesture, shrinking about its center; it never grows back (as S16's straighten).",
    ]
}

/// A 3 × 3 matrix in Float64 for projective maps of homogeneous points `(x, y, 1)`; row-major.
public struct ProjectiveMatrix: Sendable, Hashable {
    public var m: [Double]

    public init(_ m: [Double]) {
        precondition(m.count == 9, "a projective matrix has nine entries")
        self.m = m
    }

    public static let identity = ProjectiveMatrix([1, 0, 0, 0, 1, 0, 0, 0, 1])

    public subscript(row: Int, column: Int) -> Double { m[row * 3 + column] }

    public static func translation(_ x: Double, _ y: Double) -> ProjectiveMatrix { ProjectiveMatrix([1, 0, x, 0, 1, y, 0, 0, 1]) }
    public static func diagonal(_ x: Double, _ y: Double, _ z: Double = 1) -> ProjectiveMatrix { ProjectiveMatrix([x, 0, 0, 0, y, 0, 0, 0, z]) }

    /// `self · other`.
    public func multiplied(by other: ProjectiveMatrix) -> ProjectiveMatrix {
        var result = [Double](repeating: 0, count: 9)
        for row in 0..<3 {
            for column in 0..<3 {
                result[row * 3 + column] = m[row * 3] * other.m[column] + m[row * 3 + 1] * other.m[3 + column] + m[row * 3 + 2] * other.m[6 + column]
            }
        }
        return ProjectiveMatrix(result)
    }

    /// `(X, Y, w) = self · (x, y, 1)`.
    public func homogeneous(_ point: GeometryPoint) -> (x: Double, y: Double, w: Double) {
        (m[0] * point.x + m[1] * point.y + m[2], m[3] * point.x + m[4] * point.y + m[5], m[6] * point.x + m[7] * point.y + m[8])
    }

    /// The analytic inverse (adjugate over the determinant); nil when singular.
    public var inverse: ProjectiveMatrix? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let c00 = e * i - f * h, c01 = -(d * i - f * g), c02 = d * h - e * g
        let det = a * c00 + b * c01 + c * c02
        guard det != 0, det.isFinite else { return nil }
        let adjugate = [
            c00, -(b * i - c * h), b * f - c * e,
            c01, a * i - c * g, -(a * f - c * d),
            c02, -(a * h - b * g), a * e - b * d,
        ]
        return ProjectiveMatrix(adjugate.map { $0 / det })
    }
}

/// The homography of one `perspective` value on one source (``PerspectiveModel``): `forward`
/// is `H` and `inverse` is `H⁻¹ = K · R_y(β)ᵀ · R_x(α)ᵀ · K⁻¹ · A⁻¹`, both on coordinates
/// relative to the source center, in full-resolution source pixels.
public struct PerspectiveHomography: Sendable, Hashable {
    public let forward: ProjectiveMatrix
    public let inverse: ProjectiveMatrix
    public let center: GeometryPoint

    /// Nil when the values have no homography (identity, or Rotate alone).
    public init?(_ perspective: PerspectiveValues, sourceWidth: Int, sourceHeight: Int) {
        guard perspective.hasHomography else { return nil }
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let f = PerspectiveModel.focalPixels(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let tilt = PerspectiveModel.maximumTiltDegrees * .pi / 180
        let alpha = PerspectiveModel.verticalSign * Double(perspective.vertical) / 100 * tilt
        let beta = PerspectiveModel.horizontalSign * Double(perspective.horizontal) / 100 * tilt
        let rx = ProjectiveMatrix([1, 0, 0, 0, cos(alpha), -sin(alpha), 0, sin(alpha), cos(alpha)])
        let ry = ProjectiveMatrix([cos(beta), 0, sin(beta), 0, 1, 0, -sin(beta), 0, cos(beta)])
        let rxT = ProjectiveMatrix([1, 0, 0, 0, cos(alpha), sin(alpha), 0, -sin(alpha), cos(alpha)])
        let ryT = ProjectiveMatrix([cos(beta), 0, -sin(beta), 0, 1, 0, sin(beta), 0, cos(beta)])
        let k = ProjectiveMatrix.diagonal(f, f), kInverse = ProjectiveMatrix.diagonal(1 / f, 1 / f)
        let s = Double(perspective.scale) / 100
        let a: ProjectiveMatrix, aInverse: ProjectiveMatrix
        if perspective.version == 1 {
            // OP-PERSPECTIVE-1 exactly as written (its numbers bit for bit).
            let stretch = pow(2, Double(perspective.aspect) / 200)
            let tx = Double(perspective.xTenths) / 10 * w / 200, ty = Double(perspective.yTenths) / 10 * h / 200
            a = ProjectiveMatrix.translation(tx, ty).multiplied(by: .diagonal(s * stretch, s / stretch))
            aInverse = ProjectiveMatrix.diagonal(1 / (s * stretch), stretch / s).multiplied(by: .translation(-tx, -ty))
        } else {
            // OP-PERSPECTIVE-2: Lightroom's Aspect and offsets (``PerspectiveModel``).
            let (stretchX, stretchY) = PerspectiveModel.aspectScales(perspective.aspect)
            let tx = Double(perspective.xTenths) / 10 * PerspectiveModel.offsetPerUnit * w
            let ty = -Double(perspective.yTenths) / 10 * PerspectiveModel.offsetPerUnit * h
            a = ProjectiveMatrix.translation(tx, ty).multiplied(by: .diagonal(s * stretchX, s * stretchY))
            aInverse = ProjectiveMatrix.diagonal(1 / (s * stretchX), 1 / (s * stretchY)).multiplied(by: .translation(-tx, -ty))
        }
        forward = a.multiplied(by: k).multiplied(by: rx).multiplied(by: ry).multiplied(by: kInverse)
        inverse = k.multiplied(by: ryT).multiplied(by: rxT).multiplied(by: kInverse).multiplied(by: aInverse)
        center = GeometryPoint(x: w / 2, y: h / 2)
    }

    /// The homogeneous `w` of step 4 at a corrected point (full-resolution S′ pixels).
    public func depth(corrected point: GeometryPoint) -> Double {
        inverse.homogeneous(GeometryPoint(x: point.x - center.x, y: point.y - center.y)).w
    }

    /// Step 4: `p_u = c + H⁻¹(p_S′ − c)`; nil behind the camera (`w ≤ 1e-6`) or beyond the far
    /// limit.
    public func sourcePoint(corrected point: GeometryPoint) -> GeometryPoint? {
        let v = inverse.homogeneous(GeometryPoint(x: point.x - center.x, y: point.y - center.y))
        guard v.w > PerspectiveModel.behindCameraW else { return nil }
        let x = center.x + v.x / v.w, y = center.y + v.y / v.w
        guard x.isFinite, y.isFinite, abs(x) <= PerspectiveModel.farPositionLimit, abs(y) <= PerspectiveModel.farPositionLimit else { return nil }
        return GeometryPoint(x: x, y: y)
    }

    /// The forward map (analytic): where a source point appears in S′; nil when it does not
    /// (its ray leaves the corrected camera's front half-space).
    public func correctedPoint(source point: GeometryPoint) -> GeometryPoint? {
        let v = forward.homogeneous(GeometryPoint(x: point.x - center.x, y: point.y - center.y))
        guard v.w > 0 else { return nil }
        let corrected = GeometryPoint(x: center.x + v.x / v.w, y: center.y + v.y / v.w)
        guard corrected.x.isFinite, corrected.y.isFinite, depth(corrected: corrected) > PerspectiveModel.behindCameraW else { return nil }
        return corrected
    }
}

/// What one Transform history step is called.
public enum PerspectiveStep: Sendable, Hashable {
    case field(PerspectiveField)
    case reset

    public var label: String {
        switch self {
        case .field(let field): field.historyLabel
        case .reset: "Reset Transform"
        }
    }
}

/// Transform edits as pure functions (S16b): the new perspective values and, with the crop's
/// Constrain on, the crop refitted to the new warp. Constrain is resolved here, at edit time.
public enum PerspectiveEditing {
    /// The recipe's crop after the perspective became `perspective`: with Constrain on and a
    /// known source size, refitted by the general-warp rule (``CropEditing/resolved(_:sourceWidth:sourceHeight:perspective:lens:)``);
    /// otherwise unchanged. B1 review F1: `lens` is the recipe's lens operations, whose geometry is
    /// part of the same warp (S17b), so a Transform step never keeps a rectangle that reaches into
    /// the fill a lens correction leaves.
    public static func resolvedCrop(
        _ crop: CropValues, perspective: PerspectiveValues, lens: LensCorrectionValues, source: GeometrySourceSize?
    ) -> CropValues {
        guard crop.constrain, let source else { return crop }
        return CropEditing.resolved(crop, sourceWidth: source.width, sourceHeight: source.height, perspective: perspective, lens: lens)
    }
}
