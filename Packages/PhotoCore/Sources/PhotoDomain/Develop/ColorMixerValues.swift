import Foundation

/// The eight hue bands of OP-HSL-1 in recipe array order (S10–S15 operator sheets section 1.3):
/// red, orange, yellow, green, aqua, blue, purple, magenta. The raw value is the array index.
public enum HueBand: Int, Sendable, Hashable, CaseIterable, Codable, Comparable {
    case red
    case orange
    case yellow
    case green
    case aqua
    case blue
    case purple
    case magenta

    public static let count = 8

    /// "red" … "magenta" (control identifiers and ledgers).
    public var name: String { String(describing: self) }

    /// "Red" … "Magenta" (row titles and history labels).
    public var label: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .aqua: "Aqua"
        case .blue: "Blue"
        case .purple: "Purple"
        case .magenta: "Magenta"
        }
    }

    public static func < (lhs: HueBand, rhs: HueBand) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The treatment of the color mixer (`mode` in recipe bytes): the HSL mixer, or Black & White
/// with its own mixer (`crs:ConvertToGrayscale`). `V` toggles it.
public enum MixerMode: String, Sendable, Hashable, CaseIterable, Codable {
    case color
    case grayscale

    /// "Color" / "Black & White".
    public var label: String {
        switch self {
        case .color: "Color"
        case .grayscale: "Black & White"
        }
    }

    public var toggled: MixerMode { self == .color ? .grayscale : .color }
}

/// One of the four per-band value arrays of `colorMixer` v1.
public enum MixerField: String, Sendable, Hashable, CaseIterable, Codable {
    case hue
    case saturation
    case luminance
    /// The B&W mixer (`crs:GrayMixer…`).
    case gray

    /// "Hue", "Saturation", "Luminance", "B&W Mix" (tab titles and history labels).
    public var label: String {
        switch self {
        case .hue: "Hue"
        case .saturation: "Saturation"
        case .luminance: "Luminance"
        case .gray: "B&W Mix"
        }
    }

    /// "hue", "sat", "lum", "gray" (the middle part of a row's control identifier).
    public var token: String {
        switch self {
        case .hue: "hue"
        case .saturation: "sat"
        case .luminance: "lum"
        case .gray: "gray"
        }
    }

    /// The treatment in which the field is rendered. In the other treatment its values are
    /// stored but inert (operator sheet 0.6).
    public var mode: MixerMode { self == .gray ? .grayscale : .color }

    /// The three HSL fields in tab order.
    public static let colorFields: [MixerField] = [.hue, .saturation, .luminance]

    /// `mixer.sat.orange` (accessibility id `develop.mixer.sat.orange`).
    public func controlID(_ band: HueBand) -> String { "mixer.\(token).\(band.name)" }

    /// "Orange Saturation", "Red Hue", "Blue Luminance", "Orange B&W Mix".
    public func label(_ band: HueBand) -> String { "\(band.label) \(label)" }
}

/// One band's value in a targeted adjustment.
public struct MixerBandValue: Sendable, Hashable {
    public let band: HueBand
    public let value: Int

    public init(band: HueBand, value: Int) {
        self.band = band
        self.value = ColorMixerValues.clamp(value)
    }
}

/// What one drag of the Targeted Adjustment Tool sets (operator sheet 1.5): the values of the
/// one or two bands under the sampled hue, in one field. `dominant` names the step
/// ("Targeted: Orange Saturation").
public struct TargetedMixerChange: Sendable, Hashable {
    public let field: MixerField
    public let dominant: HueBand
    /// In ascending band order.
    public let values: [MixerBandValue]

    public init(field: MixerField, dominant: HueBand, values: [MixerBandValue]) {
        self.field = field
        self.dominant = dominant
        self.values = values.sorted { $0.band < $1.band }
    }

    /// "Targeted: Orange Saturation".
    public var label: String { "Targeted: \(field.label(dominant))" }
}

/// The parameters of `colorMixer` v1 (OP-HSL-1; operator sheets 0.10, 1.3, 1.4): the treatment
/// and four arrays of eight integers (Lightroom's numbers, −100…+100, default 0), in band order
/// red … magenta. The operator runs after the tone curve slot, in the pinned Oklab of the
/// working image. No pixel match with Lightroom is claimed for any value.
///
/// **Recipe identity and render identity differ (operator sheet 0.6, C-20).** The operation is
/// in the recipe when any stored value differs from its default, so a B&W mix set while in
/// Black & White survives a round trip through Color (and HSL values survive a round trip
/// through Black & White). Its graph node exists only when it changes pixels: Black & White
/// always, Color only when a hue, saturation or luminance value is not 0.
public struct ColorMixerValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "colorMixer"
    public static let algorithmVersion = 1
    public static let minimum = -100
    public static let maximum = 100
    public static let keyboardStep = 5
    public static let fineStep = 1

    public static let identity = ColorMixerValues(
        unchecked: .color, hue: ColorMixerValues.zeros, saturation: ColorMixerValues.zeros, luminance: ColorMixerValues.zeros,
        gray: ColorMixerValues.zeros
    )
    static let zeros = [Int](repeating: 0, count: HueBand.count)

    public let mode: MixerMode
    /// Eight values each, indexed by ``HueBand``.
    public let hue: [Int]
    public let saturation: [Int]
    public let luminance: [Int]
    public let gray: [Int]

    private init(unchecked mode: MixerMode, hue: [Int], saturation: [Int], luminance: [Int], gray: [Int]) {
        self.mode = mode
        self.hue = hue
        self.saturation = saturation
        self.luminance = luminance
        self.gray = gray
    }

    /// Validation before any graph execution: each array has exactly eight values within
    /// −100…100, else `invalidInput`.
    public init(mode: MixerMode = .color, hue: [Int] = ColorMixerValues.identity.hue, saturation: [Int] = ColorMixerValues.identity.saturation,
                luminance: [Int] = ColorMixerValues.identity.luminance, gray: [Int] = ColorMixerValues.identity.gray) throws(PhotoError) {
        for (field, values) in [(MixerField.hue, hue), (.saturation, saturation), (.luminance, luminance), (.gray, gray)] {
            guard values.count == HueBand.count else {
                throw PhotoError(.invalidInput, safeDiagnostic: "colorMixer \(field.rawValue) has \(values.count) values, not 8")
            }
            guard values.allSatisfy({ (Self.minimum...Self.maximum).contains($0) }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "colorMixer \(field.rawValue) has a value outside -100...100")
            }
        }
        self.init(unchecked: mode, hue: hue, saturation: saturation, luminance: luminance, gray: gray)
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, minimum), maximum) }

    /// The eight values of one field.
    public subscript(field: MixerField) -> [Int] {
        switch field {
        case .hue: hue
        case .saturation: saturation
        case .luminance: luminance
        case .gray: gray
        }
    }

    public subscript(field: MixerField, band: HueBand) -> Int { self[field][band.rawValue] }

    /// The same values with one field's eight values replaced (each clamped; a list of another
    /// length leaves the field unchanged).
    public func with(_ field: MixerField, values: [Int]) -> ColorMixerValues {
        guard values.count == HueBand.count else { return self }
        let clamped = values.map(Self.clamp)
        return ColorMixerValues(
            unchecked: mode, hue: field == .hue ? clamped : hue, saturation: field == .saturation ? clamped : saturation,
            luminance: field == .luminance ? clamped : luminance, gray: field == .gray ? clamped : gray
        )
    }

    /// The same values with one band of one field changed (clamped to the range).
    public func with(_ field: MixerField, _ band: HueBand, _ value: Int) -> ColorMixerValues {
        var values = self[field]
        values[band.rawValue] = Self.clamp(value)
        return with(field, values: values)
    }

    /// The same values in another treatment (every array is kept).
    public func with(mode: MixerMode) -> ColorMixerValues {
        ColorMixerValues(unchecked: mode, hue: hue, saturation: saturation, luminance: luminance, gray: gray)
    }

    /// The same values after a targeted adjustment.
    public func applying(_ change: TargetedMixerChange) -> ColorMixerValues {
        change.values.reduce(self) { $0.with(change.field, $1.band, $1.value) }
    }

    /// The same values with one field's eight values back at 0 (the tab header's Reset).
    public func resetting(_ field: MixerField) -> ColorMixerValues { with(field, values: Self.zeros) }

    /// Color treatment with every value 0: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { self == .identity }

    /// No graph node: Color treatment with hue, saturation and luminance all 0 (a stored B&W
    /// mix is inert in Color). Black & White is never a render identity.
    public var isRenderIdentity: Bool {
        mode == .color && hue == Self.zeros && saturation == Self.zeros && luminance == Self.zeros
    }

    public var description: String {
        "mode \(mode.rawValue), hue \(hue), saturation \(saturation), luminance \(luminance), gray \(gray)"
    }
}

/// The encoder element of one `colorMixer` operation (version 1):
/// `{"id":"colorMixer","params":{"gray":[0,0,0,0,0,0,0,0],"hue":[…],"luminance":[…],"mode":"color","saturation":[…]},"version":1}`.
/// All five keys are always present; the strict decoder requires exactly them.
public struct ColorMixerOperationElement: Sendable, Hashable, Encodable {
    public let mixer: ColorMixerValues

    public init(_ mixer: ColorMixerValues) {
        self.mixer = mixer
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let gray: [Int]
        let hue: [Int]
        let luminance: [Int]
        let mode: String
        let saturation: [Int]
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ColorMixerValues.operationID, forKey: .id)
        try container.encode(
            Parameters(gray: mixer.gray, hue: mixer.hue, luminance: mixer.luminance, mode: mixer.mode.rawValue, saturation: mixer.saturation),
            forKey: .params
        )
        try container.encode(ColorMixerValues.algorithmVersion, forKey: .version)
    }
}

/// History labels of the S10 edits, and the label of a recovered gesture (launch recovery names
/// the recovered step from the checkpointed recipe, which stores no label).
public enum ColorEditLabels {
    /// "Treatment: Black & White" / "Treatment: Color".
    public static func treatment(_ mode: MixerMode) -> String { "Treatment: \(mode.label)" }

    /// "Reset Hue", "Reset Saturation", "Reset Luminance", "Reset B&W Mix".
    public static func reset(_ field: MixerField) -> String { "Reset \(field.label)" }

    /// The label of the gesture that changed only Presence or the color mixer from `base` to
    /// `recipe`; nil when it changed several unrelated things:
    /// - one Presence field: its name ("Vibrance");
    /// - one band of one mixer field: "Orange Saturation";
    /// - several bands of one mixer field (a targeted drag): "Targeted: Orange Saturation",
    ///   named after the band that moved most (the lower band on a tie);
    /// - the treatment alone: "Treatment: Black & White".
    public static func gestureLabel(from base: DevelopRecipe, to recipe: DevelopRecipe) -> String? {
        let presenceChanged = PresenceField.allCases.filter { base.presence[$0] != recipe.presence[$0] }
        let mixerChanged = base.colorMixer != recipe.colorMixer
        if !presenceChanged.isEmpty {
            return presenceChanged.count == 1 && !mixerChanged ? presenceChanged[0].label : nil
        }
        guard mixerChanged else { return nil }
        let fields = MixerField.allCases.filter { base.colorMixer[$0] != recipe.colorMixer[$0] }
        if fields.isEmpty { return treatment(recipe.colorMixer.mode) }
        guard fields.count == 1, base.colorMixer.mode == recipe.colorMixer.mode else { return nil }
        let field = fields[0]
        let moved = HueBand.allCases.filter { base.colorMixer[field, $0] != recipe.colorMixer[field, $0] }
        if moved.count == 1 { return field.label(moved[0]) }
        var dominant = moved[0]
        for band in moved where abs(recipe.colorMixer[field, band] - base.colorMixer[field, band])
            > abs(recipe.colorMixer[field, dominant] - base.colorMixer[field, dominant]) {
            dominant = band
        }
        return "Targeted: \(field.label(dominant))"
    }
}
