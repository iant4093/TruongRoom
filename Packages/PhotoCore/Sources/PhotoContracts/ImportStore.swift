import Foundation
import PhotoDomain

/// Document 26: "read at most 32 lightweight descriptors into memory" for batch jobs.
public enum ImportLimits {
    public static let windowSize = 32
}

/// The start of an import job: one `import.start` command that creates the `jobs` row and
/// its `source_roots` rows in one writer transaction.
public struct ImportJobStart: Sendable {
    public let jobID: JobID
    public let commandID: CommandID
    public let intent: ImportJobIntent
    /// Canonical JSON bytes of `intent`, and their SHA-256.
    public let intentBytes: Data
    public let intentHash: SHA256Digest
    /// Roots created by this start (source; Copy destination). Existing roots may be reused.
    public let roots: [SourceRootRecord]
    /// S19d: the second copy's chosen folder, when it is not recorded yet (S06's `output_roots`).
    public let outputRoots: [OutputRootRecord]

    public init(
        jobID: JobID, commandID: CommandID, intent: ImportJobIntent, intentBytes: Data, intentHash: SHA256Digest, roots: [SourceRootRecord],
        outputRoots: [OutputRootRecord] = []
    ) {
        self.jobID = jobID
        self.commandID = commandID
        self.intent = intent
        self.intentBytes = intentBytes
        self.intentHash = intentHash
        self.roots = roots
        self.outputRoots = outputRoots
    }
}

/// A discovered file to persist as an `import_items` row with its fixed command ID.
public struct NewImportItem: Sendable, Hashable {
    public let file: DiscoveredFile
    public let commandID: CommandID
    /// S19d (schema 11): the RAW + companion pair key (folder + stem, NFC + case folded) of RAWs
    /// and companion candidates; nil for every other file.
    public let pairKey: String?
    /// S19d: 1 for companion candidates (processed after every RAW of the job), else 0.
    public let phase: Int

    public init(file: DiscoveredFile, commandID: CommandID) {
        self.file = file
        self.commandID = commandID
        let name = (file.relativePath as NSString).lastPathComponent
        phase = ImportPairing.phase(fileName: name, fileClass: file.fileClass)
        pairKey = file.fileClass == .raw || phase == 1 ? ImportPairing.pairKey(relativePath: file.relativePath) : nil
    }
}

/// A pending item read in a keyset window of at most 32 (document 26).
public struct PendingImportItem: Sendable, Hashable {
    public let ordinal: Int64
    public let relativePath: String
    public let discoveredSize: Int64
    public let discoveredModificationNanoseconds: Int64?
    public let fileClass: ImportFileClass
    public let commandID: CommandID
    public let attempt: Int
    public let destinationRootID: SourceRootID?
    public let destinationRelativePath: String?
    /// S19d (schema 11): 1 for companion candidates, 0 otherwise (and on older schemas).
    public let phase: Int
    public let pairKey: String?

    public init(
        ordinal: Int64, relativePath: String, discoveredSize: Int64, discoveredModificationNanoseconds: Int64?,
        fileClass: ImportFileClass, commandID: CommandID, attempt: Int, destinationRootID: SourceRootID?,
        destinationRelativePath: String?, phase: Int = 0, pairKey: String? = nil
    ) {
        self.ordinal = ordinal
        self.relativePath = relativePath
        self.discoveredSize = discoveredSize
        self.discoveredModificationNanoseconds = discoveredModificationNanoseconds
        self.fileClass = fileClass
        self.commandID = commandID
        self.attempt = attempt
        self.destinationRootID = destinationRootID
        self.destinationRelativePath = destinationRelativePath
        self.phase = phase
        self.pairKey = pairKey
    }

    /// The keyset position of the item in processing order (phase, then ordinal).
    public var position: ImportItemPosition { ImportItemPosition(phase: phase, ordinal: ordinal) }
}

/// A position in an import job's processing order: every phase-0 item (RAWs, standalone files,
/// non-photo files) before every phase-1 item (companion candidates), each by ordinal.
public struct ImportItemPosition: Sendable, Hashable, Comparable {
    public let phase: Int
    public let ordinal: Int64

    public init(phase: Int, ordinal: Int64) {
        self.phase = phase
        self.ordinal = ordinal
    }

    public static func < (a: ImportItemPosition, b: ImportItemPosition) -> Bool {
        (a.phase, a.ordinal) < (b.phase, b.ordinal)
    }
}

/// Everything one `import.registerAsset` command writes (S03 brief section 3.3).
public struct ImportRegistration: Sendable, Hashable {
    public let ordinal: Int64
    public let commandID: CommandID
    public let intent: ImportRegistrationIntent
    public let intentBytes: Data
    public let assetID: AssetID
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let historyEventID: HistoryEventID
    public let locationID: AssetLocationID
    /// The root and relative path of the asset's primary location (the source for Add, the
    /// verified copy for Copy).
    public let locationRootID: SourceRootID
    public let locationRelativePath: String
    public let locationFacts: SourceReadFacts
    public let sourceHash: SHA256Digest
    /// Location key of the original the user chose (equals the location key for Add).
    public let sourceLocationKey: SHA256Digest
    public let metadata: SourceImageMetadata
    public let metadataJSON: Data
    public let recipe: Data
    public let recipeHash: SHA256Digest
    /// "referenced", "copied", "cloned" or "adopted" (stored as the item's outcome detail).
    public let transferDetail: String
    /// S19d: the preset step ("Import: Preset …"), one `develop.applyPreset` revision on the baseline,
    /// committed in the same transaction (base = the baseline, expected generation 0).
    public var presetStep: RevisionCommit?
    /// S19d: the metadata step ("Import: Template …"), computed inside the transaction (it resolves
    /// typed keywords there), on the head the preset step left.
    public var metadataStep: ImportMetadataStep?
    /// S19d: the second copy's outcome, recorded with the registration.
    public var secondCopy: SecondCopyOutcome?
    /// S19d: `import_items.options_note` (an ambiguous pair, a preset that was skipped …).
    public var optionsNote: String?
    /// S22b: the RAW's sidecar, read once in this item step: its report, the metadata it sets on
    /// the baseline revision and its retained bytes (`sidecar_reads`; the bytes in `retained_interchange`, `retained_sidecars` at schema 12). When
    /// its outcome applies develop settings, ``recipe`` already holds them and the baseline's
    /// history label is "Imported settings from sidecar".
    public var sidecarRead: SidecarReadRecord?
    /// A note the import report shows for this imported item (``ImportNoteCode``; stored as the item's
    /// outcome code, NULL when there is none). ADR-098 item 8: an Unsupported RAW.
    public var noteCode: ImportNoteCode?
    /// ADR-144 F1: the provenance of a sidecar baseline pinned at import (the OS RAW identity an
    /// edit's result records with its pin); written into the command's result only when
    /// `intent.baselinePin` is set.
    public var baselineProvenance: CommandProvenance?

    public init(
        ordinal: Int64, commandID: CommandID, intent: ImportRegistrationIntent, intentBytes: Data, assetID: AssetID,
        variantID: VariantID, revisionID: RevisionID, historyEventID: HistoryEventID, locationID: AssetLocationID,
        locationRootID: SourceRootID, locationRelativePath: String, locationFacts: SourceReadFacts,
        sourceHash: SHA256Digest, sourceLocationKey: SHA256Digest, metadata: SourceImageMetadata, metadataJSON: Data,
        recipe: Data, recipeHash: SHA256Digest, transferDetail: String
    ) {
        self.ordinal = ordinal
        self.commandID = commandID
        self.intent = intent
        self.intentBytes = intentBytes
        self.assetID = assetID
        self.variantID = variantID
        self.revisionID = revisionID
        self.historyEventID = historyEventID
        self.locationID = locationID
        self.locationRootID = locationRootID
        self.locationRelativePath = locationRelativePath
        self.locationFacts = locationFacts
        self.sourceHash = sourceHash
        self.sourceLocationKey = sourceLocationKey
        self.metadata = metadata
        self.metadataJSON = metadataJSON
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.transferDetail = transferDetail
    }
}

/// A non-imported item outcome.
public struct ImportItemOutcome: Sendable, Hashable {
    public let ordinal: Int64
    public let state: ImportItemState
    /// A ``PhotoErrorCode`` raw value (or nil for skipped classes).
    public let code: String?
    /// A safe, path-free detail (``PhotoErrorDetail`` name or reason).
    public let detail: String?
    public let sourceHash: SHA256Digest?
    public let sourceLocationKey: SHA256Digest?
    public let matchedAssetID: AssetID?
    /// S19d: a file copied alongside (WF-19) can have a second copy too.
    public var secondCopy: SecondCopyOutcome?
    /// S19d: `import_items.options_note`.
    public var optionsNote: String?

    public init(
        ordinal: Int64, state: ImportItemState, code: String?, detail: String?, sourceHash: SHA256Digest? = nil,
        sourceLocationKey: SHA256Digest? = nil, matchedAssetID: AssetID? = nil, secondCopy: SecondCopyOutcome? = nil,
        optionsNote: String? = nil
    ) {
        precondition(state != .pending && state != .imported, "outcome must be final and non-imported")
        self.ordinal = ordinal
        self.state = state
        self.code = code
        self.detail = detail
        self.sourceHash = sourceHash
        self.sourceLocationKey = sourceLocationKey
        self.matchedAssetID = matchedAssetID
        self.secondCopy = secondCopy
        self.optionsNote = optionsNote
    }
}

public enum ImportItemResult: Sendable, Hashable {
    case imported(ImportRegistration)
    case outcome(ImportItemOutcome)
    /// S19d: a JPEG/HEIF/XMP/THM companion attached to its RAW's asset (`import.attachSidecar`).
    case attachedSidecar(SidecarAttachment)

    public var ordinal: Int64 {
        switch self {
        case .imported(let registration): registration.ordinal
        case .outcome(let outcome): outcome.ordinal
        case .attachedSidecar(let attachment): attachment.ordinal
        }
    }
}

/// The recorded result of one registration (replayed when the command already existed).
public struct RegistrationAcknowledgement: Sendable, Hashable {
    public let ordinal: Int64
    public let result: ImportRegistrationResult
    public let sequence: CommandSequence
    public let replayed: Bool

    public init(ordinal: Int64, result: ImportRegistrationResult, sequence: CommandSequence, replayed: Bool) {
        self.ordinal = ordinal
        self.result = result
        self.sequence = sequence
        self.replayed = replayed
    }
}

/// Who holds a destination reservation.
public struct ReservationHolder: Sendable, Hashable {
    public let jobID: JobID
    public let ordinal: Int64
    public let state: ImportItemState
    public let sourceHash: SHA256Digest?

    public init(jobID: JobID, ordinal: Int64, state: ImportItemState, sourceHash: SHA256Digest?) {
        self.jobID = jobID
        self.ordinal = ordinal
        self.state = state
        self.sourceHash = sourceHash
    }
}

/// A job-level command other than start (cancel, reconcile, resume, retry failed).
public struct ImportJobCommand: Sendable, Hashable {
    public let commandID: CommandID
    public let jobID: JobID

    public init(commandID: CommandID = CommandID(), jobID: JobID) {
        self.commandID = commandID
        self.jobID = jobID
    }
}

/// The persisted import job and its items (implemented by PhotoCatalog; migration v2).
///
/// Every mutation is one writer transaction. Item registrations check the job's state and
/// generation inside that transaction, so nothing commits after a cancel (document 17).
public protocol ImportStore: AnyObject, Sendable {
    func startImportJob(_ start: ImportJobStart) async throws
    /// Inserts discovered items (≤32 per call); rows already present for the same relative
    /// path are kept unchanged (idempotent restart). Returns the number inserted.
    func appendDiscoveredItems(job: JobID, generation: Int64, items: [NewImportItem]) async throws -> Int
    func finishDiscovery(job: JobID, generation: Int64) async throws
    /// Pending items with `ordinal > after`, in ordinal order, at most `limit` (≤32).
    func pendingItems(job: JobID, after ordinal: Int64?, limit: Int) async throws -> [PendingImportItem]

    /// Writes a destination reservation in its own transaction before any copy (WF-18).
    /// Returns false when another item already holds the same destination key.
    func reserveDestination(job: JobID, generation: Int64, ordinal: Int64, rootID: SourceRootID, relativePath: String) async throws -> Bool
    func reservationHolder(rootID: SourceRootID, relativePath: String) async throws -> ReservationHolder?
    /// Moves a reservation from a non-imported item (any job) to this pending item, when the
    /// file at that name was verified to hold this item's bytes (idempotent restart).
    func takeOverReservation(from holder: ReservationHolder, toJob job: JobID, generation: Int64, ordinal: Int64) async throws -> Bool
    func clearReservation(job: JobID, generation: Int64, ordinal: Int64) async throws

    /// Commits one chunk: one command per imported item plus the outcomes of the others,
    /// all in one writer transaction guarded by `jobs.state='running' AND generation=?`.
    func commitImportResults(job: JobID, generation: Int64, results: [ImportItemResult]) async throws -> [RegistrationAcknowledgement]

    /// The asset whose primary location has this key (Add: same original seen again).
    func assetForLocation(key: SHA256Digest) async throws -> AssetID?
    /// An asset imported earlier from the same original location with the same bytes
    /// (Copy: same original seen again).
    func assetImported(fromSourceLocation key: SHA256Digest, sourceHash: SHA256Digest) async throws -> AssetID?
    /// True when some asset has this size and capture time (duplicate stage 1 prefilter).
    func hasFingerprintCandidate(byteLength: Int64, captureTime: Int64?) async throws -> Bool
    /// An asset with the same size, capture time and full SHA-256 (duplicate stage 2).
    func duplicateAsset(byteLength: Int64, captureTime: Int64?, sourceHash: SHA256Digest) async throws -> AssetID?
    /// True when a previous import item recorded this source location (Copy provenance).
    func hasImportedSourceLocation(key: SHA256Digest) async throws -> Bool

    /// Completes the job. Batch B1-H: when `importDefaults` names parts, the same transaction
    /// records the durable fact "import defaults are pending for this job"
    /// (``ImportDefaultsStepRequest``; `notNeeded` at once when the job added no photo), so a kill
    /// right after the import cannot lose the request. Nil records nothing.
    func completeImportJob(job: JobID, generation: Int64, importDefaults: ImportDefaultsParts?) async throws
    /// Cancel: a terminal, generation-bumping command. Pending items become `cancelled`;
    /// committed items stay imported (C-7).
    func cancelImportJob(_ command: ImportJobCommand) async throws -> ImportJobSummary
    /// Marks every `discovering`/`running` job `interrupted` (one command). Returns them.
    func markInterruptedJobs(commandID: CommandID) async throws -> [JobID]
    /// Resume an interrupted job: bumps the generation and returns the new summary.
    func resumeImportJob(_ command: ImportJobCommand) async throws -> ImportJobSummary
    /// Retry failed items (transferError/unavailable/failed → pending, attempt+1, same
    /// command IDs); bumps the generation and sets the job running. Returns the count.
    func retryFailedItems(_ command: ImportJobCommand) async throws -> (summary: ImportJobSummary, retried: Int)

    func importJobSummary(job: JobID) async throws -> ImportJobSummary?
    func importJobIntent(job: JobID) async throws -> ImportJobIntent?
    /// Most recent jobs first.
    func recentImportJobs(limit: Int) async throws -> [ImportJobSummary]
    /// Non-imported items for the report, in ordinal order.
    func importReportRows(job: JobID, limit: Int) async throws -> [ImportReportRow]

    func sourceRoot(id: SourceRootID) async throws -> SourceRootRecord?
    /// Every root with this role, oldest first (Copy destinations are reused per folder).
    func sourceRoots(role: SourceRootRole) async throws -> [SourceRootRecord]
    func updateSourceRootBookmark(id: SourceRootID, bookmark: Data) async throws
}

public extension ImportStore {
    /// Completes the job without asking for import defaults.
    func completeImportJob(job: JobID, generation: Int64) async throws {
        try await completeImportJob(job: job, generation: generation, importDefaults: nil)
    }
}
