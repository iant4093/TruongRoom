import Foundation
import PhotoDomain

// Catalog-side backup, restore, migration and storage-GC contracts (S05b brief sections 2–6).
// PhotoCatalog implements them (the only GRDB/SQL owner); PhotoApplication's BackupRunner,
// RestoreCoordinator, MigrationCoordinator and StorageOptimizer orchestrate them with the file
// side (``BackupDestinationAccess``, PhotoFiles).

/// One `backup_manifests` row as the app sees it.
public struct BackupRunRecord: Sendable, Hashable {
    public let backupID: BackupID
    public let sourceCatalogID: CatalogID
    public let sourceSequence: Int64
    public let sourceSchemaVersion: Int64
    public let reason: BackupReason
    public let state: BackupRunState
    public let setName: String
    public let destinationDisplay: String
    public let databaseBytes: Int64?
    public let databaseSHA256: SHA256Digest?
    public let manifestSHA256: SHA256Digest?
    public let artifactCount: Int64?
    public let artifactBytes: Int64?
    public let errorCode: String?
    /// Informational wall times (document 26 item 2).
    public let startedAt: Date
    public let finishedAt: Date?

    public init(
        backupID: BackupID, sourceCatalogID: CatalogID, sourceSequence: Int64, sourceSchemaVersion: Int64, reason: BackupReason,
        state: BackupRunState, setName: String, destinationDisplay: String, databaseBytes: Int64?, databaseSHA256: SHA256Digest?,
        manifestSHA256: SHA256Digest?, artifactCount: Int64?, artifactBytes: Int64?, errorCode: String?, startedAt: Date, finishedAt: Date?
    ) {
        self.backupID = backupID
        self.sourceCatalogID = sourceCatalogID
        self.sourceSequence = sourceSequence
        self.sourceSchemaVersion = sourceSchemaVersion
        self.reason = reason
        self.state = state
        self.setName = setName
        self.destinationDisplay = destinationDisplay
        self.databaseBytes = databaseBytes
        self.databaseSHA256 = databaseSHA256
        self.manifestSHA256 = manifestSHA256
        self.artifactCount = artifactCount
        self.artifactBytes = artifactBytes
        self.errorCode = errorCode
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

/// What a run needs before it pins anything (brief section 2.3 step 1).
public struct BackupPreflightFacts: Sendable, Hashable {
    /// `page_count × page_size` of the live database.
    public let databaseBytes: Int64
    /// Every `artifacts` row (all are reachable: no pruning in R1).
    public let artifacts: [BackupArtifactRow]
    public let committedSequence: CatalogSequence

    public init(databaseBytes: Int64, artifacts: [BackupArtifactRow], committedSequence: CatalogSequence) {
        self.databaseBytes = databaseBytes
        self.artifacts = artifacts
        self.committedSequence = committedSequence
    }
}

/// The `running` row a run inserts together with its pins.
public struct BackupStart: Sendable, Hashable {
    public let backupID: BackupID
    public let reason: BackupReason
    public let setName: BackupSetName
    public let destinationDisplay: String
    public let startedAt: Date

    public init(backupID: BackupID, reason: BackupReason, setName: BackupSetName, destinationDisplay: String, startedAt: Date) {
        self.backupID = backupID
        self.reason = reason
        self.setName = setName
        self.destinationDisplay = destinationDisplay
        self.startedAt = startedAt
    }
}

/// Progress of the database copy (SQLite backup API pages).
public struct BackupCopyProgress: Sendable, Hashable {
    public let copiedPages: Int
    public let totalPages: Int

    public init(copiedPages: Int, totalPages: Int) {
        self.copiedPages = copiedPages
        self.totalPages = totalPages
    }

    public var fraction: Double { totalPages > 0 ? Double(copiedPages) / Double(totalPages) : 0 }
}

/// What the snapshot copy holds (the `S` of brief section 2.3).
public struct SnapshotCopyResult: Sendable, Hashable {
    public let catalogID: CatalogID
    public let sourceSequence: CatalogSequence
    public let schemaVersion: Int64
    public let minimumReader: Int64
    public let minimumWriter: Int64
    /// Pins inserted for this run (0 for a pre-migration copy, which writes nothing live).
    public let pinnedArtifacts: Int
    public let pages: Int

    public init(
        catalogID: CatalogID, sourceSequence: CatalogSequence, schemaVersion: Int64, minimumReader: Int64, minimumWriter: Int64,
        pinnedArtifacts: Int, pages: Int
    ) {
        self.catalogID = catalogID
        self.sourceSequence = sourceSequence
        self.schemaVersion = schemaVersion
        self.minimumReader = minimumReader
        self.minimumWriter = minimumWriter
        self.pinnedArtifacts = pinnedArtifacts
        self.pages = pages
    }
}

/// Step 9: the live row becomes `complete` and its pins are released, in one transaction.
public struct BackupCompletion: Sendable, Hashable {
    public let backupID: BackupID
    public let databaseBytes: Int64
    public let databaseSHA256: SHA256Digest
    public let manifestSHA256: SHA256Digest
    public let artifactCount: Int64
    public let artifactBytes: Int64
    public let finishedAt: Date

    public init(
        backupID: BackupID, databaseBytes: Int64, databaseSHA256: SHA256Digest, manifestSHA256: SHA256Digest, artifactCount: Int64,
        artifactBytes: Int64, finishedAt: Date
    ) {
        self.backupID = backupID
        self.databaseBytes = databaseBytes
        self.databaseSHA256 = databaseSHA256
        self.manifestSHA256 = manifestSHA256
        self.artifactCount = artifactCount
        self.artifactBytes = artifactBytes
        self.finishedAt = finishedAt
    }
}

/// The GC mark of brief section 5, read in one writer access.
public struct StorageMarkFacts: Sendable, Hashable {
    /// Every `artifacts` row and its recorded length.
    public let registered: [SHA256Digest: Int64]
    /// Every `backup_artifacts` pin.
    public let pinned: Set<SHA256Digest>
    /// The tables whose artifact references the mark covers (the GC registry; V57).
    public let registry: [String]

    public init(registered: [SHA256Digest: Int64], pinned: Set<SHA256Digest>, registry: [String]) {
        self.registered = registered
        self.pinned = pinned
        self.registry = registry
    }
}

/// The result of re-checking and removing candidates under the writer.
public struct StorageSweepOutcome: Sendable, Hashable {
    public let removed: [SHA256Digest]
    public let keptOnRecheck: [SHA256Digest]
    public let failures: Int

    public init(removed: [SHA256Digest], keptOnRecheck: [SHA256Digest], failures: Int) {
        self.removed = removed
        self.keptOnRecheck = keptOnRecheck
        self.failures = failures
    }
}

/// The live catalog's backup tables (schema ≥ 5). Writes are refused on read-only sessions
/// (`permissionDenied` / `readOnlyCatalog`) before the database is touched.
public protocol BackupCatalogStore: AnyObject, Sendable {
    func backupSettings() async throws -> BackupSettings
    /// One `backup.configure` command (no history event, no generation change).
    func saveBackupSettings(_ settings: BackupSettings, commandID: CommandID) async throws
    /// This catalog's runs, newest first (rows of other catalog IDs, e.g. copied by a restore,
    /// are not this catalog's chain).
    func backupRuns(limit: Int) async throws -> [BackupRunRecord]
    func newestCompleteBackup() async throws -> BackupRunRecord?
    func runningBackup() async throws -> BackupRunRecord?
    func committedSequence() async throws -> CatalogSequence
    func backupPreflight() async throws -> BackupPreflightFacts
    /// Steps 2–3 (C-2): in one writer access, starts the snapshot read S and commits the
    /// `running` row with a pin per artifact row; then copies S with the SQLite backup API into
    /// the existing empty file at `databaseURL` (`pagesPerStep` per step; `shouldContinue`
    /// false cancels), converts it to `journal_mode=DELETE`, closes it and ends the read.
    /// `atFirstStep` runs once after the first step (barrier BK2).
    func pinAndCopySnapshot(
        _ start: BackupStart, into databaseURL: URL, pagesPerStep: Int32,
        shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool, atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult
    /// Step 9: `complete` with hashes and sizes; this run's pins are deleted.
    func completeBackup(_ completion: BackupCompletion) async throws
    /// `failed` (with a code), `cancelled` or `abandoned`; this run's pins are deleted.
    func endBackup(_ backupID: BackupID, as state: BackupRunState, errorCode: PhotoErrorCode?, at time: Date) async throws
    /// The GC mark (brief section 5), read fresh inside one writer access.
    func storageMark() async throws -> StorageMarkFacts
    /// Re-checks each candidate under the writer (batches of ≤256) and calls `remove` only for a
    /// hash that is still neither registered, pinned nor in `active`. `remove` re-checks the file
    /// itself and returns false when it kept it (modified since the plan: re-referenced).
    func sweepUnreferenced(
        _ candidates: [SHA256Digest], active: Set<SHA256Digest>, remove: @escaping @Sendable (SHA256Digest) throws -> Bool
    ) async throws -> StorageSweepOutcome
}

/// What an existing package's database declares (read-only inspection).
public struct CatalogInspectionFacts: Sendable, Hashable {
    public enum State: Sendable, Hashable {
        case current
        case pendingMigration
        case newer(readable: Bool)
    }

    public let catalogID: CatalogID
    public let schemaVersion: Int64
    public let minimumReader: Int64
    public let minimumWriter: Int64
    public let committedSequence: CatalogSequence
    public let state: State
    /// The schema version this build writes.
    public let currentVersion: Int64

    public init(
        catalogID: CatalogID, schemaVersion: Int64, minimumReader: Int64, minimumWriter: Int64, committedSequence: CatalogSequence,
        state: State, currentVersion: Int64
    ) {
        self.catalogID = catalogID
        self.schemaVersion = schemaVersion
        self.minimumReader = minimumReader
        self.minimumWriter = minimumWriter
        self.committedSequence = committedSequence
        self.state = state
        self.currentVersion = currentVersion
    }
}

/// Facts read independently from a backup set's `catalog.sqlite` (read-only open).
public struct BackupDatabaseFacts: Sendable, Hashable {
    public let catalogID: CatalogID
    public let schemaVersion: Int64
    public let minimumReader: Int64
    public let minimumWriter: Int64
    public let committedSequence: Int64
    public let artifacts: [BackupArtifactRow]
    public let assetCount: Int
    /// File header bytes 18/19 (1 = rollback journal, the required DELETE mode).
    public let headerVersions: [UInt8]
    public let integrityOK: Bool
    public let foreignKeysOK: Bool

    public init(
        catalogID: CatalogID, schemaVersion: Int64, minimumReader: Int64, minimumWriter: Int64, committedSequence: Int64,
        artifacts: [BackupArtifactRow], assetCount: Int, headerVersions: [UInt8], integrityOK: Bool, foreignKeysOK: Bool
    ) {
        self.catalogID = catalogID
        self.schemaVersion = schemaVersion
        self.minimumReader = minimumReader
        self.minimumWriter = minimumWriter
        self.committedSequence = committedSequence
        self.artifacts = artifacts
        self.assetCount = assetCount
        self.headerVersions = headerVersions
        self.integrityOK = integrityOK
        self.foreignKeysOK = foreignKeysOK
    }
}

/// The identity changes of a restored database (brief section 3 step 5, C-6).
public struct RestoreFinalization: Sendable, Hashable {
    public let newCatalogID: CatalogID
    public let restoreID: RestoreID
    public let sourceCatalogID: CatalogID
    public let sourceBackupID: BackupID
    public let sourceSequence: Int64
    public let recordedAt: Date

    public init(
        newCatalogID: CatalogID, restoreID: RestoreID, sourceCatalogID: CatalogID, sourceBackupID: BackupID, sourceSequence: Int64,
        recordedAt: Date
    ) {
        self.newCatalogID = newCatalogID
        self.restoreID = restoreID
        self.sourceCatalogID = sourceCatalogID
        self.sourceBackupID = sourceBackupID
        self.sourceSequence = sourceSequence
        self.recordedAt = recordedAt
    }
}

public struct RestoreFinalizationResult: Sendable, Hashable {
    public let schemaVersion: Int64
    public let abandonedRuns: Int
    /// False below schema 5 (no `catalog_events` table: no lineage, a stated limit).
    public let lineageRecorded: Bool

    public init(schemaVersion: Int64, abandonedRuns: Int, lineageRecorded: Bool) {
        self.schemaVersion = schemaVersion
        self.abandonedRuns = abandonedRuns
        self.lineageRecorded = lineageRecorded
    }
}

/// The verified pre-migration set a migration records (`migrated` event, a `complete` row).
public struct PreMigrationRecord: Sendable, Hashable {
    public let backupID: BackupID
    public let setName: BackupSetName
    public let destinationDisplay: String
    public let sourceSequence: Int64
    public let sourceSchemaVersion: Int64
    public let databaseBytes: Int64
    public let databaseSHA256: SHA256Digest
    public let manifestSHA256: SHA256Digest
    public let artifactCount: Int64
    public let artifactBytes: Int64
    public let startedAt: Date
    public let finishedAt: Date

    public init(
        backupID: BackupID, setName: BackupSetName, destinationDisplay: String, sourceSequence: Int64, sourceSchemaVersion: Int64,
        databaseBytes: Int64, databaseSHA256: SHA256Digest, manifestSHA256: SHA256Digest, artifactCount: Int64, artifactBytes: Int64,
        startedAt: Date, finishedAt: Date
    ) {
        self.backupID = backupID
        self.setName = setName
        self.destinationDisplay = destinationDisplay
        self.sourceSequence = sourceSequence
        self.sourceSchemaVersion = sourceSchemaVersion
        self.databaseBytes = databaseBytes
        self.databaseSHA256 = databaseSHA256
        self.manifestSHA256 = manifestSHA256
        self.artifactCount = artifactCount
        self.artifactBytes = artifactBytes
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

public struct CatalogMigrationResult: Sendable, Hashable {
    public let fromVersion: Int64
    public let toVersion: Int64

    public init(fromVersion: Int64, toVersion: Int64) {
        self.fromVersion = fromVersion
        self.toVersion = toVersion
    }
}

/// Package-level database operations that need no open session (PhotoCatalog).
public protocol CatalogMaintenance: Sendable {
    /// Version gates on a short-lived read-only connection (nothing is written).
    func inspect(_ paths: CatalogPackagePaths) async throws -> CatalogInspectionFacts
    /// The pre-migration snapshot: a read-only open of the old schema copied with the backup
    /// API into the existing empty file at `databaseURL` (no pins, nothing live is written).
    func copyReadOnlySnapshot(
        of paths: CatalogPackagePaths, into databaseURL: URL, pagesPerStep: Int32,
        shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool, atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult
    /// Runs the registered migrations (one GRDB transaction per version; a failed step rolls
    /// back to the previous version, C-5) under the held writer lease, then records the
    /// `migrated` event and the verified pre-migration set (schema ≥ 5), checkpoints and closes.
    func migrate(_ paths: CatalogPackagePaths, lease: any CatalogWriterLease, backup: PreMigrationRecord) async throws -> CatalogMigrationResult
    /// Facts of a backup set's database (read-only; integrity, foreign keys, version gates).
    func inspectBackupDatabase(at url: URL) async throws -> BackupDatabaseFacts
    /// A private writable open of a restored database copy: new catalog ID, `running` rows
    /// abandoned and their pins deleted, the `restored` event (schema ≥ 5); integrity and
    /// foreign-key checks; WAL; checkpoint(TRUNCATE); close.
    func finalizeRestoredDatabase(at url: URL, _ finalization: RestoreFinalization) async throws -> RestoreFinalizationResult

    /// After the finalized copy is installed as the new package's `catalog.sqlite`: one open and
    /// close with the catalog's own connection settings, so the file is left as a closed catalog
    /// is left (its `-wal`/`-shm` pair present) and a read-only open works.
    func settleInstalledDatabase(at url: URL) async throws
}

/// Encodes and strictly decodes `backup-manifest.json` (PhotoParsers through PhotoCatalog).
public protocol BackupManifestCodec: Sendable {
    func encode(_ manifest: BackupManifestRecord) throws -> Data
    /// A malformed or unsupported manifest is `integrityFailure` / `unsupportedFormat`.
    func decode(_ bytes: Data) throws -> BackupManifestRecord
}
