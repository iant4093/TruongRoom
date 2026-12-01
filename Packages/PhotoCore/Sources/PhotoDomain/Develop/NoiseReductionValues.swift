import Foundation

/// One field of OP-NR-CONV-1 (`noiseReduction` v1; S10–S15 operator sheet section 4.3): the
/// provider's own, conventional noise reduction. It is never ML denoise and is never labeled AI
/// or "Denoise" (document 27; ML denoise is a different slice).
///
/// What the lab evidence fixed (ADR-058 item 3, ADR-060 item 2, ADR-062 item 5):
/// - **Color** → the provider's `colorNoiseReductionAmount`: adopted.
/// - **Luminance Contrast** → `contrastAmount`: adopted.
/// - **Luminance** → `luminanceNoiseReductionAmount`: adopted for **provider decoder 8 only**,
///   keyed on the decoder version read back for the file (a DNG can read back 7, 8 or 8.dng).
///   With another decoder the row is unavailable for that photo, with the reason.
/// - **Luminance Detail** (`detailAmount`): unsupported (it did not behave as Lightroom's Detail).
/// - **Color Detail** and **Color Smoothness**: no provider control; disabled until the graph
///   noise reduction of R1 (ADR-053 item 1).
/// The three unavailable fields exist in the v1 encoding with Lightroom's defaults; a recipe with
/// another value for one of them is refused by the catalog's recipe codec, never rendered as if
/// it were the default.
public enum NoiseReductionField: String, Sendable, Hashable, CaseIterable, Codable {
    case luminance
    case luminanceDetail
    case luminanceContrast
    case color
    case colorDetail
    case colorSmoothness

    /// The row title inside the "Noise Reduction" group, as in Lightroom ("Luminance", "Detail",
    /// "Contrast", "Color", "Detail", "Smoothness").
    public var label: String {
        switch self {
        case .luminance: "Luminance"
        case .luminanceDetail, .colorDetail: "Detail"
        case .luminanceContrast: "Contrast"
        case .color: "Color"
        case .colorSmoothness: "Smoothness"
        }
    }

    /// The history label ("Color Noise Reduction"; menus read "Undo Color Noise Reduction").
    public var historyLabel: String {
        switch self {
        case .luminance: "Luminance Noise Reduction"
        case .luminanceDetail: "Luminance Noise Reduction Detail"
        case .luminanceContrast: "Luminance Noise Reduction Contrast"
        case .color: "Color Noise Reduction"
        case .colorDetail: "Color Noise Reduction Detail"
        case .colorSmoothness: "Color Noise Reduction Smoothness"
        }
    }

    /// The slider row's control identifier (`noise.color`; accessibility id `develop.noise.color`).
    public var controlID: String { "noise.\(rawValue)" }

    /// Lightroom's RAW defaults (operator sheet 0.10): 0 / 50 / 0 / 25 / 50 / 50.
    public var defaultValue: Int {
        switch self {
        case .luminance, .luminanceContrast: 0
        case .color: 25
        case .luminanceDetail, .colorDetail, .colorSmoothness: 50
        }
    }

    /// The provider control this field overrides; nil for a field with no usable provider control.
    public var providerControl: ProviderOverrides.Control? {
        switch self {
        case .luminance: .luminanceNoiseReductionAmount
        case .luminanceContrast: .contrastAmount
        case .color: .colorNoiseReductionAmount
        case .luminanceDetail, .colorDetail, .colorSmoothness: nil
        }
    }

    /// False for the three fields this build has no method for.
    public var isAvailable: Bool { providerControl != nil }

    /// Why an unavailable field's row is disabled (its tooltip and accessibility help).
    public var unavailableReason: String? {
        switch self {
        case .luminance, .luminanceContrast, .color:
            nil
        case .luminanceDetail:
            "Luminance Detail is not available: Apple's RAW decoder has no control that behaves like it (measured). The value stays 50."
        case .colorDetail:
            "Color Detail is not available yet: it arrives with the app's own noise reduction (first full release). The value stays 50."
        case .colorSmoothness:
            "Color Smoothness is not available yet: it arrives with the app's own noise reduction (first full release). The value stays 50."
        }
    }

    /// Luminance, Detail, Contrast, then Color, Detail, Smoothness (Lightroom's order).
    public static let displayOrder: [NoiseReductionField] = [.luminance, .luminanceDetail, .luminanceContrast, .color, .colorDetail, .colorSmoothness]
}

/// The six integer parameters of `noiseReduction` v1 (Lightroom's numbers, 0…100).
///
/// It is a **provider-stage** operation: it has no graph node. Each available field that differs
/// from its default becomes a decode override (``ProviderOverrides``), converted to the provider's
/// own amount by the anchored mapping (``NoiseReductionMapping``), so every change re-decodes.
/// All six at their defaults is the absence of the operation: the decode is exactly the provider's
/// default (Luminance 0 is the provider's default floor, not "none": ADR-053 item 1).
public struct NoiseReductionValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "noiseReduction"
    public static let algorithmVersion = 1
    public static let range: ClosedRange<Int> = 0...100
    /// Arrow-key step and Shift+arrow fine step (brief section 7).
    public static let keyboardStep = 5
    public static let fineStep = 1
    /// The phrase the recipe codec uses when it refuses a value for an unavailable field; Develop's
    /// coverage line recognizes it.
    public static let unavailableFieldsDiagnostic = "Luminance Detail, Color Detail and Color Smoothness are not available in this build"

    public static let defaults = NoiseReductionValues(unchecked: 0, 50, 0, 25, 50, 50)

    public let luminance: Int
    public let luminanceDetail: Int
    public let luminanceContrast: Int
    public let color: Int
    public let colorDetail: Int
    public let colorSmoothness: Int

    private init(unchecked luminance: Int, _ luminanceDetail: Int, _ luminanceContrast: Int, _ color: Int, _ colorDetail: Int,
                 _ colorSmoothness: Int) {
        self.luminance = luminance
        self.luminanceDetail = luminanceDetail
        self.luminanceContrast = luminanceContrast
        self.color = color
        self.colorDetail = colorDetail
        self.colorSmoothness = colorSmoothness
    }

    /// Validation before any decode: a value outside 0…100 is `invalidInput`.
    public init(luminance: Int = 0, luminanceDetail: Int = 50, luminanceContrast: Int = 0, color: Int = 25, colorDetail: Int = 50,
                colorSmoothness: Int = 50) throws(PhotoError) {
        for (field, value) in [(NoiseReductionField.luminance, luminance), (.luminanceDetail, luminanceDetail),
                               (.luminanceContrast, luminanceContrast), (.color, color), (.colorDetail, colorDetail),
                               (.colorSmoothness, colorSmoothness)] {
            guard Self.range.contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "noiseReduction \(field.rawValue) \(value) is outside 0...100")
            }
        }
        self.init(unchecked: luminance, luminanceDetail, luminanceContrast, color, colorDetail, colorSmoothness)
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, range.lowerBound), range.upperBound) }

    public subscript(field: NoiseReductionField) -> Int {
        switch field {
        case .luminance: luminance
        case .luminanceDetail: luminanceDetail
        case .luminanceContrast: luminanceContrast
        case .color: color
        case .colorDetail: colorDetail
        case .colorSmoothness: colorSmoothness
        }
    }

    /// The same values with one field changed (clamped to 0…100).
    public func with(_ field: NoiseReductionField, _ value: Int) -> NoiseReductionValues {
        let clamped = Self.clamp(value)
        return NoiseReductionValues(
            unchecked: field == .luminance ? clamped : luminance, field == .luminanceDetail ? clamped : luminanceDetail,
            field == .luminanceContrast ? clamped : luminanceContrast, field == .color ? clamped : color,
            field == .colorDetail ? clamped : colorDetail, field == .colorSmoothness ? clamped : colorSmoothness
        )
    }

    /// Every field at its default: the operation is absent from the recipe, and the decode is the
    /// provider's default (both identities are the same for this operation).
    public var isIdentity: Bool { self == Self.defaults }
    public var isRecipeIdentity: Bool { isIdentity }
    public var isRenderIdentity: Bool { isIdentity }

    /// A value for a field this build has no method for (not its default).
    public var usesUnavailableFields: Bool {
        NoiseReductionField.allCases.contains { !$0.isAvailable && self[$0] != $0.defaultValue }
    }

    /// The decode overrides of these values: one entry per available field that differs from its
    /// default, in the operation's own units (0…100). A field at its default adds nothing, so the
    /// provider's read-back default is used for it exactly.
    public func addOverrides(to overrides: inout ProviderOverrides) {
        for field in NoiseReductionField.allCases where self[field] != field.defaultValue {
            guard let control = field.providerControl else { continue }
            overrides[control] = Double(self[field])
        }
    }

    /// "25", "0" (monospaced digits in the UI).
    public static func displayText(_ value: Int) -> String { "\(value)" }

    /// Typed text: one to three digits; anything else is nil. The caller clamps.
    public static func parse(_ text: String) -> Int? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = CharacterSet(charactersIn: "0123456789")
        guard !body.isEmpty, body.count <= 3, body.unicodeScalars.allSatisfy(digits.contains) else { return nil }
        return Int(body)
    }

    public var description: String {
        "luminance \(luminance)/\(luminanceDetail)/\(luminanceContrast), color \(color)/\(colorDetail)/\(colorSmoothness)"
    }
}

/// The encoder element of one `noiseReduction` operation (version 1):
/// `{"id":"noiseReduction","params":{"color":60,"colorDetail":50,"colorSmoothness":50,"luminance":0,"luminanceContrast":0,"luminanceDetail":50},"version":1}`.
/// All six keys are always present; the strict decoder requires exactly them.
public struct NoiseReductionOperationElement: Sendable, Hashable, Encodable {
    public let values: NoiseReductionValues

    public init(_ values: NoiseReductionValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let color: Int
        let colorDetail: Int
        let colorSmoothness: Int
        let luminance: Int
        let luminanceContrast: Int
        let luminanceDetail: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(NoiseReductionValues.operationID, forKey: .id)
        try container.encode(
            Parameters(color: values.color, colorDetail: values.colorDetail, colorSmoothness: values.colorSmoothness,
                       luminance: values.luminance, luminanceContrast: values.luminanceContrast, luminanceDetail: values.luminanceDetail),
            forKey: .params
        )
        try container.encode(NoiseReductionValues.algorithmVersion, forKey: .version)
    }
}

/// The anchored mapping from Lightroom's 0…100 to the provider's amount (operator sheet 4.3).
///
/// For a value `v` with Lightroom default `D`, the provider's read-back default `p₀` for the file
/// and the provider maximum `p_max` (1: the documented maximum; E-DET-API found no clamp, so the
/// app keeps to it):
/// - `v = D` → exactly `p₀` (so an untouched field decodes exactly as the provider's default);
/// - `v < D` → `p₀ · v / D` (down to 0);
/// - `v > D` → `p₀ + (max(p_max, p₀) − p₀) · (v − D) / (100 − D)`.
/// It is continuous and non-decreasing. With `D = 0` (Luminance, Contrast) the value 0 is the
/// provider's default floor: it cannot remove noise reduction the provider applies by default.
public enum NoiseReductionMapping {
    public static let providerMaximum = 1.0
    public static let sliderMaximum = 100

    public static func providerValue(_ value: Int, defaultValue: Int, readBack: Double, maximum: Double = providerMaximum) -> Double {
        if value == defaultValue { return readBack }
        if value < defaultValue {
            return readBack * Double(value) / Double(defaultValue)
        }
        let upper = max(maximum, readBack)
        return readBack + (upper - readBack) * Double(value - defaultValue) / Double(sliderMaximum - defaultValue)
    }
}

/// Whether one noise-reduction row can be used for a photo, with the reason when not.
public enum NoiseReductionSupport: Sendable, Hashable {
    case supported
    case unsupported(reason: String)

    public var isSupported: Bool { self == .supported }

    public var reason: String? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }

    /// The row reason for a file whose provider has no such control (rendered files: JPEG, HEIC,
    /// TIFF, PNG).
    public static let notRawReason = "Noise reduction is available for RAW photos only; this file's decoder has no such control"
    /// INT-2: the same answer for a rendered file (the rendered-file provider reports no noise controls).
    public static let renderedFileReason = RenderedProviderIdentity.rawOnlyRowReason

    /// Batch B1-H (orchestrator decision 10): Luminance from a preset or a sidecar when the decoder
    /// that renders the photo is not known (the same rule as a manual edit needs it).
    public static let luminanceUnknownDecoderReason = "Luminance noise reduction needs the photo's RAW decoder, which could not be determined; not applied"
    /// The note token of an import preset step that left Luminance out for this photo.
    public static let luminanceNotAppliedNote = "presetFieldNotApplied:LuminanceSmoothing"

    /// The row reason for Luminance on a decoder other than 8 (ADR-060 item 2).
    public static func luminanceDecoderReason(_ decoderVersion: String) -> String {
        "Luminance noise reduction is available with Apple RAW decoder 8 only; this photo uses decoder \(decoderVersion), where the control did not behave reliably in testing"
    }
}

extension RawInspection {
    /// The per-photo answer for one noise-reduction field: the build-level availability first,
    /// then the provider's own control inventory and, for Luminance, the decoder that renders the
    /// photo (`renderingDecoder`: ``renderingDecoder(for:)`` of the recipe's provider
    /// configuration; nil for an unpinned photo). It never looks at a file name or extension, and
    /// it answers through the same decision as `DecodeConfig.applying`.
    public func noiseReductionSupport(_ field: NoiseReductionField, renderingDecoder: String? = nil) -> NoiseReductionSupport {
        if let reason = field.unavailableReason { return .unsupported(reason: reason) }
        guard decodability.isDecodable else { return .unsupported(reason: "Noise reduction is unavailable: this photo cannot be decoded") }
        guard let control = field.providerControl else { return .unsupported(reason: NoiseReductionSupport.notRawReason) }
        let decoder = renderingDecoder ?? readBackDecoderVersion
        switch control.decision(reported: self.control(control.rawValue), renderingDecoder: decoder) {
        case .applicable: return .supported
        // INT-2: the capability decided; a rendered file's provider is named in the reason.
        case .notReported: return .unsupported(reason: isRenderedSource ? NoiseReductionSupport.renderedFileReason : NoiseReductionSupport.notRawReason)
        case .decoderExcluded: return .unsupported(reason: NoiseReductionSupport.luminanceDecoderReason(decoder))
        }
    }
}
