import Foundation

// S17d: Defringe in presets, sidecars and Copy / Paste / Sync (S17 brief section 10; PHASE1-RULES
// "Operator slices: settings groups and preset fields"; ADR-071). **Structural, unverified units**
// (ADR-049.5): the six `crs:Defringe*` numbers (FT-186…191) are carried as the same six integers;
// what a number does to the photo is our candidate operator's (OP-DEFRINGE-1 v1, unaccepted until
// E-DF), never claimed to be what Lightroom does with it.

/// The Defringe settings of a preset as a delta: a nil field leaves that number untouched.
public struct DefringePresetDelta: Sendable, Hashable, Encodable {
    public var purpleAmount: Int?
    public var purpleHueLo: Int?
    public var purpleHueHi: Int?
    public var greenAmount: Int?
    public var greenHueLo: Int?
    public var greenHueHi: Int?

    public init(
        purpleAmount: Int? = nil, purpleHueLo: Int? = nil, purpleHueHi: Int? = nil, greenAmount: Int? = nil, greenHueLo: Int? = nil,
        greenHueHi: Int? = nil
    ) {
        self.purpleAmount = purpleAmount
        self.purpleHueLo = purpleHueLo
        self.purpleHueHi = purpleHueHi
        self.greenAmount = greenAmount
        self.greenHueLo = greenHueLo
        self.greenHueHi = greenHueHi
    }

    /// Every field of `values` (a preset made from a photo's own settings).
    public init(_ values: DefringeValues) {
        self.init(purpleAmount: values.purpleAmount, purpleHueLo: values.purpleHueLo, purpleHueHi: values.purpleHueHi,
                  greenAmount: values.greenAmount, greenHueLo: values.greenHueLo, greenHueHi: values.greenHueHi)
    }

    public var isEmpty: Bool { self == DefringePresetDelta() }

    public subscript(field: DefringeField) -> Int? {
        get {
            switch field {
            case .purpleAmount: purpleAmount
            case .purpleHueLo: purpleHueLo
            case .purpleHueHi: purpleHueHi
            case .greenAmount: greenAmount
            case .greenHueLo: greenHueLo
            case .greenHueHi: greenHueHi
            }
        }
        set {
            switch field {
            case .purpleAmount: purpleAmount = newValue
            case .purpleHueLo: purpleHueLo = newValue
            case .purpleHueHi: purpleHueHi = newValue
            case .greenAmount: greenAmount = newValue
            case .greenHueLo: greenHueLo = newValue
            case .greenHueHi: greenHueHi = newValue
            }
        }
    }

    /// Later members win.
    public func merging(_ other: DefringePresetDelta) -> DefringePresetDelta {
        var merged = self
        for field in DefringeField.allCases { if let value = other[field] { merged[field] = value } }
        return merged
    }

    /// The values with the present fields set. Each colour's window is set as a whole:
    /// - both endpoints given: taken together when the low one is not above the high one, else both
    ///   are left as they were (a preset whose window is inverted sets no window);
    /// - one endpoint given: it is clamped to the destination's other endpoint, as a drag of that
    ///   row would be.
    public func applied(to values: DefringeValues) -> DefringeValues {
        var result = values
        for color in DefringeColor.allCases {
            let current = result[color]
            let amount = self[color.amountField] ?? current.amount
            var lo = current.hueLo, hi = current.hueHi
            switch (self[color.hueLoField], self[color.hueHiField]) {
            case (let newLo?, let newHi?):
                if newLo <= newHi { lo = newLo; hi = newHi }
            case (let newLo?, nil):
                lo = min(newLo, hi)
            case (nil, let newHi?):
                hi = max(newHi, lo)
            case (nil, nil):
                break
            }
            result = result.with(color, DefringeWindow(amount: amount, hueLo: lo, hueHi: hi)) ?? result
        }
        return result
    }

    enum CodingKeys: String, CodingKey {
        case greenAmount, greenHueHi, greenHueLo, purpleAmount, purpleHueHi, purpleHueLo
    }

    /// Present fields only (sorted keys through the canonical encoder).
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(greenAmount, forKey: .greenAmount)
        try container.encodeIfPresent(greenHueHi, forKey: .greenHueHi)
        try container.encodeIfPresent(greenHueLo, forKey: .greenHueLo)
        try container.encodeIfPresent(purpleAmount, forKey: .purpleAmount)
        try container.encodeIfPresent(purpleHueHi, forKey: .purpleHueHi)
        try container.encodeIfPresent(purpleHueLo, forKey: .purpleHueLo)
    }
}

/// `crs:Defringe*` ↔ `defringe` (FT-186…191; structural, unverified units).
public enum DefringeXMPMapping {
    public static let unverifiedLabel = "Defringe settings mapped structurally (units unverified; a candidate operator, not Lightroom's)"

    /// The Camera Raw field-table row and local name of each field.
    public static func rowID(_ field: DefringeField) -> String {
        switch field {
        case .purpleAmount: "FT-186"
        case .purpleHueLo: "FT-187"
        case .purpleHueHi: "FT-188"
        case .greenAmount: "FT-189"
        case .greenHueLo: "FT-190"
        case .greenHueHi: "FT-191"
        }
    }

    public static func field(rowID: String) -> DefringeField? {
        DefringeField.allCases.first { self.rowID($0) == rowID }
    }

    /// `DefringePurpleAmount`, `DefringePurpleHueLo`, `DefringePurpleHueHi`, `DefringeGreenAmount`, …
    public static func crsName(_ field: DefringeField) -> String {
        "Defringe" + field.rawValue.prefix(1).uppercased() + field.rawValue.dropFirst()
    }

    /// What an importer (a sidecar or a Lightroom catalog) read, already parsed; absent fields nil.
    public struct Import: Sendable, Hashable {
        public let delta: DefringePresetDelta
        public let label: String
        public let notes: [String]
    }

    /// Lightroom's numbers as a delta: integers inside the field's range are taken; a fraction, a
    /// non-finite number or a value outside the range is ignored with a note (never clamped, never
    /// guessed).
    public static func importFields(_ fields: [DefringeField: Double]) -> Import {
        var delta = DefringePresetDelta()
        var notes: [String] = []
        for field in DefringeField.allCases {
            guard let value = fields[field] else { continue }
            // The range is checked on the Double: `Int(value)` traps for a finite number beyond Int's range.
            guard value.isFinite, value == value.rounded(), value >= Double(field.range.lowerBound), value <= Double(field.range.upperBound) else {
                notes.append("\(crsName(field)) was not an integer in \(field.range.lowerBound)…\(field.range.upperBound) and was ignored.")
                continue
            }
            delta[field] = Int(value)
        }
        for color in DefringeColor.allCases {
            if let lo = delta[color.hueLoField], let hi = delta[color.hueHiField], lo > hi {
                notes.append("The \(color.label.lowercased()) Defringe hue range was inverted and was ignored.")
                delta[color.hueLoField] = nil
                delta[color.hueHiField] = nil
            }
        }
        return Import(delta: delta, label: unverifiedLabel, notes: notes)
    }

    /// The fields an export writes for these values, in field-table order (plain unsigned integers,
    /// as the public table's `integer` encoder writes them).
    public static func exportFields(_ values: DefringeValues) -> [(field: String, value: String)] {
        DefringeField.allCases.map { (crsName($0), String(values[$0])) }
    }
}
