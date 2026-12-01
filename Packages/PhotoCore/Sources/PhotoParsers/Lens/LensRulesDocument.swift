import Foundation

/// The strict reader of the app-wide lens rule book `Application Support/TruongRoom/LensRules.json`,
/// format 1 (S17b; S17 brief section 9 item 5; ADR-054 item 4). The file is written by
/// PhotoDomain's `LensRules.encoded()` (sorted keys, no whitespace) and read at launch, so it is
/// parsed like every other on-disk input (document 26 GAP-26): portable, bounded, typed failures,
/// never a partial result, seeded mutation tests on macOS and the Linux libFuzzer target
/// `FuzzLensRules`.
///
/// One JSON object with **exactly** these keys (every object below likewise):
///
///     formatVersion  1 (another positive integer: unsupported)
///     rules          array (≤ 200) of rules, in the order the user sees them (the first match wins)
///
/// A rule:
///
///     id          "rule-" + 1…48 of [a-z0-9-], unique in the file
///     name        ≤ 256 UTF-8 bytes, no character below U+0020, not only spaces
///     match       {cameraMake, cameraModel: ≤ 256 bytes, not blank;
///                  lens: {"kind":"noLensData"} | {"kind":"exactModel","model": ≤ 256 bytes, not blank}}
///     assignment  {profileKey, profileVersion: 1…256 bytes;
///                  profileSource: "lensfun" | "userLCP" | "projectCalibration";
///                  focalMM: 0.1…5000; defaultFNumber: null | 0.5…128; defaultDistanceM: null | 0.01…100000}
///     enable      boolean
///     scales      {distortion, tca, vignetting: integers 0…200}
///     version     integer 1…1,000,000
///
/// The bounds are the PhotoDomain validators' (`LensRule`, `LensRuleMatch`, `LensRuleAssignment`,
/// `LensComponentScales`), restated here because PhotoParsers depends on no project module: every
/// file the encoder writes is accepted, and every accepted file builds the Domain values. Strict
/// JSON (UTF-8, no BOM, no duplicate key, finite numbers, nothing after the value); at most
/// 512 KiB, depth 8, 8,000 values. No file path can appear.
public enum ParsedLensRuleLens: Sendable, Hashable {
    case noLensData
    case exactModel(String)
}

public struct ParsedLensRuleAssignment: Sendable, Hashable {
    public var profileKey: String
    /// "lensfun", "userLCP" or "projectCalibration".
    public var profileSource: String
    public var profileVersion: String
    public var focalMM: Double
    public var defaultFNumber: Double?
    public var defaultDistanceM: Double?

    public init(profileKey: String, profileSource: String, profileVersion: String, focalMM: Double, defaultFNumber: Double?, defaultDistanceM: Double?) {
        self.profileKey = profileKey
        self.profileSource = profileSource
        self.profileVersion = profileVersion
        self.focalMM = focalMM
        self.defaultFNumber = defaultFNumber
        self.defaultDistanceM = defaultDistanceM
    }
}

public struct ParsedLensRule: Sendable, Hashable {
    public var id: String
    public var name: String
    public var cameraMake: String
    public var cameraModel: String
    public var lens: ParsedLensRuleLens
    public var assignment: ParsedLensRuleAssignment
    public var enable: Bool
    public var distortionScale: Int
    public var tcaScale: Int
    public var vignettingScale: Int
    public var version: Int

    public init(
        id: String, name: String, cameraMake: String, cameraModel: String, lens: ParsedLensRuleLens, assignment: ParsedLensRuleAssignment,
        enable: Bool, distortionScale: Int, tcaScale: Int, vignettingScale: Int, version: Int
    ) {
        self.id = id
        self.name = name
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lens = lens
        self.assignment = assignment
        self.enable = enable
        self.distortionScale = distortionScale
        self.tcaScale = tcaScale
        self.vignettingScale = vignettingScale
        self.version = version
    }
}

public struct ParsedLensRules: Sendable, Hashable {
    public var rules: [ParsedLensRule]

    public init(rules: [ParsedLensRule]) {
        self.rules = rules
    }
}

public enum LensRulesDocumentParser {
    public static let supportedFormatVersion: Int64 = 1
    public static let maximumBytes = 512 * 1024
    public static let maximumRules = 200
    public static let maximumVersion: Int64 = 1_000_000
    public static let maximumTextBytes = 256
    public static let profileSources: Set<String> = ["lensfun", "userLCP", "projectCalibration"]
    public static let focalRange = 0.1...5000.0
    public static let fNumberRange = 0.5...128.0
    public static let distanceRange = 0.01...100_000.0
    public static let scaleRange: ClosedRange<Int64> = 0...200
    public static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 8, maximumValues: 8_000, maximumNumberLength: 32)

    static let topLevelKeys: Set<String> = ["formatVersion", "rules"]
    static let ruleKeys: Set<String> = ["assignment", "enable", "id", "match", "name", "scales", "version"]
    static let matchKeys: Set<String> = ["cameraMake", "cameraModel", "lens"]
    static let assignmentKeys: Set<String> = ["defaultDistanceM", "defaultFNumber", "focalMM", "profileKey", "profileSource", "profileVersion"]
    static let scaleKeys: Set<String> = ["distortion", "tca", "vignetting"]

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedLensRules {
        guard bytes.count <= maximumBytes else {
            throw ParseFailure(.limitExceeded, "lens rules are \(bytes.count) bytes; at most \(maximumBytes) allowed")
        }
        guard case .object(let root) = try StrictJSON.parse(bytes, limits: limits) else {
            throw ParseFailure(.malformed, "lens rules must be a JSON object")
        }
        try RecipeDecoder.requireKeys(root, topLevelKeys, context: "lens rules")
        let formatVersion = try RecipeDecoder.positiveInteger(root["formatVersion"], context: "formatVersion")
        guard formatVersion == supportedFormatVersion else {
            throw ParseFailure(.unsupported, "lens rules format \(formatVersion) is not supported (this build reads 1)")
        }
        guard case .array(let elements) = root["rules"] else { throw ParseFailure(.malformed, "rules must be an array") }
        guard elements.count <= maximumRules else { throw ParseFailure(.limitExceeded, "more than \(maximumRules) lens rules") }
        var rules: [ParsedLensRule] = []
        rules.reserveCapacity(elements.count)
        var ids = Set<String>()
        for element in elements {
            let parsed = try rule(element)
            guard ids.insert(parsed.id).inserted else { throw ParseFailure(.integrity, "two lens rules have the same id") }
            rules.append(parsed)
        }
        return ParsedLensRules(rules: rules)
    }

    // MARK: Parts

    private static func rule(_ value: StrictJSONValue) throws(ParseFailure) -> ParsedLensRule {
        let object = try object(value, "a lens rule")
        try RecipeDecoder.requireKeys(object, ruleKeys, context: "lens rule")
        guard case .string(let id) = object["id"], isRuleID(id) else {
            throw ParseFailure(.malformed, "id must be rule- and 1...48 lowercase letters, digits or hyphens")
        }
        guard case .string(let name) = object["name"], isRuleName(name) else {
            throw ParseFailure(.malformed, "name must be 1...256 bytes without control characters and not blank")
        }
        let match = try self.object(object["match"], "match")
        try RecipeDecoder.requireKeys(match, matchKeys, context: "match")
        let make = try cameraText(match["cameraMake"], "match.cameraMake")
        let model = try cameraText(match["cameraModel"], "match.cameraModel")
        let lensObject = try self.object(match["lens"], "match.lens")
        let lens: ParsedLensRuleLens
        switch lensObject["kind"] {
        case .string("noLensData")?:
            try RecipeDecoder.requireKeys(lensObject, ["kind"], context: "match.lens")
            lens = .noLensData
        case .string("exactModel")?:
            try RecipeDecoder.requireKeys(lensObject, ["kind", "model"], context: "match.lens")
            lens = .exactModel(try cameraText(lensObject["model"], "match.lens.model"))
        default:
            throw ParseFailure(.malformed, "match.lens.kind must be noLensData or exactModel")
        }
        let assignmentObject = try self.object(object["assignment"], "assignment")
        try RecipeDecoder.requireKeys(assignmentObject, assignmentKeys, context: "assignment")
        let key = try profileText(assignmentObject["profileKey"], "assignment.profileKey")
        guard case .string(let source) = assignmentObject["profileSource"], profileSources.contains(source) else {
            throw ParseFailure(.malformed, "assignment.profileSource must be lensfun, userLCP or projectCalibration")
        }
        let profileVersion = try profileText(assignmentObject["profileVersion"], "assignment.profileVersion")
        let focal = try number(assignmentObject["focalMM"], "assignment.focalMM", focalRange)
        let fNumber = try optionalNumber(assignmentObject["defaultFNumber"], "assignment.defaultFNumber", fNumberRange)
        let distance = try optionalNumber(assignmentObject["defaultDistanceM"], "assignment.defaultDistanceM", distanceRange)
        guard case .bool(let enable) = object["enable"] else { throw ParseFailure(.malformed, "enable must be a boolean") }
        let scales = try self.object(object["scales"], "scales")
        try RecipeDecoder.requireKeys(scales, scaleKeys, context: "scales")
        let distortion = try integer(scales["distortion"], "scales.distortion", scaleRange)
        let tca = try integer(scales["tca"], "scales.tca", scaleRange)
        let vignetting = try integer(scales["vignetting"], "scales.vignetting", scaleRange)
        let version = try integer(object["version"], "version", 1...maximumVersion)
        return ParsedLensRule(
            id: id, name: name, cameraMake: make, cameraModel: model, lens: lens,
            assignment: ParsedLensRuleAssignment(
                profileKey: key, profileSource: source, profileVersion: profileVersion, focalMM: focal, defaultFNumber: fNumber, defaultDistanceM: distance
            ),
            enable: enable, distortionScale: Int(distortion), tcaScale: Int(tca), vignettingScale: Int(vignetting), version: Int(version)
        )
    }

    // MARK: Values

    /// `rule-` followed by 1…48 lowercase letters, digits or hyphens (PhotoDomain `LensRuleID`).
    public static func isRuleID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count >= 6, bytes.count <= 53, text.hasPrefix("rule-") else { return false }
        return bytes.dropFirst(5).allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }

    /// PhotoDomain `LensRule`'s name rule: not only spaces, ≤ 256 bytes, nothing below U+0020.
    static func isRuleName(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespaces).isEmpty && text.utf8.count <= maximumTextBytes
            && !text.unicodeScalars.contains(where: { $0.value < 0x20 })
    }

    /// PhotoDomain `LensRuleMatch`'s rule: ≤ 256 bytes and something other than white space.
    private static func cameraText(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, text.utf8.count <= maximumTextBytes,
              !text.split(whereSeparator: { $0.isWhitespace }).isEmpty
        else {
            throw ParseFailure(.malformed, "\(context) must be 1...256 bytes and not blank")
        }
        return text
    }

    /// PhotoDomain `LensRuleAssignment`'s rule: 1…256 bytes.
    private static func profileText(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, !text.isEmpty, text.utf8.count <= maximumTextBytes else {
            throw ParseFailure(.malformed, "\(context) must be 1...256 bytes")
        }
        return text
    }

    private static func object(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> StrictJSONObject {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "\(context) must be an object") }
        return object
    }

    private static func integer(_ value: StrictJSONValue?, _ context: String, _ range: ClosedRange<Int64>) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard range.contains(integer) else { throw ParseFailure(.malformed, "\(context) is out of range") }
        return integer
    }

    private static func number(_ value: StrictJSONValue?, _ context: String, _ range: ClosedRange<Double>) throws(ParseFailure) -> Double {
        guard case .number(let number) = value, number.value.isFinite else { throw ParseFailure(.malformed, "\(context) must be a number") }
        guard range.contains(number.value) else { throw ParseFailure(.malformed, "\(context) is out of range") }
        return number.value
    }

    private static func optionalNumber(_ value: StrictJSONValue?, _ context: String, _ range: ClosedRange<Double>) throws(ParseFailure) -> Double? {
        if case .null? = value { return nil }
        return try number(value, context, range)
    }
}
