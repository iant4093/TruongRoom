import Foundation

// S17b: app-wide lens rules and the index of imported lens profiles (S17 brief sections 8 and 9;
// ADR-054 item 4: rules and imported profiles are app-wide; ADR-031 item 2: "no lens data → this
// lens"). Both are stored outside the catalog, under `Application Support/TruongRoom/`, written
// durably (temporary file, fsync, atomic rename). A catalog never depends on them to render: each
// photo's recipe holds its own resolved terms.

/// How a rule recognizes a photo's lens.
public enum LensRuleLensMatch: Sendable, Hashable {
    /// The file records no lens name (a manual lens without electronic contacts).
    case noLensData
    /// The file's Exif `LensModel` equals this text (case-insensitive, white space collapsed).
    case exactModel(String)
}

/// A rule's match: the camera's Exif make and model (case-insensitive, white space collapsed) and
/// the lens condition.
public struct LensRuleMatch: Sendable, Hashable {
    public let cameraMake: String
    public let cameraModel: String
    public let lens: LensRuleLensMatch

    public init(cameraMake: String, cameraModel: String, lens: LensRuleLensMatch) throws(PhotoError) {
        for text in [cameraMake, cameraModel] {
            guard !LensRules.normalized(text).isEmpty, text.utf8.count <= LensValueLimits.maximumTextBytes else {
                throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule needs a camera make and model of at most 256 bytes")
            }
        }
        if case .exactModel(let model) = lens, LensRules.normalized(model).isEmpty || model.utf8.count > LensValueLimits.maximumTextBytes {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule's lens name is empty or longer than 256 bytes")
        }
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lens = lens
    }

    /// Whether a photo matches (never by focal length or Canon's numeric LensType; document 11).
    public func matches(_ shot: LensShotIdentity) -> Bool {
        guard let make = shot.cameraMake, let model = shot.cameraModel,
              LensRules.normalized(make) == LensRules.normalized(cameraMake), LensRules.normalized(model) == LensRules.normalized(cameraModel)
        else { return false }
        let lensName = LensRules.normalized(shot.lensModel ?? "")
        switch lens {
        case .noLensData: return lensName.isEmpty
        case .exactModel(let wanted): return !lensName.isEmpty && lensName == LensRules.normalized(wanted)
        }
    }
}

/// What a rule assigns: the profile (by its candidate key and source), the focal length and the
/// default aperture and focus distance (ADR-054 item 4: the Viltrox rule defaults to f/1.2).
public struct LensRuleAssignment: Sendable, Hashable {
    public let profileKey: String
    public let profileSource: LensProfileSourceID
    /// The Lensfun commit or the imported file's SHA-256 the rule was made with (informational: a
    /// rule applied later resolves the profile from the active source with this key).
    public let profileVersion: String
    public let focalMM: Double
    public let defaultFNumber: Double?
    public let defaultDistanceM: Double?

    public init(
        profileKey: String, profileSource: LensProfileSourceID, profileVersion: String, focalMM: Double, defaultFNumber: Double?,
        defaultDistanceM: Double? = nil
    ) throws(PhotoError) {
        guard !profileKey.isEmpty, profileKey.utf8.count <= LensValueLimits.maximumTextBytes, !profileVersion.isEmpty,
              profileVersion.utf8.count <= LensValueLimits.maximumTextBytes
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule names no profile")
        }
        guard focalMM.isFinite, LensValueLimits.focalRange.contains(focalMM) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule's focal length is outside \(LensValueLimits.focalRange)")
        }
        if let defaultFNumber, !(defaultFNumber.isFinite && LensValueLimits.fNumberRange.contains(defaultFNumber)) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule's aperture is outside \(LensValueLimits.fNumberRange)")
        }
        if let defaultDistanceM, !(defaultDistanceM.isFinite && LensValueLimits.distanceRange.contains(defaultDistanceM)) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule's focus distance is out of range")
        }
        self.profileKey = profileKey
        self.profileSource = profileSource
        self.profileVersion = profileVersion
        self.focalMM = focalMM
        self.defaultFNumber = defaultFNumber
        self.defaultDistanceM = defaultDistanceM
    }
}

/// One app-wide lens rule (S17 brief section 9 item 5).
public struct LensRule: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let match: LensRuleMatch
    public let assignment: LensRuleAssignment
    /// Enable Profile Corrections for photos the rule assigns.
    public let enable: Bool
    public let scales: LensComponentScales
    /// Increases with every edit of the rule. Editing a rule never rewrites existing photos;
    /// "Re-apply to N photos" is one Library batch.
    public let version: Int

    public init(
        id: String, name: String, match: LensRuleMatch, assignment: LensRuleAssignment, enable: Bool = true, scales: LensComponentScales = .defaults,
        version: Int = 1
    ) throws(PhotoError) {
        guard LensRuleID.isValid(id) else { throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule ID is not `rule-` and a token") }
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, name.utf8.count <= LensValueLimits.maximumTextBytes,
              !name.unicodeScalars.contains(where: { $0.value < 0x20 })
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule needs a name of at most 256 bytes")
        }
        guard (1...LensRules.maximumVersion).contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule version is out of range")
        }
        self.id = id
        self.name = name
        self.match = match
        self.assignment = assignment
        self.enable = enable
        self.scales = scales
        self.version = version
    }

    /// The same rule edited (its version increased).
    public func edited(name: String? = nil, assignment: LensRuleAssignment? = nil, enable: Bool? = nil, scales: LensComponentScales? = nil)
        throws(PhotoError) -> LensRule {
        try LensRule(
            id: id, name: name ?? self.name, match: match, assignment: assignment ?? self.assignment, enable: enable ?? self.enable,
            scales: scales ?? self.scales, version: min(version + 1, LensRules.maximumVersion)
        )
    }
}

/// The app-wide rule book (`LensRules.json`, format 1).
public struct LensRules: Sendable, Hashable {
    public static let formatVersion = 1
    public static let maximumRules = 200
    public static let maximumVersion = 1_000_000
    public static let maximumByteCount = 512 * 1024

    /// In the order the user sees them; the first matching rule wins.
    public let rules: [LensRule]

    public init(rules: [LensRule]) throws(PhotoError) {
        guard rules.count <= Self.maximumRules else {
            throw PhotoError(.invalidInput, safeDiagnostic: "at most \(Self.maximumRules) lens rules are allowed")
        }
        guard Set(rules.map(\.id)).count == rules.count else {
            throw PhotoError(.invalidInput, safeDiagnostic: "two lens rules have the same ID")
        }
        self.rules = rules
    }

    public static let empty = LensRules(uncheckedRules: [])

    private init(uncheckedRules: [LensRule]) {
        rules = uncheckedRules
    }

    /// The first rule that matches the photo (S17 brief section 3, order of selection: a rule first).
    public func rule(for shot: LensShotIdentity) -> LensRule? {
        rules.first { $0.match.matches(shot) }
    }

    public func rule(id: String) -> LensRule? { rules.first { $0.id == id } }

    /// Case-insensitive, white space collapsed and trimmed (the camera-identity rule of S17a).
    public static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// One imported Adobe LCP in the app-wide index (`LensProfiles/index.json`; S17 brief section 8).
/// No absolute path is ever recorded (document 25 privacy): only the file's own name.
public struct ImportedLensProfileEntry: Sendable, Hashable, Identifiable {
    /// SHA-256 of the file (lowercase hexadecimal); the stored copy is `imported/<sha256>.lcp`.
    public let sha256: String
    /// The lens name used for identity (`Lens`, else `LensPrettyName`).
    public let lensName: String
    /// The name shown (`LensPrettyName`, else `Lens`).
    public let displayName: String
    public let cameraMake: String
    public let cameraModel: String?
    public let subProfileCount: Int
    /// Seconds since 1970 (UTC), whole seconds.
    public let importedAt: Int64
    /// The imported file's own name (no folder).
    public let sourceFileName: String

    public var id: String { sha256 }

    public init(
        sha256: String, lensName: String, displayName: String, cameraMake: String, cameraModel: String?, subProfileCount: Int, importedAt: Int64,
        sourceFileName: String
    ) throws(PhotoError) {
        let bytes = Array(sha256.utf8)
        guard bytes.count == 64, bytes.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an imported lens profile's hash is not 64 lowercase hexadecimal digits")
        }
        for text in [lensName, displayName, cameraMake, cameraModel ?? "", sourceFileName] where text.utf8.count > LensValueLimits.maximumTextBytes {
            throw PhotoError(.invalidInput, safeDiagnostic: "an imported lens profile's text is longer than 256 bytes")
        }
        guard !sourceFileName.contains("/"), !sourceFileName.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an imported lens profile records a file name, never a path")
        }
        guard (1...500).contains(subProfileCount), importedAt >= 0 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an imported lens profile's count or date is out of range")
        }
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

/// The result sheet of one LCP import (S17 brief section 8: imported N, duplicates M, rejected K
/// with typed reasons; each file all or nothing).
public struct LensProfileImportReport: Sendable, Hashable {
    public enum Rejection: String, Sendable, Hashable, CaseIterable {
        case notLCP
        case tooLarge
        case malformed
        case noUsableModel
        case unreadable
        case symlink
        case tooDeep
        case tooManyFiles
        case storeFailed
        /// ADR-142: Find Adobe Lens Profiles on This Mac skips a profile made for rendered (JPEG/TIFF) files: this app
        /// never lens-corrects a rendered file (S17 brief section 7), so such a profile could never be used.
        case notForRaw
        /// ADR-142: the library already holds its maximum number of profiles (5,000).
        case profileLimit
        /// ADR-142: one import operation reads at most 1 GiB of profiles; later files are left for another run.
        case readBudget

        public var text: String {
            switch self {
            case .notLCP: "not an .lcp file"
            case .tooLarge: "larger than 8 MiB"
            case .malformed: "not a valid lens profile"
            case .noUsableModel: "no sub-profile this build can use"
            case .unreadable: "could not be read"
            case .symlink: "a symbolic link (not followed)"
            case .tooDeep: "more than 6 folders deep"
            case .tooManyFiles: "too many files and folders (the rest were not read)"
            case .storeFailed: "could not be stored"
            case .notForRaw: "made for JPEG or TIFF files (TruongRoom corrects lenses on RAW photos only)"
            case .profileLimit: "the library already holds 5,000 lens profiles"
            case .readBudget: "more than 1 GiB of profiles in one go (run it again for the rest)"
            }
        }
    }

    public struct Item: Sendable, Hashable {
        /// The file's own name (never a path).
        public let fileName: String
        public let outcome: Outcome

        public init(fileName: String, outcome: Outcome) {
            self.fileName = fileName
            self.outcome = outcome
        }
    }

    public enum Outcome: Sendable, Hashable {
        case imported(ImportedLensProfileEntry)
        case duplicate(sha256: String)
        case rejected(Rejection, detail: String)
    }

    public let items: [Item]

    public init(items: [Item]) {
        self.items = items
    }

    public var importedCount: Int { items.filter { if case .imported = $0.outcome { true } else { false } }.count }
    public var duplicateCount: Int { items.filter { if case .duplicate = $0.outcome { true } else { false } }.count }
    public var rejectedCount: Int { items.filter { if case .rejected = $0.outcome { true } else { false } }.count }

    /// ADR-142: the rejected items counted by reason, most frequent first (ties in declaration order). A large
    /// import (Adobe's set can exceed 3,000 files) is summarized by reason, never by thousands of lines.
    public var rejectionCounts: [(reason: Rejection, count: Int)] {
        var counts: [Rejection: Int] = [:]
        for item in items {
            if case .rejected(let reason, _) = item.outcome { counts[reason, default: 0] += 1 }
        }
        let ordered: [(reason: Rejection, count: Int)] = Rejection.allCases.compactMap { reason in
            counts[reason].map { (reason: reason, count: $0) }
        }
        // A stable sort by count (Rejection.allCases order breaks ties).
        return ordered.enumerated()
            .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .map { $0.element }
    }

    /// "Imported 2 lens profiles, 1 duplicate, 1 rejected."
    public var summary: String {
        func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        return "Imported \(plural(importedCount, "lens profile")), \(plural(duplicateCount, "duplicate")), \(rejectedCount) rejected."
    }
}
