import Foundation

/// The aspect of the crop rectangle (S16 brief section 1), stored in K's orientation (before the
/// quarter turns). It is tool state: rendering reads only the rectangle. `free` is "lock off".
public enum CropAspect: Sendable, Hashable, CustomStringConvertible {
    /// No lock: the handles move independently.
    case free
    /// Locked to the photo's own width : height.
    case original
    /// Locked to `width : height`, reduced, each 1…9999.
    case ratio(width: Int, height: Int)

    public static let maximumTerm = 9999

    /// `width : height` reduced by their greatest common divisor; nil when either is < 1 or a
    /// reduced term exceeds 9999.
    public static func reduced(width: Int, height: Int) -> CropAspect? {
        guard width >= 1, height >= 1 else { return nil }
        let divisor = gcd(width, height)
        let w = width / divisor, h = height / divisor
        guard w <= maximumTerm, h <= maximumTerm else { return nil }
        return .ratio(width: w, height: h)
    }

    static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a), y = abs(b)
        while y != 0 { (x, y) = (y, x % y) }
        return max(x, 1)
    }

    public var isLocked: Bool { self != .free }

    /// A ratio is stored reduced and within 1…9999; the other cases are always valid.
    public var isValid: Bool {
        guard case .ratio(let w, let h) = self else { return true }
        return w >= 1 && h >= 1 && w <= Self.maximumTerm && h <= Self.maximumTerm && Self.gcd(w, h) == 1
    }

    /// Width ÷ height in pixels for a source of `sourceWidth × sourceHeight`; nil for `free`.
    public func value(sourceWidth: Int, sourceHeight: Int) -> Double? {
        switch self {
        case .free: nil
        case .original: Double(sourceWidth) / Double(max(1, sourceHeight))
        case .ratio(let w, let h): Double(w) / Double(h)
        }
    }

    /// The integer terms of a locked aspect (the source's own size for `original`); nil for `free`.
    public func terms(sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int)? {
        switch self {
        case .free: nil
        case .original: (max(1, sourceWidth), max(1, sourceHeight))
        case .ratio(let w, let h): (w, h)
        }
    }

    /// `X` in the crop tool: the same aspect turned by 90°. `original` becomes the photo's own
    /// ratio the other way round (as an explicit ratio, or `free` when it cannot be reduced into
    /// 1…9999); `free` stays free (the rectangle itself is turned by the tool).
    public func swapped(sourceWidth: Int, sourceHeight: Int) -> CropAspect {
        switch self {
        case .free: return .free
        case .original:
            guard sourceWidth != sourceHeight else { return .original }
            return Self.reduced(width: sourceHeight, height: sourceWidth) ?? .free
        case .ratio(let w, let h):
            let swapped = CropAspect.ratio(width: h, height: w)
            // Turning back to the photo's own ratio is `original` again.
            if let own = Self.reduced(width: sourceWidth, height: sourceHeight), own == swapped { return .original }
            return swapped
        }
    }

    /// "Original", "Free", "4 × 5".
    public var description: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .ratio(let w, let h): "\(w) × \(h)"
        }
    }
}

/// The parameters of the `crop` operation, version 1 (OP-CROP-GEOM-1; S16 brief sections 1–2):
/// crop rectangle, straighten angle, quarter turns, flip, aspect lock and constrain-to-image.
///
/// **Frames.** S is the oriented, uncropped source (W × H). T is S rotated by the angle about its
/// center, keeping W × H; the rectangle is axis-aligned in T and its edges are fractions of W
/// (left, right) and H (top, bottom). K is the rectangle, O is K after the dihedral element.
///
/// **Units.** Edges are held as integer millionths (0…1 000 000) and the angle as integer
/// hundredths of a degree, so recipe bytes are deterministic and equality is exact. One millionth
/// of a 16 384 px side is 0.016 px. A **positive angle turns the content counterclockwise** on
/// screen (fixture F-ROT); Lightroom's sign is unverified (Q05 OQ-13).
///
/// **Identity.** The operation is absent from a recipe iff every field has its default
/// (``isIdentity``). The geometry node is absent iff the rectangle is the whole frame, the angle
/// is 0 and there is no turn or flip (``isRenderIdentity``): an aspect or constrain value alone is
/// tool state and never changes a pixel.
///
/// **Constrain** is resolved when the user edits: commands store the resolved rectangle and
/// rendering never runs the constrain solver, so a later solver change cannot alter old edits.
/// It is one per-photo flag shared by the crop tool's Constrain to Image and the Transform
/// panel's Constrain Crop, **off by default** as in Lightroom (`crs:CropConstrainToWarp`;
/// ADR-067). Reset Crop keeps it (``cleared``).
public struct CropValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "crop"
    public static let algorithmVersion = 1
    /// Edge units per whole side.
    public static let unitsPerSide = 1_000_000
    public static let minimumAngleHundredths = -4500
    public static let maximumAngleHundredths = 4500
    /// Arrow-key step 0.1°, Shift+arrow 0.01° (S16 brief section 4).
    public static let keyboardStepHundredths = 10
    public static let fineStepHundredths = 1
    /// The Angle row's Shift step on a selected row (ADR-085): 0.5°, its documented 5× of a 0.1° step
    /// (not a 5-unit row, so ADR-098's 4× pattern does not apply; Lightroom's not observed, unverified).
    public static let largeKeyboardStepHundredths = 50
    /// The smallest crop side: max(16 px, 1 % of the short side) (enforced when editing).
    public static let minimumSidePixels = 16
    public static let minimumSideFraction = 0.01

    public static let identity = CropValues(
        unchecked: 0, 0, unitsPerSide, unitsPerSide, angleHundredths: 0, aspect: .original, dihedral: .identity, constrain: false
    )

    /// Edges in millionths of W (left, right) and H (top, bottom), in frame T.
    public let left: Int
    public let top: Int
    public let right: Int
    public let bottom: Int
    /// The straighten angle × 100, −4500…4500.
    public let angleHundredths: Int
    public let aspect: CropAspect
    /// Quarter turns and flip, applied after the crop.
    public let dihedral: DihedralTransform
    /// "Constrain to Image" / Transform "Constrain Crop" (edit-time behaviour only; default off,
    /// ADR-067).
    public let constrain: Bool

    private init(
        unchecked left: Int, _ top: Int, _ right: Int, _ bottom: Int, angleHundredths: Int, aspect: CropAspect,
        dihedral: DihedralTransform, constrain: Bool
    ) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
        self.angleHundredths = angleHundredths
        self.aspect = aspect
        self.dihedral = dihedral
        self.constrain = constrain
    }

    /// Validation before any graph execution: 0 ≤ left < right ≤ 1 000 000 (and top/bottom
    /// likewise), the angle within ±45°, a reduced aspect ratio within 1…9999. Anything else is
    /// `invalidInput`.
    public init(
        left: Int = 0, top: Int = 0, right: Int = CropValues.unitsPerSide, bottom: Int = CropValues.unitsPerSide,
        angleHundredths: Int = 0, aspect: CropAspect = .original, dihedral: DihedralTransform = .identity, constrain: Bool = false
    ) throws(PhotoError) {
        guard left >= 0, left < right, right <= Self.unitsPerSide, top >= 0, top < bottom, bottom <= Self.unitsPerSide else {
            throw PhotoError(.invalidInput, safeDiagnostic: "crop edges are outside 0 <= left < right <= 1, 0 <= top < bottom <= 1")
        }
        guard (Self.minimumAngleHundredths...Self.maximumAngleHundredths).contains(angleHundredths) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "crop angle \(angleHundredths)/100 is outside -45...+45 degrees")
        }
        guard aspect.isValid else {
            throw PhotoError(.invalidInput, safeDiagnostic: "crop aspect is not a reduced ratio within 1...9999")
        }
        self.init(unchecked: left, top, right, bottom, angleHundredths: angleHundredths, aspect: aspect, dihedral: dihedral,
                  constrain: constrain)
    }

    // MARK: Derived values

    public var leftFraction: Double { Double(left) / Double(Self.unitsPerSide) }
    public var topFraction: Double { Double(top) / Double(Self.unitsPerSide) }
    public var rightFraction: Double { Double(right) / Double(Self.unitsPerSide) }
    public var bottomFraction: Double { Double(bottom) / Double(Self.unitsPerSide) }
    public var angleDegrees: Double { Double(angleHundredths) / 100 }
    public var angleRadians: Double { angleDegrees * .pi / 180 }
    public var quarterTurns: Int { dihedral.quarterTurns }
    public var flipH: Bool { dihedral.flipH }

    /// The rectangle in T fractions.
    public var rect: CropRect { CropRect(left: leftFraction, top: topFraction, right: rightFraction, bottom: bottomFraction) }

    public var isFullFrame: Bool { left == 0 && top == 0 && right == Self.unitsPerSide && bottom == Self.unitsPerSide }

    /// Every field at its default: the operation is not written.
    public var isIdentity: Bool { self == .identity }

    /// No geometry node: the whole frame, unrotated, unturned, unflipped (an exact byte bypass).
    public var isRenderIdentity: Bool { isFullFrame && angleHundredths == 0 && dihedral.isIdentity }

    // MARK: Changes (each returns valid values)

    public static func clampAngle(_ hundredths: Int) -> Int {
        min(max(hundredths, minimumAngleHundredths), maximumAngleHundredths)
    }

    /// Edges from T fractions, rounded to millionths: to the nearest, or **inward** (left and top
    /// up, right and bottom down) so that a rectangle the constrain solver found valid stays
    /// valid. A degenerate result is widened to one unit.
    public func with(rect: CropRect, roundingInward: Bool) -> CropValues {
        let units = Double(Self.unitsPerSide)
        func low(_ value: Double) -> Int {
            let scaled = min(max(value, 0), 1) * units
            // 1e-6 of a unit absorbs binary noise, so 0.25 stays 250 000 and never becomes 250 001.
            return Int(roundingInward ? (scaled - 1e-6).rounded(.up) : scaled.rounded(.toNearestOrAwayFromZero))
        }
        func high(_ value: Double) -> Int {
            let scaled = min(max(value, 0), 1) * units
            return Int(roundingInward ? (scaled + 1e-6).rounded(.down) : scaled.rounded(.toNearestOrAwayFromZero))
        }
        var l = min(max(low(rect.left), 0), Self.unitsPerSide - 1)
        var t = min(max(low(rect.top), 0), Self.unitsPerSide - 1)
        var r = min(max(high(rect.right), 1), Self.unitsPerSide)
        var b = min(max(high(rect.bottom), 1), Self.unitsPerSide)
        if r <= l { if l + 1 <= Self.unitsPerSide { r = l + 1 } else { l = r - 1 } }
        if b <= t { if t + 1 <= Self.unitsPerSide { b = t + 1 } else { t = b - 1 } }
        return CropValues(unchecked: l, t, r, b, angleHundredths: angleHundredths, aspect: aspect, dihedral: dihedral, constrain: constrain)
    }

    public func with(angleHundredths value: Int) -> CropValues {
        CropValues(unchecked: left, top, right, bottom, angleHundredths: Self.clampAngle(value), aspect: aspect, dihedral: dihedral,
                   constrain: constrain)
    }

    /// An invalid ratio is ignored (the aspect is kept).
    public func with(aspect value: CropAspect) -> CropValues {
        CropValues(unchecked: left, top, right, bottom, angleHundredths: angleHundredths, aspect: value.isValid ? value : aspect,
                   dihedral: dihedral, constrain: constrain)
    }

    public func with(dihedral value: DihedralTransform) -> CropValues {
        CropValues(unchecked: left, top, right, bottom, angleHundredths: angleHundredths, aspect: aspect, dihedral: value, constrain: constrain)
    }

    /// What the stored `resetCrop` patch leaves (its recorded meaning, S16): every field at its default
    /// except Constrain, the per-photo flag the crop tool and the Transform panel share (ADR-067). Kept
    /// so histories written before ADR-098 replay and verify unchanged; Reset Crop itself now leaves
    /// ``frameReset``.
    public var cleared: CropValues { Self.identity.with(constrain: constrain) }

    /// What Reset Crop (⌥⌘R, the crop tool's Reset) leaves since ADR-098 results item 3 (Lightroom
    /// Classic, observed: Reset Crop sets the straighten angle to 0 and resets the frame; the flip is not
    /// part of Lightroom's crop): the whole frame, angle 0 and the Original aspect. The quarter turns and
    /// the flip (Lightroom's orientation; the turns were not observed, unverified) and Constrain (ADR-067)
    /// are kept. New Reset Crops are stored as a `setCrop` carrying this value with the Reset Crop step.
    public var frameReset: CropValues { Self.identity.with(dihedral: dihedral).with(constrain: constrain) }

    public func with(constrain value: Bool) -> CropValues {
        CropValues(unchecked: left, top, right, bottom, angleHundredths: angleHundredths, aspect: aspect, dihedral: dihedral, constrain: value)
    }

    /// ⌘] / ⌘[: one quarter turn of the displayed image. The rectangle (in T) is unchanged.
    public func rotated(clockwise: Bool) -> CropValues { with(dihedral: dihedral.rotated(clockwise: clockwise)) }
    public func flippedHorizontally() -> CropValues { with(dihedral: dihedral.flippedHorizontally()) }
    public func flippedVertically() -> CropValues { with(dihedral: dihedral.flippedVertically()) }

    /// What the crop tool shows: the whole T frame (crop ignored) with the angle and the turns and
    /// flip applied, so the overlay can be drawn over everything that can be cropped.
    public var toolView: CropValues {
        CropValues(unchecked: 0, 0, Self.unitsPerSide, Self.unitsPerSide, angleHundredths: angleHundredths, aspect: aspect,
                   dihedral: dihedral, constrain: constrain)
    }

    /// "+1.72°", "0.00°", "-13.00°" (ASCII sign; monospaced digits in the UI).
    public static func angleText(_ hundredths: Int) -> String {
        let magnitude = abs(hundredths)
        let fraction = magnitude % 100
        let body = "\(magnitude / 100).\(fraction < 10 ? "0" : "")\(fraction)°"
        return hundredths > 0 ? "+" + body : (hundredths < 0 ? "-" + body : body)
    }

    /// Typed text: an optional sign, digits, an optional fraction of one or two digits and an
    /// optional "°". Out-of-range values clamp to ±45°; anything else is nil.
    public static func parseAngle(_ text: String) -> Int? {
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
        guard !(whole.isEmpty && fraction.isEmpty), whole.count <= 3, whole.unicodeScalars.allSatisfy(digits.contains),
              fraction.count <= 2, fraction.unicodeScalars.allSatisfy(digits.contains), !(parts.count == 2 && fraction.isEmpty)
        else { return nil }
        var hundredths = (Int(whole) ?? 0) * 100 + (Int(fraction) ?? 0) * (fraction.count == 1 ? 10 : 1)
        if negative { hundredths = -hundredths }
        return clampAngle(hundredths)
    }

    public var description: String {
        "crop \(left),\(top),\(right),\(bottom) angle \(Self.angleText(angleHundredths)) aspect \(aspect) \(dihedral) constrain \(constrain)"
    }
}

/// A crop rectangle in T fractions (continuous; used while editing, before it is rounded into
/// ``CropValues``).
public struct CropRect: Sendable, Hashable {
    public var left: Double
    public var top: Double
    public var right: Double
    public var bottom: Double

    public init(left: Double, top: Double, right: Double, bottom: Double) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public static let full = CropRect(left: 0, top: 0, right: 1, bottom: 1)

    public var width: Double { right - left }
    public var height: Double { bottom - top }
    public var centerX: Double { (left + right) / 2 }
    public var centerY: Double { (top + bottom) / 2 }

    public func offsetBy(dx: Double, dy: Double) -> CropRect {
        CropRect(left: left + dx, top: top + dy, right: right + dx, bottom: bottom + dy)
    }

    /// `self` moved a fraction `t` of the way to `other` (every edge linearly).
    public func interpolated(to other: CropRect, _ t: Double) -> CropRect {
        CropRect(left: left + (other.left - left) * t, top: top + (other.top - top) * t,
                 right: right + (other.right - right) * t, bottom: bottom + (other.bottom - bottom) * t)
    }
}

/// The encoder element of one `crop` operation (version 1; S16 brief section 1):
/// `{"id":"crop","params":{"angle":1.72,"aspect":{"h":4,"w":5},"bottom":0.978665,"constrain":true,
/// "flipH":false,"left":0.021335,"quarterTurns":1,"right":0.978665,"top":0.021335},"version":1}`.
/// All nine keys are always present; the strict decoder requires exactly them. Edges are written
/// as the binary64 nearest the exact millionth and the angle as the one nearest the exact
/// hundredth (whole values print without a fraction, as `JSONEncoder` writes them).
public struct CropOperationElement: Sendable, Hashable, Encodable {
    public let crop: CropValues

    public init(_ crop: CropValues) {
        self.crop = crop
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    struct Parameters: Encodable {
        let crop: CropValues

        enum CodingKeys: String, CodingKey {
            case angle, aspect, bottom, constrain, flipH, left, quarterTurns, right, top
        }

        struct Ratio: Encodable {
            let h: Int
            let w: Int
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(crop.angleDegrees, forKey: .angle)
            switch crop.aspect {
            case .free: try container.encode("free", forKey: .aspect)
            case .original: try container.encode("original", forKey: .aspect)
            case .ratio(let width, let height): try container.encode(Ratio(h: height, w: width), forKey: .aspect)
            }
            try container.encode(crop.bottomFraction, forKey: .bottom)
            try container.encode(crop.constrain, forKey: .constrain)
            try container.encode(crop.flipH, forKey: .flipH)
            try container.encode(crop.leftFraction, forKey: .left)
            try container.encode(crop.quarterTurns, forKey: .quarterTurns)
            try container.encode(crop.rightFraction, forKey: .right)
            try container.encode(crop.topFraction, forKey: .top)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(CropValues.operationID, forKey: .id)
        try container.encode(Parameters(crop: crop), forKey: .params)
        try container.encode(CropValues.algorithmVersion, forKey: .version)
    }
}

/// What one crop history step is called (S16 brief section 5; menus read "Undo Straighten").
public enum CropStep: String, Sendable, Hashable, CaseIterable, Codable {
    case crop
    case straighten
    case aspect
    case constrain
    case rotateLeft
    case rotateRight
    case flipHorizontal
    case flipVertical
    case reset

    public var label: String {
        switch self {
        case .crop: "Crop"
        case .straighten: "Straighten"
        case .aspect: "Crop Aspect"
        case .constrain: "Constrain Crop"
        case .rotateLeft: "Rotate Left"
        case .rotateRight: "Rotate Right"
        case .flipHorizontal: "Flip Horizontal"
        case .flipVertical: "Flip Vertical"
        case .reset: "Reset Crop"
        }
    }

    /// The step that turns `before` into `after`, judged from the values alone (launch recovery
    /// names a recovered crop with it; a live crop session knows what the user did and passes
    /// its own step). A change of several kinds is "Crop".
    public static func classify(from before: CropValues, to after: CropValues) -> CropStep {
        if after.isIdentity, !before.isIdentity { return .reset }
        // Reset Crop keeps the per-photo Constrain flag (ADR-067).
        if after == before.cleared, before != after { return .reset }
        // ADR-098 item 3: Reset Crop keeps the turns and the flip.
        if after == before.frameReset, before != after { return .reset }
        let rectChanged = before.left != after.left || before.top != after.top || before.right != after.right || before.bottom != after.bottom
        let angleChanged = before.angleHundredths != after.angleHundredths
        let aspectChanged = before.aspect != after.aspect
        let constrainChanged = before.constrain != after.constrain
        let dihedralChanged = before.dihedral != after.dihedral
        if dihedralChanged, !rectChanged, !angleChanged, !aspectChanged, !constrainChanged {
            // The element applied to the displayed image: after = relative ∘ before.
            let relative = before.dihedral.inverse.followed(by: after.dihedral)
            switch (relative.quarterTurns, relative.flipH) {
            case (1, false): return .rotateRight
            case (3, false): return .rotateLeft
            case (0, true): return .flipHorizontal
            case (2, true): return .flipVertical
            default: return .crop
            }
        }
        if dihedralChanged { return .crop }
        // A straighten with Constrain on also refits the rectangle, so the rectangle may differ.
        if angleChanged, !aspectChanged, !constrainChanged { return .straighten }
        if aspectChanged, !angleChanged, !constrainChanged { return .aspect }
        if constrainChanged, !angleChanged, !aspectChanged { return .constrain }
        return .crop
    }
}
