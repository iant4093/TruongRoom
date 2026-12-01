import Foundation

/// Dehaze (`dehaze`, the declared slot of graph v3 between exposure and detailBand) ships as an
/// **approximate, labelled** operator (ADR-130, the user's decision of 2026-11-07): card 5's H-c arm
/// for positive amounts and N-b for negative ones (lab `e-dehaze-card7-2026-11-03/IMPLEMENTATION-NOTES.md`).
/// E-DH-7 found no arm that matches Lightroom (LR-D fails at |amount| ≤ 50), so the row, the inventory
/// and every import report say "approximate — not matching Lightroom"; it is never described as
/// Lightroom-matched.
///
/// **Process version (ADR-130 item 3, ADR-100.1).** The operator is `dehaze` version 1. A later matched
/// Dehaze is a new operation version; recipes that recorded version 1 keep rendering version 1 (the
/// recorded version is kept by edits, as detailBand's is), so no existing photo's render changes.
public enum DehazeStatus {
    /// True since ADR-130 (approximate, labelled).
    public static let isAvailable = true
    /// The row title.
    public static let label = "Dehaze"
    /// ADR-130 item 1: the label shown with the row (and in the inventory), verbatim.
    public static let approximateLabel = "approximate — not matching Lightroom"
    /// The note under Presence and the row's tooltip.
    public static let approximateNote = "Dehaze is approximate — not matching Lightroom."
    /// ADR-130 item 2: the per-photo report note when an imported Lightroom Dehaze value is applied
    /// (sidecar, preset, catalog import).
    public static let importedNote = "Dehaze applied: approximate — not matching Lightroom"
    /// The row's control identifier (`develop.detail.dehaze`).
    public static let controlID = "detail.dehaze"
    /// The operation id in recipe bytes.
    public static let operationID = "dehaze"
    /// The Lightroom XMP field (operator sheet 8: `crs:Dehaze` ↔ amount, FT-046).
    public static let xmpKey = "crs:Dehaze"
}

/// The one integer parameter of `dehaze` (Lightroom's number and range, −100…+100, default 0;
/// `crs:Dehaze`) and the operation version that renders it.
///
/// Amount is render-effective, so recipe identity and render identity coincide: the operation is
/// stored, and has a graph node, exactly when the amount is not 0. **The recorded version is kept**:
/// ``with(amount:)`` keeps it, and values at identity carry ``algorithmVersion`` (there is no
/// operation to version), so an operation that starts from no Dehaze records the current version.
public struct DehazeValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = DehazeStatus.operationID
    /// The version new values record: 1, card 5's H-c (+) / N-b (−) approximation (ADR-130).
    public static let algorithmVersion = 1
    /// The versions this build renders.
    public static let renderableVersions: Set<Int> = [1]
    public static let range: ClosedRange<Int> = -100...100
    /// Arrow-key step and Shift+arrow fine step (as Texture and Clarity).
    public static let keyboardStep = 5
    public static let fineStep = 1

    /// Amount 0.
    public static let identity = DehazeValues(unchecked: 0, version: algorithmVersion)

    public let amount: Int
    /// The operation version that renders these values (``algorithmVersion`` at identity).
    public let version: Int

    private init(unchecked amount: Int, version: Int) {
        self.amount = amount
        self.version = amount == 0 ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: an amount outside −100…100, or a version this build
    /// does not render, is `invalidInput`.
    public init(amount: Int = 0, version: Int = DehazeValues.algorithmVersion) throws(PhotoError) {
        guard Self.range.contains(amount) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "dehaze amount \(amount) is outside -100...100")
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "dehaze version \(version) is not rendered by this build")
        }
        self.init(unchecked: amount, version: version)
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, range.lowerBound), range.upperBound) }

    /// The same values with another amount (clamped), at the recorded version.
    public func with(amount value: Int) -> DehazeValues {
        DehazeValues(unchecked: Self.clamp(value), version: version)
    }

    /// Amount 0: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { amount == 0 }
    /// Amount 0: the operation has no graph node (an exact bypass).
    public var isRenderIdentity: Bool { isRecipeIdentity }
    public var isIdentity: Bool { isRecipeIdentity }

    /// a = amount / 100 ∈ [−1, 1] (the operator's strength argument).
    public var strength: Double { Double(amount) / 100 }

    public var description: String { "amount \(amount) (v\(version))" }
}

/// The encoder element of one `dehaze` operation: `{"id":"dehaze","params":{"amount":-25},"version":1}`.
/// The strict decoder requires exactly the `amount` key.
public struct DehazeOperationElement: Sendable, Hashable, Encodable {
    public let dehaze: DehazeValues

    public init(_ dehaze: DehazeValues) {
        self.dehaze = dehaze
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let amount: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(DehazeValues.operationID, forKey: .id)
        try container.encode(Parameters(amount: dehaze.amount), forKey: .params)
        try container.encode(dehaze.version, forKey: .version)
    }
}
