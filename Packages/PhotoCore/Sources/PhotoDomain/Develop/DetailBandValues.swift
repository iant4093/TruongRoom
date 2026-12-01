import Foundation

/// One field of `detailBand` (v1: OP-DETAIL-BAND-1, S10–S15 operator sheet section 5.1; v2:
/// OP-DETAIL-BAND-2, ADR-095):
/// Clarity and Texture, in Lightroom's numbers (−100…+100, default 0; ADR-046 item 1). No pixel
/// match with Lightroom is claimed for any value (ADR-046.1): the operator acts after Apple's
/// rendering, and its constants are not frozen until the GPU cost lines of ADR-095.4 pass
/// (``DetailBandConstants`` and ``DetailBandPyramidConstants`` in PhotoImaging).
public enum DetailBandField: String, Sendable, Hashable, CaseIterable, Codable {
    case texture
    case clarity

    /// The row title in the Basic panel's Presence group ("Texture", "Clarity").
    public var label: String {
        switch self {
        case .texture: "Texture"
        case .clarity: "Clarity"
        }
    }

    /// The history label ("Texture"; menus read "Undo Texture"; brief section 5).
    public var historyLabel: String { label }

    /// The slider row's control identifier (`detail.texture`; accessibility id
    /// `develop.detail.texture`; brief section 7).
    public var controlID: String { "detail.\(rawValue)" }

    /// The field's key in the recipe's `params` and in a command intent.
    public var recipeKey: String { rawValue }

    /// The Lightroom XMP field this one maps to, structurally (operator sheet 8: `crs:Texture` ↔
    /// texture FT-044, `crs:Clarity2012` ↔ clarity FT-045; level 2 after E-DB). The legacy
    /// `crs:Clarity` (process versions before 2012) is unsupported (FT-055). The importer is S22's;
    /// no visual equivalence is claimed (Q05).
    public var xmpKey: String {
        switch self {
        case .texture: "crs:Texture"
        case .clarity: "crs:Clarity2012"
        }
    }

    /// Lightroom's order inside Presence: Texture, Clarity (then Dehaze, Vibrance, Saturation).
    public static let displayOrder: [DetailBandField] = [.texture, .clarity]
}

/// The two integer parameters of `detailBand`, and the operation version that renders them.
///
/// Both fields are render-effective, so recipe identity and render identity coincide: the
/// operation is stored, and has a graph node, exactly when one of them is not 0 (operator sheet
/// 0.10).
///
/// **Versions (ADR-095.3, ADR-134).** Version 1 is OP-DETAIL-BAND-1 (guided-filter bands, Clarity's
/// base from the analysis node); version 2 is OP-DETAIL-BAND-2 (a local-Laplacian pyramid in log
/// luminance; no analysis). The parameters are the same in both. ADR-134: version 2 is far weaker
/// than Lightroom (and than version 1), so it is **not** the user-facing Clarity/Texture: new values
/// record ``algorithmVersion`` (1), and no Update-to-Current-Process step moves 1 to 2. Version 2
/// stays renderable (an internal operator: Dehaze's ADR-130 detail term uses its pyramid) and a value
/// that recorded it keeps it. **The recorded version is kept**: decoded values carry their version,
/// and ``with(_:_:)`` (an edit of one field) keeps it, so an edit never changes the operator. Values
/// at identity carry ``algorithmVersion`` whatever they were built from (there is no operation to
/// version; every identity is equal).
public struct DetailBandValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "detailBand"
    /// The version new values record (ADR-134): 1, OP-DETAIL-BAND-1 (version 2 is not user-facing).
    public static let algorithmVersion = 1
    /// The versions this build renders: 1 and 2 (OP-DETAIL-BAND-2, an internal operator; ADR-134).
    public static let renderableVersions: Set<Int> = [1, 2]
    public static let range: ClosedRange<Int> = -100...100
    /// Arrow-key step and Shift+arrow fine step (brief section 7: ±5 / ±1).
    public static let keyboardStep = 5
    public static let fineStep = 1

    /// Both 0.
    public static let identity = DetailBandValues(unchecked: 0, 0, version: algorithmVersion)

    public let texture: Int
    public let clarity: Int
    /// The operation version that renders these values (1 or 2; ``algorithmVersion`` at identity).
    public let version: Int

    private init(unchecked texture: Int, _ clarity: Int, version: Int) {
        self.texture = texture
        self.clarity = clarity
        self.version = texture == 0 && clarity == 0 ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: a value outside −100…100, or a version this build
    /// does not render, is `invalidInput`.
    public init(texture: Int = 0, clarity: Int = 0, version: Int = DetailBandValues.algorithmVersion) throws(PhotoError) {
        for (field, value) in [(DetailBandField.texture, texture), (.clarity, clarity)] where !Self.range.contains(value) {
            throw PhotoError(.invalidInput, safeDiagnostic: "detailBand \(field.recipeKey) \(value) is outside -100...100")
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "detailBand version \(version) is not rendered by this build")
        }
        self.init(unchecked: texture, clarity, version: version)
    }

    public static func clamp(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    public subscript(field: DetailBandField) -> Int {
        switch field {
        case .texture: texture
        case .clarity: clarity
        }
    }

    /// The same values with one field changed (clamped to the range), **at `self`'s version**: an
    /// edit never changes the operator. From identity (no operation) the result is at
    /// ``algorithmVersion``.
    public func with(_ field: DetailBandField, _ value: Int) -> DetailBandValues {
        let clamped = Self.clamp(value)
        return DetailBandValues(unchecked: field == .texture ? clamped : texture, field == .clarity ? clamped : clarity, version: version)
    }

    /// Both 0: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { texture == 0 && clarity == 0 }

    /// Both 0: no graph node (an exact byte bypass). Equal to recipe identity for this operation.
    public var isRenderIdentity: Bool { isRecipeIdentity }

    /// True when the clarity term needs the analysis node's clarity coefficients: version 1 only
    /// (version 2's pyramid needs no analysis; ADR-095.3).
    public var needsClarityAnalysis: Bool { clarity != 0 && version == 1 }

    /// "+11", "0", "-12" (ASCII sign; monospaced digits in the UI), as Basic tone.
    public static func displayText(_ value: Int) -> String {
        value > 0 ? "+\(value)" : "\(value)"
    }

    /// Typed text: an optional sign (`+`, `-` or `−`) and one to three digits; anything else is
    /// nil. The caller clamps.
    public static func parse(_ text: String) -> Int? {
        BasicToneValues.parse(text)
    }

    public var description: String { "texture \(texture), clarity \(clarity) (v\(version))" }
}

/// The encoder element of one `detailBand` operation, at the values' own version:
/// `{"id":"detailBand","params":{"clarity":-12,"texture":11},"version":1}` (operator sheet 0.10;
/// a version-2 value re-encodes as version 2). Both keys are always present; the strict decoder
/// requires exactly them.
public struct DetailBandOperationElement: Sendable, Hashable, Encodable {
    public let values: DetailBandValues

    public init(_ values: DetailBandValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let clarity: Int
        let texture: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(DetailBandValues.operationID, forKey: .id)
        try container.encode(Parameters(clarity: values.clarity, texture: values.texture), forKey: .params)
        try container.encode(values.version, forKey: .version)
    }
}
