import Foundation
import PhotoDomain

// Develop presets (S22a; documents 12, 26, 32, 36; ADR-018, ADR-049, ADR-054.1). PhotoInterchange
// implements ``PresetLibraryService`` (classification, safe ZIP ingress, the registry);
// PhotoFiles implements ``PresetLibraryStorage`` (durable files); PhotoApplication's
// coordinators and the Develop panel use only these protocols.
//
// The library is shared by all catalogs (ADR-054.1), so it is a folder in the app's Application
// Support directory, not catalog rows:
//
//     DevelopPresets/
//       library.json          the registry manifest (strict JSON; replaced atomically)
//       sources/<sha256>.xmp  the exact imported bytes, content-addressed, never changed
//       staging/<uuid>/       an import in progress (removed on every path; swept at load)
//       library.lock          flock for manifest replaces
//
// A preset applied to a photo is recorded in that catalog's command intent by the SHA-256 of
// its imported bytes, so a catalog never depends on the library to explain its history.

/// What a load-time sweep removed.
public struct PresetLibrarySweep: Sendable, Hashable {
    public let removedSources: Int
    public let removedStagingFolders: Int

    public init(removedSources: Int, removedStagingFolders: Int) {
        self.removedSources = removedSources
        self.removedStagingFolders = removedStagingFolders
    }
}

/// The preset library's files. Every write is durable before it returns (write, `F_FULLFSYNC`,
/// rename, folder flush); errors are typed ``PhotoError``s without paths.
public protocol PresetLibraryStorage: Sendable {
    /// The manifest's bytes, or nil when no library exists yet.
    func readManifest() throws(PhotoError) -> Data?
    /// Replaces the manifest atomically under the library lock. `expecting` is the SHA-256 of the
    /// manifest the caller read (nil: none existed); when the file on disk differs, nothing is
    /// written and the error is `staleGeneration` (another process changed the library).
    func replaceManifest(_ bytes: Data, expecting previous: SHA256Digest?) throws(PhotoError)
    /// Stores imported bytes under their SHA-256. Idempotent: an existing file with the same
    /// bytes is kept. The stored file is re-read and verified before this returns.
    func writeSource(_ bytes: Data, hash: SHA256Digest) throws(PhotoError)
    /// The stored bytes, verified against `hash` (a mismatch is `integrityFailure`).
    func readSource(_ hash: SHA256Digest) throws(PhotoError) -> Data
    /// A new empty folder under `staging/` for one import.
    func makeStagingFolder() throws(PhotoError) -> URL
    /// Removes one staging folder and everything in it (only a folder this storage made).
    func removeStagingFolder(_ folder: URL) throws(PhotoError)
    /// Removes every staging folder and every source file no manifest entry names. Call only
    /// when no import is in progress.
    func sweep(referenced: Set<SHA256Digest>) throws(PhotoError) -> PresetLibrarySweep
}

// MARK: Import

public struct PresetImportID: Sendable, Hashable, CustomStringConvertible {
    public let uuid: UUID

    public init(uuid: UUID = UUID()) {
        self.uuid = uuid
    }

    public var description: String { uuid.uuidString.lowercased() }
}

/// How one member of an import relates to the registry (document 32: "byte-identical reimport is
/// idempotent; the same external UUID with different bytes … requires an explicit choice; never
/// silently overwrite").
public enum PresetDuplicate: Sendable, Hashable {
    /// Identical bytes of a preset in the library: nothing changes.
    case alreadyImported(PresetID)
    /// Identical bytes of a deleted preset: it comes back.
    case restoresDeleted(PresetID)
    /// The same `crs:UUID` with other bytes: the user chooses (``PresetDuplicateChoice``).
    case sameExternalUUID(existingName: String)
    /// Another UUID with the same name in the same group: kept as "Name (2)", and shown.
    case sameNameInGroup
    /// The same bytes appear earlier in this import: registered once.
    case repeatedInImport
    /// ADR-121 item 5 (ADR-115 area review EF 22a): identical bytes of an earlier, not current, version of a live
    /// preset. The user chooses Replace as New Version (that version becomes current again) or Skip; Keep Both is
    /// not offered, since a file is stored once and cannot belong to two presets.
    case earlierVersion(existingName: String)

    /// The choices this relation offers, in sheet order (empty: no choice is needed).
    public var offeredChoices: [PresetDuplicateChoice] {
        switch self {
        case .sameExternalUUID: PresetDuplicateChoice.allCases
        case .earlierVersion: [.replaceAsNewVersion, .skip]
        case .alreadyImported, .restoresDeleted, .sameNameInGroup, .repeatedInImport: []
        }
    }
}

public enum PresetDuplicateChoice: String, Sendable, Hashable, CaseIterable {
    /// The import becomes the preset's new current version; older versions are kept.
    case replaceAsNewVersion
    /// The import becomes another preset named "Name (2)".
    case keepBoth
    case skip

    public var title: String {
        switch self {
        case .replaceAsNewVersion: "Replace as New Version"
        case .keepBoth: "Keep Both"
        case .skip: "Skip"
        }
    }
}

/// What a member of an import is.
public enum PresetImportMemberStatus: Sendable, Hashable {
    /// A develop preset that will be registered.
    case ready
    /// A valid file that is not a develop preset (a look/profile, a photo sidecar, an unknown
    /// settings file, a non-XMP pack member): listed, never registered (ADR-054.1).
    case listedOnly(String)
    /// A develop preset this build cannot use at all (RGB tables, PV2003/PV2010): listed, never
    /// registered.
    case unsupported(String)
    /// Damaged or unsafe (not well-formed, over a limit, a DTD, conflicting or invalid values):
    /// never registered, and it rejects its whole pack.
    case rejected(String)

    public var reason: String {
        switch self {
        case .ready: ""
        case .listedOnly(let text), .unsupported(let text), .rejected(let text): text
        }
    }
}

/// One XMP member of an import: a chosen `.xmp` file or a member of a ZIP pack.
public struct PresetImportMember: Sendable, Hashable, Identifiable {
    /// Position in the plan (stable; choices refer to it).
    public let index: Int
    /// The file name, or the member's path inside its pack (display only; never logged).
    public let fileName: String
    public let status: PresetImportMemberStatus
    public let name: String
    public let group: String
    public let sourceHash: SHA256Digest?
    public let summary: PresetClassificationSummary?
    public let duplicate: PresetDuplicate?

    public init(
        index: Int, fileName: String, status: PresetImportMemberStatus, name: String, group: String, sourceHash: SHA256Digest?,
        summary: PresetClassificationSummary?, duplicate: PresetDuplicate?
    ) {
        self.index = index
        self.fileName = fileName
        self.status = status
        self.name = name
        self.group = group
        self.sourceHash = sourceHash
        self.summary = summary
        self.duplicate = duplicate
    }

    public var id: Int { index }

    public var needsChoice: Bool {
        guard case .ready = status, let duplicate else { return false }
        return !duplicate.offeredChoices.isEmpty
    }

    /// The choices the duplicate sheet offers for this member (ADR-121 item 5: never one the app cannot perform).
    public var offeredChoices: [PresetDuplicateChoice] { needsChoice ? duplicate?.offeredChoices ?? [] : [] }
}

/// One chosen file: a single `.xmp`, or a ZIP pack. A pack registers all of its develop presets
/// or none (document 26: "no partially registered failed pack").
public struct PresetImportUnit: Sendable, Hashable, Identifiable {
    public let index: Int
    public let fileName: String
    public let origin: PresetOrigin
    /// Why nothing from this unit will be registered (fixed phrases), or nil.
    public let rejection: String?
    public let members: [PresetImportMember]

    public init(index: Int, fileName: String, origin: PresetOrigin, rejection: String?, members: [PresetImportMember]) {
        self.index = index
        self.fileName = fileName
        self.origin = origin
        self.rejection = rejection
        self.members = members
    }

    public var id: Int { index }
}

/// A classified import that has registered nothing yet.
public struct PresetImportPlan: Sendable, Hashable {
    public let importID: PresetImportID
    public let units: [PresetImportUnit]

    public init(importID: PresetImportID, units: [PresetImportUnit]) {
        self.importID = importID
        self.units = units
    }

    public var members: [PresetImportMember] { units.flatMap(\.members) }
    /// Members whose duplicate relation needs the user's choice before the commit.
    public var membersNeedingChoice: [PresetImportMember] {
        units.filter { $0.rejection == nil }.flatMap(\.members).filter(\.needsChoice)
    }
    public var registrableCount: Int {
        units.filter { $0.rejection == nil }.flatMap(\.members).filter { $0.status == .ready }.count
    }
}

/// What happened to one member at the commit.
public enum PresetImportAction: String, Sendable, Hashable, CaseIterable {
    case registered
    case newVersion
    case keptBoth
    case alreadyImported
    case restored
    case skipped
    case listedOnly
    case unsupported
    case rejected
    /// A valid member of a pack that was rejected because of another member.
    case packRejected

    public var changesRegistry: Bool {
        switch self {
        case .registered, .newVersion, .keptBoth, .restored: true
        default: false
        }
    }

    public var text: String {
        switch self {
        case .registered: "Imported"
        case .newVersion: "Imported as a new version"
        case .keptBoth: "Imported as a second preset"
        case .alreadyImported: "Already imported"
        case .restored: "Restored"
        case .skipped: "Skipped"
        case .listedOnly: "Not a develop preset"
        case .unsupported: "Unsupported"
        case .rejected: "Rejected"
        case .packRejected: "Not imported (the pack was rejected)"
        }
    }
}

public struct PresetImportRow: Sendable, Hashable, Identifiable {
    public let index: Int
    public let unitFileName: String
    public let fileName: String
    public let origin: PresetOrigin
    public let action: PresetImportAction
    /// The registered name (after "(2)" disambiguation), or the member's own name.
    public let name: String
    public let group: String
    public let reason: String
    public let sourceHash: SHA256Digest?
    public let summary: PresetClassificationSummary?
    public let presetID: PresetID?

    public init(
        index: Int, unitFileName: String, fileName: String, origin: PresetOrigin, action: PresetImportAction, name: String, group: String,
        reason: String, sourceHash: SHA256Digest?, summary: PresetClassificationSummary?, presetID: PresetID?
    ) {
        self.index = index
        self.unitFileName = unitFileName
        self.fileName = fileName
        self.origin = origin
        self.action = action
        self.name = name
        self.group = group
        self.reason = reason
        self.sourceHash = sourceHash
        self.summary = summary
        self.presetID = presetID
    }

    public var id: Int { index }
}

/// The result of an import, shown in the report sheet and savable as CSV. File names only,
/// never paths.
public struct PresetImportReport: Sendable, Hashable {
    public let importID: PresetImportID
    public let rows: [PresetImportRow]
    public let snapshot: PresetLibrarySnapshot

    public init(importID: PresetImportID, rows: [PresetImportRow], snapshot: PresetLibrarySnapshot) {
        self.importID = importID
        self.rows = rows
        self.snapshot = snapshot
    }

    public func count(_ action: PresetImportAction) -> Int { rows.filter { $0.action == action }.count }
    public var changedCount: Int { rows.filter(\.action.changesRegistry).count }

    /// "Imported 3 presets · 1 already imported · 2 not develop presets · 1 pack rejected".
    public var headline: String {
        var parts: [String] = []
        let imported = count(.registered) + count(.newVersion) + count(.keptBoth) + count(.restored)
        parts.append(imported == 1 ? "Imported 1 preset" : "Imported \(imported) presets")
        if count(.alreadyImported) > 0 { parts.append("\(count(.alreadyImported)) already imported") }
        if count(.skipped) > 0 { parts.append("\(count(.skipped)) skipped") }
        if count(.listedOnly) > 0 { parts.append("\(count(.listedOnly)) not develop presets") }
        if count(.unsupported) > 0 { parts.append("\(count(.unsupported)) unsupported") }
        let rejected = count(.rejected) + count(.packRejected)
        if rejected > 0 { parts.append("\(rejected) rejected") }
        return parts.joined(separator: " · ")
    }

    public static let csvHeader = [
        "file_name", "pack", "preset_name", "group", "action", "outcome", "applicable", "supported", "substituted", "deferred",
        "unsupported", "unknown", "corrections", "unverified_mapping", "default_assumed", "warnings", "source_sha256", "reason",
    ]

    /// RFC 4180 CSV (CRLF line ends, quotes doubled), one row per member.
    public var csv: String {
        func cell(_ raw: String) -> String {
            // Names come from imported files: a cell that a spreadsheet would read as a formula
            // is written as text (a leading apostrophe).
            var text = raw
            if let first = raw.unicodeScalars.first, first == "=" || first == "+" || first == "-" || first == "@" || first == "\t" {
                text = "'" + raw
            }
            let special = text.unicodeScalars.contains { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }
            guard special else { return text }
            return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        func number(_ value: Int?) -> String {
            guard let value else { return "" }
            return String(value)
        }
        var lines = [Self.csvHeader.joined(separator: ",")]
        for row in rows {
            let summary = row.summary
            var cells: [String] = [row.fileName, row.origin == .zipPack ? row.unitFileName : "", row.name, row.group, row.action.rawValue]
            cells.append(summary?.outcome.rawValue ?? "")
            cells.append(number(summary?.applicable))
            cells.append(number(summary?.counts.supported))
            cells.append(number(summary?.counts.substituted))
            cells.append(number(summary?.counts.deferred))
            cells.append(number(summary?.counts.unsupported))
            cells.append(number(summary?.counts.unknown))
            cells.append(number(summary?.corrections))
            cells.append(number(summary?.unverifiedMapping))
            cells.append(number(summary?.defaultAssumed))
            cells.append((summary?.warnings ?? []).map(\.rawValue).joined(separator: " "))
            cells.append(row.sourceHash?.hex ?? "")
            cells.append(row.reason)
            lines.append(cells.map(cell).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}

// MARK: Service

/// What loading the library did.
public struct PresetLibraryLoad: Sendable, Hashable {
    public let snapshot: PresetLibrarySnapshot
    /// Versions classified again because this build's capability set differs from the stored one.
    public let reclassified: Int
    public let sweep: PresetLibrarySweep
    /// Presets whose stored source bytes are missing or damaged (listed, never applied).
    public let unreadable: [PresetID]

    public init(snapshot: PresetLibrarySnapshot, reclassified: Int, sweep: PresetLibrarySweep, unreadable: [PresetID]) {
        self.snapshot = snapshot
        self.reclassified = reclassified
        self.sweep = sweep
        self.unreadable = unreadable
    }
}

/// Evidence events of the preset library (the app records them only under the UI-test guard).
/// Opaque IDs, hashes and counts only; no names and no paths.
public enum PresetLibraryEvent: Sendable, Hashable {
    case loaded(sequence: Int64, presets: Int, reclassified: Int, sweptSources: Int, sweptStaging: Int)
    case loadFailed(code: PhotoErrorCode, diagnostic: String)
    case importPrepared(importID: PresetImportID, units: Int, members: Int, registrable: Int, rejectedUnits: Int)
    case sourcesWritten(importID: PresetImportID, count: Int)
    case importCommitted(importID: PresetImportID, sequence: Int64, changed: Int, sourceHashes: [SHA256Digest])
    case importFailed(importID: PresetImportID, code: PhotoErrorCode, diagnostic: String)
    case importCancelled(importID: PresetImportID)
    case changed(kind: String, presetID: PresetID, sequence: Int64)
    /// S22c: a native version was registered (`kind` is "create" or "update").
    case authored(kind: String, presetID: PresetID, versionID: PresetVersionID, sourceHash: SHA256Digest, sequence: Int64)
    /// S22c: Export Preset… produced bytes (`written` are field-table row IDs).
    case exported(presetID: PresetID, mode: PresetExportMode, verbatim: Bool, outputHash: SHA256Digest, written: [String], omitted: Int)
    /// S22c: the default export was refused because settings would be left out.
    case exportBlocked(presetID: PresetID, omitted: Int)
}

/// The develop preset library (implemented by PhotoInterchange). Every mutating call replaces
/// the manifest once, durably, before it returns; a failed call changes nothing.
public protocol PresetLibraryService: Sendable {
    /// SHA-256 over this build's capability set, field table version and field map version.
    var capabilityHash: SHA256Digest { get }
    /// Reads the manifest (an absent one is an empty library), sweeps leftovers of interrupted
    /// imports and classifies current versions that have no result for this build yet.
    func load() async throws -> PresetLibraryLoad
    func snapshot() async -> PresetLibrarySnapshot
    /// Stages and classifies the chosen `.xmp` files and `.zip` packs. Registers nothing.
    func prepareImport(of urls: [URL]) async throws -> PresetImportPlan
    /// Registers a prepared import: every accepted member in one manifest replace. A member with
    /// ``PresetDuplicate/sameExternalUUID(existingName:)`` needs an entry in `choices`.
    func commitImport(_ importID: PresetImportID, choices: [Int: PresetDuplicateChoice]) async throws -> PresetImportReport
    /// Discards a prepared import and its staging folder.
    func cancelImport(_ importID: PresetImportID) async
    /// The capability report of one version for one destination photo (nil: no photo).
    func report(for versionID: PresetVersionID, destination: PresetDestination?) async throws -> PresetCompatibilityReport
    func rename(_ presetID: PresetID, to name: String) async throws -> PresetLibrarySnapshot
    func setGroup(_ presetID: PresetID, to group: String) async throws -> PresetLibrarySnapshot
    func setFavorite(_ presetID: PresetID, _ favorite: Bool) async throws -> PresetLibrarySnapshot
    /// Tombstones a preset (its bytes stay, so history provenance stays explainable).
    func delete(_ presetID: PresetID) async throws -> PresetLibrarySnapshot
}
