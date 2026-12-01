import Foundation

/// One field of OP-VIGNETTE-PC-1 (`postCropVignette` v1; S10–S15 operator sheets section 6.1).
public enum VignetteField: String, Sendable, Hashable, CaseIterable, Codable {
    case amount
    case midpoint
    case roundness
    case feather
    case highlights

    /// The row title ("Amount").
    public var label: String {
        switch self {
        case .amount: "Amount"
        case .midpoint: "Midpoint"
        case .roundness: "Roundness"
        case .feather: "Feather"
        case .highlights: "Highlights"
        }
    }

    /// The history label ("Vignette Amount"; menus read "Undo Vignette Amount").
    public var historyLabel: String { "Vignette \(label)" }

    /// The slider row's control identifier (`vignette.amount`; accessibility id `develop.vignette.amount`).
    public var controlID: String { "vignette.\(rawValue)" }

    public var minimum: Int {
        switch self {
        case .amount, .roundness: -100
        case .midpoint, .feather, .highlights: 0
        }
    }

    public var maximum: Int { 100 }

    /// Lightroom's defaults: 0 / 50 / 0 / 50 / 0.
    public var defaultValue: Int {
        switch self {
        case .amount, .roundness, .highlights: 0
        case .midpoint, .feather: 50
        }
    }

    /// Whether the row shows a sign ("−2", "+10"): the two fields whose range is −100…+100.
    public var isSigned: Bool { minimum < 0 }

    /// The rows of the Post-Crop Vignetting section in display order (Lightroom's order).
    public static let displayOrder: [VignetteField] = [.amount, .midpoint, .roundness, .feather, .highlights]
}

/// The rendering style of the post-crop vignette (`style` in recipe bytes; `crs:PostCropVignetteStyle`).
///
/// Only Highlight Priority (Lightroom's style 1 and its default) is implemented (C-17; ADR-053
/// item 4, U-10). Color Priority and Paint Overlay are named here so that a recipe carrying one
/// is recognized and reported as **unsupported**, never rendered as Highlight Priority; the app
/// never writes them and no control offers them as a working option.
public enum VignetteStyle: String, Sendable, Hashable, CaseIterable, Codable {
    case highlightPriority
    case colorPriority
    case paintOverlay

    /// "Highlight Priority", "Color Priority", "Paint Overlay".
    public var label: String {
        switch self {
        case .highlightPriority: "Highlight Priority"
        case .colorPriority: "Color Priority"
        case .paintOverlay: "Paint Overlay"
        }
    }

    /// Whether this build renders the style.
    public var isSupported: Bool { self == .highlightPriority }

    /// The styles this build cannot render, in Lightroom's menu order.
    public static let unsupported: [VignetteStyle] = [.colorPriority, .paintOverlay]
}

/// The parameters of `postCropVignette` v1 (Lightroom's numbers and ranges: amount −100…+100,
/// midpoint 0…100, roundness −100…+100, feather 0…100, highlights 0…100; defaults 0 / 50 / 0 /
/// 50 / 0; `crs:PostCropVignetteAmount/Midpoint/Roundness/Feather/HighlightContrast`). The
/// operator runs after the geometry slot, in the crop frame. No pixel match with Lightroom is
/// claimed for any value.
///
/// **Recipe identity is not render identity** (operator sheet 0.6): the operation is stored
/// whenever a field differs from its default (a midpoint set while the amount is 0 survives a
/// reopen), and has a graph node only when the amount is not 0.
///
/// **Versions (ADR-140, under ADR-100.1).** Version 1 is OP-VIGNETTE-PC-1 (S15, after geometry). Version 2 is VG-1
/// (e-vignette-2026-11-14, frozen `050ab42f…`), which renders in the scene stage. **The recorded version is kept**, as
/// for `grain` and `perspective`: decoded values carry their version and every edit (``with(_:_:)``, Copy/Paste/Sync,
/// a preset onto an existing operation) keeps it; only the edit that creates the operation (values at recipe identity
/// become non-identity) records ``algorithmVersion``, because values at identity always carry it (there is no operation
/// to version). Both versions have the same parameters. ``ToneProcessV3/isEnabled`` decides whether version 2 exists.
public struct VignetteValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "postCropVignette"
    /// The version new operations record: 2 (VG-1) when ``ToneProcessV3/isEnabled``, else 1.
    public static var algorithmVersion: Int { ToneProcessV3.isEnabled ? 2 : legacyVersion }
    /// S15's OP-VIGNETTE-PC-1, kept for the recipes that recorded it.
    public static let legacyVersion = 1
    /// The versions this build renders (version 2 only with ``ToneProcessV3/isEnabled``).
    public static var renderableVersions: Set<Int> { ToneProcessV3.isEnabled ? [1, 2] : [1] }
    /// Arrow-key step and Shift+arrow fine step (brief section 7; to be verified against Lightroom).
    public static let keyboardStep = 5
    public static let fineStep = 1
    /// What the Highlights row shows while the amount is 0 or positive.
    public static let highlightsDisabledReason = "Highlights applies to a darkening vignette (a negative Amount)"
    /// What Develop and export report for a recipe that carries another style.
    public static let unsupportedStyleDiagnostic = "post-crop vignette style is not supported (only Highlight Priority is)"

    /// Every field at its default and the default style, at ``algorithmVersion`` (computed: it follows ``ToneProcessV3``).
    public static var identity: VignetteValues { VignetteValues(unchecked: 0, 50, 0, 50, 0, .highlightPriority, version: algorithmVersion) }

    public let amount: Int
    public let midpoint: Int
    public let roundness: Int
    public let feather: Int
    public let highlights: Int
    public let style: VignetteStyle
    /// The operation version that renders these values (1 or 2; ``algorithmVersion`` at recipe identity).
    public let version: Int

    private init(
        unchecked amount: Int, _ midpoint: Int, _ roundness: Int, _ feather: Int, _ highlights: Int, _ style: VignetteStyle, version: Int
    ) {
        self.amount = amount
        self.midpoint = midpoint
        self.roundness = roundness
        self.feather = feather
        self.highlights = highlights
        self.style = style
        // No operation, nothing to version: values at recipe identity always carry the current version.
        let isDefault = amount == 0 && midpoint == 50 && roundness == 0 && feather == 50 && highlights == 0 && style == .highlightPriority
        self.version = isDefault ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: a value outside its field's range, or a version this build does not
    /// render, is `invalidInput`. The style is kept as given; ``usesUnsupportedStyle`` says whether this build renders it.
    public init(
        amount: Int = 0, midpoint: Int = 50, roundness: Int = 0, feather: Int = 50, highlights: Int = 0,
        style: VignetteStyle = .highlightPriority, version: Int = VignetteValues.algorithmVersion
    ) throws(PhotoError) {
        let given: [(VignetteField, Int)] = [
            (.amount, amount), (.midpoint, midpoint), (.roundness, roundness), (.feather, feather), (.highlights, highlights),
        ]
        for (field, value) in given {
            guard (field.minimum...field.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "vignette \(field.rawValue) \(value) is outside \(field.minimum)...\(field.maximum)")
            }
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "postCropVignette version \(version) is not rendered by this build")
        }
        self.init(unchecked: amount, midpoint, roundness, feather, highlights, style, version: version)
    }

    public static func clamp(_ value: Int, _ field: VignetteField) -> Int { min(max(value, field.minimum), field.maximum) }

    public subscript(field: VignetteField) -> Int {
        switch field {
        case .amount: amount
        case .midpoint: midpoint
        case .roundness: roundness
        case .feather: feather
        case .highlights: highlights
        }
    }

    /// The same values with one field changed (clamped to its range), **at `self`'s version**: an edit never changes
    /// the operator. The style is kept. From recipe identity (which carries ``algorithmVersion``) this is the edit that
    /// creates the operation, so it records ``algorithmVersion``.
    public func with(_ field: VignetteField, _ value: Int) -> VignetteValues {
        let clamped = Self.clamp(value, field)
        return VignetteValues(
            unchecked: field == .amount ? clamped : amount, field == .midpoint ? clamped : midpoint,
            field == .roundness ? clamped : roundness, field == .feather ? clamped : feather,
            field == .highlights ? clamped : highlights, style, version: version
        )
    }

    /// ADR-140 with ADR-100.1: the same slider values and style at the current version (Update to Current Process).
    /// Values without an operation are returned unchanged.
    public var atCurrentProcess: VignetteValues {
        guard !isRecipeIdentity else { return self }
        return VignetteValues(unchecked: amount, midpoint, roundness, feather, highlights, style, version: Self.algorithmVersion)
    }

    /// A stored operation that is not at the current version.
    public var needsProcessUpdate: Bool { !isRecipeIdentity && version != Self.algorithmVersion }

    /// Every field at its default and the default style: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { self == .identity }
    /// Amount 0: the operation has no graph node (an exact bypass), whatever the other fields hold.
    public var isRenderIdentity: Bool { amount == 0 }
    public var isIdentity: Bool { isRecipeIdentity }

    /// A style this build cannot render (Color Priority, Paint Overlay; U-10). A recipe that
    /// carries one is unsupported even at amount 0: it is never shown as if it were Highlight
    /// Priority.
    public var usesUnsupportedStyle: Bool { !style.isSupported }

    /// Highlights acts on darkening only (operator sheet 6.1): its row is disabled at amount ≥ 0.
    public var highlightsApplies: Bool { amount < 0 }

    /// "+12", "−2", "0" for the signed fields; "50" for the others (U+2212 minus).
    public static func displayText(_ value: Int, _ field: VignetteField) -> String {
        guard field.isSigned else { return String(value) }
        if value > 0 { return "+\(value)" }
        if value < 0 { return "\u{2212}\(-value)" }
        return "0"
    }

    /// Parses a typed value: an optional sign (ASCII or U+2212) and digits; nil when it is not
    /// a whole number. The caller clamps to the field's range.
    public static func parse(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{2212}", with: "-")
        guard !trimmed.isEmpty, trimmed.utf8.count <= 6 else { return nil }
        return Int(trimmed.hasPrefix("+") ? String(trimmed.dropFirst()) : trimmed)
    }

    public var description: String {
        let base = "amount \(amount), midpoint \(midpoint), roundness \(roundness), feather \(feather), highlights \(highlights), style \(style.rawValue)"
        return version == Self.legacyVersion ? base : base + ", version \(version)"
    }
}

/// The encoder element of one `postCropVignette` operation, at the values' own version (versions 1 and 2 have the
/// same parameters):
/// `{"id":"postCropVignette","params":{"amount":-2,"feather":78,"highlights":0,"midpoint":45,"roundness":0,"style":"highlightPriority"},"version":1}`
/// (a version-1 recipe re-encodes as version 1, byte for byte).
/// All six keys are always present; the strict decoder requires exactly them.
public struct VignetteOperationElement: Sendable, Hashable, Encodable {
    public let vignette: VignetteValues

    public init(_ vignette: VignetteValues) {
        self.vignette = vignette
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let amount: Int
        let feather: Int
        let highlights: Int
        let midpoint: Int
        let roundness: Int
        let style: String
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(VignetteValues.operationID, forKey: .id)
        try container.encode(
            Parameters(amount: vignette.amount, feather: vignette.feather, highlights: vignette.highlights, midpoint: vignette.midpoint,
                       roundness: vignette.roundness, style: vignette.style.rawValue),
            forKey: .params
        )
        try container.encode(vignette.version, forKey: .version)
    }
}
