/// The camera-look manifest `Resources/ProfileManifests/camera-looks.json`, schema 1 (S18a; S18
/// brief section 3.2; document 25: "shipping coefficients need a profile manifest"). It lists
/// every look file this copy of the app has, with the SHA-256 of its bytes and its labels. A
/// test-launch look folder (ADR-083 item 2) carries a manifest of the same schema.
///
///     schemaVersion   1 (a larger integer: unsupported)
///     looks[]         ≤ 256 rows:
///       id, version             the look's identity (unique as a pair)
///       path                    the look file, relative to the manifest's look folder:
///                               `<id>/<version>.trlook.json` (plain components, no "..")
///       sha256                  64 lowercase hexadecimal digits: the SHA-256 of the file's bytes
///       displayName, style      as in the look file
///       applicability           {decoderVersions[], make, model, providerID, sourceKinds[]}
///       source                  "project-made" | "public-domain" | "user-made"
///       license                 1…64 bytes
///       qualification           {evidence: string | null, status: "qualified" | "unqualified"}
///       substitutes[]           ≤ 16 imported profile names this look may stand in for (S18c);
///                               empty for an experimental look
///
/// Strict JSON (no duplicate keys, finite numbers), at most 256 KiB, depth 6, 10,000 values; every
/// object has exactly its keys. A `qualified` row must name its evidence. The store compares each
/// row with its look file: a row whose file is missing, whose bytes hash to something else, or
/// whose labels disagree with the file makes **that look** unavailable; the others still load.
public struct CameraLookManifest: Sendable, Hashable {
    public struct Row: Sendable, Hashable {
        public let id: String
        public let version: Int
        public let path: String
        public let sha256: String
        public let displayName: String
        public let style: String
        public let make: String
        public let model: String
        public let providerID: String
        public let decoderVersions: [String]
        public let sourceKinds: [String]
        public let source: String
        public let license: String
        public let qualificationStatus: String
        public let evidence: String?
        public let substitutes: [String]

        /// The labels a manifest row and its look file must agree on; nil when they do.
        public func disagreement(with look: ParsedCameraLook) -> String? {
            if id != look.id || version != look.version { return "the manifest row names another look than its file" }
            if sha256 != look.sha256 { return "the look file's bytes do not match the manifest hash" }
            if displayName != look.displayName || style != look.style { return "the manifest's name or style differs from the look file" }
            if make != look.make || model != look.model || providerID != look.providerID || decoderVersions != look.decoderVersions
                || sourceKinds != look.sourceKinds { return "the manifest's applicability differs from the look file" }
            if source != look.source || license != look.license { return "the manifest's source or license differs from the look file" }
            if qualificationStatus != look.qualificationStatus || evidence != look.evidence {
                return "the manifest's qualification differs from the look file"
            }
            return nil
        }
    }

    public let schemaVersion: Int
    public let looks: [Row]

    public static let empty = CameraLookManifest(schemaVersion: CameraLookManifestParser.schemaVersion, looks: [])
}

public enum CameraLookManifestParser {
    public static let schemaVersion = 1
    public static let fileName = "camera-looks.json"
    public static let maximumLooks = 256
    public static let limits = StrictJSONLimits(maximumBytes: 256 * 1024, maximumDepth: 6, maximumValues: 10_000, maximumNumberLength: 32)

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> CameraLookManifest {
        guard case .object(let root) = try StrictJSON.parse(bytes, limits: limits) else {
            throw ParseFailure(.malformed, "look manifest: not a JSON object")
        }
        guard case .number(let versionNumber)? = root["schemaVersion"], let version = versionNumber.int64, version >= 1 else {
            throw ParseFailure(.malformed, "look manifest: schemaVersion is not a positive integer")
        }
        guard version == Int64(schemaVersion) else {
            throw ParseFailure(.unsupported, "look manifest: schema version \(version); this build reads \(schemaVersion)")
        }
        try requireKeys(root, ["looks", "schemaVersion"], "manifest")
        guard case .array(let elements)? = root["looks"] else { throw ParseFailure(.malformed, "look manifest: looks is not an array") }
        guard elements.count <= maximumLooks else { throw ParseFailure(.limitExceeded, "look manifest: more than \(maximumLooks) looks") }
        var rows: [CameraLookManifest.Row] = []
        var seen = Set<String>()
        var paths = Set<String>()
        for element in elements {
            let row = try self.row(element)
            guard seen.insert("\(row.id)@\(row.version)").inserted else { throw ParseFailure(.malformed, "look manifest: a look is listed twice") }
            guard paths.insert(row.path).inserted else { throw ParseFailure(.malformed, "look manifest: two looks name the same file") }
            rows.append(row)
        }
        return CameraLookManifest(schemaVersion: schemaVersion, looks: rows)
    }

    private static func row(_ value: StrictJSONValue) throws(ParseFailure) -> CameraLookManifest.Row {
        guard case .object(let entry) = value else { throw ParseFailure(.malformed, "look manifest: a look row is not an object") }
        try requireKeys(entry, [
            "applicability", "displayName", "id", "license", "path", "qualification", "sha256", "source", "style", "substitutes", "version",
        ], "look row")
        let id = try string(entry, "id", 64)
        guard CameraLookFileParser.isLookID(id) else { throw ParseFailure(.malformed, "look manifest: id is not a look id") }
        guard case .number(let number)? = entry["version"], let version = number.int64, version >= 1, version <= 65535 else {
            throw ParseFailure(.malformed, "look manifest: version is not an integer from 1 to 65535")
        }
        let path = try string(entry, "path", 256)
        guard isRelativePath(path) else { throw ParseFailure(.malformed, "look manifest: path is not a plain relative path") }
        let hash = try string(entry, "sha256", 64)
        guard CameraLookFileParser.isLowercaseSHA256(hash) else {
            throw ParseFailure(.malformed, "look manifest: sha256 is not 64 lowercase hexadecimal digits")
        }
        guard case .object(let applicability)? = entry["applicability"] else {
            throw ParseFailure(.malformed, "look manifest: applicability is not an object")
        }
        try requireKeys(applicability, ["decoderVersions", "make", "model", "providerID", "sourceKinds"], "applicability")
        let providerID = try string(applicability, "providerID", 64)
        guard CameraLookFileParser.isToken(providerID) else { throw ParseFailure(.malformed, "look manifest: providerID is not a token") }
        let source = try string(entry, "source", 32)
        guard CameraLookFileParser.sources.contains(source) else { throw ParseFailure(.malformed, "look manifest: unknown source") }
        guard case .object(let qualification)? = entry["qualification"] else {
            throw ParseFailure(.malformed, "look manifest: qualification is not an object")
        }
        try requireKeys(qualification, ["evidence", "status"], "qualification")
        let status = try string(qualification, "status", 32)
        guard CameraLookFileParser.statuses.contains(status) else { throw ParseFailure(.malformed, "look manifest: unknown qualification status") }
        let evidence: String?
        switch qualification["evidence"] {
        case .null?: evidence = nil
        case .string(let text)? where !text.isEmpty && text.utf8.count <= 256: evidence = text
        default: throw ParseFailure(.malformed, "look manifest: evidence is not a short string or null")
        }
        // "qualified" is a claim: it must point at its recorded evidence (document 16; hard rule 6).
        guard status != "qualified" || evidence != nil else {
            throw ParseFailure(.malformed, "look manifest: a qualified look without evidence")
        }
        return CameraLookManifest.Row(
            id: id, version: Int(version), path: path, sha256: hash, displayName: try text(entry, "displayName", 64),
            style: try text(entry, "style", 32), make: try text(applicability, "make", 256), model: try text(applicability, "model", 256),
            providerID: providerID, decoderVersions: try strings(applicability, "decoderVersions", 16, tokens: true),
            sourceKinds: try strings(applicability, "sourceKinds", 4, tokens: true), source: source,
            license: try text(entry, "license", 64), qualificationStatus: status, evidence: evidence,
            substitutes: try strings(entry, "substitutes", 16, tokens: false)
        )
    }

    // MARK: Helpers

    private static func requireKeys(_ object: StrictJSONObject, _ expected: Set<String>, _ context: String) throws(ParseFailure) {
        let keys = Set(object.keys)
        guard keys == expected else {
            throw ParseFailure(.malformed, "look manifest: \(context) has \(expected.subtracting(keys).count) missing and \(keys.subtracting(expected).count) unknown keys")
        }
    }

    private static func string(_ object: StrictJSONObject, _ key: String, _ maximumBytes: Int) throws(ParseFailure) -> String {
        guard case .string(let text)? = object[key], !text.isEmpty, text.utf8.count <= maximumBytes else {
            throw ParseFailure(.malformed, "look manifest: \(key) is not a string of 1 to \(maximumBytes) bytes")
        }
        return text
    }

    /// A display string: no control character, not blank.
    private static func text(_ object: StrictJSONObject, _ key: String, _ maximumBytes: Int) throws(ParseFailure) -> String {
        let value = try string(object, key, maximumBytes)
        guard value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }), !value.unicodeScalars.allSatisfy({ $0 == " " }) else {
            throw ParseFailure(.malformed, "look manifest: \(key) is blank or has a control character")
        }
        return value
    }

    private static func strings(_ object: StrictJSONObject, _ key: String, _ maximumCount: Int, tokens: Bool) throws(ParseFailure) -> [String] {
        guard case .array(let elements)? = object[key], elements.count <= maximumCount else {
            throw ParseFailure(.malformed, "look manifest: \(key) is not an array of at most \(maximumCount) entries")
        }
        var result: [String] = []
        for element in elements {
            guard case .string(let entry) = element, !entry.isEmpty, entry.utf8.count <= 64,
                  entry.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }), !tokens || CameraLookFileParser.isToken(entry),
                  !result.contains(entry)
            else { throw ParseFailure(.malformed, "look manifest: \(key) has an invalid or duplicate entry") }
            result.append(entry)
        }
        return result
    }

    /// 1…8 components of `[A-Za-z0-9._-]`, none of them "." or "..", joined by "/".
    static func isRelativePath(_ path: String) -> Bool {
        let components = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !components.isEmpty, components.count <= 8 else { return false }
        for component in components {
            guard !component.isEmpty, component.count <= 96 else { return false }
            let bytes = Array(component)
            if bytes == [UInt8(ascii: ".")] || bytes == [UInt8(ascii: "."), UInt8(ascii: ".")] { return false }
            guard bytes.allSatisfy({ byte in
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                    || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_")
                    || byte == UInt8(ascii: "-")
            }) else { return false }
        }
        return true
    }
}
