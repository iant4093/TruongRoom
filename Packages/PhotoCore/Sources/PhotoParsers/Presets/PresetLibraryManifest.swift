/// The strict parser and canonical writer of `library.json` v1, the manifest of the develop
/// preset library (S22a; ADR-054.1: presets are shared by all catalogs, so the registry is a
/// global file set, not catalog rows). The file lives in the app's Application Support folder
/// and is read at every launch, so it is parsed like every other on-disk input (document 26
/// GAP-26): portable Swift, seeded mutation tests on macOS and the Linux libFuzzer target
/// `FuzzPresetLibraryManifest`.
///
/// One JSON object with **exactly** these keys:
///
///     format         "app.truongroom.develop-presets"
///     formatVersion  1 (another positive integer: unsupported)
///     sequence       integer ≥ 0: the registry's change counter (each committed change adds 1)
///     presets        array (≤ 5,000) of preset objects
///
/// A preset (the logical entry; display values are never keys):
///
///     presetID         lowercase hyphenated UUID, unique
///     name             1…256 UTF-8 bytes, no control character, not blank
///     group            0…256 UTF-8 bytes, no control character
///     favorite         boolean
///     externalUUID     null, or the opaque `crs:UUID` text (1…256 bytes, no control character)
///     createdSequence  integer 1…sequence
///     deletedSequence  null, or an integer in createdSequence…sequence (a tombstone)
///     currentVersion   the versionID of one of its versions
///     versions         array (1…64) of version objects, ordinals 1, 2, 3 … in order
///
/// A version (immutable once written):
///
///     versionID        lowercase hyphenated UUID, unique in the library
///     ordinal          integer ≥ 1
///     origin           "xmpFile" | "zipPack" | "native" (S22c: made with New Preset… or Update
///                      with Current Settings; its bytes are a `NativePresetDocument`)
///     sourceSHA256     64 lowercase hex: SHA-256 of the exact imported bytes, or of the
///                      native document (`sources/<sourceSHA256>.xmp`), unique in the library
///     byteLength       integer 1…8,388,608
///     typedHash        64 lowercase hex (SHA-256 of the canonical typed-field text)
///     tableVersion     printable ASCII token (the field table the typed hash was made with)
///     createdSequence  integer 1…sequence
///     classifications  array (≤ 4) of classification objects, one per capability hash
///
/// A classification (the compatibility result under one capability set):
///
///     capabilityHash      64 lowercase hex
///     outcome             "fully" | "fullyWithSubstitutions" | "partial" | "needsAdaptive" | "unsupported"
///     counts              {"deferred","inert","invalid","metadata","substituted","supported","unknown",
///                          "unsupported": integers 0…100,000}
///     applicable          integer 0…100,000 (fields this build can apply)
///     corrections         integer 0…100,000 (local corrections listed, none applied)
///     unverifiedMapping   integer 0…100,000
///     defaultAssumed      integer 0…100,000
///     warnings            array of distinct tokens in ascending order, from
///                         "processVersionAbsent" | "processVersionNewer" | "processVersionOlder"
///     classifiedSequence  integer 1…sequence
///
/// Strict JSON (UTF-8, no BOM, no duplicate key, nothing after the value); at most 24 MiB, depth
/// 8, 1,200,000 values; at most 10,000 versions in total. No file path can appear. The writer
/// emits sorted keys without whitespace; the parser accepts any key order.
public struct ParsedPresetCounts: Sendable, Hashable {
    public var metadata: Int64
    public var inert: Int64
    public var supported: Int64
    public var substituted: Int64
    public var deferred: Int64
    public var unsupported: Int64
    public var unknown: Int64
    public var invalid: Int64

    public init(
        metadata: Int64 = 0, inert: Int64 = 0, supported: Int64 = 0, substituted: Int64 = 0, deferred: Int64 = 0, unsupported: Int64 = 0,
        unknown: Int64 = 0, invalid: Int64 = 0
    ) {
        self.metadata = metadata
        self.inert = inert
        self.supported = supported
        self.substituted = substituted
        self.deferred = deferred
        self.unsupported = unsupported
        self.unknown = unknown
        self.invalid = invalid
    }
}

public struct ParsedPresetClassification: Sendable, Hashable {
    public var capabilityHash: String
    public var outcome: String
    public var counts: ParsedPresetCounts
    public var applicable: Int64
    public var corrections: Int64
    public var unverifiedMapping: Int64
    public var defaultAssumed: Int64
    public var warnings: [String]
    public var classifiedSequence: Int64

    public init(
        capabilityHash: String, outcome: String, counts: ParsedPresetCounts, applicable: Int64, corrections: Int64, unverifiedMapping: Int64,
        defaultAssumed: Int64, warnings: [String], classifiedSequence: Int64
    ) {
        self.capabilityHash = capabilityHash
        self.outcome = outcome
        self.counts = counts
        self.applicable = applicable
        self.corrections = corrections
        self.unverifiedMapping = unverifiedMapping
        self.defaultAssumed = defaultAssumed
        self.warnings = warnings
        self.classifiedSequence = classifiedSequence
    }
}

public struct ParsedPresetVersion: Sendable, Hashable {
    public var versionID: String
    public var ordinal: Int64
    public var origin: String
    public var sourceSHA256: String
    public var byteLength: Int64
    public var typedHash: String
    public var tableVersion: String
    public var createdSequence: Int64
    public var classifications: [ParsedPresetClassification]

    public init(
        versionID: String, ordinal: Int64, origin: String, sourceSHA256: String, byteLength: Int64, typedHash: String, tableVersion: String,
        createdSequence: Int64, classifications: [ParsedPresetClassification]
    ) {
        self.versionID = versionID
        self.ordinal = ordinal
        self.origin = origin
        self.sourceSHA256 = sourceSHA256
        self.byteLength = byteLength
        self.typedHash = typedHash
        self.tableVersion = tableVersion
        self.createdSequence = createdSequence
        self.classifications = classifications
    }
}

public struct ParsedPreset: Sendable, Hashable {
    public var presetID: String
    public var name: String
    public var group: String
    public var favorite: Bool
    public var externalUUID: String?
    public var createdSequence: Int64
    public var deletedSequence: Int64?
    public var currentVersion: String
    public var versions: [ParsedPresetVersion]

    public init(
        presetID: String, name: String, group: String, favorite: Bool, externalUUID: String?, createdSequence: Int64, deletedSequence: Int64?,
        currentVersion: String, versions: [ParsedPresetVersion]
    ) {
        self.presetID = presetID
        self.name = name
        self.group = group
        self.favorite = favorite
        self.externalUUID = externalUUID
        self.createdSequence = createdSequence
        self.deletedSequence = deletedSequence
        self.currentVersion = currentVersion
        self.versions = versions
    }
}

public struct ParsedPresetLibrary: Sendable, Hashable {
    public var sequence: Int64
    public var presets: [ParsedPreset]

    public init(sequence: Int64, presets: [ParsedPreset]) {
        self.sequence = sequence
        self.presets = presets
    }

    public static let empty = ParsedPresetLibrary(sequence: 0, presets: [])
}

public enum PresetLibraryManifestParser {
    public static let format = "app.truongroom.develop-presets"
    public static let supportedFormatVersion: Int64 = 1
    public static let maximumBytes = 24 << 20
    public static let maximumPresets = 5_000
    public static let maximumVersionsPerPreset = 64
    public static let maximumVersions = 10_000
    public static let maximumClassificationsPerVersion = 4
    public static let maximumSourceBytes: Int64 = 8 << 20
    public static let maximumCount: Int64 = 100_000
    public static let maximumTextBytes = 256
    public static let origins: Set<String> = ["xmpFile", "zipPack", "native"]
    public static let outcomes: Set<String> = ["fully", "fullyWithSubstitutions", "partial", "needsAdaptive", "unsupported"]
    public static let warnings: Set<String> = ["processVersionAbsent", "processVersionNewer", "processVersionOlder"]
    public static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 8, maximumValues: 1_200_000, maximumNumberLength: 24)

    static let topLevelKeys: Set<String> = ["format", "formatVersion", "presets", "sequence"]
    static let presetKeys: Set<String> = [
        "createdSequence", "currentVersion", "deletedSequence", "externalUUID", "favorite", "group", "name", "presetID", "versions",
    ]
    static let versionKeys: Set<String> = [
        "byteLength", "classifications", "createdSequence", "ordinal", "origin", "sourceSHA256", "tableVersion", "typedHash", "versionID",
    ]
    static let classificationKeys: Set<String> = [
        "applicable", "capabilityHash", "classifiedSequence", "corrections", "counts", "defaultAssumed", "outcome", "unverifiedMapping",
        "warnings",
    ]
    static let countKeys: Set<String> = ["deferred", "inert", "invalid", "metadata", "substituted", "supported", "unknown", "unsupported"]

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedPresetLibrary {
        let document = try StrictJSON.parse(bytes, limits: limits)
        guard case .object(let root) = document else { throw ParseFailure(.malformed, "a preset library manifest must be a JSON object") }
        try RecipeDecoder.requireKeys(root, topLevelKeys, context: "preset library manifest")
        guard case .string(let format) = root["format"] else { throw ParseFailure(.malformed, "format must be a string") }
        guard format == Self.format else { throw ParseFailure(.unsupported, "not a TruongRoom develop preset library manifest") }
        let formatVersion = try RecipeDecoder.positiveInteger(root["formatVersion"], context: "formatVersion")
        guard formatVersion == supportedFormatVersion else {
            throw ParseFailure(.unsupported, "preset library manifest version \(formatVersion) is not supported (this build reads 1)")
        }
        let sequence = try integer(root["sequence"], "sequence", 0...Int64.max)
        guard case .array(let elements) = root["presets"] else { throw ParseFailure(.malformed, "presets must be an array") }
        guard elements.count <= maximumPresets else { throw ParseFailure(.limitExceeded, "more than \(maximumPresets) presets") }

        var presets: [ParsedPreset] = []
        presets.reserveCapacity(elements.count)
        var presetIDs = Set<String>()
        var versionIDs = Set<String>()
        var sources = Set<String>()
        var versionTotal = 0
        for element in elements {
            let parsed = try preset(element, sequence: sequence)
            guard presetIDs.insert(parsed.presetID).inserted else { throw ParseFailure(.integrity, "duplicate presetID") }
            versionTotal += parsed.versions.count
            guard versionTotal <= maximumVersions else { throw ParseFailure(.limitExceeded, "more than \(maximumVersions) versions") }
            for parsedVersion in parsed.versions {
                guard versionIDs.insert(parsedVersion.versionID).inserted else { throw ParseFailure(.integrity, "duplicate versionID") }
                guard sources.insert(parsedVersion.sourceSHA256).inserted else {
                    throw ParseFailure(.integrity, "two versions name the same source bytes")
                }
            }
            presets.append(parsed)
        }
        return ParsedPresetLibrary(sequence: sequence, presets: presets)
    }

    // MARK: Parts

    private static func preset(_ value: StrictJSONValue, sequence: Int64) throws(ParseFailure) -> ParsedPreset {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "a preset must be an object") }
        try RecipeDecoder.requireKeys(object, presetKeys, context: "preset")
        let presetID = try uuid(object["presetID"], "presetID")
        guard case .string(let name) = object["name"], isDisplayText(name, allowEmpty: false) else {
            throw ParseFailure(.malformed, "name must be 1...256 bytes without control characters and not blank")
        }
        guard case .string(let group) = object["group"], isDisplayText(group, allowEmpty: true) else {
            throw ParseFailure(.malformed, "group must be 0...256 bytes without control characters")
        }
        guard case .bool(let favorite) = object["favorite"] else { throw ParseFailure(.malformed, "favorite must be a boolean") }
        var externalUUID: String?
        switch object["externalUUID"] {
        case .null:
            externalUUID = nil
        case .string(let text):
            guard isDisplayText(text, allowEmpty: false) else {
                throw ParseFailure(.malformed, "externalUUID must be 1...256 bytes without control characters")
            }
            externalUUID = text
        default:
            throw ParseFailure(.malformed, "externalUUID must be a string or null")
        }
        guard sequence >= 1 else { throw ParseFailure(.integrity, "a library with presets must have a sequence of at least 1") }
        let created = try integer(object["createdSequence"], "createdSequence", 1...sequence)
        var deleted: Int64?
        if case .null = object["deletedSequence"] {
            deleted = nil
        } else {
            deleted = try integer(object["deletedSequence"], "deletedSequence", created...sequence)
        }
        let current = try uuid(object["currentVersion"], "currentVersion")
        guard case .array(let elements) = object["versions"] else { throw ParseFailure(.malformed, "versions must be an array") }
        guard !elements.isEmpty, elements.count <= maximumVersionsPerPreset else {
            throw ParseFailure(.limitExceeded, "a preset must have 1...\(maximumVersionsPerPreset) versions")
        }
        var versions: [ParsedPresetVersion] = []
        for (index, element) in elements.enumerated() {
            let parsed = try version(element, sequence: sequence)
            guard parsed.ordinal == Int64(index + 1) else { throw ParseFailure(.integrity, "version ordinals must be 1, 2, 3 in order") }
            versions.append(parsed)
        }
        guard versions.contains(where: { $0.versionID == current }) else {
            throw ParseFailure(.integrity, "currentVersion is not one of the preset's versions")
        }
        return ParsedPreset(
            presetID: presetID, name: name, group: group, favorite: favorite, externalUUID: externalUUID, createdSequence: created,
            deletedSequence: deleted, currentVersion: current, versions: versions
        )
    }

    private static func version(_ value: StrictJSONValue, sequence: Int64) throws(ParseFailure) -> ParsedPresetVersion {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "a version must be an object") }
        try RecipeDecoder.requireKeys(object, versionKeys, context: "version")
        let versionID = try uuid(object["versionID"], "versionID")
        let ordinal = try integer(object["ordinal"], "ordinal", 1...Int64(maximumVersionsPerPreset))
        guard case .string(let origin) = object["origin"], origins.contains(origin) else {
            throw ParseFailure(.malformed, "origin must be xmpFile, zipPack or native")
        }
        let source = try hex64(object["sourceSHA256"], "sourceSHA256")
        let byteLength = try integer(object["byteLength"], "byteLength", 1...maximumSourceBytes)
        let typedHash = try hex64(object["typedHash"], "typedHash")
        guard case .string(let tableVersion) = object["tableVersion"], RecipeDecoder.isToken(tableVersion) else {
            throw ParseFailure(.malformed, "tableVersion must be a printable ASCII token")
        }
        let created = try integer(object["createdSequence"], "createdSequence", 1...sequence)
        guard case .array(let elements) = object["classifications"] else {
            throw ParseFailure(.malformed, "classifications must be an array")
        }
        guard elements.count <= maximumClassificationsPerVersion else {
            throw ParseFailure(.limitExceeded, "more than \(maximumClassificationsPerVersion) classifications in a version")
        }
        var classifications: [ParsedPresetClassification] = []
        var hashes = Set<String>()
        for element in elements {
            let parsed = try classification(element, sequence: sequence)
            guard hashes.insert(parsed.capabilityHash).inserted else {
                throw ParseFailure(.integrity, "two classifications for the same capability hash")
            }
            classifications.append(parsed)
        }
        return ParsedPresetVersion(
            versionID: versionID, ordinal: ordinal, origin: origin, sourceSHA256: source, byteLength: byteLength, typedHash: typedHash,
            tableVersion: tableVersion, createdSequence: created, classifications: classifications
        )
    }

    private static func classification(_ value: StrictJSONValue, sequence: Int64) throws(ParseFailure) -> ParsedPresetClassification {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "a classification must be an object") }
        try RecipeDecoder.requireKeys(object, classificationKeys, context: "classification")
        let capability = try hex64(object["capabilityHash"], "capabilityHash")
        guard case .string(let outcome) = object["outcome"], outcomes.contains(outcome) else {
            throw ParseFailure(.malformed, "outcome is not a known preset outcome")
        }
        guard case .object(let counts) = object["counts"] else { throw ParseFailure(.malformed, "counts must be an object") }
        try RecipeDecoder.requireKeys(counts, countKeys, context: "counts")
        let range: ClosedRange<Int64> = 0...maximumCount
        let metadata = try integer(counts["metadata"], "counts.metadata", range)
        let inert = try integer(counts["inert"], "counts.inert", range)
        let supported = try integer(counts["supported"], "counts.supported", range)
        let substituted = try integer(counts["substituted"], "counts.substituted", range)
        let deferred = try integer(counts["deferred"], "counts.deferred", range)
        let unsupported = try integer(counts["unsupported"], "counts.unsupported", range)
        let unknown = try integer(counts["unknown"], "counts.unknown", range)
        let invalid = try integer(counts["invalid"], "counts.invalid", range)
        let parsedCounts = ParsedPresetCounts(
            metadata: metadata, inert: inert, supported: supported, substituted: substituted, deferred: deferred, unsupported: unsupported,
            unknown: unknown, invalid: invalid
        )
        guard case .array(let warningValues) = object["warnings"], warningValues.count <= warnings.count else {
            throw ParseFailure(.malformed, "warnings must be an array of known tokens")
        }
        var parsedWarnings: [String] = []
        for warningValue in warningValues {
            guard case .string(let token) = warningValue, warnings.contains(token) else {
                throw ParseFailure(.malformed, "warnings must be an array of known tokens")
            }
            if let last = parsedWarnings.last, last >= token { throw ParseFailure(.malformed, "warnings must be distinct and ascending") }
            parsedWarnings.append(token)
        }
        guard sequence >= 1 else { throw ParseFailure(.integrity, "a library with classifications must have a sequence of at least 1") }
        let applicable = try integer(object["applicable"], "applicable", range)
        let corrections = try integer(object["corrections"], "corrections", range)
        let unverifiedMapping = try integer(object["unverifiedMapping"], "unverifiedMapping", range)
        let defaultAssumed = try integer(object["defaultAssumed"], "defaultAssumed", range)
        let classified = try integer(object["classifiedSequence"], "classifiedSequence", 1...sequence)
        return ParsedPresetClassification(
            capabilityHash: capability, outcome: outcome, counts: parsedCounts, applicable: applicable, corrections: corrections,
            unverifiedMapping: unverifiedMapping, defaultAssumed: defaultAssumed, warnings: parsedWarnings, classifiedSequence: classified
        )
    }

    // MARK: Helpers

    private static func integer(_ value: StrictJSONValue?, _ context: String, _ range: ClosedRange<Int64>) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard range.contains(integer) else { throw ParseFailure(.malformed, "\(context) is out of range") }
        return integer
    }

    private static func uuid(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, RecipeDecoder.isLowercaseUUID(text) else {
            throw ParseFailure(.malformed, "\(context) must be a lowercase hyphenated UUID")
        }
        return text
    }

    private static func hex64(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, isLowercaseHex64(text) else {
            throw ParseFailure(.malformed, "\(context) must be 64 lowercase hex digits")
        }
        return text
    }

    public static func isLowercaseHex64(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// At most 256 UTF-8 bytes, no control character (C0, DEL, C1, line and paragraph separators);
    /// when `allowEmpty` is false, also at least one character that is not a space.
    public static func isDisplayText(_ text: String, allowEmpty: Bool) -> Bool {
        guard text.utf8.count <= maximumTextBytes else { return false }
        var hasVisible = false
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || (value >= 0x7F && value <= 0x9F) || value == 0x2028 || value == 0x2029 { return false }
            if value != 0x20 && value != 0xA0 { hasVisible = true }
        }
        return allowEmpty || hasVisible
    }
}

/// Canonical bytes of `library.json`: sorted keys, no whitespace, minimal string escapes.
public enum PresetLibraryManifestWriter {
    public static func encode(_ library: ParsedPresetLibrary) -> [UInt8] {
        let members = [
            member("format", quoted(PresetLibraryManifestParser.format)),
            member("formatVersion", String(PresetLibraryManifestParser.supportedFormatVersion)),
            member("presets", list(library.presets.map(preset))),
            member("sequence", String(library.sequence)),
        ]
        return Array(object(members).utf8)
    }

    private static func preset(_ value: ParsedPreset) -> String {
        object([
            member("createdSequence", String(value.createdSequence)),
            member("currentVersion", quoted(value.currentVersion)),
            member("deletedSequence", value.deletedSequence.map { String($0) } ?? "null"),
            member("externalUUID", value.externalUUID.map { quoted($0) } ?? "null"),
            member("favorite", value.favorite ? "true" : "false"),
            member("group", quoted(value.group)),
            member("name", quoted(value.name)),
            member("presetID", quoted(value.presetID)),
            member("versions", list(value.versions.map(version))),
        ])
    }

    private static func version(_ value: ParsedPresetVersion) -> String {
        object([
            member("byteLength", String(value.byteLength)),
            member("classifications", list(value.classifications.map(classification))),
            member("createdSequence", String(value.createdSequence)),
            member("ordinal", String(value.ordinal)),
            member("origin", quoted(value.origin)),
            member("sourceSHA256", quoted(value.sourceSHA256)),
            member("tableVersion", quoted(value.tableVersion)),
            member("typedHash", quoted(value.typedHash)),
            member("versionID", quoted(value.versionID)),
        ])
    }

    private static func classification(_ value: ParsedPresetClassification) -> String {
        let counts = object([
            member("deferred", String(value.counts.deferred)),
            member("inert", String(value.counts.inert)),
            member("invalid", String(value.counts.invalid)),
            member("metadata", String(value.counts.metadata)),
            member("substituted", String(value.counts.substituted)),
            member("supported", String(value.counts.supported)),
            member("unknown", String(value.counts.unknown)),
            member("unsupported", String(value.counts.unsupported)),
        ])
        return object([
            member("applicable", String(value.applicable)),
            member("capabilityHash", quoted(value.capabilityHash)),
            member("classifiedSequence", String(value.classifiedSequence)),
            member("corrections", String(value.corrections)),
            member("counts", counts),
            member("defaultAssumed", String(value.defaultAssumed)),
            member("outcome", quoted(value.outcome)),
            member("unverifiedMapping", String(value.unverifiedMapping)),
            member("warnings", list(value.warnings.map { quoted($0) })),
        ])
    }

    /// `"key":value` (keys here are fixed ASCII names; callers list them in sorted order).
    private static func member(_ key: String, _ value: String) -> String {
        var out = "\""
        out += key
        out += "\":"
        out += value
        return out
    }

    private static func object(_ members: [String]) -> String {
        var out = "{"
        out += members.joined(separator: ",")
        out += "}"
        return out
    }

    private static func list(_ items: [String]) -> String {
        var out = "["
        out += items.joined(separator: ",")
        out += "]"
        return out
    }

    /// A JSON string: `"` and `\` escaped, control characters as `\u00XX`, everything else verbatim.
    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x00...0x1F:
                let digits = Array("0123456789abcdef".unicodeScalars)
                out += "\\u00"
                out.unicodeScalars.append(digits[Int(scalar.value >> 4)])
                out.unicodeScalars.append(digits[Int(scalar.value & 0x0F)])
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
