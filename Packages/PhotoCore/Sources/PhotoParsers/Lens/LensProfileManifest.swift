/// The lens-profile manifest `Resources/ProfileManifests/lens-profiles.json`, schema 1 (S17a
/// brief section 2; document 25: "shipping coefficients need a profile manifest").
///
/// It names every bundled lens-data source with its licence and the SHA-256 of each file, the
/// other-mount aliases the project has evidence for, the Q02 qualification rows (none exist:
/// the controlled captures are NOT RUN by user decision, ADR-054 item 5) and the open disputes.
///
///     schemaVersion      1 (a larger integer: unsupported)
///     unqualifiedLabel   the label shown for every component without a qualification row
///     sources[]          {id, kind: "lensfun" | "project-calibration", version, license,
///                         attribution, origin, directory, files[]: {path, sha256, bytes}}
///     aliases[]          {id, source, lensMaker, lensModel, cameraMount,
///                         kind: "otherMount-sameOptics" | "otherMount-unverifiedOptics",
///                         requiresConfirmation: true, evidence, caveats[]}
///     qualification[]    {source, lensMaker, lensModel, body, component, focalRange: [lo, hi],
///                         apertureRange: [lo, hi] | null, distanceRange: [lo, hi] | null,
///                         status: "qualified" | "unqualified" | "disputed", evidenceRow,
///                         residuals: {name: number}}
///     disputes[]         {id, source, lensMaker, lensModel, component, summary,
///                         measurements[]: {source, value}, resolution}
///
/// Strict JSON (no duplicate keys, finite numbers), at most 1 MiB; every object has exactly its
/// keys. An alias must require confirmation: an other-mount profile is never used by itself.
/// A "qualified" row must name its evidence row. Foundation-free; fuzzed with the other parsers.
public struct LensProfileManifest: Sendable, Hashable {
    public enum SourceKind: String, Sendable, Hashable, CaseIterable {
        case lensfun
        case projectCalibration = "project-calibration"
    }

    public struct File: Sendable, Hashable {
        /// A file name inside the source's directory (no path separators).
        public let path: String
        /// 64 lowercase hexadecimal digits.
        public let sha256: String
        public let bytes: Int
    }

    public struct Source: Sendable, Hashable {
        public let id: String
        public let kind: SourceKind
        public let version: String
        public let license: String
        /// Bundle-relative path of the attribution and licence text.
        public let attribution: String
        public let origin: String
        /// Bundle-relative directory holding `files`.
        public let directory: String
        public let files: [File]
    }

    public struct Alias: Sendable, Hashable {
        public let id: String
        public let source: String
        public let lensMaker: String
        public let lensModel: String
        public let cameraMount: String
        /// "otherMount-sameOptics" or "otherMount-unverifiedOptics".
        public let kind: String
        public let evidence: String
        public let caveats: [String]
    }

    public struct Qualification: Sendable, Hashable {
        public let source: String
        public let lensMaker: String
        public let lensModel: String
        public let body: String
        /// "distortion", "vignetting" or "chromaticAberration".
        public let component: String
        public let focalRange: ClosedRange<Double>
        public let apertureRange: ClosedRange<Double>?
        public let distanceRange: ClosedRange<Double>?
        /// "qualified", "unqualified" or "disputed".
        public let status: String
        public let evidenceRow: String
        public let residuals: [String: Double]
    }

    public struct Measurement: Sendable, Hashable {
        public let source: String
        public let value: String
    }

    public struct Dispute: Sendable, Hashable {
        public let id: String
        public let source: String
        public let lensMaker: String
        public let lensModel: String
        public let component: String
        public let summary: String
        public let measurements: [Measurement]
        public let resolution: String
    }

    public let schemaVersion: Int
    public let unqualifiedLabel: String
    public let sources: [Source]
    public let aliases: [Alias]
    public let qualification: [Qualification]
    public let disputes: [Dispute]

    public func source(_ id: String) -> Source? {
        sources.first { $0.id == id }
    }
}

public enum LensProfileManifestParser {
    public static let schemaVersion = 1
    public static let limits = StrictJSONLimits(maximumBytes: 1 << 20, maximumDepth: 8, maximumValues: 20_000, maximumNumberLength: 32)
    static let components: Set<String> = ["distortion", "vignetting", "chromaticAberration"]
    static let statuses: Set<String> = ["qualified", "unqualified", "disputed"]
    static let aliasKinds: Set<String> = ["otherMount-sameOptics", "otherMount-unverifiedOptics"]

    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> LensProfileManifest {
        let root = try object(try StrictJSON.parse(bytes, limits: limits), "manifest")
        // The version is read first, so a newer manifest is "unsupported", not "malformed".
        guard case .number(let versionNumber)? = root["schemaVersion"], let version = versionNumber.int64, version >= 1 else {
            throw ParseFailure(.malformed, "lens manifest: schemaVersion is not a positive integer")
        }
        guard version == Int64(schemaVersion) else {
            throw ParseFailure(.unsupported, "lens manifest: schema version \(version); this build reads \(schemaVersion)")
        }
        try requireKeys(root, ["schemaVersion", "unqualifiedLabel", "sources", "aliases", "qualification", "disputes"], "manifest")

        var sources: [LensProfileManifest.Source] = []
        for value in try array(root, "sources", 64, "manifest") {
            sources.append(try source(value))
        }
        guard Set(sources.map(\.id)).count == sources.count else { throw ParseFailure(.malformed, "lens manifest: duplicate source id") }
        let sourceIDs = Set(sources.map(\.id))

        var aliases: [LensProfileManifest.Alias] = []
        for value in try array(root, "aliases", 4096, "manifest") {
            let entry = try object(value, "alias")
            try requireKeys(entry, ["id", "source", "lensMaker", "lensModel", "cameraMount", "kind", "requiresConfirmation", "evidence", "caveats"], "alias")
            guard case .bool(true)? = entry["requiresConfirmation"] else {
                throw ParseFailure(.malformed, "lens manifest: an alias must require confirmation")
            }
            let kind = try string(entry, "kind", "alias")
            guard aliasKinds.contains(kind) else { throw ParseFailure(.malformed, "lens manifest: unknown alias kind") }
            var caveats: [String] = []
            for caveat in try array(entry, "caveats", 16, "alias") {
                guard case .string(let text) = caveat, !text.isEmpty, text.utf8.count <= 512 else {
                    throw ParseFailure(.malformed, "lens manifest: alias caveat is not a short string")
                }
                caveats.append(text)
            }
            let alias = LensProfileManifest.Alias(
                id: try string(entry, "id", "alias"), source: try string(entry, "source", "alias"),
                lensMaker: try string(entry, "lensMaker", "alias"), lensModel: try string(entry, "lensModel", "alias"),
                cameraMount: try string(entry, "cameraMount", "alias"), kind: kind, evidence: try string(entry, "evidence", "alias"),
                caveats: caveats
            )
            guard sourceIDs.contains(alias.source) else { throw ParseFailure(.malformed, "lens manifest: alias names an unknown source") }
            aliases.append(alias)
        }
        guard Set(aliases.map(\.id)).count == aliases.count else { throw ParseFailure(.malformed, "lens manifest: duplicate alias id") }

        var qualification: [LensProfileManifest.Qualification] = []
        for value in try array(root, "qualification", 4096, "manifest") {
            let row = try qualificationRow(value)
            guard sourceIDs.contains(row.source) else { throw ParseFailure(.malformed, "lens manifest: qualification names an unknown source") }
            qualification.append(row)
        }

        var disputes: [LensProfileManifest.Dispute] = []
        for value in try array(root, "disputes", 1024, "manifest") {
            let entry = try object(value, "dispute")
            try requireKeys(entry, ["id", "source", "lensMaker", "lensModel", "component", "summary", "measurements", "resolution"], "dispute")
            let component = try string(entry, "component", "dispute")
            guard components.contains(component) else { throw ParseFailure(.malformed, "lens manifest: unknown component") }
            var measurements: [LensProfileManifest.Measurement] = []
            for item in try array(entry, "measurements", 16, "dispute") {
                let measurement = try object(item, "measurement")
                try requireKeys(measurement, ["source", "value"], "measurement")
                measurements.append(.init(source: try string(measurement, "source", "measurement"), value: try string(measurement, "value", "measurement")))
            }
            let dispute = LensProfileManifest.Dispute(
                id: try string(entry, "id", "dispute"), source: try string(entry, "source", "dispute"),
                lensMaker: try string(entry, "lensMaker", "dispute"), lensModel: try string(entry, "lensModel", "dispute"),
                component: component, summary: try string(entry, "summary", "dispute"), measurements: measurements,
                resolution: try string(entry, "resolution", "dispute")
            )
            guard sourceIDs.contains(dispute.source) else { throw ParseFailure(.malformed, "lens manifest: dispute names an unknown source") }
            disputes.append(dispute)
        }
        guard Set(disputes.map(\.id)).count == disputes.count else { throw ParseFailure(.malformed, "lens manifest: duplicate dispute id") }

        return LensProfileManifest(
            schemaVersion: schemaVersion, unqualifiedLabel: try string(root, "unqualifiedLabel", "manifest"), sources: sources,
            aliases: aliases, qualification: qualification, disputes: disputes
        )
    }

    // MARK: Entries

    private static func source(_ value: StrictJSONValue) throws(ParseFailure) -> LensProfileManifest.Source {
        let entry = try object(value, "source")
        try requireKeys(entry, ["id", "kind", "version", "license", "attribution", "origin", "directory", "files"], "source")
        guard let kind = LensProfileManifest.SourceKind(rawValue: try string(entry, "kind", "source")) else {
            throw ParseFailure(.malformed, "lens manifest: unknown source kind")
        }
        var files: [LensProfileManifest.File] = []
        for item in try array(entry, "files", 256, "source") {
            let file = try object(item, "file")
            try requireKeys(file, ["path", "sha256", "bytes"], "file")
            let path = try string(file, "path", "file")
            guard isFileName(path) else { throw ParseFailure(.malformed, "lens manifest: a file path is not a plain file name") }
            let hash = try string(file, "sha256", "file")
            guard hash.utf8.count == 64, hash.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
                throw ParseFailure(.malformed, "lens manifest: sha256 is not 64 lowercase hexadecimal digits")
            }
            guard case .number(let number)? = file["bytes"], let bytes = number.int64, bytes >= 0, bytes <= 8 << 20 else {
                throw ParseFailure(.malformed, "lens manifest: file bytes is not an integer from 0 to 8 MiB")
            }
            files.append(.init(path: path, sha256: hash, bytes: Int(bytes)))
        }
        guard Set(files.map(\.path)).count == files.count else { throw ParseFailure(.malformed, "lens manifest: duplicate file path") }
        let directory = try string(entry, "directory", "source")
        let attribution = try string(entry, "attribution", "source")
        guard isRelativePath(directory), isRelativePath(attribution) else {
            throw ParseFailure(.malformed, "lens manifest: a bundle path is not a plain relative path")
        }
        return LensProfileManifest.Source(
            id: try string(entry, "id", "source"), kind: kind, version: try string(entry, "version", "source"),
            license: try string(entry, "license", "source"), attribution: attribution, origin: try string(entry, "origin", "source"),
            directory: directory, files: files
        )
    }

    private static func qualificationRow(_ value: StrictJSONValue) throws(ParseFailure) -> LensProfileManifest.Qualification {
        let entry = try object(value, "qualification")
        try requireKeys(entry, [
            "source", "lensMaker", "lensModel", "body", "component", "focalRange", "apertureRange", "distanceRange", "status",
            "evidenceRow", "residuals",
        ], "qualification")
        let component = try string(entry, "component", "qualification")
        guard components.contains(component) else { throw ParseFailure(.malformed, "lens manifest: unknown component") }
        let status = try string(entry, "status", "qualification")
        guard statuses.contains(status) else { throw ParseFailure(.malformed, "lens manifest: unknown qualification status") }
        guard case .string(let evidenceRow)? = entry["evidenceRow"], evidenceRow.utf8.count <= 256 else {
            throw ParseFailure(.malformed, "lens manifest: evidenceRow is not a short string")
        }
        // "qualified" is a claim: it must point at its recorded evidence (document 16).
        guard status != "qualified" || !evidenceRow.isEmpty else {
            throw ParseFailure(.malformed, "lens manifest: a qualified row without an evidence row")
        }
        guard let focalRange = try range(entry, "focalRange") else {
            throw ParseFailure(.malformed, "lens manifest: focalRange is required")
        }
        guard case .object(let residualObject)? = entry["residuals"], residualObject.members.count <= 16 else {
            throw ParseFailure(.malformed, "lens manifest: residuals is not a small object")
        }
        var residuals: [String: Double] = [:]
        for member in residualObject.members {
            guard case .number(let number) = member.value, member.key.utf8.count <= 64 else {
                throw ParseFailure(.malformed, "lens manifest: a residual is not a number")
            }
            residuals[member.key] = number.value
        }
        return LensProfileManifest.Qualification(
            source: try string(entry, "source", "qualification"), lensMaker: try string(entry, "lensMaker", "qualification"),
            lensModel: try string(entry, "lensModel", "qualification"), body: try string(entry, "body", "qualification"),
            component: component, focalRange: focalRange, apertureRange: try range(entry, "apertureRange"),
            distanceRange: try range(entry, "distanceRange"), status: status, evidenceRow: evidenceRow, residuals: residuals
        )
    }

    // MARK: JSON helpers

    private static func object(_ value: StrictJSONValue, _ context: String) throws(ParseFailure) -> StrictJSONObject {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "lens manifest: \(context) is not an object") }
        return object
    }

    private static func requireKeys(_ object: StrictJSONObject, _ keys: Set<String>, _ context: String) throws(ParseFailure) {
        guard Set(object.keys) == keys else { throw ParseFailure(.malformed, "lens manifest: \(context) does not have exactly its keys") }
    }

    private static func string(_ object: StrictJSONObject, _ key: String, _ context: String) throws(ParseFailure) -> String {
        guard case .string(let text)? = object[key], !text.isEmpty, text.utf8.count <= 1024,
              !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { throw ParseFailure(.malformed, "lens manifest: \(context).\(key) is not a non-empty short string") }
        return text
    }

    private static func array(_ object: StrictJSONObject, _ key: String, _ maximum: Int, _ context: String) throws(ParseFailure) -> [StrictJSONValue] {
        guard case .array(let values)? = object[key] else { throw ParseFailure(.malformed, "lens manifest: \(context).\(key) is not an array") }
        guard values.count <= maximum else { throw ParseFailure(.limitExceeded, "lens manifest: \(context).\(key) has more than \(maximum) entries") }
        return values
    }

    /// `[low, high]` with finite low ≤ high, or null.
    private static func range(_ object: StrictJSONObject, _ key: String) throws(ParseFailure) -> ClosedRange<Double>? {
        switch object[key] {
        case .null?:
            return nil
        case .array(let values)?:
            guard values.count == 2, case .number(let low) = values[0], case .number(let high) = values[1], low.value <= high.value else {
                throw ParseFailure(.malformed, "lens manifest: \(key) is not [low, high]")
            }
            return low.value...high.value
        default:
            throw ParseFailure(.malformed, "lens manifest: \(key) is not [low, high] or null")
        }
    }

    /// Letters, digits, ".", "_" and "-" only; not hidden; no ".."; at most 128 bytes.
    static func isFileName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 128, bytes[0] != 0x2E, !text.contains("..") else { return false }
        return bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D }
    }

    /// One or more file names joined by "/": no "..", no leading "/".
    static func isRelativePath(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.count <= 8 && parts.allSatisfy { isFileName(String($0)) }
    }
}
