import Foundation

/// One of the two numbers of OP-WB-1 (`whiteBalance` v1; S08/S09 operator sheet section 1).
public enum WhiteBalanceField: String, Sendable, Hashable, CaseIterable, Codable {
    case temperature
    case tint

    /// The row title and the history label of a gesture on the row ("Temperature"; menus read
    /// "Undo Temperature").
    public var label: String {
        switch self {
        case .temperature: "Temperature"
        case .tint: "Tint"
        }
    }

    /// The slider row's control identifier (`wb.temperature`; accessibility id `develop.wb.temperature`).
    public var controlID: String { "wb.\(rawValue)" }

    public var other: WhiteBalanceField { self == .temperature ? .tint : .temperature }
}

/// The stored mode of an explicit white balance (operator sheet 0.6). As Shot is never a mode:
/// it is the absence of the operation. The mode only labels the popup (and a later XMP export);
/// it never changes rendering.
public enum WhiteBalanceMode: String, Sendable, Hashable, CaseIterable, Codable {
    case custom
    /// Stored by Auto white balance, which is not available in this build (ADR-046 item 4): the
    /// recipe format defines it, the strict decoder reads it, and nothing in the app writes it
    /// (no Auto in Beta 1: ADR-150 item 14).
    case auto
}

/// What the "WB:" popup shows.
public enum WhiteBalancePopupMode: String, Sendable, Hashable, CaseIterable {
    case asShot
    case auto
    case custom

    public var title: String {
        switch self {
        case .asShot: "As Shot"
        case .auto: "Auto"
        case .custom: "Custom"
        }
    }
}

/// The As-Shot white balance of one source, as the provider read it back (floats), with the
/// integers the rows show for it.
///
/// As Shot itself is never these integers: an As-Shot recipe has no `whiteBalance` operation and
/// decodes with the provider's own read-back values, bit for bit as before S08 (WB-F1). The
/// integers are only what the rows display and the value a row's reset returns to (WB-F2:
/// rounded half away from zero).
public struct AsShotWhiteBalance: Sendable, Hashable {
    /// Kelvin on Apple's scale, as read back.
    public let temperature: Double
    /// Tint on Apple's scale, as read back (+ is magenta; E-WB-API, ADR-058 item 4).
    public let tint: Double

    public init(temperature: Double, tint: Double) {
        self.temperature = temperature
        self.tint = tint
    }

    /// The read-back values of an inspection whose provider can apply a white-balance override;
    /// nil when it cannot (see ``RawInspection/whiteBalanceSupport``).
    public init?(inspection: RawInspection) {
        guard inspection.whiteBalanceSupport.isSupported,
              let temperature = inspection.control(ProviderOverrides.Control.neutralTemperature.rawValue)?.value,
              let tint = inspection.control(ProviderOverrides.Control.neutralTint.rawValue)?.value
        else { return nil }
        self.init(temperature: temperature, tint: tint)
    }

    /// The Temperature row's value for As Shot: rounded half away from zero, inside 2000…50000.
    public var displayTemperature: Int {
        WhiteBalanceSetting.clampTemperature(Int(temperature.rounded(.toNearestOrAwayFromZero)))
    }

    /// The Tint row's value for As Shot: rounded half away from zero, inside −150…150.
    public var displayTint: Int {
        WhiteBalanceSetting.clampTint(Int(tint.rounded(.toNearestOrAwayFromZero)))
    }

    public func display(_ field: WhiteBalanceField) -> Int {
        field == .temperature ? displayTemperature : displayTint
    }
}

/// The white balance of a recipe (OP-WB-1, `whiteBalance` v1; ADR-046 item 1: Lightroom's
/// numbers and ranges, with no claim that a number looks the same as in Lightroom).
///
/// - **As Shot** (``asShot``): no operation in the recipe; the decode keeps every provider
///   control at its read-back default.
/// - **Explicit**: a mode (`custom`, or `auto`), an integer temperature in kelvin and an integer
///   tint, both on Apple's scale. They become provider overrides of the decode
///   (``ProviderOverrides``), never a graph node, and no second white balance is applied
///   downstream (document 22).
///
/// White balance is RAW-only: a provider that cannot apply the override reports so through
/// ``RawInspection/whiteBalanceSupport`` and the controls are shown unavailable.
public struct WhiteBalanceSetting: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "whiteBalance"
    public static let algorithmVersion = 1
    public static let temperatureRange = 2000...50000
    public static let tintRange = -150...150
    /// Tint arrow-key step and Shift+arrow fine step (ADR-046 item 2; to be verified against Lightroom).
    public static let tintKeyboardStep = 5
    public static let tintFineStep = 1

    public struct Explicit: Sendable, Hashable {
        public let mode: WhiteBalanceMode
        public let temperature: Int
        public let tint: Int

        fileprivate init(mode: WhiteBalanceMode, temperature: Int, tint: Int) {
            self.mode = mode
            self.temperature = temperature
            self.tint = tint
        }
    }

    /// nil: As Shot.
    public let explicit: Explicit?

    private init(explicit: Explicit?) {
        self.explicit = explicit
    }

    /// No operation: the provider's own read-back white balance.
    public static let asShot = WhiteBalanceSetting(explicit: nil)

    /// Validation before any decode (operator sheet 0.4): a value outside its range is `invalidInput`.
    public init(mode: WhiteBalanceMode, temperature: Int, tint: Int) throws(PhotoError) {
        guard Self.temperatureRange.contains(temperature) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "temperature \(temperature) is outside 2000...50000")
        }
        guard Self.tintRange.contains(tint) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "tint \(tint) is outside -150...150")
        }
        self.init(explicit: Explicit(mode: mode, temperature: temperature, tint: tint))
    }

    /// An explicit setting with both numbers clamped to their ranges (UI input).
    public static func clamping(mode: WhiteBalanceMode = .custom, temperature: Int, tint: Int) -> WhiteBalanceSetting {
        WhiteBalanceSetting(explicit: Explicit(mode: mode, temperature: clampTemperature(temperature), tint: clampTint(tint)))
    }

    public static func clampTemperature(_ value: Int) -> Int {
        min(max(value, temperatureRange.lowerBound), temperatureRange.upperBound)
    }

    public static func clampTint(_ value: Int) -> Int {
        min(max(value, tintRange.lowerBound), tintRange.upperBound)
    }

    public static func clamp(_ value: Int, _ field: WhiteBalanceField) -> Int {
        field == .temperature ? clampTemperature(value) : clampTint(value)
    }

    /// As Shot: the operation is absent from the recipe and the decode has no override.
    public var isIdentity: Bool { explicit == nil }
    public var mode: WhiteBalanceMode? { explicit?.mode }
    public var temperature: Int? { explicit?.temperature }
    public var tint: Int? { explicit?.tint }

    public var popupMode: WhiteBalancePopupMode {
        switch explicit?.mode {
        case nil: .asShot
        case .custom?: .custom
        case .auto?: .auto
        }
    }

    /// The value a row shows: the explicit number, or the As-Shot read-back rounded.
    public func shown(_ field: WhiteBalanceField, asShot: AsShotWhiteBalance) -> Int {
        guard let explicit else { return asShot.display(field) }
        return field == .temperature ? explicit.temperature : explicit.tint
    }

    /// A manual change of one number (a drag, key steps or a typed value): the result is always
    /// `custom`; the other number is the one shown (the explicit one, or As Shot rounded).
    public func setting(_ field: WhiteBalanceField, to value: Int, asShot: AsShotWhiteBalance) -> WhiteBalanceSetting {
        .clamping(
            mode: .custom,
            temperature: field == .temperature ? value : shown(.temperature, asShot: asShot),
            tint: field == .tint ? value : shown(.tint, asShot: asShot)
        )
    }

    /// A row's reset (operator sheet 1.2): that number returns to the rounded As-Shot value; when
    /// both numbers then equal the rounded As-Shot pair the operation is **removed** (exact As
    /// Shot, with the provider's unrounded values).
    public func resetting(_ field: WhiteBalanceField, asShot: AsShotWhiteBalance) -> WhiteBalanceSetting {
        guard !isIdentity else { return self }
        let reset = setting(field, to: asShot.display(field), asShot: asShot)
        if reset.temperature == asShot.displayTemperature, reset.tint == asShot.displayTint { return .asShot }
        return reset
    }

    /// "5275" (kelvin, no sign).
    public static func temperatureText(_ kelvin: Int) -> String { "\(kelvin)" }

    /// "+16", "0", "-8" (ASCII sign; monospaced digits in the UI).
    public static func tintText(_ value: Int) -> String { value > 0 ? "+\(value)" : "\(value)" }

    /// Typed Temperature: four or five digits with an optional "K" (or "kelvin"); anything else
    /// is nil (the field restores the previous value). The caller clamps.
    public static func parseTemperature(_ text: String) -> Int? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["kelvin", "k"] where body.hasSuffix(suffix) {
            body = String(body.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        let digits = CharacterSet(charactersIn: "0123456789")
        guard !body.isEmpty, body.count <= 6, body.unicodeScalars.allSatisfy(digits.contains) else { return nil }
        return Int(body)
    }

    /// Typed Tint: an optional sign (`+`, `-` or `−`) and one to three digits. The caller clamps.
    public static func parseTint(_ text: String) -> Int? {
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
        guard let explicit else { return "asShot" }
        return "\(explicit.mode.rawValue) \(explicit.temperature) K, tint \(explicit.tint)"
    }
}

/// The Temperature track (operator sheet 1.2): linear in **mired** (10⁶ / K), 2000 K at the left
/// end and 50000 K at the right, so equal distances are about equal color steps. Tint is linear.
public enum WhiteBalanceScale {
    /// 10⁶ / 2000 K and 10⁶ / 50000 K.
    public static let leftMired = 500.0
    public static let rightMired = 20.0
    /// Arrow-key step and Shift+arrow fine step in mired (ADR-046 item 2: about ±50 K and ±10 K
    /// at 5000 K, constant in mired; to be verified against Lightroom).
    public static let keyMiredStep = 2.0
    public static let fineKeyMiredStep = 0.4

    public static func mired(kelvin: Double) -> Double { 1_000_000 / kelvin }

    /// The track position (0…1) of a temperature.
    public static func position(kelvin: Int) -> Double {
        let clamped = WhiteBalanceSetting.clampTemperature(kelvin)
        return min(max((leftMired - mired(kelvin: Double(clamped))) / (leftMired - rightMired), 0), 1)
    }

    /// The temperature at a track position (clamped to 0…1): `T = round(10⁶ / (500 − 480·p))`.
    public static func kelvin(position: Double) -> Int {
        let clamped = min(max(position, 0), 1)
        let value = leftMired - (leftMired - rightMired) * clamped
        return WhiteBalanceSetting.clampTemperature(Int((1_000_000 / value).rounded(.toNearestOrAwayFromZero)))
    }

    /// One key step from `kelvin`: `direction` +1 is warmer numbers (a higher temperature, a lower
    /// mired value). The result always differs by at least 1 K, until a range end is reached.
    public static func stepped(kelvin: Int, direction: Int, fine: Bool) -> Int {
        let current = WhiteBalanceSetting.clampTemperature(kelvin)
        let step = fine ? fineKeyMiredStep : keyMiredStep
        let target = mired(kelvin: Double(current)) - Double(direction.signum()) * step
        var result: Int
        if target <= rightMired {
            result = WhiteBalanceSetting.temperatureRange.upperBound
        } else if target >= leftMired {
            result = WhiteBalanceSetting.temperatureRange.lowerBound
        } else {
            result = Int((1_000_000 / target).rounded(.toNearestOrAwayFromZero))
        }
        if direction > 0, result <= current { result = current + 1 }
        if direction < 0, result >= current { result = current - 1 }
        return WhiteBalanceSetting.clampTemperature(result)
    }
}

/// Why an explicit white balance was set (the history label and the command intent's `change`).
public enum WhiteBalanceChange: String, Sendable, Hashable, CaseIterable, Codable {
    /// A gesture, typed value or reset on the Temperature row.
    case temperature
    /// The same on the Tint row.
    case tint
    /// A pick with the white balance selector (`W`).
    case picker
    /// Auto white balance (`⇧⌘U`). Declared for the recipe and intent formats; no code path
    /// creates it in this build (ADR-046 item 4).
    case auto
    /// "As Shot" chosen in the popup: the operation is removed.
    case asShot

    public var historyLabel: String {
        switch self {
        case .temperature: WhiteBalanceField.temperature.label
        case .tint: WhiteBalanceField.tint.label
        case .picker: "White Balance (picker)"
        case .auto: "Auto White Balance"
        case .asShot: "White Balance: As Shot"
        }
    }
}

/// What ships and what does not (single switches; the UI reads only these).
public enum WhiteBalanceFeatures {
    /// **The picker's single flag.** The white balance selector (`W`) ships enabled only when its
    /// phase-2 acceptance passes (operator sheet 6.2: the picked patch within ΔE00 1.0 median and
    /// 2.0 maximum of neutral, every clipped patch rejected, the exact frame within 1.5 s p95).
    /// Until then the control is shown disabled with ``pickerUnqualifiedReason``. The acceptance
    /// run itself enables the picker through the UI-test guard only (`-TRWhiteBalancePickerUnderTest YES`).
    public static let pickerQualified = false
    public static let pickerUnqualifiedReason = "The white balance selector is not available yet: its accuracy check has not passed"

    /// Auto white balance (`⇧⌘U`) is our own algorithm (AWB-v1; the provider has none: ADR-058
    /// item 4). It stays visible and disabled in Beta 1 (ADR-150 item 14). The algorithm is not
    /// implemented in this build.
    public static let autoQualified = false
    public static let autoUnavailableReason = "One-click Auto white balance is not available yet"
    /// The version the command intent records for an Auto command (provenance only; never in a recipe).
    public static let autoAlgorithmVersion = 1
}

/// The encoder element of one `whiteBalance` operation (version 1):
/// `{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1}`.
/// The three keys are always present; the strict decoder requires exactly them.
public struct WhiteBalanceOperationElement: Sendable, Hashable, Encodable {
    public let whiteBalance: WhiteBalanceSetting.Explicit

    public init(_ whiteBalance: WhiteBalanceSetting.Explicit) {
        self.whiteBalance = whiteBalance
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let mode: String
        let temperature: Int
        let tint: Int
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(WhiteBalanceSetting.operationID, forKey: .id)
        try container.encode(
            Parameters(mode: whiteBalance.mode.rawValue, temperature: whiteBalance.temperature, tint: whiteBalance.tint),
            forKey: .params
        )
        try container.encode(WhiteBalanceSetting.algorithmVersion, forKey: .version)
    }
}
