import Foundation
import PhotoDomain

// S19d import options on the catalog's import path (migration v11; S19 brief sections 2.5 and
// 5.1–5.6). The additions to ``ImportStore`` have default implementations for stores and test
// doubles that predate v11: they answer "nothing recorded" or refuse with `unsupportedOperation`.

// MARK: Second copies

/// What happened to one file's second copy (WF-18): written below the chosen folder, flushed and
/// re-read independently, and equal to the primary copy's verified hash; or the failure. A
/// failure fails only this row, never the import of the photo.
public enum SecondCopyOutcome: Sendable, Hashable {
    case verified(relativePath: String, hash: SHA256Digest)
    case failed(relativePath: String?, code: String)
}

/// The reservation of a second copy's name (`import_second_copies`, state `pending` until the
/// item's commit records `verified` or `failed`).
public struct SecondCopyReservation: Sendable, Hashable {
    public let outputRootID: OutputRootID
    public let relativePath: String
    public let state: ImportSecondCopyState

    public init(outputRootID: OutputRootID, relativePath: String, state: ImportSecondCopyState) {
        self.outputRootID = outputRootID
        self.relativePath = relativePath
        self.state = state
    }
}

// MARK: Steps applied at import

/// The metadata step of one registration ("Import: Template …"): its pre-assigned IDs and the
/// frozen spec. The catalog resolves the typed keywords (creating missing ones, recorded in the
/// step's intent) and the new descriptive set inside the registration's transaction.
public struct ImportMetadataStep: Sendable, Hashable {
    public let commandID: CommandID
    public let revisionID: RevisionID
    public let historyEventID: HistoryEventID
    public let jobID: JobID
    public let ordinal: Int64
    public let spec: ImportMetadataSpec

    public init(commandID: CommandID, revisionID: RevisionID, historyEventID: HistoryEventID, jobID: JobID, ordinal: Int64, spec: ImportMetadataSpec) {
        self.commandID = commandID
        self.revisionID = revisionID
        self.historyEventID = historyEventID
        self.jobID = jobID
        self.ordinal = ordinal
        self.spec = spec
    }

    /// `commands.kind` of the step.
    public static let commandKind = "import.applyMetadata"
}

// MARK: Companions

/// The intent of one `import.attachSidecar` command (a retry with the same command ID must carry
/// these bytes).
public struct SidecarAttachmentIntent: Sendable, Hashable, Codable {
    public let jobID: JobID
    public let ordinal: Int64
    public let assetID: AssetID
    public let kind: ImportSidecarKind
    public let sourceHash: SHA256Digest
    public let locationKey: SHA256Digest

    public init(jobID: JobID, ordinal: Int64, assetID: AssetID, kind: ImportSidecarKind, sourceHash: SHA256Digest, locationKey: SHA256Digest) {
        self.jobID = jobID
        self.ordinal = ordinal
        self.assetID = assetID
        self.kind = kind
        self.sourceHash = sourceHash
        self.locationKey = locationKey
    }
}

/// Everything one `import.attachSidecar` command writes: an `asset_sidecars` row for the RAW's
/// asset and the item's `imported` state with `outcome_detail = attachedSidecar`.
public struct SidecarAttachment: Sendable, Hashable {
    public static let commandKind = "import.attachSidecar"

    public let ordinal: Int64
    public let commandID: CommandID
    public let intent: SidecarAttachmentIntent
    public let intentBytes: Data
    public let sidecarID: SidecarID
    public let assetID: AssetID
    public let kind: ImportSidecarKind
    /// The root and path of the companion's file (the source for Add, its verified copy for Copy).
    public let rootID: SourceRootID
    public let relativePath: String
    public let facts: SourceReadFacts
    public let sourceHash: SHA256Digest
    public let sourceLocationKey: SHA256Digest
    /// "referenced", "copied", "cloned" or "adopted".
    public let transferDetail: String
    public var secondCopy: SecondCopyOutcome?

    public init(
        ordinal: Int64, commandID: CommandID, intent: SidecarAttachmentIntent, intentBytes: Data, sidecarID: SidecarID, assetID: AssetID,
        kind: ImportSidecarKind, rootID: SourceRootID, relativePath: String, facts: SourceReadFacts, sourceHash: SHA256Digest,
        sourceLocationKey: SHA256Digest, transferDetail: String, secondCopy: SecondCopyOutcome? = nil
    ) {
        self.ordinal = ordinal
        self.commandID = commandID
        self.intent = intent
        self.intentBytes = intentBytes
        self.sidecarID = sidecarID
        self.assetID = assetID
        self.kind = kind
        self.rootID = rootID
        self.relativePath = relativePath
        self.facts = facts
        self.sourceHash = sourceHash
        self.sourceLocationKey = sourceLocationKey
        self.transferDetail = transferDetail
        self.secondCopy = secondCopy
    }
}

/// One `asset_sidecars` row as the Library and Synchronize Folder read it.
public struct AssetSidecarRecord: Sendable, Hashable {
    public let sidecarID: SidecarID
    public let assetID: AssetID
    public let kind: ImportSidecarKind
    public let rootID: SourceRootID
    public let relativePath: String
    public let verifiedSize: Int64
    public let verifiedHash: SHA256Digest
    public let availability: LocationAvailability

    public init(
        sidecarID: SidecarID, assetID: AssetID, kind: ImportSidecarKind, rootID: SourceRootID, relativePath: String, verifiedSize: Int64,
        verifiedHash: SHA256Digest, availability: LocationAvailability
    ) {
        self.sidecarID = sidecarID
        self.assetID = assetID
        self.kind = kind
        self.rootID = rootID
        self.relativePath = relativePath
        self.verifiedSize = verifiedSize
        self.verifiedHash = verifiedHash
        self.availability = availability
    }
}

// MARK: Store

/// The S19d additions to the import store (PhotoCatalog implements them on schema 11).
public protocol ImportOptionsStore: AnyObject, Sendable {
    /// Pending items after `position` in processing order (phase, then ordinal), at most `limit` (≤32).
    func pendingItems(job: JobID, afterPosition position: ImportItemPosition?, limit: Int) async throws -> [PendingImportItem]
    /// The job's items with this pair key (RAWs and companion candidates), in ordinal order.
    func pairMembers(job: JobID, pairKey: String) async throws -> [ImportPairing.Member]
    /// The asset of a catalogued RAW at one of `candidates` (same folder and stem) in `rootID`.
    func cataloguedRawSibling(rootID: SourceRootID, candidates: [String]) async throws -> AssetID?
    /// Batch B1-H (decisions 3 and 8): **every** catalogued RAW among `candidates` (one stem can have
    /// two: `IMG_1.CR3` and `IMG_1.DNG`), in path order, each with whether its photo was removed
    /// from the catalog. Nothing is guessed from this list.
    func cataloguedRawSiblings(rootID: SourceRootID, candidates: [String]) async throws -> [CataloguedRawSibling]
    /// Decision 8: the camera model and capture time the catalog holds for these assets.
    func pairingFacts(of assets: [AssetID]) async throws -> [AssetID: ImportPairing.Facts]
    /// How many of the job's photos hold a destination name (the next `{seq}` index of a rename).
    func renamedCount(job: JobID) async throws -> Int
    /// The S06 output root a second copy goes to.
    func secondCopyRoot(id: OutputRootID) async throws -> OutputRootRecord?
    /// Every `chosenFolder` output root (the second copy reuses the row of the same folder).
    func chosenOutputRoots() async throws -> [OutputRootRecord]
    /// Reserves the second copy's name in its own transaction before any byte is written. Returns
    /// false when another item holds the same key; an existing reservation of this item is kept.
    func reserveSecondCopy(job: JobID, generation: Int64, ordinal: Int64, outputRootID: OutputRootID, relativePath: String) async throws -> Bool
    /// The item's second-copy row, if any.
    func secondCopyReservation(job: JobID, ordinal: Int64) async throws -> SecondCopyReservation?
    /// The asset whose sidecar has this location key (Add: the same companion seen again).
    func assetForSidecarLocation(key: SHA256Digest) async throws -> AssetID?
    /// True when an earlier item copied this original alongside (same place, and the same bytes
    /// when `sourceHash` is given; nil asks about the place only, before any hashing).
    func copiedAlongsideEarlier(sourceLocation key: SHA256Digest, sourceHash: SHA256Digest?) async throws -> Bool

    // Synchronize Folder
    /// The NFC + case-folded keys of `relativePaths` that a location or sidecar in `rootID` names.
    func cataloguedKeys(rootID: SourceRootID, among relativePaths: [String]) async throws -> Set<String>
    /// Catalogued files (primary locations and sidecars) inside `folder` of `rootID`, in relative
    /// path order after `after`, at most `limit` (≤500).
    func syncCatalogEntries(rootID: SourceRootID, folder: String, after: String?, limit: Int) async throws -> [FolderSyncDiff.CatalogEntry]
    /// The sidecars of these assets (the grid's "+JPG" badge; at most 256 assets).
    func sidecars(of assets: [AssetID]) async throws -> [AssetSidecarRecord]
}

extension ImportOptionsStore {
    public func pendingItems(job: JobID, afterPosition position: ImportItemPosition?, limit: Int) async throws -> [PendingImportItem] { [] }
    public func pairMembers(job: JobID, pairKey: String) async throws -> [ImportPairing.Member] { [] }
    public func cataloguedRawSibling(rootID: SourceRootID, candidates: [String]) async throws -> AssetID? { nil }
    public func cataloguedRawSiblings(rootID: SourceRootID, candidates: [String]) async throws -> [CataloguedRawSibling] {
        try await cataloguedRawSibling(rootID: rootID, candidates: candidates).map { [CataloguedRawSibling(assetID: $0, removed: false)] } ?? []
    }
    public func pairingFacts(of assets: [AssetID]) async throws -> [AssetID: ImportPairing.Facts] { [:] }
    public func renamedCount(job: JobID) async throws -> Int { 0 }
    public func secondCopyRoot(id: OutputRootID) async throws -> OutputRootRecord? { nil }
    public func chosenOutputRoots() async throws -> [OutputRootRecord] { [] }
    public func reserveSecondCopy(job: JobID, generation: Int64, ordinal: Int64, outputRootID: OutputRootID, relativePath: String) async throws -> Bool {
        throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record second copies")
    }
    public func secondCopyReservation(job: JobID, ordinal: Int64) async throws -> SecondCopyReservation? { nil }
    public func assetForSidecarLocation(key: SHA256Digest) async throws -> AssetID? { nil }
    public func copiedAlongsideEarlier(sourceLocation key: SHA256Digest, sourceHash: SHA256Digest?) async throws -> Bool { false }
    public func cataloguedKeys(rootID: SourceRootID, among relativePaths: [String]) async throws -> Set<String> { [] }
    public func syncCatalogEntries(rootID: SourceRootID, folder: String, after: String?, limit: Int) async throws -> [FolderSyncDiff.CatalogEntry] { [] }
    public func sidecars(of assets: [AssetID]) async throws -> [AssetSidecarRecord] { [] }
}

// MARK: Services the import coordinator asks

/// The decoder a photo's own inspection selects, for the preset step's pin (S05 D4-2: every edit
/// revision pins its decoder). Nil when the file cannot be inspected now: the preset is then not
/// applied to that photo and the report says why (`presetSkipped:decoderUnresolved`).
public protocol ImportDecoderPinning: Sendable {
    func decoderPin(forFile url: URL, sourceHash: SHA256Digest, metadata: SourceImageMetadata) async -> DecoderPin?
    /// Batch B1-I (orchestrator decision 1): whether the decoder that renders this file corrects its
    /// lens itself (a rendered file counts as corrected; its camera may have done it), from the same
    /// inspection as the pin. Nil when the file cannot be inspected now: a lens profile is then never
    /// assigned at import (never a double correction).
    func decoderLensCorrection(forFile url: URL, sourceHash: SHA256Digest, metadata: SourceImageMetadata) async -> LensCorrectionState?
}

extension ImportDecoderPinning {
    public func decoderLensCorrection(forFile url: URL, sourceHash: SHA256Digest, metadata: SourceImageMetadata) async -> LensCorrectionState? { nil }
}

/// Re-derives the application of a preset version under this build (S22's apply decision for a
/// Fully supported preset). Nil when the preset is gone, no longer Fully supported, or cannot be
/// read; the import then applies no preset to the remaining photos and says so.
public protocol ImportPresetResolving: Sendable {
    func application(presetID: PresetID, versionID: PresetVersionID) async -> PresetApplication?
}

/// Batch B1-H: a catalogued RAW with a companion candidate's stem, and whether its photo (the
/// asset's master variant) was removed from the catalog (S19b tombstone).
public struct CataloguedRawSibling: Sendable, Hashable {
    public let assetID: AssetID
    public let removed: Bool

    public init(assetID: AssetID, removed: Bool) {
        self.assetID = assetID
        self.removed = removed
    }
}
