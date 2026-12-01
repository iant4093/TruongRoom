import Foundation

/// One field of OP-PRESENCE-1 (`presence` v1; S10–S15 operator sheets sections 1.1 and 1.2).
public enum PresenceField: String, Sendable, Hashable, CaseIterable, Codable {
    case saturation
    case vibrance

    /// The history label and row title ("Vibrance"; menus read "Undo Vibrance").
    public var label: String {
        switch self {
        case .saturation: "Saturation"
        case .vibrance: "Vibrance"
        }
    }

    /// The slider row's control identifier (`presence.vibrance`; accessibility id `develop.presence.vibrance`).
    public var controlID: String { "presence.\(rawValue)" }

    /// The rows of the Presence section in display order (document 33: Vibrance, then Saturation).
    public static let displayOrder: [PresenceField] = [.vibrance, .saturation]
}

/// The two integer parameters of `presence` (Lightroom's numbers and ranges, −100…+100,
/// default 0: `crs:Saturation`, `crs:Vibrance`; ADR-046 item 1). The operator runs after
/// Basic tone. Version 1 (OP-PRESENCE-1, S10): Saturation first, then Vibrance, both in the pinned Oklab of the working
/// image; no pixel match with Lightroom is claimed for any value. Version 2 (OP-PRESENCE-2, "vibrance v2", ADR-144 item
/// 1(a)): Vibrance > 0 is VP-b⁺ in linear ProPhoto, then version 1's Saturation; Vibrance ≤ 0 and Saturation are version
/// 1's maths byte for byte.
///
/// **Versions (ADR-144, under ADR-100.1).** **The recorded version is kept**, as for the post-crop vignette: decoded
/// values carry their version and every edit (``with(_:_:)``, Copy/Paste/Sync, a preset onto an existing operation)
/// keeps it; only the edit that creates the operation (values at recipe identity become non-identity) records
/// ``algorithmVersion``, because values at identity always carry it (there is no operation to version). Both versions
/// have the same parameters, Lightroom's numbers in both (Copy/Paste keeps the destination's version).
/// ``ProcessBump2/isEnabled`` decides whether version 2 exists.
///
/// Every field of this operation is render-effective, so its recipe identity and its render
/// identity are the same predicate (operator sheet 0.6).
public struct PresenceValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "presence"
    /// The version new operations record: 2 (vibrance v2) when ``ProcessBump2/isEnabled``, else 1.
    public static var algorithmVersion: Int { ProcessBump2.isEnabled ? 2 : legacyVersion }
    /// S10's OP-PRESENCE-1, kept for the recipes that recorded it.
    public static let legacyVersion = 1
    /// The versions this build renders (version 2 only with ``ProcessBump2/isEnabled``).
    public static var renderableVersions: Set<Int> { ProcessBump2.isEnabled ? [1, 2] : [1] }
    public static let minimum = -100
    public static let maximum = 100
    /// Arrow-key step and Shift+arrow fine step (brief section 7; to be verified against Lightroom).
    public static let keyboardStep = 5
    public static let fineStep = 1

    /// Both fields 0, at ``algorithmVersion`` (computed: it follows ``ProcessBump2``).
    public static var identity: PresenceValues { PresenceValues(unchecked: 0, 0, version: algorithmVersion) }

    public let saturation: Int
    public let vibrance: Int
    /// The operation version that renders these values (1 or 2; ``algorithmVersion`` at recipe identity).
    public let version: Int

    private init(unchecked saturation: Int, _ vibrance: Int, version: Int) {
        self.saturation = saturation
        self.vibrance = vibrance
        // No operation, nothing to version: values at recipe identity always carry the current version.
        self.version = saturation == 0 && vibrance == 0 ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: a value outside −100…100, or a version this build does not render
    /// (``renderableVersions``), is `invalidInput`.
    public init(saturation: Int = 0, vibrance: Int = 0, version: Int = PresenceValues.algorithmVersion) throws(PhotoError) {
        for (field, value) in [(PresenceField.saturation, saturation), (.vibrance, vibrance)] {
            guard (Self.minimum...Self.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "\(field.rawValue) \(value) is outside -100...100")
            }
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "presence version \(version) is not rendered by this build")
        }
        self.init(unchecked: saturation, vibrance, version: version)
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, minimum), maximum) }

    public subscript(field: PresenceField) -> Int {
        switch field {
        case .saturation: saturation
        case .vibrance: vibrance
        }
    }

    /// The same values with one field changed (clamped to the range), **at `self`'s version**: an edit never changes the
    /// operator. From recipe identity (which carries ``algorithmVersion``) this is the edit that creates the operation, so
    /// it records ``algorithmVersion``.
    public func with(_ field: PresenceField, _ value: Int) -> PresenceValues {
        let clamped = Self.clamp(value)
        return PresenceValues(unchecked: field == .saturation ? clamped : saturation, field == .vibrance ? clamped : vibrance,
                              version: version)
    }

    /// ADR-144 with ADR-100.1: the same values at the current version (Update to Current Process). Values without an
    /// operation are returned unchanged.
    public var atCurrentProcess: PresenceValues {
        guard !isRecipeIdentity else { return self }
        return PresenceValues(unchecked: saturation, vibrance, version: Self.algorithmVersion)
    }

    /// A stored operation that is not at the current version.
    public var needsProcessUpdate: Bool { !isRecipeIdentity && version != Self.algorithmVersion }

    /// Both at 0: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { saturation == 0 && vibrance == 0 }
    /// Both at 0: the operation has no graph node (an exact bypass).
    public var isRenderIdentity: Bool { isRecipeIdentity }
    public var isIdentity: Bool { isRecipeIdentity }

    public var description: String {
        let base = "saturation \(saturation), vibrance \(vibrance)"
        return version == Self.legacyVersion ? base : base + ", version \(version)"
    }
}

/// The encoder element of one `presence` operation, at the values' own version (versions 1 and 2 have the same
/// parameters): `{"id":"presence","params":{"saturation":-3,"vibrance":11},"version":1}` (a version-1 recipe re-encodes
/// as version 1, byte for byte). Both keys are always present; the strict decoder requires exactly them.
public struct PresenceOperationElement: Sendable, Hashable, Encodable {
    public let presence: PresenceValues

    public init(_ presence: PresenceValues) {
        self.presence = presence
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let saturation: Int
        let vibrance: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(PresenceValues.operationID, forKey: .id)
        try container.encode(Parameters(saturation: presence.saturation, vibrance: presence.vibrance), forKey: .params)
        try container.encode(presence.version, forKey: .version)
    }
}
