/// The strict parser and canonical writer of `backup-manifest.json` v1 (S05b brief section 2.4,
/// C-9). A backup set is external bytes when it is restored, so the manifest is parsed like every
/// other untrusted input (document 26 GAP-26): portable Swift (Foundation only), seeded mutation
/// tests on macOS and the Linux libFuzzer target `FuzzBackupManifest`.
///
/// The document is one JSON object with **exactly** these keys:
///
///     format                  "app.truongroom.catalog-backup"
///     formatVersion           1 (another positive integer: unsupported)
///     backupID                lowercase hyphenated UUID
///     sourceCatalogID         lowercase hyphenated UUID
///     sourceCatalogName       1…255 UTF-8 bytes, no control character, no "/" (display only)
///     sourceSchemaVersion     integer ≥ 1
///     sourceMinReader         integer ≥ 1
///     sourceMinWriter         integer ≥ 1
///     sourceCommittedSequence integer ≥ 0
///     reason                  "scheduled" | "manual" | "preMigration"
///     createdAtUTC            "yyyy-MM-ddTHH:mm:ssZ" (a valid UTC date-time, informational)
///     app                     {"build": token, "version": token}
///     database                {"byteLength": integer ≥ 1, "path": "catalog.sqlite", "sha256": 64 lowercase hex}
///     artifacts               {"copied", "count", "linked", "totalBytes": integers ≥ 0, "listSHA256": 64 lowercase hex}
///                             with linked + copied = count, and totalBytes = 0 when count = 0
///     originalsIncluded       false
///     excluded                ["originals", "caches", "previews"]
///     volume                  {"exclusiveRename", "fullFsync", "hardLinks", "journaled", "lockedFileModes": booleans,
///                              "format": 1…16 lowercase ASCII letters/digits (statfs type, informational)}
///                             what the destination volume measured when the set was written (S05b review F1);
///                             verification expects 0444 artifacts only when lockedFileModes is true
///
/// Strict JSON (UTF-8, no BOM, no duplicate key at any depth, no NaN/Infinity, nothing after
/// the value), at most 1 MiB, depth 3, 64 values. No paths and no photo names can appear.
/// The writer emits sorted keys with no whitespace; the parser accepts any key order.
public struct ParsedBackupManifest: Sendable, Hashable {
    public var backupID: String
    public var sourceCatalogID: String
    public var sourceCatalogName: String
    public var sourceSchemaVersion: Int64
    public var sourceMinReader: Int64
    public var sourceMinWriter: Int64
    public var sourceCommittedSequence: Int64
    public var reason: String
    public var createdAtUTC: String
    public var appVersion: String
    public var appBuild: String
    public var databaseByteLength: Int64
    public var databaseSHA256: String
    public var artifactCount: Int64
    public var artifactTotalBytes: Int64
    public var artifactListSHA256: String
    public var artifactsLinked: Int64
    public var artifactsCopied: Int64
    public var volume: ParsedBackupVolume

    public init(
        backupID: String, sourceCatalogID: String, sourceCatalogName: String, sourceSchemaVersion: Int64, sourceMinReader: Int64,
        sourceMinWriter: Int64, sourceCommittedSequence: Int64, reason: String, createdAtUTC: String, appVersion: String,
        appBuild: String, databaseByteLength: Int64, databaseSHA256: String, artifactCount: Int64, artifactTotalBytes: Int64,
        artifactListSHA256: String, artifactsLinked: Int64, artifactsCopied: Int64, volume: ParsedBackupVolume = .apfs
    ) {
        self.volume = volume
        self.backupID = backupID
        self.sourceCatalogID = sourceCatalogID
        self.sourceCatalogName = sourceCatalogName
        self.sourceSchemaVersion = sourceSchemaVersion
        self.sourceMinReader = sourceMinReader
        self.sourceMinWriter = sourceMinWriter
        self.sourceCommittedSequence = sourceCommittedSequence
        self.reason = reason
        self.createdAtUTC = createdAtUTC
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.databaseByteLength = databaseByteLength
        self.databaseSHA256 = databaseSHA256
        self.artifactCount = artifactCount
        self.artifactTotalBytes = artifactTotalBytes
        self.artifactListSHA256 = artifactListSHA256
        self.artifactsLinked = artifactsLinked
        self.artifactsCopied = artifactsCopied
    }
}

/// The manifest's `volume` object.
public struct ParsedBackupVolume: Sendable, Hashable {
    public var format: String
    public var exclusiveRename: Bool
    public var fullFsync: Bool
    public var hardLinks: Bool
    public var journaled: Bool
    public var lockedFileModes: Bool

    public init(format: String, exclusiveRename: Bool, fullFsync: Bool, hardLinks: Bool, journaled: Bool, lockedFileModes: Bool) {
        self.format = format
        self.exclusiveRename = exclusiveRename
        self.fullFsync = fullFsync
        self.hardLinks = hardLinks
        self.journaled = journaled
        self.lockedFileModes = lockedFileModes
    }

    public static let apfs = ParsedBackupVolume(
        format: "apfs", exclusiveRename: true, fullFsync: true, hardLinks: true, journaled: true, lockedFileModes: true
    )

    /// 1…16 lowercase ASCII letters or digits.
    public static func isFormatToken(_ text: String) -> Bool {
        (1...16).contains(text.utf8.count) && text.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }
    }
}

public enum BackupManifestParser {
    public static let format = "app.truongroom.catalog-backup"
    public static let supportedFormatVersion: Int64 = 1
    public static let reasons: Set<String> = ["scheduled", "manual", "preMigration"]
    public static let excluded = ["originals", "caches", "previews"]
    public static let maximumBytes = 1 << 20
    public static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 3, maximumValues: 64, maximumNumberLength: 24)
    public static let topLevelKeys: Set<String> = [
        "app", "artifacts", "backupID", "createdAtUTC", "database", "excluded", "format", "formatVersion", "originalsIncluded",
        "reason", "sourceCatalogID", "sourceCatalogName", "sourceCommittedSequence", "sourceMinReader", "sourceMinWriter",
        "sourceSchemaVersion", "volume",
    ]
    public static let volumeKeys: Set<String> = ["exclusiveRename", "format", "fullFsync", "hardLinks", "journaled", "lockedFileModes"]

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedBackupManifest {
        let document = try StrictJSON.parse(bytes, limits: limits)
        guard case .object(let root) = document else { throw ParseFailure(.malformed, "a backup manifest must be a JSON object") }
        try RecipeDecoder.requireKeys(root, topLevelKeys, context: "backup manifest")

        guard case .string(let format) = root["format"] else { throw ParseFailure(.malformed, "format must be a string") }
        guard format == Self.format else { throw ParseFailure(.unsupported, "not a TruongRoom catalog backup manifest") }
        let version = try RecipeDecoder.positiveInteger(root["formatVersion"], context: "formatVersion")
        guard version == supportedFormatVersion else {
            throw ParseFailure(.unsupported, "backup manifest version \(version) is not supported (this build reads 1)")
        }

        let backupID = try uuid(root["backupID"], "backupID")
        let catalogID = try uuid(root["sourceCatalogID"], "sourceCatalogID")
        guard case .string(let name) = root["sourceCatalogName"], isDisplayName(name) else {
            throw ParseFailure(.malformed, "sourceCatalogName must be 1...255 bytes without control characters or slashes")
        }
        let schema = try RecipeDecoder.positiveInteger(root["sourceSchemaVersion"], context: "sourceSchemaVersion")
        let minReader = try RecipeDecoder.positiveInteger(root["sourceMinReader"], context: "sourceMinReader")
        let minWriter = try RecipeDecoder.positiveInteger(root["sourceMinWriter"], context: "sourceMinWriter")
        let sequence = try nonNegative(root["sourceCommittedSequence"], "sourceCommittedSequence")
        guard case .string(let reason) = root["reason"], reasons.contains(reason) else {
            throw ParseFailure(.malformed, "reason must be scheduled, manual or preMigration")
        }
        guard case .string(let created) = root["createdAtUTC"], isUTCTimestamp(created) else {
            throw ParseFailure(.malformed, "createdAtUTC must be a valid yyyy-MM-ddTHH:mm:ssZ time")
        }

        guard case .object(let app) = root["app"] else { throw ParseFailure(.malformed, "app must be an object") }
        try RecipeDecoder.requireKeys(app, ["build", "version"], context: "app")
        guard case .string(let appVersion) = app["version"], RecipeDecoder.isToken(appVersion),
              case .string(let appBuild) = app["build"], RecipeDecoder.isToken(appBuild)
        else { throw ParseFailure(.malformed, "app.version and app.build must be printable ASCII tokens") }

        guard case .object(let database) = root["database"] else { throw ParseFailure(.malformed, "database must be an object") }
        try RecipeDecoder.requireKeys(database, ["byteLength", "path", "sha256"], context: "database")
        guard case .string(let path) = database["path"], path == "catalog.sqlite" else {
            throw ParseFailure(.malformed, "database.path must be catalog.sqlite")
        }
        let databaseBytes = try RecipeDecoder.positiveInteger(database["byteLength"], context: "database.byteLength")
        let databaseHash = try hex64(database["sha256"], "database.sha256")

        guard case .object(let artifacts) = root["artifacts"] else { throw ParseFailure(.malformed, "artifacts must be an object") }
        try RecipeDecoder.requireKeys(artifacts, ["copied", "count", "linked", "listSHA256", "totalBytes"], context: "artifacts")
        let count = try nonNegative(artifacts["count"], "artifacts.count")
        let total = try nonNegative(artifacts["totalBytes"], "artifacts.totalBytes")
        let linked = try nonNegative(artifacts["linked"], "artifacts.linked")
        let copied = try nonNegative(artifacts["copied"], "artifacts.copied")
        let listHash = try hex64(artifacts["listSHA256"], "artifacts.listSHA256")
        let (sum, overflow) = linked.addingReportingOverflow(copied)
        guard !overflow, sum == count else { throw ParseFailure(.integrity, "artifacts.linked + artifacts.copied differs from artifacts.count") }
        guard count > 0 || total == 0 else { throw ParseFailure(.integrity, "artifacts.totalBytes is not 0 with no artifacts") }
        guard total >= count else { throw ParseFailure(.integrity, "artifacts.totalBytes is smaller than artifacts.count") }

        guard case .bool(let originals) = root["originalsIncluded"], originals == false else {
            throw ParseFailure(.unsupported, "originalsIncluded must be false (originals are never backed up)")
        }
        guard case .array(let excludedList) = root["excluded"], excludedList.count == excluded.count else {
            throw ParseFailure(.malformed, "excluded must be [\"originals\",\"caches\",\"previews\"]")
        }
        for (value, expected) in zip(excludedList, excluded) {
            guard case .string(let text) = value, text == expected else {
                throw ParseFailure(.malformed, "excluded must be [\"originals\",\"caches\",\"previews\"]")
            }
        }

        guard case .object(let volumeObject) = root["volume"] else { throw ParseFailure(.malformed, "volume must be an object") }
        try RecipeDecoder.requireKeys(volumeObject, volumeKeys, context: "volume")
        guard case .string(let volumeFormat) = volumeObject["format"], ParsedBackupVolume.isFormatToken(volumeFormat) else {
            throw ParseFailure(.malformed, "volume.format must be 1...16 lowercase letters or digits")
        }
        func flag(_ key: String) throws(ParseFailure) -> Bool {
            guard case .bool(let value) = volumeObject[key] else { throw ParseFailure(.malformed, "volume.\(key) must be a boolean") }
            return value
        }
        let volume = ParsedBackupVolume(
            format: volumeFormat, exclusiveRename: try flag("exclusiveRename"), fullFsync: try flag("fullFsync"),
            hardLinks: try flag("hardLinks"), journaled: try flag("journaled"), lockedFileModes: try flag("lockedFileModes")
        )
        guard volume.hardLinks || linked == 0 else {
            throw ParseFailure(.integrity, "artifacts.linked is not 0 on a volume without hard links")
        }

        return ParsedBackupManifest(
            backupID: backupID, sourceCatalogID: catalogID, sourceCatalogName: name, sourceSchemaVersion: schema, sourceMinReader: minReader,
            sourceMinWriter: minWriter, sourceCommittedSequence: sequence, reason: reason, createdAtUTC: created, appVersion: appVersion,
            appBuild: appBuild, databaseByteLength: databaseBytes, databaseSHA256: databaseHash, artifactCount: count,
            artifactTotalBytes: total, artifactListSHA256: listHash, artifactsLinked: linked, artifactsCopied: copied, volume: volume
        )
    }

    // MARK: Fields

    static func uuid(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, RecipeDecoder.isLowercaseUUID(text) else {
            throw ParseFailure(.malformed, "\(context) must be a lowercase hyphenated UUID")
        }
        return text
    }

    static func hex64(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, text.utf8.count == 64,
              text.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else { throw ParseFailure(.malformed, "\(context) must be 64 lowercase hex digits") }
        return text
    }

    static func nonNegative(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard integer >= 0 else { throw ParseFailure(.malformed, "\(context) must not be negative") }
        return integer
    }

    /// 1…255 UTF-8 bytes; no C0/C1 control, DEL, slash or backslash; no leading/trailing space.
    public static func isDisplayName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...255).contains(bytes.count), bytes.first != 0x20, bytes.last != 0x20 else { return false }
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value) || value == 0x2F || value == 0x5C { return false }
        }
        return true
    }

    /// `yyyy-MM-ddTHH:mm:ssZ` with a real calendar date (1970…9999).
    public static func isUTCTimestamp(_ text: String) -> Bool {
        let b = Array(text.utf8)
        guard b.count == 20, b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54, b[13] == 0x3A, b[16] == 0x3A, b[19] == 0x5A else { return false }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                let digit = Int(b[index]) - 48
                guard (0...9).contains(digit) else { return nil }
                value = value * 10 + digit
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), let hour = number(11..<13),
              let minute = number(14..<16), let second = number(17..<19)
        else { return false }
        guard (1970...9999).contains(year), (1...12).contains(month), hour <= 23, minute <= 59, second <= 59 else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return (1...days).contains(day)
    }
}

/// The canonical manifest bytes: sorted keys, no whitespace, strings escaped per RFC 8259.
/// Its output parses with ``BackupManifestParser`` to the same value (round-trip tested).
public enum BackupManifestWriter {
    public static func encode(_ manifest: ParsedBackupManifest) -> [UInt8] {
        func string(_ text: String) -> String {
            var out = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default:
                    if scalar.value < 0x20 {
                        let hex = String(scalar.value, radix: 16)
                        out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                    } else {
                        out.unicodeScalars.append(scalar)
                    }
                }
            }
            return out + "\""
        }
        let app = "{\"build\":\(string(manifest.appBuild)),\"version\":\(string(manifest.appVersion))}"
        let artifacts = "{\"copied\":\(manifest.artifactsCopied),\"count\":\(manifest.artifactCount),\"linked\":\(manifest.artifactsLinked),"
            + "\"listSHA256\":\(string(manifest.artifactListSHA256)),\"totalBytes\":\(manifest.artifactTotalBytes)}"
        let database = "{\"byteLength\":\(manifest.databaseByteLength),\"path\":\"catalog.sqlite\",\"sha256\":\(string(manifest.databaseSHA256))}"
        let excluded = "[" + BackupManifestParser.excluded.map(string).joined(separator: ",") + "]"
        let v = manifest.volume
        let volume = "{\"exclusiveRename\":\(v.exclusiveRename),\"format\":\(string(v.format)),\"fullFsync\":\(v.fullFsync),"
            + "\"hardLinks\":\(v.hardLinks),\"journaled\":\(v.journaled),\"lockedFileModes\":\(v.lockedFileModes)}"
        let members: [(String, String)] = [
            ("app", app),
            ("artifacts", artifacts),
            ("backupID", string(manifest.backupID)),
            ("createdAtUTC", string(manifest.createdAtUTC)),
            ("database", database),
            ("excluded", excluded),
            ("format", string(BackupManifestParser.format)),
            ("formatVersion", String(BackupManifestParser.supportedFormatVersion)),
            ("originalsIncluded", "false"),
            ("reason", string(manifest.reason)),
            ("sourceCatalogID", string(manifest.sourceCatalogID)),
            ("sourceCatalogName", string(manifest.sourceCatalogName)),
            ("sourceCommittedSequence", String(manifest.sourceCommittedSequence)),
            ("sourceMinReader", String(manifest.sourceMinReader)),
            ("sourceMinWriter", String(manifest.sourceMinWriter)),
            ("sourceSchemaVersion", String(manifest.sourceSchemaVersion)),
            ("volume", volume),
        ]
        let body = members.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",")
        return Array(("{" + body + "}").utf8)
    }
}
