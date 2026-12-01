/// The strict reader of the imported lens-profile index
/// `Application Support/TruongRoom/LensProfiles/index.json`, format 1 (S17b; S17 brief section 8).
/// The file is written by PhotoDomain's `ImportedLensProfileIndex.encoded()` (sorted keys, no
/// whitespace) and read whenever the imported profiles are listed, so it is parsed like every
/// other on-disk input (document 26 GAP-26): bounded, typed failures, never a partial result,
/// seeded mutation tests on macOS and the Linux libFuzzer target `FuzzLensIndex`.
///
/// One JSON object with **exactly** these keys (each entry likewise):
///
///     formatVersion  1 (another positive integer: unsupported)
///     profiles       array (≤ 5,000) of entries:
///         sha256           64 lowercase hex digits, unique: the stored copy is imported/<sha256>.lcp
///         lensName         ≤ 256 UTF-8 bytes (the identity name: LCP Lens, else LensPrettyName)
///         displayName      ≤ 256 bytes (LensPrettyName, else Lens)
///         cameraMake       ≤ 256 bytes
///         cameraModel      null, or ≤ 256 bytes
///         subProfileCount  integer 1…500
///         importedAt       integer ≥ 0 (seconds since 1970, UTC)
///         sourceFileName   1…256 bytes without "/" (the imported file's own name; never a path)
///
/// The bounds are PhotoDomain `ImportedLensProfileEntry`'s, restated because PhotoParsers depends
/// on no project module. Strict JSON; at most 4 MiB, depth 6, 50,000 values. Foundation-free.
public struct ParsedImportedLensEntry: Sendable, Hashable {
    public var sha256: String
    public var lensName: String
    public var displayName: String
    public var cameraMake: String
    public var cameraModel: String?
    public var subProfileCount: Int
    public var importedAt: Int64
    public var sourceFileName: String

    public init(
        sha256: String, lensName: String, displayName: String, cameraMake: String, cameraModel: String?, subProfileCount: Int, importedAt: Int64,
        sourceFileName: String
    ) {
        self.sha256 = sha256
        self.lensName = lensName
        self.displayName = displayName
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.subProfileCount = subProfileCount
        self.importedAt = importedAt
        self.sourceFileName = sourceFileName
    }
}

public struct ParsedImportedLensIndex: Sendable, Hashable {
    public var profiles: [ParsedImportedLensEntry]

    public init(profiles: [ParsedImportedLensEntry]) {
        self.profiles = profiles
    }
}

public enum ImportedLensIndexParser {
    public static let supportedFormatVersion: Int64 = 1
    public static let maximumBytes = 4 << 20
    public static let maximumEntries = 5_000
    public static let maximumSubProfiles: Int64 = 500
    public static let maximumTextBytes = 256
    public static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 6, maximumValues: 50_000, maximumNumberLength: 24)

    static let topLevelKeys: Set<String> = ["formatVersion", "profiles"]
    static let entryKeys: Set<String> = [
        "cameraMake", "cameraModel", "displayName", "importedAt", "lensName", "sha256", "sourceFileName", "subProfileCount",
    ]

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedImportedLensIndex {
        guard bytes.count <= maximumBytes else {
            throw ParseFailure(.limitExceeded, "the lens profile index is \(bytes.count) bytes; at most \(maximumBytes) allowed")
        }
        guard case .object(let root) = try StrictJSON.parse(bytes, limits: limits) else {
            throw ParseFailure(.malformed, "the lens profile index must be a JSON object")
        }
        try RecipeDecoder.requireKeys(root, topLevelKeys, context: "lens profile index")
        let formatVersion = try RecipeDecoder.positiveInteger(root["formatVersion"], context: "formatVersion")
        guard formatVersion == supportedFormatVersion else {
            throw ParseFailure(.unsupported, "lens profile index format \(formatVersion) is not supported (this build reads 1)")
        }
        guard case .array(let elements) = root["profiles"] else { throw ParseFailure(.malformed, "profiles must be an array") }
        guard elements.count <= maximumEntries else { throw ParseFailure(.limitExceeded, "more than \(maximumEntries) imported lens profiles") }
        var entries: [ParsedImportedLensEntry] = []
        entries.reserveCapacity(elements.count)
        var hashes = Set<String>()
        for element in elements {
            let parsed = try entry(element)
            guard hashes.insert(parsed.sha256).inserted else { throw ParseFailure(.integrity, "two index entries name the same file hash") }
            entries.append(parsed)
        }
        return ParsedImportedLensIndex(profiles: entries)
    }

    private static func entry(_ value: StrictJSONValue) throws(ParseFailure) -> ParsedImportedLensEntry {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "an index entry must be an object") }
        try RecipeDecoder.requireKeys(object, entryKeys, context: "index entry")
        guard case .string(let sha256) = object["sha256"], PresetLibraryManifestParser.isLowercaseHex64(sha256) else {
            throw ParseFailure(.malformed, "sha256 must be 64 lowercase hex digits")
        }
        let lensName = try text(object["lensName"], "lensName")
        let displayName = try text(object["displayName"], "displayName")
        let make = try text(object["cameraMake"], "cameraMake")
        var model: String?
        if case .null? = object["cameraModel"] {
            model = nil
        } else {
            model = try text(object["cameraModel"], "cameraModel")
        }
        let count = try integer(object["subProfileCount"], "subProfileCount", 1...maximumSubProfiles)
        let importedAt = try integer(object["importedAt"], "importedAt", 0...Int64.max)
        let fileName = try text(object["sourceFileName"], "sourceFileName")
        guard !fileName.isEmpty, !fileName.utf8.contains(UInt8(ascii: "/")) else {
            throw ParseFailure(.malformed, "sourceFileName must be a file name, never a path")
        }
        return ParsedImportedLensEntry(
            sha256: sha256, lensName: lensName, displayName: displayName, cameraMake: make, cameraModel: model, subProfileCount: Int(count),
            importedAt: importedAt, sourceFileName: fileName
        )
    }

    private static func text(_ value: StrictJSONValue?, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text) = value, text.utf8.count <= maximumTextBytes else {
            throw ParseFailure(.malformed, "\(context) must be a string of at most 256 bytes")
        }
        return text
    }

    private static func integer(_ value: StrictJSONValue?, _ context: String, _ range: ClosedRange<Int64>) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard range.contains(integer) else { throw ParseFailure(.malformed, "\(context) is out of range") }
        return integer
    }
}
