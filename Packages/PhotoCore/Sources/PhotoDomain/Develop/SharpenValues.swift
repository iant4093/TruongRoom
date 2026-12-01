import Foundation

/// One field of OP-SHARPEN-BASELINE-1 (`sharpen` v1; S10–S15 operator sheet section 4.1).
///
/// The numbers are Lightroom's (ADR-046 item 1): Amount 0…150, Radius 0.5…3.0 px (stored in
/// tenths), Detail 0…100, Masking 0…100. No pixel match with Lightroom is claimed for any value.
public enum SharpenField: String, Sendable, Hashable, CaseIterable, Codable {
    case amount
    case radius
    case detail
    case masking

    /// The row title inside the "Sharpening" group ("Amount").
    public var label: String {
        switch self {
        case .amount: "Amount"
        case .radius: "Radius"
        case .detail: "Detail"
        case .masking: "Masking"
        }
    }

    /// The history label ("Sharpening Amount"; menus read "Undo Sharpening Amount").
    public var historyLabel: String { "Sharpening \(label)" }

    /// The slider row's control identifier (`sharpen.amount`; accessibility id `develop.sharpen.amount`).
    public var controlID: String { "sharpen.\(rawValue)" }

    /// The field's key in the recipe's `params` and in a command intent (`radiusTenths` for Radius).
    public var recipeKey: String { self == .radius ? "radiusTenths" : rawValue }

    public var range: ClosedRange<Int> {
        switch self {
        case .amount: 0...150
        case .radius: 5...30
        case .detail, .masking: 0...100
        }
    }

    /// ADR-058 item 1: Amount starts at 0, **on top of Apple's own sharpening** (the test for
    /// switching Apple's off failed). The others are Lightroom's defaults.
    public var defaultValue: Int {
        switch self {
        case .amount: 0
        case .radius: 10
        case .detail: 25
        case .masking: 0
        }
    }

    /// Arrow-key step and Shift+arrow fine step: ±5 / ±1, Radius ±0.5 / ±0.1 px (brief section 7).
    public var keyboardStep: Int { 5 }
    public var fineStep: Int { 1 }

    /// The Option view of the row (document 28; operator sheet 4.2).
    public var diagnosticView: SharpenDiagnosticView {
        switch self {
        case .amount: .amount
        case .radius, .detail: .response
        case .masking: .mask
        }
    }

    /// Amount, Radius, Detail, Masking (document 33: Lightroom's order).
    public static let displayOrder: [SharpenField] = [.amount, .radius, .detail, .masking]
}

/// The four integer parameters of `sharpen` v1.
///
/// **Recipe identity is not render identity** (operator sheet 0.6): the operation is stored when
/// any field differs from its default (a Radius of 1.5 with Amount 0 survives a reopen), while
/// its graph node exists only when Amount is not 0.
public struct SharpenValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "sharpen"
    public static let algorithmVersion = 1

    /// Amount 0, Radius 1.0, Detail 25, Masking 0 (ADR-058 item 1).
    public static let defaults = SharpenValues(unchecked: 0, 10, 25, 0)

    public let amount: Int
    /// Radius in tenths of a source pixel (10 = 1.0 px).
    public let radiusTenths: Int
    public let detail: Int
    public let masking: Int

    private init(unchecked amount: Int, _ radiusTenths: Int, _ detail: Int, _ masking: Int) {
        self.amount = amount
        self.radiusTenths = radiusTenths
        self.detail = detail
        self.masking = masking
    }

    /// Validation before any graph execution: a value outside its range is `invalidInput`.
    public init(amount: Int = 0, radiusTenths: Int = 10, detail: Int = 25, masking: Int = 0) throws(PhotoError) {
        for (field, value) in [(SharpenField.amount, amount), (.radius, radiusTenths), (.detail, detail), (.masking, masking)] {
            guard field.range.contains(value) else {
                throw PhotoError(.invalidInput,
                                 safeDiagnostic: "sharpen \(field.recipeKey) \(value) is outside \(field.range.lowerBound)...\(field.range.upperBound)")
            }
        }
        self.init(unchecked: amount, radiusTenths, detail, masking)
    }

    public static func clamp(_ field: SharpenField, _ value: Int) -> Int {
        min(max(value, field.range.lowerBound), field.range.upperBound)
    }

    public subscript(field: SharpenField) -> Int {
        switch field {
        case .amount: amount
        case .radius: radiusTenths
        case .detail: detail
        case .masking: masking
        }
    }

    /// The same values with one field changed (clamped to its range).
    public func with(_ field: SharpenField, _ value: Int) -> SharpenValues {
        let clamped = Self.clamp(field, value)
        return SharpenValues(
            unchecked: field == .amount ? clamped : amount, field == .radius ? clamped : radiusTenths,
            field == .detail ? clamped : detail, field == .masking ? clamped : masking
        )
    }

    /// Every field at its default: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { self == Self.defaults }

    /// Amount 0: no graph node, whatever the other fields are (our sharpening adds nothing; the
    /// provider's own sharpening is untouched either way).
    public var isRenderIdentity: Bool { amount == 0 }

    /// Radius in source pixels (σ of the operator's Gaussian at 100 %).
    public var radius: Double { Double(radiusTenths) / 10 }

    /// "40", "25", "0"; Radius "1.0", "0.5", "3.0" (monospaced digits in the UI).
    public static func displayText(_ field: SharpenField, _ value: Int) -> String {
        guard field == .radius else { return "\(value)" }
        return "\(value / 10).\(value % 10)"
    }

    /// Typed text: digits (Radius: `d` or `d.d`, in pixels); anything else is nil. The caller clamps.
    public static func parse(_ field: SharpenField, _ text: String) -> Int? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = CharacterSet(charactersIn: "0123456789")
        guard field == .radius else {
            guard !body.isEmpty, body.count <= 3, body.unicodeScalars.allSatisfy(digits.contains) else { return nil }
            return Int(body)
        }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2, !whole.isEmpty, whole.count <= 2, whole.unicodeScalars.allSatisfy(digits.contains),
              let pixels = Int(whole) else { return nil }
        var tenths = 0
        if parts.count == 2 {
            guard parts[1].count == 1, parts[1].unicodeScalars.allSatisfy(digits.contains), let fraction = Int(parts[1]) else { return nil }
            tenths = fraction
        }
        return pixels * 10 + tenths
    }

    public var description: String {
        "amount \(amount), radius \(Self.displayText(.radius, radiusTenths)), detail \(detail), masking \(masking)"
    }
}

/// The encoder element of one `sharpen` operation (version 1):
/// `{"id":"sharpen","params":{"amount":40,"detail":25,"masking":0,"radiusTenths":10},"version":1}`.
/// All four keys are always present; the strict decoder requires exactly them.
public struct SharpenOperationElement: Sendable, Hashable, Encodable {
    public let values: SharpenValues

    public init(_ values: SharpenValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let amount: Int
        let detail: Int
        let masking: Int
        let radiusTenths: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(SharpenValues.operationID, forKey: .id)
        try container.encode(
            Parameters(amount: values.amount, detail: values.detail, masking: values.masking, radiusTenths: values.radiusTenths),
            forKey: .params
        )
        try container.encode(SharpenValues.algorithmVersion, forKey: .version)
    }
}

/// The Option views of the four sharpening rows (document 28 DIAG-02; operator sheet 4.2). Each
/// is rendered from the buffers of the operator itself for the same transient recipe; none is
/// ever part of a recipe, the history or an export.
public enum SharpenDiagnosticView: String, Sendable, Hashable, CaseIterable {
    /// Masking: the eligibility e(x), shown directly as gray (0 black: protected; 1 white: sharpened).
    case mask
    /// Amount: the luminance of the final output, sharpening included, as a neutral image.
    case amount
    /// Radius and Detail: the response R, shown as gray `clamp(0.5 + 4 R, 0, 1)`.
    case response

    /// "sharpenMask", "sharpenAmount", "sharpenResponse" (ledgers and the canvas accessibility value).
    public var identityName: String {
        switch self {
        case .mask: "sharpenMask"
        case .amount: "sharpenAmount"
        case .response: "sharpenResponse"
        }
    }

    /// The label over the canvas.
    public var label: String {
        switch self {
        case .mask: "Sharpening mask (white is sharpened, black is protected)"
        case .amount: "Sharpening amount (monochrome view of the sharpened photo)"
        case .response: "Sharpening response (gray is unchanged)"
        }
    }

    public func kind(controlID: String, gestureID: UUID) -> DiagnosticKind {
        .sharpening(self, controlID: controlID, gestureID: gestureID)
    }

    /// The gray gain of the response view: display gray = clamp(0.5 + gain · R, 0, 1) (tune).
    public static let responseGain = 4.0
    /// Added to the label while Amount is 0 (document 28: the fields describe eligibility and
    /// response even then).
    public static let amountZeroNote = "Amount 0 — no sharpening applied"
    /// Added to the label at fit (document 28; operator sheet 0.9: radii are scaled at fit).
    public static let reducedResolutionNote = "Reduced-resolution preview — zoom to 100%"
}
