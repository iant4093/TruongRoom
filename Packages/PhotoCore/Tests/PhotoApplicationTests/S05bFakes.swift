import Foundation
import PhotoContracts
import PhotoDomain

/// In-memory fakes of the S05b file, catalog and codec contracts for the runner's protocol
/// tests (order, resume, abandon, cleanup, retention). The real file and catalog layers are
/// tested in PhotoFilesTests/PhotoCatalogTests, and end to end by the DurabilityHost and the
/// Release real-use runs.
final class BackupCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) { lock.lock(); entries.append(entry); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    func contains(_ prefix: String) -> Bool { all.contains { $0.hasPrefix(prefix) } }
}

// The digest is ImportFakes' FakeDigester (deterministic, not SHA-256; the runner only compares its own outputs).

/// Encodes a manifest as its backup ID's bytes and keeps the record (round trip only).
final class FakeManifestCodec: BackupManifestCodec, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [Data: BackupManifestRecord] = [:]
    func encode(_ manifest: BackupManifestRecord) throws -> Data {
        let key = Data(manifest.backupID.description.utf8)
        lock.lock(); records[key] = manifest; lock.unlock()
        return key
    }
    func decode(_ bytes: Data) throws -> BackupManifestRecord {
        lock.lock(); defer { lock.unlock() }
        guard let record = records[bytes] else { throw PhotoError(.integrityFailure, safeDiagnostic: "unknown manifest") }
        return record
    }
}

/// The file layer as a dictionary of folders.
final class FakeBackupFiles: BackupDestinationAccess, @unchecked Sendable {
    struct Folder {
        var seal: SHA256Digest?
        var manifest: Data?
        var artifacts = 0
    }

    let log: BackupCallLog
    private let lock = NSLock()
    var free: Int64? = 1 << 40
    var chainExists = false
    var staging: [BackupID: Folder] = [:]
    var sets: [BackupSetName: Folder] = [:]
    var copyError: PhotoError?
    let destination = URL(fileURLWithPath: "/fake/destination", isDirectory: true)
    var chainLocation: BackupChainLocation {
        BackupChainLocation(destination: destination, chain: destination.appending(path: "TruongRoom Backups/C id", directoryHint: .isDirectory))
    }

    init(log: BackupCallLog) { self.log = log }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    static func id(of url: URL) -> BackupID? {
        if let name = BackupSetName(parsing: url.lastPathComponent) { return name.backupID }
        return try? BackupID(string: url.lastPathComponent)
    }

    /// What the fake destination volume "measures" (APFS unless a test sets exFAT-like limits).
    var volume: BackupVolumeCapabilities = .apfs

    func assess(destination: URL, catalogPackage: URL?) throws -> BackupDestinationAssessment {
        BackupDestinationAssessment(verdict: .allowed, facts: [:], volume: locked { volume })
    }

    func probeVolume(at folder: URL) throws -> BackupVolumeCapabilities {
        log.append("probe")
        return locked { volume }
    }

    func freeBytes(at url: URL) -> Int64? { locked { free } }
    func fileSize(at url: URL) throws -> Int64? { 4096 }

    func chain(in destination: URL, catalogID: CatalogID, catalogName: String, create: Bool) throws -> BackupChainLocation? {
        log.append("chain(create: \(create))")
        return try locked {
            if create { chainExists = true }
            return chainExists ? chainLocation : nil
        }
    }

    func listSets(in chain: BackupChainLocation) throws -> [BackupSetEntry] {
        locked { sets.keys.sorted().map { BackupSetEntry(name: $0, url: chain.setFolder($0)) } }
    }

    func discoverSets(under folder: URL) throws -> [BackupSetEntry] { try listSets(in: chainLocation) }

    func prepareStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> URL {
        log.append("prepareStaging")
        locked { staging[backupID] = Folder() }
        return chain.stagingFolder(backupID)
    }

    func sealDatabase(in folder: URL) throws -> (sha256: SHA256Digest, bytes: Int64) {
        log.append("seal")
        let id = Self.id(of: folder)!
        let digest = FakeDigester().sha256(of: Data(id.description.utf8))
        locked { staging[id]?.seal = digest }
        return (digest, 4096)
    }

    func checkDatabaseSeal(in folder: URL) throws -> (sha256: SHA256Digest, bytes: Int64)? {
        locked {
            guard let id = Self.id(of: folder) else { return nil }
            if let seal = staging[id]?.seal { return (seal, 4096) }
            if let entry = sets.first(where: { $0.key.backupID == id }), let seal = entry.value.seal { return (seal, 4096) }
            return nil
        }
    }

    func copyArtifacts(
        _ rows: [BackupArtifactRow], into folder: URL, livePackage: CatalogPackagePaths, previousSet: URL?,
        volume: BackupVolumeCapabilities, isCancelled: @escaping @Sendable () -> Bool, progress: @escaping @Sendable (Int, Int) -> Void,
        afterFirst: @escaping @Sendable () -> Void
    ) throws -> ArtifactCopyReport {
        log.append("copyArtifacts(previous: \(previousSet != nil))")
        if let copyError = locked({ copyError }) { throw copyError }
        let id = Self.id(of: folder)!
        locked { staging[id]?.artifacts = rows.count }
        afterFirst()
        progress(rows.count, rows.count)
        let linked = previousSet == nil || !volume.hardLinks ? 0 : Int64(rows.count)
        return ArtifactCopyReport(count: Int64(rows.count), totalBytes: rows.reduce(0) { $0 + $1.byteLength }, linked: linked,
                                  copied: Int64(rows.count) - linked, alreadyPresent: 0, linkFallbacks: 0)
    }

    func writeManifest(_ bytes: Data, into folder: URL) throws -> SHA256Digest {
        log.append("writeManifest")
        let id = Self.id(of: folder)!
        locked { staging[id]?.manifest = bytes }
        return FakeDigester().sha256(of: bytes)
    }

    func readManifest(in folder: URL) throws -> Data {
        try locked {
            let id = Self.id(of: folder)!
            if let bytes = staging[id]?.manifest ?? sets.first(where: { $0.key.backupID == id })?.value.manifest { return bytes }
            throw PhotoError(.integrityFailure, safeDiagnostic: "no manifest")
        }
    }

    func checkSetFiles(
        in folder: URL, rows: [BackupArtifactRow], codecs: [String: any ArtifactFormatCodec], lockedFileModes: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> BackupSetFileCheck {
        log.append("checkSetFiles")
        return try locked {
            let id = Self.id(of: folder)!
            guard let seal = staging[id]?.seal ?? sets.first(where: { $0.key.backupID == id })?.value.seal else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "no database")
            }
            return BackupSetFileCheck(databaseSHA256: seal, databaseBytes: 4096, artifactsChecked: rows.count, decodedByCodec: 0,
                                      unexpectedEntries: [], partials: 0)
        }
    }

    func publish(staging folder: URL, in chain: BackupChainLocation, as name: BackupSetName, volume: BackupVolumeCapabilities) throws -> URL {
        log.append(volume.exclusiveRename ? "publish" : "publish(plain)")
        if locked({ sets[name] != nil }) { throw PhotoError(.integrityFailure, safeDiagnostic: "name taken") }
        locked {
            sets[name] = staging.removeValue(forKey: name.backupID)
        }
        return chain.setFolder(name)
    }

    func publishedSet(in chain: BackupChainLocation, backupID: BackupID) throws -> URL? {
        locked { sets.keys.first { $0.backupID == backupID }.map { chain.setFolder($0) } }
    }

    func cleanStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> BackupCleanupReport {
        log.append("cleanStaging(\(backupID))")
        locked { _ = staging.removeValue(forKey: backupID) }
        return BackupCleanupReport(removedFiles: 1)
    }

    func cleanStaleStaging(in chain: BackupChainLocation, except running: BackupID?) throws -> BackupCleanupReport {
        log.append("cleanStaleStaging")
        return BackupCleanupReport()
    }

    func retire(_ set: BackupSetEntry, in chain: BackupChainLocation, volume: BackupVolumeCapabilities, afterRename: @escaping @Sendable () -> Void) throws -> BackupCleanupReport {
        log.append("retire(\(set.name.rawValue))")
        locked { _ = sets.removeValue(forKey: set.name) }
        afterRename()
        return BackupCleanupReport()
    }

    func finishTrash(in chain: BackupChainLocation) throws -> BackupCleanupReport {
        log.append("finishTrash")
        return BackupCleanupReport()
    }
}

/// The catalog's backup tables in memory.
final class FakeBackupStore: BackupCatalogStore, @unchecked Sendable {
    let log: BackupCallLog
    let catalogID: CatalogID
    private let lock = NSLock()
    var runs: [BackupID: BackupRunRecord] = [:]
    var committed: Int64 = 42
    var settings = BackupSettings.defaults
    let artifacts: [BackupArtifactRow]

    init(log: BackupCallLog, catalogID: CatalogID, artifacts: [BackupArtifactRow]) {
        self.log = log
        self.catalogID = catalogID
        self.artifacts = artifacts
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func record(_ id: BackupID, reason: BackupReason, state: BackupRunState, name: BackupSetName, sequence: Int64) -> BackupRunRecord {
        BackupRunRecord(
            backupID: id, sourceCatalogID: catalogID, sourceSequence: sequence, sourceSchemaVersion: 5, reason: reason, state: state,
            setName: name.rawValue, destinationDisplay: "Disk", databaseBytes: nil, databaseSHA256: nil, manifestSHA256: nil, artifactCount: nil,
            artifactBytes: nil, errorCode: nil, startedAt: name.createdAt, finishedAt: nil
        )
    }

    func backupSettings() async throws -> BackupSettings { locked { settings } }
    func saveBackupSettings(_ settings: BackupSettings, commandID: CommandID) async throws { locked { self.settings = settings } }
    func backupRuns(limit: Int) async throws -> [BackupRunRecord] { locked { Array(runs.values) } }
    func newestCompleteBackup() async throws -> BackupRunRecord? {
        locked { runs.values.filter { $0.state == .complete }.max { $0.sourceSequence < $1.sourceSequence } }
    }
    func runningBackup() async throws -> BackupRunRecord? { locked { runs.values.first { $0.state == .running } } }
    func committedSequence() async throws -> CatalogSequence { try CatalogSequence(locked { committed }) }
    func backupPreflight() async throws -> BackupPreflightFacts {
        BackupPreflightFacts(databaseBytes: 4096, artifacts: artifacts, committedSequence: try CatalogSequence(locked { committed }))
    }

    func pinAndCopySnapshot(
        _ start: BackupStart, into databaseURL: URL, pagesPerStep: Int32, shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool,
        atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult {
        log.append("pin")
        let sequence = locked { () -> Int64 in
            runs[start.backupID] = record(start.backupID, reason: start.reason, state: .running, name: start.setName, sequence: committed)
            return committed
        }
        atFirstStep()
        guard shouldContinue(BackupCopyProgress(copiedPages: 1, totalPages: 2)) else {
            throw PhotoError(.cancelled, safeDiagnostic: "cancelled")
        }
        return SnapshotCopyResult(catalogID: catalogID, sourceSequence: try CatalogSequence(sequence), schemaVersion: 5, minimumReader: 1,
                                  minimumWriter: 5, pinnedArtifacts: artifacts.count, pages: 2)
    }

    func completeBackup(_ completion: BackupCompletion) async throws {
        log.append("complete")
        try locked {
            guard let run = runs[completion.backupID], run.state == .running else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "not running")
            }
            runs[completion.backupID] = BackupRunRecord(
                backupID: run.backupID, sourceCatalogID: run.sourceCatalogID, sourceSequence: run.sourceSequence, sourceSchemaVersion: 5,
                reason: run.reason, state: .complete, setName: run.setName, destinationDisplay: run.destinationDisplay,
                databaseBytes: completion.databaseBytes, databaseSHA256: completion.databaseSHA256, manifestSHA256: completion.manifestSHA256,
                artifactCount: completion.artifactCount, artifactBytes: completion.artifactBytes, errorCode: nil, startedAt: run.startedAt,
                finishedAt: completion.finishedAt
            )
        }
    }

    func endBackup(_ backupID: BackupID, as state: BackupRunState, errorCode: PhotoErrorCode?, at time: Date) async throws {
        log.append("end(\(state.rawValue)\(errorCode.map { ":" + $0.rawValue } ?? ""))")
        locked {
            guard let run = runs[backupID], run.state == .running else { return }
            runs[backupID] = BackupRunRecord(
                backupID: run.backupID, sourceCatalogID: run.sourceCatalogID, sourceSequence: run.sourceSequence, sourceSchemaVersion: 5,
                reason: run.reason, state: state, setName: run.setName, destinationDisplay: run.destinationDisplay, databaseBytes: nil,
                databaseSHA256: nil, manifestSHA256: nil, artifactCount: nil, artifactBytes: nil, errorCode: errorCode?.rawValue,
                startedAt: run.startedAt, finishedAt: time
            )
        }
    }

    func storageMark() async throws -> StorageMarkFacts {
        StorageMarkFacts(registered: Dictionary(uniqueKeysWithValues: artifacts.map { ($0.hash, $0.byteLength) }), pinned: [], registry: [])
    }

    func sweepUnreferenced(_ candidates: [SHA256Digest], active: Set<SHA256Digest>, remove: @escaping @Sendable (SHA256Digest) throws -> Bool)
        async throws -> StorageSweepOutcome {
        var removed: [SHA256Digest] = []
        var kept: [SHA256Digest] = []
        for hash in candidates where !active.contains(hash) && !artifacts.contains(where: { $0.hash == hash }) {
            if try remove(hash) { removed.append(hash) } else { kept.append(hash) }
        }
        return StorageSweepOutcome(removed: removed, keptOnRecheck: kept, failures: 0)
    }
}

/// Database facts consistent with whatever the fake store copied.
final class FakeMaintenance: CatalogMaintenance, @unchecked Sendable {
    let log: BackupCallLog
    let catalogID: CatalogID
    let artifacts: [BackupArtifactRow]
    var sequence: Int64 = 42
    var schema: Int64 = 5

    init(log: BackupCallLog, catalogID: CatalogID, artifacts: [BackupArtifactRow]) {
        self.log = log
        self.catalogID = catalogID
        self.artifacts = artifacts
    }

    func inspect(_ paths: CatalogPackagePaths) async throws -> CatalogInspectionFacts {
        CatalogInspectionFacts(catalogID: catalogID, schemaVersion: schema, minimumReader: 1, minimumWriter: schema,
                               committedSequence: try CatalogSequence(sequence), state: schema < 5 ? .pendingMigration : .current, currentVersion: 5)
    }

    func copyReadOnlySnapshot(
        of paths: CatalogPackagePaths, into databaseURL: URL, pagesPerStep: Int32, shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool,
        atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult {
        log.append("readOnlyCopy")
        atFirstStep()
        return SnapshotCopyResult(catalogID: catalogID, sourceSequence: try CatalogSequence(sequence), schemaVersion: schema, minimumReader: 1,
                                  minimumWriter: schema, pinnedArtifacts: 0, pages: 2)
    }

    func migrate(_ paths: CatalogPackagePaths, lease: any CatalogWriterLease, backup: PreMigrationRecord) async throws -> CatalogMigrationResult {
        log.append("migrate")
        return CatalogMigrationResult(fromVersion: schema, toVersion: 5)
    }

    func inspectBackupDatabase(at url: URL) async throws -> BackupDatabaseFacts {
        BackupDatabaseFacts(catalogID: catalogID, schemaVersion: schema, minimumReader: 1, minimumWriter: schema, committedSequence: sequence,
                            artifacts: artifacts.sorted(), assetCount: 3, headerVersions: [1, 1], integrityOK: true, foreignKeysOK: true)
    }

    func finalizeRestoredDatabase(at url: URL, _ finalization: RestoreFinalization) async throws -> RestoreFinalizationResult {
        RestoreFinalizationResult(schemaVersion: schema, abandonedRuns: 0, lineageRecorded: schema >= 5)
    }

    func settleInstalledDatabase(at url: URL) async throws {
        log.append("settle")
    }
}
