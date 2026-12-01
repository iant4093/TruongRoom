import Foundation
import PhotoDomain

/// A destination folder recorded at enqueue when it is new to the catalog.
public struct NewOutputRoot: Sendable, Hashable {
    public let rootID: OutputRootID
    /// App-scoped, read-write security bookmark.
    public let bookmark: Data
    public let volumeUUID: String?
    /// The folder's name only.
    public let displayName: String

    public init(rootID: OutputRootID, bookmark: Data, volumeUUID: String?, displayName: String) {
        self.rootID = rootID
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.displayName = displayName
    }
}

/// One planned output of an enqueue. The store allocates the final name in the enqueue
/// transaction from the stem, the destination listing and the catalog's reservations.
public struct ExportItemPlan: Sendable, Hashable {
    public let itemToken: UUID
    public let variantID: VariantID
    /// The frozen revision (provenance only; pinned by the composite FK, never a key).
    public let revisionID: RevisionID
    public let recipeHash: SHA256Digest
    public let sourceHash: SHA256Digest
    public let dependencyHash: SHA256Digest
    public let configIndex: Int
    public let settingsHash: SHA256Digest
    public let stem: String
    public let fileExtension: String
    /// A blocked row the user removed at preflight: recorded `skipped`, never rendered.
    public let skipped: Bool
    /// S21d: this item's folder root (nil: the request's `rootID`).
    public let outputRootID: OutputRootID?
    /// S21d: the relative folder below the root (nil: the root itself).
    public let outputSubpath: String?

    public init(
        itemToken: UUID = UUID(), variantID: VariantID, revisionID: RevisionID, recipeHash: SHA256Digest, sourceHash: SHA256Digest,
        dependencyHash: SHA256Digest, configIndex: Int = 0, settingsHash: SHA256Digest, stem: String, fileExtension: String,
        skipped: Bool = false, outputRootID: OutputRootID? = nil, outputSubpath: String? = nil
    ) {
        self.outputRootID = outputRootID
        self.outputSubpath = (outputSubpath?.isEmpty ?? true) ? nil : outputSubpath
        self.itemToken = itemToken
        self.variantID = variantID
        self.revisionID = revisionID
        self.recipeHash = recipeHash
        self.sourceHash = sourceHash
        self.dependencyHash = dependencyHash
        self.configIndex = configIndex
        self.settingsHash = settingsHash
        self.stem = stem
        self.fileExtension = fileExtension
        self.skipped = skipped
    }
}

/// `export.enqueue` (S06 brief 2.1): command and job IDs are assigned at the click; one writer
/// transaction records the command, the job, the root (if new) and every item with its final
/// name. A retry with the same command ID returns the recorded job (docs/26:52); the same ID
/// with another intent is `invalidInput`.
public struct ExportEnqueue: Sendable {
    public let commandID: CommandID
    public let jobID: JobID
    public let intent: ExportJobIntent
    public let intentBytes: Data
    public let intentHash: SHA256Digest
    public let rootID: OutputRootID
    public let newRoot: NewOutputRoot?
    public let items: [ExportItemPlan]
    /// Collision keys (``OutputNaming/collisionKey(_:)``) of the names already in the destination,
    /// from one bounded listing taken just before the enqueue.
    public let occupiedKeys: Set<String>
    /// S21d: further folders recorded with this job (a fan-out with several chosen folders).
    public let additionalNewRoots: [NewOutputRoot]
    /// S21d: the names already in each other destination folder (plain name keys, no subpath),
    /// one bounded listing per folder. A location not listed here and not the request's root
    /// itself is treated as empty (a subfolder that does not exist yet).
    public let occupiedByLocation: ExportOccupiedNames

    public init(
        commandID: CommandID, jobID: JobID, intent: ExportJobIntent, intentBytes: Data, intentHash: SHA256Digest, rootID: OutputRootID,
        newRoot: NewOutputRoot?, items: [ExportItemPlan], occupiedKeys: Set<String>, additionalNewRoots: [NewOutputRoot] = [],
        occupiedByLocation: ExportOccupiedNames = ExportOccupiedNames()
    ) {
        self.additionalNewRoots = additionalNewRoots
        self.occupiedByLocation = occupiedByLocation
        self.commandID = commandID
        self.jobID = jobID
        self.intent = intent
        self.intentBytes = intentBytes
        self.intentHash = intentHash
        self.rootID = rootID
        self.newRoot = newRoot
        self.items = items
        self.occupiedKeys = occupiedKeys
    }
}

public struct ExportEnqueueResult: Sendable {
    public let summary: ExportJobSummary
    /// True when the command already existed (a retry of the same click).
    public let replayed: Bool

    public init(summary: ExportJobSummary, replayed: Bool) {
        self.summary = summary
        self.replayed = replayed
    }
}

/// Cancel / Retry / Resume / Discard of one job, as ledger commands (import's pattern).
public struct ExportJobCommand: Sendable, Hashable {
    public let commandID: CommandID
    public let jobID: JobID

    public init(commandID: CommandID = CommandID(), jobID: JobID) {
        self.commandID = commandID
        self.jobID = jobID
    }
}

/// How a `promoting` item left by a crash is settled at open (S06 brief 2.4, C6-10).
public enum PromotingResolution: Sendable, Hashable {
    /// The final file exists with the recorded hash (or the verified temporary was renamed to it).
    case succeeded
    /// Neither: the item runs again at Resume (its temporary is removed then).
    case pending
}

/// A frozen revision's recipe as the strict decoder reads it (an item renders exactly this; a
/// rejected recipe blocks the item, never a baseline render instead; S06 brief 3.6).
public struct FrozenRecipe: Sendable, Hashable {
    public let revisionID: RevisionID
    public let variantID: VariantID
    public let assetID: AssetID
    public let recipeHash: SHA256Digest
    public let recipe: DevelopRecipe?
    public let failure: PhotoError?

    public init(revisionID: RevisionID, variantID: VariantID, assetID: AssetID, recipeHash: SHA256Digest, recipe: DevelopRecipe?,
                failure: PhotoError?) {
        self.revisionID = revisionID
        self.variantID = variantID
        self.assetID = assetID
        self.recipeHash = recipeHash
        self.recipe = recipe
        self.failure = recipe == nil ? (failure ?? PhotoError(.unsupportedOperation, safeDiagnostic: "the recipe was not decoded")) : nil
    }
}

/// S21d: the plain-name collision keys already present in each destination folder (one bounded
/// listing per folder, taken just before an enqueue, retry or rename).
public struct ExportOccupiedNames: Sendable, Hashable {
    public var byLocation: [ExportOutputLocation: Set<String>]

    public init(_ byLocation: [ExportOutputLocation: Set<String>] = [:]) {
        self.byLocation = byLocation
    }

    public func keys(at location: ExportOutputLocation) -> Set<String> { byLocation[location] ?? [] }

    /// Every key of every folder (the single-folder APIs of S06).
    public var union: Set<String> { byLocation.values.reduce(into: Set<String>()) { $0.formUnion($1) } }
}

/// S21d: a one-time write grant into a source root for "same folder as original" (C21-4): the
/// user chose that root's folder in an NSOpenPanel; the read-write bookmark is stored as an
/// `output_roots` row of kind `sourceFolder` linked to the source root. One row per source root:
/// granting again (after a revoke) replaces the bookmark in place, so queued items keep their root.
public struct SourceFolderGrant: Sendable, Hashable {
    /// The longest a stored folder name may be, in the unit of the table's constraint
    /// (`length(display_name) BETWEEN 1 AND 255`): SQLite counts Unicode code points.
    public static let maximumDisplayNameScalars = 255

    /// The folder name as it is stored: the longest prefix of whole characters with at most
    /// ``maximumDisplayNameScalars`` code points. (S21d phase-2 fix: the store cut at 255 Swift
    /// characters; a name with combining marks has more code points than characters, so the
    /// table's check could refuse a grant the store had accepted.)
    public static func storedDisplayName(_ text: String) -> String {
        var scalars = 0
        var end = text.startIndex
        for index in text.indices {
            let next = text.index(after: index)
            scalars += text[index..<next].unicodeScalars.count
            if scalars > maximumDisplayNameScalars { break }
            end = next
        }
        return String(text[..<end])
    }

    /// The `export.grantSourceFolder` command (a retry with the same ID returns the recorded row).
    public let commandID: CommandID
    public let sourceRootID: SourceRootID
    /// Used only when the source root has no grant row yet.
    public let rootID: OutputRootID
    public let bookmark: Data
    public let volumeUUID: String?
    public let displayName: String

    public init(commandID: CommandID = CommandID(), sourceRootID: SourceRootID, rootID: OutputRootID = OutputRootID(), bookmark: Data,
                volumeUUID: String?, displayName: String) {
        self.commandID = commandID
        self.sourceRootID = sourceRootID
        self.rootID = rootID
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.displayName = displayName
    }
}

/// S21d (C21-16): one file Synchronize Folder found (S19d), to be matched against this catalog's
/// succeeded export outputs before it is offered as a new photo.
public struct ExportedFileCandidate: Sendable, Hashable {
    public let sourceRootID: SourceRootID
    /// The file's path relative to the source root.
    public let relativePath: String
    public let byteCount: Int64
    public let contentHash: SHA256Digest

    public init(sourceRootID: SourceRootID, relativePath: String, byteCount: Int64, contentHash: SHA256Digest) {
        self.sourceRootID = sourceRootID
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.contentHash = contentHash
    }
}

/// Export jobs and items (migration v6; PhotoCatalog). Every mutation is one writer
/// transaction; output never commits after a generation change (docs/17:31).
public protocol ExportStore: AnyObject, Sendable {
    // MARK: Enqueue and roots
    func enqueueExport(_ request: ExportEnqueue) async throws -> ExportEnqueueResult
    func outputRoot(id: OutputRootID) async throws -> OutputRootRecord?
    func updateOutputRootBookmark(id: OutputRootID, bookmark: Data) async throws
    /// Which of these collision keys are reserved in `root` by a pending, promoting or failed item
    /// (the preflight's "will be saved as …" preview).
    func reservedOutputKeys(root: OutputRootID, keys: [String]) async throws -> Set<String>

    // MARK: Runner
    /// The oldest `queued` export job (FIFO by `enqueue_sequence`), or nil.
    func nextQueuedExportJob() async throws -> JobID?
    /// `queued` → `running`; returns the job's generation.
    func beginExportJob(_ job: JobID) async throws -> Int64
    func exportJobState(_ job: JobID) async throws -> (state: ExportJobState, generation: Int64)?
    /// Pending items after `itemID` (keyset window of at most 32).
    func pendingExportItems(job: JobID, after itemID: Int64?, limit: Int) async throws -> [ExportItemRecord]
    /// The accept point SP7: `pending` → `promoting` with the verified facts, only while the job
    /// is `running` at `generation` and the item is at `attempt`. False: cancelled (nothing commits).
    func acceptExportOutput(job: JobID, generation: Int64, itemID: Int64, attempt: Int, facts: ExportOutputFacts) async throws -> Bool
    /// `EEXIST` at the rename: the next free suffix, recorded in one transaction.
    func reallocateExportName(job: JobID, itemID: Int64, occupiedKeys: Set<String>) async throws -> String
    /// `promoting` → `succeeded` (the file is final, verified and flushed).
    /// `note` (review R7): set when the folder flush after the rename failed; stored in
    /// `outcome_detail` of the succeeded row.
    func completeExportOutput(job: JobID, itemID: Int64, note: String?) async throws -> ExportItemRecord
    /// `promoting` → `failed` when the rename itself is impossible (`unsupportedOperation`, I/O).
    func failPromotingItem(job: JobID, itemID: Int64, code: PhotoErrorCode, detail: String) async throws
    /// `pending` → `failed` (only while running at `generation`); false when not applied.
    func failExportItem(job: JobID, generation: Int64, itemID: Int64, attempt: Int, code: PhotoErrorCode, detail: String) async throws -> Bool
    /// A job-level stop (`diskFull`, `permissionDenied`, `databaseFailure`): job `failed` with the
    /// code; the remaining items stay `pending`.
    func stopExportJob(job: JobID, generation: Int64, code: PhotoErrorCode) async throws -> ExportJobSummary
    /// `running` → `completed` once nothing is pending or promoting.
    func completeExportJob(job: JobID, generation: Int64) async throws -> ExportJobSummary

    // MARK: Commands
    /// Terminal intent: generation + 1, job `cancelled`, pending items `cancelled`.
    func cancelExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary
    /// Failed and cancelled items → `pending` (attempt + 1, names kept unless now reserved by
    /// another item); job → `queued` with generation + 1 and retry_count + 1. Succeeded items
    /// never rerun.
    func retryExportJob(_ command: ExportJobCommand, occupiedKeys: Set<String>) async throws -> ExportJobSummary
    /// One failed row → `pending` (attempt + 1); the job is queued again if it was finished.
    func retryExportItem(_ command: ExportJobCommand, itemID: Int64, occupiedKeys: Set<String>) async throws -> ExportJobSummary
    /// At writable open: `queued`/`running` export jobs → `interrupted` (generation + 1).
    func markInterruptedExportJobs(commandID: CommandID) async throws -> [JobID]
    /// `interrupted` (or `failed`) → `queued`, generation + 1.
    func resumeExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary
    /// `interrupted`/`failed` → `cancelled`; pending items `cancelled`.
    func discardExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary

    // MARK: Reconciliation
    /// Every `promoting` item (at most one per job).
    func promotingExportItems() async throws -> [ExportItemRecord]
    func resolvePromotingItem(job: JobID, itemID: Int64, resolution: PromotingResolution) async throws

    // MARK: Queries
    func exportJobSummary(job: JobID) async throws -> ExportJobSummary?
    func recentExportJobs(limit: Int) async throws -> [ExportJobSummary]
    func exportItems(job: JobID, after itemID: Int64?, limit: Int) async throws -> [ExportItemRecord]
    func exportJobIntent(job: JobID) async throws -> ExportJobIntent?
    /// The recipe of exactly this revision of this variant (head or not; revisions are immutable).
    func frozenRecipe(revisionID: RevisionID, variantID: VariantID) async throws -> FrozenRecipe?
    /// S21e: the descriptive metadata of these revisions (any count; read in bounded slices), in no
    /// particular order. A revision that does not exist is omitted. A catalog without the
    /// descriptive tables returns nothing (no revision of it can set a value). A stored set that
    /// cannot be decoded throws: an item never exports the file's values in place of a damaged set.
    func frozenDescriptives(_ revisions: [FrozenRevisionKey]) async throws -> [FrozenDescriptive]

    // MARK: S21d (locations, grants, exported files)
    /// Which of these collision keys (NFC + case fold of `<subpath>/<name>`) are reserved at
    /// `location` by a pending, promoting or failed item.
    func reservedOutputKeys(location: ExportOutputLocation, names: [String]) async throws -> Set<String>
    /// `EEXIST` at the rename: the next free suffix in the item's own folder.
    func reallocateExportName(job: JobID, itemID: Int64, occupied: ExportOccupiedNames) async throws -> String
    /// Retry with per-folder listings (names are kept unless they now collide in their folder).
    func retryExportJob(_ command: ExportJobCommand, occupied: ExportOccupiedNames) async throws -> ExportJobSummary
    func retryExportItem(_ command: ExportJobCommand, itemID: Int64, occupied: ExportOccupiedNames) async throws -> ExportJobSummary
    /// The distinct folders of a job's items (bounded).
    func exportLocations(job: JobID) async throws -> [ExportOutputLocation]
    /// Every recorded folder root (chosen folders and grants), newest first, at most `limit`.
    func outputRoots(limit: Int) async throws -> [OutputRootRecord]
    /// The "same folder as original" grant row of a source root (revoked rows included), or nil.
    func sourceFolderGrant(sourceRoot: SourceRootID) async throws -> OutputRootRecord?
    /// Records (or replaces in place) the write grant of a source root; returns the row.
    func recordSourceFolderGrant(_ grant: SourceFolderGrant) async throws -> OutputRootRecord
    /// Revokes a grant (the bookmark becomes ``OutputRootRecord/revokedBookmark``); false when
    /// there was none. Items that still reference it fail with "write permission was revoked".
    func revokeSourceFolderGrant(sourceRoot: SourceRootID) async throws -> Bool
    /// For each candidate, whether a `succeeded` export output of this catalog has its name (NFC +
    /// case fold), size and SHA-256 (C21-16: Synchronize Folder never offers those as new photos).
    func exportedOutputMatches(_ candidates: [ExportedFileCandidate]) async throws -> [Bool]

    // MARK: Batch B1-G (Resume after the original's folder changed; batch B1-E decision 5)
    /// Moves a `pending` item of the running job to `location` — the "same folder as original"
    /// grant folder its original is in **now** — and gives it a free name there: its plain name
    /// when that is free in `occupied` (the new folder's listing) and unreserved, else the next
    /// suffix. The same compare-and-set as ``failExportItem(job:generation:itemID:attempt:code:detail:)``
    /// (`pending`, this attempt, the job `running` at `generation`); both the item's present root
    /// and the new one must be source-folder grants. Returns the item as stored; nothing else of
    /// it changes. The frozen intent is not changed (a `sameAsOriginal` configuration names no folder).
    func relocateExportItem(
        job: JobID, generation: Int64, itemID: Int64, attempt: Int, location: ExportOutputLocation, occupied: ExportOccupiedNames
    ) async throws -> ExportItemRecord
}

/// Defaults for stores that predate S21d (test doubles): one destination folder per job, no grants.
extension ExportStore {
    /// A store without grants has no "same folder as original" items to move.
    public func relocateExportItem(
        job: JobID, generation: Int64, itemID: Int64, attempt: Int, location: ExportOutputLocation, occupied: ExportOccupiedNames
    ) async throws -> ExportItemRecord {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "this catalog cannot move an export item to another folder")
    }

    public func reservedOutputKeys(location: ExportOutputLocation, names: [String]) async throws -> Set<String> {
        let keys = names.map { OutputNaming.collisionKey($0, subpath: location.subpath) }
        return try await reservedOutputKeys(root: location.rootID, keys: keys)
    }

    public func reallocateExportName(job: JobID, itemID: Int64, occupied: ExportOccupiedNames) async throws -> String {
        try await reallocateExportName(job: job, itemID: itemID, occupiedKeys: occupied.union)
    }

    public func retryExportJob(_ command: ExportJobCommand, occupied: ExportOccupiedNames) async throws -> ExportJobSummary {
        try await retryExportJob(command, occupiedKeys: occupied.union)
    }

    public func retryExportItem(_ command: ExportJobCommand, itemID: Int64, occupied: ExportOccupiedNames) async throws -> ExportJobSummary {
        try await retryExportItem(command, itemID: itemID, occupiedKeys: occupied.union)
    }

    public func exportLocations(job: JobID) async throws -> [ExportOutputLocation] {
        guard let root = try await exportJobSummary(job: job)?.destinationRootID else { return [] }
        return [ExportOutputLocation(rootID: root, subpath: nil)]
    }

    public func outputRoots(limit: Int) async throws -> [OutputRootRecord] { [] }

    public func sourceFolderGrant(sourceRoot: SourceRootID) async throws -> OutputRootRecord? { nil }

    public func recordSourceFolderGrant(_ grant: SourceFolderGrant) async throws -> OutputRootRecord {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "this catalog store cannot record folder grants")
    }

    public func revokeSourceFolderGrant(sourceRoot: SourceRootID) async throws -> Bool { false }

    public func frozenDescriptives(_ revisions: [FrozenRevisionKey]) async throws -> [FrozenDescriptive] { [] }

    public func exportedOutputMatches(_ candidates: [ExportedFileCandidate]) async throws -> [Bool] {
        Array(repeating: false, count: candidates.count)
    }
}
