import Foundation

// S17b: the canonical bytes of the two app-wide lens files (S17 brief sections 8 and 9), written
// through ``CanonicalJSON`` (sorted keys, no whitespace, unescaped slashes). Their strict readers
// are PhotoParsers' `LensRulesDocumentParser` and `ImportedLensIndexParser`; every file written
// here is accepted there (the parsers restate these types' bounds).

extension LensRules {
    /// `LensRules.json`, format 1:
    /// `{"formatVersion":1,"rules":[{"assignment":{…},"enable":B,"id":S,"match":{…},"name":S,"scales":{…},"version":N}]}`.
    public func encoded() throws(PhotoError) -> Data {
        let data = try CanonicalJSON.encode(LensRulesFileElement(rules: rules))
        guard data.count <= Self.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the lens rules are \(data.count) bytes; at most \(Self.maximumByteCount) are allowed")
        }
        return data
    }
}

/// The app-wide index of imported lens profiles (`LensProfiles/index.json`, format 1), in import
/// order. Never holds a path: each entry records only its file's own name.
public struct ImportedLensProfileIndex: Sendable, Hashable {
    public static let formatVersion = 1
    public static let maximumEntries = 5_000
    public static let maximumByteCount = 4 << 20

    public let entries: [ImportedLensProfileEntry]

    public init(entries: [ImportedLensProfileEntry]) throws(PhotoError) {
        guard entries.count <= Self.maximumEntries else {
            throw PhotoError(.invalidInput, safeDiagnostic: "at most \(Self.maximumEntries) imported lens profiles are allowed")
        }
        guard Set(entries.map(\.sha256)).count == entries.count else {
            throw PhotoError(.invalidInput, safeDiagnostic: "two imported lens profiles have the same hash")
        }
        self.entries = entries
    }

    public static let empty = ImportedLensProfileIndex(uncheckedEntries: [])

    private init(uncheckedEntries: [ImportedLensProfileEntry]) {
        entries = uncheckedEntries
    }

    public func entry(sha256: String) -> ImportedLensProfileEntry? { entries.first { $0.sha256 == sha256 } }

    /// `{"formatVersion":1,"profiles":[{"cameraMake":S,"cameraModel":S|null,"displayName":S,"importedAt":N,
    /// "lensName":S,"sha256":S,"sourceFileName":S,"subProfileCount":N}]}`.
    public func encoded() throws(PhotoError) -> Data {
        let data = try CanonicalJSON.encode(ImportedLensIndexFileElement(entries: entries))
        guard data.count <= Self.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the lens profile index is \(data.count) bytes; at most \(Self.maximumByteCount) are allowed")
        }
        return data
    }
}

// MARK: - Encoder elements (explicit keys; a nil optional is written as null, never omitted)

private struct LensRulesFileElement: Encodable {
    let rules: [LensRule]

    enum CodingKeys: String, CodingKey { case formatVersion, rules }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(LensRules.formatVersion, forKey: .formatVersion)
        try container.encode(rules.map(LensRuleElement.init), forKey: .rules)
    }
}

private struct LensRuleElement: Encodable {
    let rule: LensRule

    enum CodingKeys: String, CodingKey { case assignment, enable, id, match, name, scales, version }
    enum MatchKeys: String, CodingKey { case cameraMake, cameraModel, lens }
    enum LensKeys: String, CodingKey { case kind, model }
    enum AssignmentKeys: String, CodingKey { case defaultDistanceM, defaultFNumber, focalMM, profileKey, profileSource, profileVersion }
    enum ScaleKeys: String, CodingKey { case distortion, tca, vignetting }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var assignment = container.nestedContainer(keyedBy: AssignmentKeys.self, forKey: .assignment)
        try assignment.encode(rule.assignment.defaultDistanceM, forKey: .defaultDistanceM)
        try assignment.encode(rule.assignment.defaultFNumber, forKey: .defaultFNumber)
        try assignment.encode(rule.assignment.focalMM, forKey: .focalMM)
        try assignment.encode(rule.assignment.profileKey, forKey: .profileKey)
        try assignment.encode(rule.assignment.profileSource.rawValue, forKey: .profileSource)
        try assignment.encode(rule.assignment.profileVersion, forKey: .profileVersion)
        try container.encode(rule.enable, forKey: .enable)
        try container.encode(rule.id, forKey: .id)
        var match = container.nestedContainer(keyedBy: MatchKeys.self, forKey: .match)
        try match.encode(rule.match.cameraMake, forKey: .cameraMake)
        try match.encode(rule.match.cameraModel, forKey: .cameraModel)
        var lens = match.nestedContainer(keyedBy: LensKeys.self, forKey: .lens)
        switch rule.match.lens {
        case .noLensData:
            try lens.encode("noLensData", forKey: .kind)
        case .exactModel(let model):
            try lens.encode("exactModel", forKey: .kind)
            try lens.encode(model, forKey: .model)
        }
        try container.encode(rule.name, forKey: .name)
        var scales = container.nestedContainer(keyedBy: ScaleKeys.self, forKey: .scales)
        try scales.encode(rule.scales.distortion, forKey: .distortion)
        try scales.encode(rule.scales.tca, forKey: .tca)
        try scales.encode(rule.scales.vignetting, forKey: .vignetting)
        try container.encode(rule.version, forKey: .version)
    }
}

private struct ImportedLensIndexFileElement: Encodable {
    let entries: [ImportedLensProfileEntry]

    enum CodingKeys: String, CodingKey { case formatVersion, profiles }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ImportedLensProfileIndex.formatVersion, forKey: .formatVersion)
        try container.encode(entries.map(ImportedLensEntryElement.init), forKey: .profiles)
    }
}

private struct ImportedLensEntryElement: Encodable {
    let entry: ImportedLensProfileEntry

    enum CodingKeys: String, CodingKey {
        case cameraMake, cameraModel, displayName, importedAt, lensName, sha256, sourceFileName, subProfileCount
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entry.cameraMake, forKey: .cameraMake)
        try container.encode(entry.cameraModel, forKey: .cameraModel)
        try container.encode(entry.displayName, forKey: .displayName)
        try container.encode(entry.importedAt, forKey: .importedAt)
        try container.encode(entry.lensName, forKey: .lensName)
        try container.encode(entry.sha256, forKey: .sha256)
        try container.encode(entry.sourceFileName, forKey: .sourceFileName)
        try container.encode(entry.subProfileCount, forKey: .subProfileCount)
    }
}
