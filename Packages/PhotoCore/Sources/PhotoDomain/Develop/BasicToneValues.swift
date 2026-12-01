import Foundation

/// One field of OP-TONE-BASIC-1 (`basicTone` v1; S08/S09 operator sheet section 2).
///
/// **Highlights and Shadows (S09b; ADR-063 item 3, ADR-060 item 1, ADR-062 item 2).** Both are
/// available, with the method the lab selected: a pointwise **global curve** of the pixel's own
/// log luminance (no base layer, no halo). Their fields were always part of the `basicTone` v1
/// encoding (integers in −100…100), so enabling them changed neither the recipe format nor the
/// graph version. The global curve is our own method: Lightroom's is local, and no equivalence
/// with it is claimed.
public enum ToneField: String, Sendable, Hashable, CaseIterable, Codable {
    case contrast
    case highlights
    case shadows
    case whites
    case blacks

    /// The history label and row title ("Contrast"; menus read "Undo Contrast").
    public var label: String {
        switch self {
        case .contrast: "Contrast"
        case .highlights: "Highlights"
        case .shadows: "Shadows"
        case .whites: "Whites"
        case .blacks: "Blacks"
        }
    }

    /// The slider row's control identifier (`tone.contrast` …; accessibility id `develop.tone.contrast`).
    public var controlID: String { "tone.\(rawValue)" }

    /// Whether this build can render the field. Every field of `basicTone` v1 is available
    /// since S09b (Highlights and Shadows were not before: ADR-058.2); the property stays as the
    /// row mechanism for a control that has no method yet.
    public var isAvailable: Bool { true }

    /// Why an unavailable field's row is disabled (its tooltip and accessibility help); nil for
    /// an available field.
    public var unavailableReason: String? {
        isAvailable ? nil : "\(label) is not available yet: quality checks are still running. The value stays 0."
    }

    /// The fields of the Basic panel in display order (document 33: Contrast, then Highlights,
    /// Shadows, Whites, Blacks).
    public static let displayOrder: [ToneField] = [.contrast, .highlights, .shadows, .whites, .blacks]
}

/// The five integer parameters of `basicTone` (ADR-046 item 1: Lightroom's numbers and
/// ranges, −100…+100, default 0; the integers are the operation's defined units, C-14). Version 1 is OP-TONE-BASIC-1
/// (S09/S09b); no pixel match with Lightroom is claimed for any value. Version 2 is OP-TONE-BASIC-2 (ADR-144 item 1(b)):
/// version 1's Highlights, Shadows and Contrast unchanged, then T10 Whites and T10 Blacks (the 10-WB generic tables) in
/// linear ProPhoto.
///
/// **Versions (ADR-144, under ADR-100.1).** **The recorded version is kept**, as for the post-crop vignette: decoded
/// values carry their version and every edit (``with(_:_:)``, Copy/Paste/Sync, a preset onto an existing operation, Auto
/// Tone on a photo that has the operation — ruling Q5) keeps it; only the edit that creates the operation (values at
/// identity become non-identity) records ``algorithmVersion``, because values at identity always carry it (there is no
/// operation to version). The five fields are one operation with one version (a sidecar with only Contrast2012 creates
/// a version-2 operation whose Contrast is version 1's maths). Both versions have the same parameters, Lightroom's
/// numbers in both. ``ProcessBump2/isEnabled`` decides whether version 2 exists.
public struct BasicToneValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "basicTone"
    /// The version new operations record: 2 (T10 Whites/Blacks) when ``ProcessBump2/isEnabled``, else 1.
    public static var algorithmVersion: Int { ProcessBump2.isEnabled ? 2 : legacyVersion }
    /// S09's OP-TONE-BASIC-1, kept for the recipes that recorded it.
    public static let legacyVersion = 1
    /// The versions this build renders (version 2 only with ``ProcessBump2/isEnabled``).
    public static var renderableVersions: Set<Int> { ProcessBump2.isEnabled ? [1, 2] : [1] }
    public static let minimum = -100
    public static let maximum = 100
    /// Arrow-key step and Shift+arrow fine step (ADR-046 item 2; to be verified against Lightroom).
    public static let keyboardStep = 5
    public static let fineStep = 1
    /// All five fields 0, at ``algorithmVersion`` (computed: it follows ``ProcessBump2``).
    public static var identity: BasicToneValues { BasicToneValues(unchecked: 0, 0, 0, 0, 0, version: algorithmVersion) }

    public let contrast: Int
    public let highlights: Int
    public let shadows: Int
    public let whites: Int
    public let blacks: Int
    /// The operation version that renders these values (1 or 2; ``algorithmVersion`` at identity).
    public let version: Int

    private init(unchecked contrast: Int, _ highlights: Int, _ shadows: Int, _ whites: Int, _ blacks: Int, version: Int) {
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.whites = whites
        self.blacks = blacks
        // No operation, nothing to version: values at identity always carry the current version.
        let isZero = contrast == 0 && highlights == 0 && shadows == 0 && whites == 0 && blacks == 0
        self.version = isZero ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution (operator sheet 0.4): a value outside −100…100, or a
    /// version this build does not render (``renderableVersions``), is `invalidInput`.
    public init(
        contrast: Int = 0, highlights: Int = 0, shadows: Int = 0, whites: Int = 0, blacks: Int = 0,
        version: Int = BasicToneValues.algorithmVersion
    ) throws(PhotoError) {
        for (field, value) in [(ToneField.contrast, contrast), (.highlights, highlights), (.shadows, shadows), (.whites, whites),
                               (.blacks, blacks)] {
            guard (Self.minimum...Self.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "\(field.rawValue) \(value) is outside -100...100")
            }
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "basicTone version \(version) is not rendered by this build")
        }
        self.init(unchecked: contrast, highlights, shadows, whites, blacks, version: version)
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, minimum), maximum) }

    public subscript(field: ToneField) -> Int {
        switch field {
        case .contrast: contrast
        case .highlights: highlights
        case .shadows: shadows
        case .whites: whites
        case .blacks: blacks
        }
    }

    /// The same values with one field changed (clamped to the range), **at `self`'s version**: an edit never changes the
    /// operator. From identity (which carries ``algorithmVersion``) this is the edit that creates the operation, so it
    /// records ``algorithmVersion``.
    public func with(_ field: ToneField, _ value: Int) -> BasicToneValues {
        let clamped = Self.clamp(value)
        return BasicToneValues(
            unchecked: field == .contrast ? clamped : contrast, field == .highlights ? clamped : highlights,
            field == .shadows ? clamped : shadows, field == .whites ? clamped : whites, field == .blacks ? clamped : blacks,
            version: version
        )
    }

    /// ADR-144 (ruling Q5, Auto Tone): `values`' five fields at **`self`'s version** when `self` holds an operation (an
    /// existing operation keeps its version), else `values` as given (the edit creates the operation; a value built
    /// with the default version records ``algorithmVersion``). Used where a whole set of new numbers replaces the
    /// operation's (Auto Tone).
    public func replacingValues(with values: BasicToneValues) -> BasicToneValues {
        guard !isIdentity else { return values }
        return BasicToneValues(unchecked: values.contrast, values.highlights, values.shadows, values.whites, values.blacks, version: version)
    }

    /// ADR-144 with ADR-100.1: the same values at the current version (Update to Current Process). Values without an
    /// operation are returned unchanged.
    public var atCurrentProcess: BasicToneValues {
        guard !isIdentity else { return self }
        return BasicToneValues(unchecked: contrast, highlights, shadows, whites, blacks, version: Self.algorithmVersion)
    }

    /// A stored operation that is not at the current version.
    public var needsProcessUpdate: Bool { !isIdentity && version != Self.algorithmVersion }

    /// All five at 0: the operation is absent from the recipe and has no graph node.
    public var isIdentity: Bool { contrast == 0 && highlights == 0 && shadows == 0 && whites == 0 && blacks == 0 }

    /// "+24", "0", "-8" (ASCII sign; monospaced digits in the UI).
    public static func displayText(_ value: Int) -> String {
        value > 0 ? "+\(value)" : "\(value)"
    }

    /// Typed text: an optional sign (`+`, `-` or `−`) and one to three digits; anything else is
    /// nil (the field restores the previous value). The caller clamps.
    public static func parse(_ text: String) -> Int? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{2212}", with: "-")
        var negative = false
        if let first = body.first, first == "+" || first == "-" {
            negative = first == "-"
            body.removeFirst()
        }
        let digits = CharacterSet(charactersIn: "0123456789")
        guard !body.isEmpty, body.count <= 3, body.unicodeScalars.allSatisfy(digits.contains), let magnitude = Int(body) else { return nil }
        return negative ? -magnitude : magnitude
    }

    public var description: String {
        let base = "contrast \(contrast), highlights \(highlights), shadows \(shadows), whites \(whites), blacks \(blacks)"
        return version == Self.legacyVersion ? base : base + ", version \(version)"
    }
}

/// The encoder element of one `basicTone` operation, at the values' own version (versions 1 and 2 have the same
/// parameters):
/// `{"id":"basicTone","params":{"blacks":-5,"contrast":12,"highlights":0,"shadows":0,"whites":9},"version":1}`
/// (a version-1 recipe re-encodes as version 1, byte for byte).
/// All five keys are always present; the strict decoder requires exactly them.
public struct BasicToneOperationElement: Sendable, Hashable, Encodable {
    public let tone: BasicToneValues

    public init(_ tone: BasicToneValues) {
        self.tone = tone
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let blacks: Int
        let contrast: Int
        let highlights: Int
        let shadows: Int
        let whites: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(BasicToneValues.operationID, forKey: .id)
        try container.encode(
            Parameters(blacks: tone.blacks, contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites),
            forKey: .params
        )
        try container.encode(tone.version, forKey: .version)
    }
}
