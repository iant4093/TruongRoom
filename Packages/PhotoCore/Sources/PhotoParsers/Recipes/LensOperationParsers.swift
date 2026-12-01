/// `lensProfile` version 1 and `lensManual` version 1 (OP-LENS-1; S17b; S17 brief section 5),
/// parsed from untrusted recipe bytes. PhotoParsers imports no project module, so the values are
/// returned in plain structures; the catalog codec maps them to Domain values (which validate again).
///
/// `lensProfile.params` is exactly `{enable, profile, resolved, scales, selection, shot}`:
/// - `enable`: a boolean;
/// - `profile`: null or exactly `{calibAspect, calibCrop, key, mountRelation, name, source, sourceVersion}`;
/// - `resolved`: null or exactly `{center, distortion, flags, imageCrop, orientation, realFocal, tca,
///   vignetting}` (see ``ParsedLensResolution``); `resolved` without `profile` is malformed;
/// - `scales`: exactly `{distortion, tca, vignetting}`, integers 0…200;
/// - `selection`: exactly `{mode, ruleID}`; `rule` mode needs a rule ID and only it may have one;
/// - `shot`: exactly `{apertureSource, distanceM, fNumber, focalMM, focalSource}`; a value and its
///   source must agree (`none` ⇔ null).
/// Every field at its default is malformed (identity is encoded as no operation). Every number is
/// finite and within the bounds of `LensValueLimits` (repeated here).
///
/// `lensManual.params` is exactly `{distortion, vignetting: {amount, midpoint}}`: integers −100…100,
/// −100…100 and 0…100; all at their defaults (0, 0, 50) is malformed.
public struct ParsedLensProfile: Sendable, Hashable {
    public struct Reference: Sendable, Hashable {
        public let calibAspect: Double
        public let calibCrop: Double
        public let key: String
        public let mountRelation: String
        public let name: String
        public let source: String
        public let sourceVersion: String
    }

    public struct ACM: Sendable, Hashable {
        public let focal: [Double]
        public let imageCenter: [Double]
        public let terms: [Double]
        /// Chromatic models only.
        public let scale: Double?
    }

    public enum Distortion: Sendable, Hashable {
        case lensfun(model: String, terms: [Double])
        case acm(ACM)
    }

    public enum TCA: Sendable, Hashable {
        case lensfun(model: String, terms: [Double])
        case acm(red: ACM, blue: ACM)
    }

    public enum Vignetting: Sendable, Hashable {
        case pa(terms: [Double])
        case acm(ACM)
    }

    public struct Resolution: Sendable, Hashable {
        public let center: [Double]
        public let distortion: Distortion?
        public let flags: [String]
        public let imageCrop: Double
        public let orientation: Int
        public let realFocal: Double
        public let tca: TCA?
        public let vignetting: Vignetting?
    }

    public let enable: Bool
    public let profile: Reference?
    public let resolved: Resolution?
    public let scales: (distortion: Int, tca: Int, vignetting: Int)
    public let selectionMode: String
    public let ruleID: String?
    public let focalMM: Double?
    public let focalSource: String
    public let fNumber: Double?
    public let apertureSource: String
    public let distanceM: Double?

    public static func == (lhs: ParsedLensProfile, rhs: ParsedLensProfile) -> Bool {
        lhs.enable == rhs.enable && lhs.profile == rhs.profile && lhs.resolved == rhs.resolved && lhs.scales == rhs.scales
            && lhs.selectionMode == rhs.selectionMode && lhs.ruleID == rhs.ruleID && lhs.focalMM == rhs.focalMM
            && lhs.focalSource == rhs.focalSource && lhs.fNumber == rhs.fNumber && lhs.apertureSource == rhs.apertureSource
            && lhs.distanceM == rhs.distanceM
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(enable)
        hasher.combine(profile)
        hasher.combine(resolved)
        hasher.combine(scales.distortion)
        hasher.combine(scales.tca)
        hasher.combine(scales.vignetting)
        hasher.combine(selectionMode)
        hasher.combine(ruleID)
        hasher.combine(focalMM)
        hasher.combine(fNumber)
        hasher.combine(distanceM)
    }

    /// Every field at its default (never decoded).
    public var isDefault: Bool {
        !enable && profile == nil && resolved == nil && scales == (100, 100, 100) && selectionMode == "auto" && ruleID == nil && focalMM == nil
            && fNumber == nil && distanceM == nil && focalSource == "none" && apertureSource == "none"
    }
}

extension RecipeDecoder {
    public static let lensProfileKeys: Set<String> = ["enable", "profile", "resolved", "scales", "selection", "shot"]
    static let lensReferenceKeys: Set<String> = ["calibAspect", "calibCrop", "key", "mountRelation", "name", "source", "sourceVersion"]
    static let lensResolutionKeys: Set<String> = ["center", "distortion", "flags", "imageCrop", "orientation", "realFocal", "tca", "vignetting"]
    /// The resolution flags this build writes (PhotoDomain `LensResolutionFlag`; a Domain test
    /// compares the two lists).
    public static let lensResolutionFlags: Set<String> = [
        "focusDistanceAssumed", "distortionOutsideCalibratedRange", "chromaticAberrationOutsideCalibratedRange",
        "vignettingOutsideCalibratedRange", "vignettingNoNearbySample", "noFocalLength", "noAperture", "unsupportedModel",
        "lcpConventionUnverified", "lcpSensorUnknown", "focalFromProfile",
    ]
    static let lensMountRelations: Set<String> = ["native", "adaptedViaCompat", "otherMount"]
    static let lensSources: Set<String> = ["lensfun", "userLCP", "projectCalibration"]
    static let lensSelectionModes: Set<String> = ["auto", "rule", "manual"]
    static let lensValueSources: Set<String> = ["exif", "manual", "rule", "none"]

    /// `lensProfile` version 1 (see ``ParsedLensProfile``).
    static func lensProfileOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "lensProfile params must be an object") }
        try requireKeys(params, lensProfileKeys, context: "lensProfile params")
        guard case .bool(let enable) = params["enable"] else { throw ParseFailure(.malformed, "lensProfile enable must be a boolean") }
        let profile = try lensReference(params["profile"])
        let resolved = try lensResolution(params["resolved"])
        if resolved != nil, profile == nil { throw ParseFailure(.malformed, "lensProfile resolved terms need a profile") }

        guard case .object(let scales) = params["scales"] else { throw ParseFailure(.malformed, "lensProfile scales must be an object") }
        try requireKeys(scales, ["distortion", "tca", "vignetting"], context: "lensProfile scales")
        let distortionScale = try perspectiveInteger(scales["distortion"], context: "lens scale", range: 0...200)
        let tcaScale = try perspectiveInteger(scales["tca"], context: "lens scale", range: 0...200)
        let vignettingScale = try perspectiveInteger(scales["vignetting"], context: "lens scale", range: 0...200)

        guard case .object(let selection) = params["selection"] else { throw ParseFailure(.malformed, "lensProfile selection must be an object") }
        try requireKeys(selection, ["mode", "ruleID"], context: "lensProfile selection")
        let mode = try lensToken(selection["mode"], allowed: lensSelectionModes, context: "selection mode")
        var ruleID: String?
        switch selection["ruleID"] {
        case .null?: ruleID = nil
        case .string(let text)?:
            guard isLensRuleID(text) else { throw ParseFailure(.malformed, "lensProfile ruleID is not a rule ID") }
            ruleID = text
        default: throw ParseFailure(.malformed, "lensProfile ruleID must be a string or null")
        }
        guard (mode == "rule") == (ruleID != nil) else { throw ParseFailure(.malformed, "lensProfile rule mode and rule ID disagree") }
        if mode != "auto", profile == nil { throw ParseFailure(.malformed, "lensProfile rule or manual mode needs a profile") }

        guard case .object(let shot) = params["shot"] else { throw ParseFailure(.malformed, "lensProfile shot must be an object") }
        try requireKeys(shot, ["apertureSource", "distanceM", "fNumber", "focalMM", "focalSource"], context: "lensProfile shot")
        let focal = try lensOptionalNumber(shot["focalMM"], range: 0.1...5000, context: "shot focalMM")
        let fNumber = try lensOptionalNumber(shot["fNumber"], range: 0.5...128, context: "shot fNumber")
        let distance = try lensOptionalNumber(shot["distanceM"], range: 0.01...100_000, context: "shot distanceM")
        let focalSource = try lensToken(shot["focalSource"], allowed: lensValueSources, context: "shot focalSource")
        let apertureSource = try lensToken(shot["apertureSource"], allowed: lensValueSources, context: "shot apertureSource")
        guard (focal == nil) == (focalSource == "none"), (fNumber == nil) == (apertureSource == "none") else {
            throw ParseFailure(.malformed, "lensProfile shot value and source disagree")
        }
        let parsed = ParsedLensProfile(
            enable: enable, profile: profile, resolved: resolved, scales: (distortionScale, tcaScale, vignettingScale), selectionMode: mode,
            ruleID: ruleID, focalMM: focal, focalSource: focalSource, fNumber: fNumber, apertureSource: apertureSource, distanceM: distance
        )
        guard !parsed.isDefault else { throw ParseFailure(.malformed, "lensProfile with every field at its default is encoded as no operation") }
        return .lensProfile(parsed)
    }

    /// `lensManual` version 1.
    static func lensManualOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "lensManual params must be an object") }
        try requireKeys(params, ["distortion", "vignetting"], context: "lensManual params")
        let distortion = try perspectiveInteger(params["distortion"], context: "lensManual distortion", range: -100...100)
        guard case .object(let vignetting) = params["vignetting"] else { throw ParseFailure(.malformed, "lensManual vignetting must be an object") }
        try requireKeys(vignetting, ["amount", "midpoint"], context: "lensManual vignetting")
        let amount = try perspectiveInteger(vignetting["amount"], context: "lensManual amount", range: -100...100)
        let midpoint = try perspectiveInteger(vignetting["midpoint"], context: "lensManual midpoint", range: 0...100)
        guard distortion != 0 || amount != 0 || midpoint != 50 else {
            throw ParseFailure(.malformed, "lensManual with every field at its default is encoded as no operation")
        }
        return .lensManual(distortion: distortion, vignettingAmount: amount, vignettingMidpoint: midpoint)
    }

    // MARK: Pieces

    static func lensReference(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedLensProfile.Reference? {
        switch value {
        case .null?: return nil
        case .object(let object)?:
            try requireKeys(object, lensReferenceKeys, context: "lensProfile profile")
            return ParsedLensProfile.Reference(
                calibAspect: try lensNumber(object["calibAspect"], range: 0.25...4, context: "calibAspect"),
                calibCrop: try lensNumber(object["calibCrop"], range: 0.1...20, context: "calibCrop"),
                key: try lensText(object["key"], context: "profile key"),
                mountRelation: try lensToken(object["mountRelation"], allowed: lensMountRelations, context: "mountRelation"),
                name: try lensText(object["name"], context: "profile name"),
                source: try lensToken(object["source"], allowed: lensSources, context: "profile source"),
                sourceVersion: try lensText(object["sourceVersion"], context: "profile sourceVersion")
            )
        default:
            throw ParseFailure(.malformed, "lensProfile profile must be an object or null")
        }
    }

    static func lensResolution(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedLensProfile.Resolution? {
        switch value {
        case .null?: return nil
        case .object(let object)?:
            try requireKeys(object, lensResolutionKeys, context: "lensProfile resolved")
            let center = try lensNumbers(object["center"], count: 2, bound: 2, context: "resolved center")
            guard case .array(let flagValues) = object["flags"], flagValues.count <= lensResolutionFlags.count else {
                throw ParseFailure(.malformed, "lensProfile flags must be a short array")
            }
            var flags: [String] = []
            for flag in flagValues {
                let text = try lensToken(flag, allowed: lensResolutionFlags, context: "resolved flag")
                if let last = flags.last, last >= text { throw ParseFailure(.malformed, "lensProfile flags must be sorted and unique") }
                flags.append(text)
            }
            guard case .number(let orientationNumber) = object["orientation"], let orientation = orientationNumber.int64, (1...8).contains(orientation) else {
                throw ParseFailure(.malformed, "lensProfile orientation must be an integer 1...8")
            }
            let distortion = try lensDistortion(object["distortion"])
            let tca = try lensTCA(object["tca"])
            let vignetting = try lensVignetting(object["vignetting"])
            let acmCount = [isACM(distortion), isACM(tca), isACM(vignetting)].filter { $0 == true }.count
            let modelCount = [distortion != nil, tca != nil, vignetting != nil].filter { $0 }.count
            guard acmCount == 0 || acmCount == modelCount else { throw ParseFailure(.malformed, "lensProfile mixes LCP and Lensfun models") }
            return ParsedLensProfile.Resolution(
                center: center, distortion: distortion, flags: flags, imageCrop: try lensNumber(object["imageCrop"], range: 0.1...20, context: "imageCrop"),
                orientation: Int(orientation), realFocal: try lensNumber(object["realFocal"], range: 0.1...5000, context: "realFocal"), tca: tca,
                vignetting: vignetting
            )
        default:
            throw ParseFailure(.malformed, "lensProfile resolved must be an object or null")
        }
    }

    private static func isACM(_ value: ParsedLensProfile.Distortion?) -> Bool? {
        guard let value else { return nil }
        if case .acm = value { return true }
        return false
    }

    private static func isACM(_ value: ParsedLensProfile.TCA?) -> Bool? {
        guard let value else { return nil }
        if case .acm = value { return true }
        return false
    }

    private static func isACM(_ value: ParsedLensProfile.Vignetting?) -> Bool? {
        guard let value else { return nil }
        if case .acm = value { return true }
        return false
    }

    /// ADR-142 item 10 (A5): ±1e15, equal to PhotoDomain's `LensValueLimits.maximumTerm` (long-focal Adobe models exceed
    /// 1e6). Non-finite numbers are refused by `lensNumbers` as before.
    static let lensTermBound = 1e15

    static func lensDistortion(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedLensProfile.Distortion? {
        switch value {
        case .null?: return nil
        case .object(let object)?:
            let model = try lensToken(object["model"], allowed: ["poly3", "poly5", "ptlens", "acm"], context: "distortion model")
            if model == "acm" {
                try requireKeys(object, ["focal", "imageCenter", "model", "terms"], context: "acm distortion")
                return .acm(try lensACM(object, termCount: 5, scaled: false))
            }
            try requireKeys(object, ["model", "terms"], context: "distortion")
            let count = model == "poly3" ? 1 : (model == "poly5" ? 2 : 3)
            let terms = try lensNumbers(object["terms"], count: count, bound: lensTermBound, context: "distortion terms")
            if model == "ptlens", 1 - terms[0] - terms[1] - terms[2] == 0 { throw ParseFailure(.malformed, "ptlens terms cannot be normalized") }
            return .lensfun(model: model, terms: terms)
        default:
            throw ParseFailure(.malformed, "lensProfile distortion must be an object or null")
        }
    }

    static func lensTCA(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedLensProfile.TCA? {
        switch value {
        case .null?: return nil
        case .object(let object)?:
            let model = try lensToken(object["model"], allowed: ["linear", "poly3", "acm"], context: "tca model")
            if model == "acm" {
                try requireKeys(object, ["blue", "model", "red"], context: "acm tca")
                guard case .object(let red) = object["red"], case .object(let blue) = object["blue"] else {
                    throw ParseFailure(.malformed, "acm tca channels must be objects")
                }
                try requireKeys(red, ["focal", "imageCenter", "scale", "terms"], context: "acm tca red")
                try requireKeys(blue, ["focal", "imageCenter", "scale", "terms"], context: "acm tca blue")
                return .acm(red: try lensACM(red, termCount: 5, scaled: true), blue: try lensACM(blue, termCount: 5, scaled: true))
            }
            try requireKeys(object, ["model", "terms"], context: "tca")
            return .lensfun(model: model, terms: try lensNumbers(object["terms"], count: model == "linear" ? 2 : 6, bound: lensTermBound, context: "tca terms"))
        default:
            throw ParseFailure(.malformed, "lensProfile tca must be an object or null")
        }
    }

    static func lensVignetting(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedLensProfile.Vignetting? {
        switch value {
        case .null?: return nil
        case .object(let object)?:
            let model = try lensToken(object["model"], allowed: ["pa", "acm"], context: "vignetting model")
            if model == "acm" {
                try requireKeys(object, ["focal", "imageCenter", "model", "terms"], context: "acm vignetting")
                return .acm(try lensACM(object, termCount: 3, scaled: false))
            }
            try requireKeys(object, ["model", "terms"], context: "vignetting")
            return .pa(terms: try lensNumbers(object["terms"], count: 3, bound: lensTermBound, context: "vignetting terms"))
        default:
            throw ParseFailure(.malformed, "lensProfile vignetting must be an object or null")
        }
    }

    static func lensACM(_ object: StrictJSONObject, termCount: Int, scaled: Bool) throws(ParseFailure) -> ParsedLensProfile.ACM {
        let focal = try lensNumbers(object["focal"], count: 2, bound: 100, context: "acm focal")
        guard focal.allSatisfy({ $0 >= 0.01 }) else { throw ParseFailure(.malformed, "acm focal is outside 0.01...100") }
        let center = try lensNumbers(object["imageCenter"], count: 2, bound: 1, context: "acm imageCenter")
        guard center.allSatisfy({ $0 >= 0 }) else { throw ParseFailure(.malformed, "acm imageCenter is outside 0...1") }
        let terms = try lensNumbers(object["terms"], count: termCount, bound: lensTermBound, context: "acm terms")
        let scale: Double? = scaled ? try lensNumber(object["scale"], range: 0.5...2, context: "acm scale") : nil
        return ParsedLensProfile.ACM(focal: focal, imageCenter: center, terms: terms, scale: scale)
    }

    static func lensNumber(_ value: StrictJSONValue?, range: ClosedRange<Double>, context: String) throws(ParseFailure) -> Double {
        guard case .number(let number) = value, number.value.isFinite, range.contains(number.value) else {
            throw ParseFailure(.malformed, "lensProfile \(context) must be a number within \(range.lowerBound)...\(range.upperBound)")
        }
        return number.value
    }

    static func lensOptionalNumber(_ value: StrictJSONValue?, range: ClosedRange<Double>, context: String) throws(ParseFailure) -> Double? {
        if case .null? = value { return nil }
        return try lensNumber(value, range: range, context: context)
    }

    static func lensNumbers(_ value: StrictJSONValue?, count: Int, bound: Double, context: String) throws(ParseFailure) -> [Double] {
        guard case .array(let items) = value, items.count == count else {
            throw ParseFailure(.malformed, "lensProfile \(context) must be an array of \(count) numbers")
        }
        var numbers: [Double] = []
        for item in items {
            guard case .number(let number) = item, number.value.isFinite, abs(number.value) <= bound else {
                throw ParseFailure(.malformed, "lensProfile \(context) must be finite numbers within ±\(bound)")
            }
            numbers.append(number.value)
        }
        return numbers
    }

    static func lensToken(_ value: StrictJSONValue?, allowed: Set<String>, context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, allowed.contains(text) else {
            throw ParseFailure(.malformed, "lensProfile \(context) is not a known value")
        }
        return text
    }

    static func lensText(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, !text.isEmpty, text.utf8.count <= 256, !text.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
            throw ParseFailure(.malformed, "lensProfile \(context) must be 1...256 bytes without control characters")
        }
        return text
    }

    /// `rule-` and 1…48 lowercase letters, digits or hyphens (PhotoDomain `LensRuleID`).
    public static func isLensRuleID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count >= 6, bytes.count <= 53, text.hasPrefix("rule-") else { return false }
        return bytes.dropFirst(5).allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }
}
