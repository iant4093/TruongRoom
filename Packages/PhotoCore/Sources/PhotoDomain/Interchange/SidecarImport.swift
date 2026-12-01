import Foundation

// XMP sidecars read at import (S22b; S22 brief section 9; WF-21 docs/15:79; ADR-049.3, ADR-054.1,
// ADR-073). The values here are pure: pairing rules, label sets, the per-photo report, the one
// summary per import and the one CSV per import. Nothing claims that a sidecar's settings look as
// they did in Lightroom (ADR-049.5): the wording is "settings mapped".

/// What happened to one photo's sidecar.
public enum SidecarOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    /// Every develop setting this build reads was applied as the import baseline.
    case fully
    /// Applied, with a profile or look substituted (ADR-049.4).
    case fullyWithSubstitutions
    /// Applied; some settings are deferred, unsupported or unknown (listed, never dropped
    /// silently). Unlike a preset there is no "Apply supported only" choice: nothing the user made
    /// in TruongRoom is overwritten (lab sidecar spec section 4).
    case partial
    /// The develop settings were not applied (the reason says why); the photo has the neutral
    /// baseline. The metadata rows still apply when the file is this photo's own sidecar.
    case notApplied
    /// The sidecar holds no Camera Raw settings: only its metadata rows apply.
    case metadataOnly
    /// The file could not be read or parsed (the typed error says why); the photo imports with
    /// the neutral baseline (S22 brief section 9 item 7).
    case unreadable

    /// True when the sidecar's develop settings are the variant's import baseline.
    public var appliesDevelopSettings: Bool {
        self == .fully || self == .fullyWithSubstitutions || self == .partial
    }

    /// Summary-sheet wording.
    public var title: String {
        switch self {
        case .fully: "Settings applied"
        case .fullyWithSubstitutions: "Settings applied with substitutions"
        case .partial: "Settings partly applied"
        case .notApplied: "Settings not applied"
        case .metadataOnly: "Metadata only"
        case .unreadable: "Sidecar unreadable"
        }
    }
}

/// Why a sidecar's develop settings were not applied (`sidecar_reads.reason`).
public enum SidecarNotAppliedReason: String, Sendable, Hashable, Codable, CaseIterable {
    /// `crs:PresetType` is present: a preset file that shares the photo's name.
    case presetFile
    /// `crs:AlreadyApplied=True`: metadata of an already rendered file.
    case alreadyApplied
    /// `crs:RawFileName` names another file.
    case namesAnotherFile
    /// PV2003/PV2010 (before 6.7) use other field names (ADR-054.1).
    case processVersionUnsupported
    /// A develop value is invalid (malformed, out of range, conflicting); never guessed.
    case invalidSettings
    /// `<name>.<ext>.xmp` (another application's naming) was found and not read.
    case otherApplicationSidecar
    /// Two or more RAWs of the folder share the stem: the sidecar is not guessed.
    case ambiguousPair
    /// Two sidecar spellings match the photo (a case-sensitive volume): not guessed.
    case ambiguousSidecar
    /// This build could not build the baseline (no recipe codec, an encoding refusal).
    case notAvailable

    public var text: String {
        switch self {
        case .presetFile: "a preset file next to the photo, not applied (import it as a preset)"
        case .alreadyApplied: "describes an already rendered file, not applied"
        case .namesAnotherFile: "the sidecar names another file, not applied"
        case .processVersionUnsupported: "process version before 2012 (PV2003/PV2010) is not supported; metadata was read"
        case .invalidSettings: "an invalid develop value; settings not applied, metadata was read"
        case .otherApplicationSidecar: "another application's sidecar (name.ext.xmp) ignored"
        case .ambiguousPair: "two or more RAW files share this name; the sidecar is not guessed"
        case .ambiguousSidecar: "two sidecar spellings match this photo; neither is guessed"
        case .notAvailable: "this build could not apply the settings; the neutral baseline is used"
        }
    }

    /// True when the file was this photo's own sidecar, so its metadata rows still apply.
    public var keepsMetadata: Bool {
        self == .processVersionUnsupported || self == .invalidSettings || self == .notAvailable
    }
}

/// Lightroom's three built-in color-label sets (S05a brief section 2.3, C5a-13; recalled and
/// **unverified** against the installed Lightroom). `xmp:Label` stores the label *text*, so a
/// sidecar's text is matched against all three; text matching none is reported, never guessed.
public enum XMPLabelSets {
    public struct LabelSet: Sendable, Hashable {
        public let name: String
        public let labels: [(ColorLabel, String)]

        public static func == (lhs: LabelSet, rhs: LabelSet) -> Bool { lhs.name == rhs.name }
        public func hash(into hasher: inout Hasher) { hasher.combine(name) }
    }

    public static let lightroomDefault = LabelSet(
        name: "Lightroom Default", labels: [(.red, "Red"), (.yellow, "Yellow"), (.green, "Green"), (.blue, "Blue"), (.purple, "Purple")]
    )
    public static let bridgeDefault = LabelSet(
        name: "Bridge Default", labels: [(.red, "Select"), (.yellow, "Second"), (.green, "Approved"), (.blue, "Review"), (.purple, "To Do")]
    )
    public static let reviewStatus = LabelSet(
        name: "Review Status",
        labels: [(.red, "To Delete"), (.yellow, "Color Correction Needed"), (.green, "Good to Use"), (.blue, "Retouching Needed"), (.purple, "To Print")]
    )
    public static let all = [lightroomDefault, bridgeDefault, reviewStatus]

    /// The slot of a label text: NFC and case-insensitive equality with a name of one of the
    /// three sets (no two names of the sets are equal under that rule), or nil.
    public static func slot(for text: String) -> (label: ColorLabel, set: String)? {
        let key = ImportPaths.destinationKey(text)
        for set in all {
            for (label, name) in set.labels where ImportPaths.destinationKey(name) == key {
                return (label, set.name)
            }
        }
        return nil
    }
}

/// Pairing of a RAW with its sidecar (S22 brief section 9 item 1; lab sidecar spec section 2):
/// `<dir>/<stem>.xmp` in the **same folder** only (never a parent walk, the S03 incident), the
/// extension case-insensitive, the stem NFC-equal and case-insensitive only on a case-insensitive
/// volume. `<stem>.<ext>.xmp` is another application's naming and is never read.
public enum SidecarPairing {
    public static func isXMP(fileName: String) -> Bool {
        (fileName as NSString).pathExtension.lowercased() == "xmp"
    }

    /// True when `sidecar` is `raw`'s sidecar: same folder, `.xmp` extension, equal stem.
    public static func matches(raw: String, sidecar: String, caseSensitiveVolume: Bool) -> Bool {
        let rawPath = raw as NSString
        let sidecarPath = sidecar as NSString
        guard isXMP(fileName: sidecarPath.lastPathComponent) else { return false }
        let rawStem = (rawPath.lastPathComponent as NSString).deletingPathExtension
        let sidecarStem = (sidecarPath.lastPathComponent as NSString).deletingPathExtension
        guard !rawStem.isEmpty, rawStem != rawPath.lastPathComponent else { return false }
        return same(rawPath.deletingLastPathComponent, sidecarPath.deletingLastPathComponent, caseSensitive: caseSensitiveVolume)
            && same(rawStem, sidecarStem, caseSensitive: caseSensitiveVolume)
    }

    /// True when `sidecar` is `<raw file name>.xmp` in the same folder (another application's naming).
    public static func isOtherApplicationSidecar(raw: String, sidecar: String, caseSensitiveVolume: Bool) -> Bool {
        let sidecarPath = sidecar as NSString
        guard isXMP(fileName: sidecarPath.lastPathComponent) else { return false }
        let rawPath = raw as NSString
        let inner = (sidecarPath.lastPathComponent as NSString).deletingPathExtension
        return same(rawPath.deletingLastPathComponent, sidecarPath.deletingLastPathComponent, caseSensitive: caseSensitiveVolume)
            && same(rawPath.lastPathComponent, inner, caseSensitive: caseSensitiveVolume)
    }

    /// The pair key under which another application's `<raw file name>.xmp` is discovered (S19d's
    /// key of folder + stem, where the stem is the RAW's whole file name).
    public static func otherApplicationPairKey(rawRelativePath: String) -> String? {
        ImportPairing.pairKey(relativePath: rawRelativePath + ".xmp")
    }

    private static func same(_ a: String, _ b: String, caseSensitive: Bool) -> Bool {
        if caseSensitive {
            return Array(a.precomposedStringWithCanonicalMapping.unicodeScalars) == Array(b.precomposedStringWithCanonicalMapping.unicodeScalars)
        }
        return ImportPaths.destinationKey(a) == ImportPaths.destinationKey(b)
    }
}

/// One photo's sidecar report (`sidecar_reads` row plus its `detail` JSON). Lists are bounded
/// (``maximumListEntries``) and hold field names and fixed phrases only, never input text except
/// the label as read (bounded) and the sidecar's file name.
public struct SidecarReadReport: Sendable, Hashable, Codable {
    public static let maximumListEntries = 64
    public static let maximumNotes = 16

    public var sidecarFileName: String
    public var sidecarSHA256: SHA256Digest?
    public var sidecarSize: Int64?
    /// `crs:ProcessVersion` as written (at most 16 characters), when present.
    public var processVersion: String?
    public var outcome: SidecarOutcome
    /// A ``SidecarNotAppliedReason`` raw value (notApplied), or nil.
    public var reason: String?
    /// The typed error of an unreadable sidecar (`parse.malformed`, `file.tooLarge`, …), or nil.
    public var error: String?
    public var applied: [String] = []
    public var substituted: [String] = []
    public var deferred: [String] = []
    public var unsupported: [String] = []
    public var unknown: [String] = []
    /// Fields absent from the state document whose Lightroom default is not known to equal ours
    /// ("default assumed (unverified)", ADR-049.5).
    public var defaultAssumed: [String] = []
    public var unverifiedMapping: [String] = []
    /// Local and AI corrections kept, never applied ("N local adjustments need Beta 2/3").
    public var localCorrections: Int = 0
    /// The sidecar states a lens-correction setting (ADR-073: such a photo gets no lens defaults).
    public var lensSettings: Bool = false
    /// `xmp:Rating` as read (−1…5), when valid.
    public var rating: Int?
    /// `xmp:Label` as read, when valid.
    public var label: String?
    /// The slot the label maps to, when it matched one of the three label sets.
    public var labelSlot: ColorLabel?
    /// Keyword entries read (flat or hierarchical) and applied to the baseline descriptive set.
    public var keywordCount: Int = 0
    public var notes: [String] = []
    /// The field table and map the report was computed with.
    public var tableVersion: String

    public init(sidecarFileName: String, outcome: SidecarOutcome, tableVersion: String) {
        self.sidecarFileName = sidecarFileName
        self.outcome = outcome
        self.tableVersion = tableVersion
    }

    public mutating func note(_ text: String) {
        if notes.count < Self.maximumNotes, !notes.contains(text) { notes.append(text) }
    }

    /// Batch B1-H: applied names that later rules read (the import-defaults field precedence, the
    /// pinned-baseline rule): kept in the bounded list whatever its length.
    public static let alwaysListedApplied: Set<String> = ["LensProfileEnable", "AutoLateralCA", "LuminanceSmoothing"]

    /// The one entry that stands for the names a bounded list left out ("+12 more"). It is not a field name.
    public static func overflowEntry(_ count: Int) -> String { "+\(count) more" }

    public static func isOverflowEntry(_ entry: String) -> Bool {
        entry.hasPrefix("+") && entry.hasSuffix(" more") && Int(entry.dropFirst().dropLast(5)) != nil
    }

    /// Bounds every list (the overflow becomes one "+N more" entry).
    public mutating func bound() {
        func cut(_ list: [String], keeping kept: Set<String> = []) -> [String] {
            guard list.count > Self.maximumListEntries else { return list }
            // Batch B1-H: the names other rules read from the applied list are never cut away.
            let first = list.filter { kept.contains($0) }
            let rest = list.filter { !kept.contains($0) }
            let room = max(Self.maximumListEntries - 1 - first.count, 0)
            return first + Array(rest.prefix(room)) + [Self.overflowEntry(list.count - first.count - min(room, rest.count))]
        }
        applied = cut(applied, keeping: Self.alwaysListedApplied)
        substituted = cut(substituted)
        deferred = cut(deferred)
        unsupported = cut(unsupported)
        unknown = cut(unknown)
        defaultAssumed = cut(defaultAssumed)
        unverifiedMapping = cut(unverifiedMapping)
    }
}

/// The counts one CSV row and the summary need (the lists themselves stay in `detail`).
public struct SidecarCounts: Sendable, Hashable, Codable {
    public var applied: Int
    public var substituted: Int
    public var deferred: Int
    public var unsupported: Int
    public var unknown: Int
    public var defaultAssumed: Int
    public var unverifiedMapping: Int

    public init(applied: Int = 0, substituted: Int = 0, deferred: Int = 0, unsupported: Int = 0, unknown: Int = 0, defaultAssumed: Int = 0,
                unverifiedMapping: Int = 0) {
        self.applied = applied
        self.substituted = substituted
        self.deferred = deferred
        self.unsupported = unsupported
        self.unknown = unknown
        self.defaultAssumed = defaultAssumed
        self.unverifiedMapping = unverifiedMapping
    }

    /// Counts of a report computed before its lists are bounded.
    public init(_ report: SidecarReadReport) {
        self.init(applied: report.applied.count, substituted: report.substituted.count, deferred: report.deferred.count,
                  unsupported: report.unsupported.count, unknown: report.unknown.count, defaultAssumed: report.defaultAssumed.count,
                  unverifiedMapping: report.unverifiedMapping.count)
    }
}

/// What the sidecar sets on the import-baseline revision besides the recipe (S05a columns and
/// S19c's descriptive set). Nil fields leave the import defaults.
public struct SidecarMetadataDecision: Sendable, Hashable {
    public var metadata: PhotoMetadata?
    /// Flat keyword names (`dc:subject`), when the sidecar has no hierarchical keywords.
    public var keywordNames: [String]?
    /// Keyword paths (`lr:hierarchicalSubject`), root first; preferred over the flat names.
    public var keywordPaths: [[String]]?

    public init(metadata: PhotoMetadata? = nil, keywordNames: [String]? = nil, keywordPaths: [[String]]? = nil) {
        self.metadata = metadata
        self.keywordNames = keywordNames
        self.keywordPaths = keywordPaths
    }

    /// Batch B1-H (orchestrator decision 9): the sidecar's title, caption, creator and copyright in
    /// their stored form. They go into the import baseline's descriptive set with the keywords,
    /// where they are explicit values: they win over what the file itself embeds ("sidecar beats
    /// embedded"), and the import dialog's metadata step, a later step, wins over them for every
    /// field it states.
    public var descriptive: [DescriptiveField: String] = [:]

    public static let none = SidecarMetadataDecision()
    public var isEmpty: Bool { metadata == nil && keywordNames == nil && keywordPaths == nil && descriptive.isEmpty }
}

/// One CSV row (S22 brief section 9 item 8): the photo's file name, its variant and the sidecar's
/// report. File names only, never paths.
public struct SidecarReportRow: Sendable, Hashable {
    public let fileName: String
    public let variantID: VariantID
    public let outcome: SidecarOutcome
    public let reason: String?
    public let error: String?
    public let sidecarFileName: String
    public let sidecarSHA256: SHA256Digest?
    public let processVersion: String?
    public let counts: SidecarCounts
    public let rating: Int?
    public let label: String?
    /// Fields assumed at a default and fields with an unverified mapping (for the summary's
    /// per-field aggregates).
    public let defaultAssumedFields: [String]
    public let unverifiedMappingFields: [String]
    public let localCorrections: Int
    public let lensSettings: Bool
    /// A Copy import whose copied sidecar (or an Add import whose sidecar on attach) differs from
    /// the bytes read (S22 brief section 9 item 2).
    public let copyDiffers: Bool

    public init(
        fileName: String, variantID: VariantID, outcome: SidecarOutcome, reason: String?, error: String?, sidecarFileName: String,
        sidecarSHA256: SHA256Digest?, processVersion: String?, counts: SidecarCounts, rating: Int?, label: String?,
        defaultAssumedFields: [String] = [], unverifiedMappingFields: [String] = [], localCorrections: Int = 0, lensSettings: Bool = false,
        copyDiffers: Bool = false
    ) {
        self.fileName = fileName
        self.variantID = variantID
        self.outcome = outcome
        self.reason = reason
        self.error = error
        self.sidecarFileName = sidecarFileName
        self.sidecarSHA256 = sidecarSHA256
        self.processVersion = processVersion
        self.counts = counts
        self.rating = rating
        self.label = label
        self.defaultAssumedFields = defaultAssumedFields
        self.unverifiedMappingFields = unverifiedMappingFields
        self.localCorrections = localCorrections
        self.lensSettings = lensSettings
        self.copyDiffers = copyDiffers
    }

    /// The CSV `error` column: the typed error, else the not-applied reason, else a copy mismatch.
    public var errorColumn: String {
        var parts: [String] = []
        if let error { parts.append(error) }
        if let reason { parts.append(reason) }
        if copyDiffers { parts.append(SidecarImportSummary.copyDiffersToken) }
        return parts.joined(separator: "; ")
    }
}

/// The one summary of an import's sidecars (ADR-049.3): counts by outcome and reason, and the
/// default-assumed and unverified-mapping fields aggregated per field (never per photo in the UI).
public struct SidecarImportSummary: Sendable, Hashable {
    public static let copyDiffersToken = "copiedSidecarDiffers"

    public var sidecarsFound = 0
    public var byOutcome: [SidecarOutcome: Int] = [:]
    public var notAppliedByReason: [String: Int] = [:]
    public var defaultAssumedByField: [String: Int] = [:]
    public var unverifiedMappingByField: [String: Int] = [:]
    public var localCorrections = 0
    public var photosWithLensSettings = 0
    public var copyMismatches = 0

    public init() {}

    public mutating func add(_ row: SidecarReportRow) {
        sidecarsFound += 1
        byOutcome[row.outcome, default: 0] += 1
        if row.outcome == .notApplied || row.outcome == .unreadable {
            notAppliedByReason[row.reason ?? row.error ?? row.outcome.rawValue, default: 0] += 1
        }
        // Batch B1-H: a bounded list's "+N more" entry is not a field name and is not counted as one.
        for field in row.defaultAssumedFields where !SidecarReadReport.isOverflowEntry(field) { defaultAssumedByField[field, default: 0] += 1 }
        for field in row.unverifiedMappingFields where !SidecarReadReport.isOverflowEntry(field) { unverifiedMappingByField[field, default: 0] += 1 }
        localCorrections += row.localCorrections
        if row.lensSettings { photosWithLensSettings += 1 }
        if row.copyDiffers { copyMismatches += 1 }
    }

    public func count(_ outcome: SidecarOutcome) -> Int { byOutcome[outcome] ?? 0 }

    /// The summary sheet's lines (stable order; unit-tested).
    public var lines: [String] {
        guard sidecarsFound > 0 else { return ["No sidecar (.xmp) files were found next to the imported photos."] }
        var result = ["\(sidecarsFound) sidecar\(sidecarsFound == 1 ? "" : "s") found next to the imported photos."]
        for outcome in SidecarOutcome.allCases where count(outcome) > 0 {
            result.append("\(outcome.title): \(count(outcome))")
        }
        for (reason, number) in notAppliedByReason.sorted(by: { $0.key < $1.key }) {
            let text = SidecarNotAppliedReason(rawValue: reason)?.text ?? reason
            result.append("  \(number) × \(text)")
        }
        if localCorrections > 0 {
            result.append("\(localCorrections) local adjustments are kept but not applied yet: they need Beta 2/3.")
        }
        if !defaultAssumedByField.isEmpty {
            let fields = defaultAssumedByField.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" }
            result.append("Default assumed (unverified) for fields the sidecars omit: " + fields.joined(separator: ", "))
        }
        if !unverifiedMappingByField.isEmpty {
            let fields = unverifiedMappingByField.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" }
            result.append("Unverified mapping: " + fields.joined(separator: ", "))
        }
        if photosWithLensSettings > 0 {
            result.append("\(photosWithLensSettings) photos keep the lens settings of their sidecar (no automatic lens defaults).")
        }
        if copyMismatches > 0 {
            result.append("\(copyMismatches) copied sidecars differ from the bytes that were read: see the CSV.")
        }
        result.append("Settings are mapped structurally; no claim is made that they look as they did in Lightroom.")
        return result
    }
}

/// The one CSV per import (S22 brief section 9 item 8). Exactly these 16 columns, RFC 4180
/// (CRLF, quoted when needed), UTF-8 without a byte order mark. Text that comes from a file (a
/// file name, a label) and would start a spreadsheet formula is prefixed with an apostrophe;
/// control characters become spaces.
public enum SidecarImportReportCSV {
    public static let header = [
        "file_name", "variant_id", "sidecar_file_name", "sidecar_sha256", "process_version", "outcome", "applied", "substituted", "deferred",
        "unsupported", "unknown", "default_assumed", "unverified_mapping", "rating", "label", "error",
    ]

    public static func render(_ rows: [SidecarReportRow]) -> String {
        var lines = [header.joined(separator: ",")]
        for row in rows {
            let counts = row.counts
            let fields: [String] = [
                untrusted(row.fileName), row.variantID.description, untrusted(row.sidecarFileName), row.sidecarSHA256?.hex ?? "",
                untrusted(row.processVersion ?? ""), row.outcome.rawValue, "\(counts.applied)", "\(counts.substituted)", "\(counts.deferred)",
                "\(counts.unsupported)", "\(counts.unknown)", "\(counts.defaultAssumed)", "\(counts.unverifiedMapping)",
                row.rating.map(String.init) ?? "", untrusted(row.label ?? ""), untrusted(row.errorColumn),
            ]
            lines.append(fields.map(quoted).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// "<source folder name> sidecar report.csv".
    public static func suggestedFileName(sourceName: String) -> String {
        let base = sourceName.trimmingCharacters(in: .whitespaces)
        return "\(base.isEmpty ? "Import" : base) sidecar report.csv"
    }

    static func untrusted(_ text: String) -> String {
        var cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F ? " " : scalar
        }))
        if let first = cleaned.unicodeScalars.first, ["=", "+", "-", "@"].contains(first) {
            cleaned = "'" + cleaned
        }
        return cleaned
    }

    static func quoted(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

/// ADR-073 as one rule (S22b × S17b): the sidecar baseline is written first, at import; the
/// separate "Apply Lens Defaults" batch that follows the import skips every photo whose sidecar
/// stated a lens-correction setting (enabled **or** disabled), so a sidecar's explicit lens choice
/// is never overridden. Photos without a sidecar, or whose sidecar has no lens field, get lens
/// defaults as before.
public enum SidecarLensRule {
    /// Field-table rows whose presence in a sidecar counts as "the sidecar has lens settings":
    /// FT-165…FT-185 (profile enable/setup/name/scales, manual distortion and vignetting, lateral
    /// CA, match keys) and FT-186…FT-191 (defringe).
    public static let lensRowIDs: Set<String> = Set((165...191).map { "FT-\($0)" })

    /// The skip reason token the lens-defaults batch records for such a photo.
    public static let skipReason = "sidecarLensSettings"

    /// Batch B1-H (orchestrator decision 2, amends ADR-075 item 5): a sidecar (or an import preset)
    /// that switches the profile corrections ON gets the photo's **own** matched profile — ours, by
    /// the lens matching rules; never an Adobe profile — and keeps its switch and amounts. When no
    /// profile of ours matches, the switch stays stored and the step's item notes this reason.
    public static let profileUnavailableReason = "sidecarLensProfileUnavailable"
    /// The report's words for ``profileUnavailableReason``.
    public static let profileUnavailableText = "lens profile requested by the sidecar, none available"

    /// The words of a lens reason of the import-defaults step, or nil for a token this rule does not own.
    public static func text(for reason: String) -> String? {
        switch reason {
        case profileUnavailableReason: profileUnavailableText
        case skipReason: "lens settings kept as the import stated them"
        default: nil
        }
    }
}
