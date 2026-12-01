import Foundation
import os
import PhotoContracts
import PhotoDomain

/// A cooperative cancellation flag for one backup or restore (checked before every step, page
/// batch and 1 MiB chunk).
public final class BackupCancellation: Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)
    public init() {}
    public func cancel() { flag.withLock { $0 = true } }
    public var isCancelled: Bool { flag.withLock { $0 } }
}

/// The verified catalog backup protocol (S05b brief section 2.3; document 30 "For backup: acquire
/// catalog writer briefly → register a retention pin … → create DB snapshot → release writer →
/// copy/hash referenced artifacts → write destination manifest → verify DB and all hashes → mark
/// backup complete → release live pin"), with the C-2 order (snapshot and pins in one writer
/// hold), the crash points BK1–BK9 and their resume or self-clean (section 2.5), and retention
/// (section 2.6).
///
/// One run at a time per runner; the `backup_one_running` index enforces one per catalog. Every
/// blocking file step runs on the runner's own worker, never on the main actor or the
/// cooperative pool. Failures are typed (`diskFull`, `sourceUnavailable`, `permissionDenied`,
/// `integrityFailure`, `cancelled` …); only this run's own staging folder is removed, and the
/// live row ends `failed`/`cancelled` with its pins deleted. A run never blocks editing: the
/// writer is held only for the pin transaction.
public actor BackupRunner {
    public struct Services: Sendable {
        public let files: any BackupDestinationAccess
        public let maintenance: any CatalogMaintenance
        public let manifests: any BackupManifestCodec
        public let digester: any ContentDigester
        /// Registered artifact formats (PEALPHA): verification fully decodes these.
        public let codecs: [String: any ArtifactFormatCodec]
        public let barriers: (any FaultBarrierHook)?
        public let appVersion: String
        public let appBuild: String
        public let now: @Sendable () -> Date
        /// Local days and months for retention (the app passes the current calendar).
        public let calendar: Calendar

        public init(
            files: any BackupDestinationAccess, maintenance: any CatalogMaintenance, manifests: any BackupManifestCodec,
            digester: any ContentDigester, codecs: [String: any ArtifactFormatCodec], barriers: (any FaultBarrierHook)? = nil,
            appVersion: String, appBuild: String, now: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current
        ) {
            self.files = files
            self.maintenance = maintenance
            self.manifests = manifests
            self.digester = digester
            self.codecs = codecs
            self.barriers = barriers
            self.appVersion = appVersion
            self.appBuild = appBuild
            self.now = now
            self.calendar = calendar
        }
    }

    public enum Phase: String, Sendable, Hashable {
        case preparing, copyingDatabase, copyingArtifacts, verifying, finishing, retention
    }

    public struct Progress: Sendable, Hashable {
        public let phase: Phase
        public let fraction: Double
    }

    public struct Request: Sendable {
        public let catalogID: CatalogID
        public let catalogName: String
        public let package: CatalogPackagePaths
        /// The destination folder, already under security-scoped access.
        public let destination: URL
        public let destinationDisplay: String
        public let reason: BackupReason

        public init(
            catalogID: CatalogID, catalogName: String, package: CatalogPackagePaths, destination: URL, destinationDisplay: String,
            reason: BackupReason
        ) {
            self.catalogID = catalogID
            self.catalogName = catalogName
            self.package = package
            self.destination = destination
            self.destinationDisplay = destinationDisplay
            self.reason = reason
        }
    }

    /// What a run did (for the status chip, the history list and the evidence ledger).
    public struct Outcome: Sendable, Hashable {
        public let backupID: BackupID
        public let setName: BackupSetName
        public let setURL: URL
        public let sourceSequence: Int64
        public let sourceSchemaVersion: Int64
        public let databaseBytes: Int64
        public let databaseSHA256: SHA256Digest
        public let manifestSHA256: SHA256Digest
        public let artifactCount: Int64
        public let artifactBytes: Int64
        public let linked: Int64
        public let copied: Int64
        /// The run continued a crashed run of the same backup ID (BK3–BK8).
        public let resumed: Bool
        public let startedAt: Date
        public let finishedAt: Date
        /// Sets retention removed (names) and what it left as unverified.
        public let retired: [String]
        public let unverifiedSets: [String]
        /// Earlier crashed runs this run settled (`abandoned`, `complete` …) and what cleanup left.
        public let reconciled: [String]
    }

    /// A set that passed the full independent verification (section 2.3 step 7).
    public struct VerifiedSet: Sendable, Hashable {
        public let manifest: BackupManifestRecord
        public let manifestSHA256: SHA256Digest
        public let database: BackupDatabaseFacts
        public let files: BackupSetFileCheck
    }

    public static let pagesPerStep: Int32 = 256
    public static let spaceMargin: Int64 = 64 << 20

    let services: Services
    let worker = BlockingWorker(label: "app.truongroom.backup")
    private var busy = false

    public init(services: Services) {
        self.services = services
    }

    // MARK: Live catalog backup

    public func run(
        _ request: Request, store: any BackupCatalogStore, cancel: BackupCancellation,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Outcome {
        guard !busy else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "a backup is already running") }
        busy = true
        defer { busy = false }
        let files = services.files
        progress(Progress(phase: .preparing, fraction: 0))
        var reconciled: [String] = []
        let existing = try await worker.run { try files.chain(in: request.destination, catalogID: request.catalogID, catalogName: request.catalogName, create: false) }

        // Section 2.5: a `running` row left by a crash is resumed, completed (BK8) or abandoned
        // before anything new starts; only paths derived from its backup ID are touched.
        if let row = try await store.runningBackup() {
            switch try await reconcile(row, chain: existing, request: request, store: store, cancel: cancel, progress: progress) {
            case .finished(let outcome):
                return outcome
            case .settled(let note):
                reconciled.append(note)
            }
        }

        // Step 1: preflight, nothing written yet.
        let facts = try await store.backupPreflight()
        let previous = try await worker.run { try existing.flatMap { try files.listSets(in: $0).last?.url } }
        let newBytes = try await worker.run { Self.bytesMissing(from: previous, rows: facts.artifacts) }
        try requireSpace(at: request.destination, bytes: facts.databaseBytes + newBytes, what: "the backup")
        guard let chain = try await worker.run({
            try files.chain(in: request.destination, catalogID: request.catalogID, catalogName: request.catalogName, create: true)
        }) else { throw PhotoError(.ioFailure, safeDiagnostic: "the backup folder could not be created") }
        let tidy = try await worker.run { () -> [String] in
            let trash = try files.finishTrash(in: chain)
            let stale = try files.cleanStaleStaging(in: chain, except: nil)
            return (trash.leftInPlace + stale.leftInPlace).map { "left in place: " + $0 }
        }
        reconciled += tidy
        // What the destination volume can do (review F1): measured on every run, never assumed.
        let volume = try await probeVolume(chain, databaseBytes: facts.databaseBytes, largestArtifact: facts.artifacts.map(\.byteLength).max() ?? 0)
        try await reach(.bk1)
        if cancel.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "backup cancelled") }

        // Steps 2–3: pins and the snapshot copy (one writer hold), into a new staging folder.
        let backupID = BackupID()
        let startedAt = services.now()
        let name = BackupSetName(createdAt: try await setTime(in: chain, now: startedAt), backupID: backupID)
        let staging = try await worker.run { try files.prepareStaging(in: chain, backupID: backupID) }
        let barriers = services.barriers
        do {
            progress(Progress(phase: .copyingDatabase, fraction: 0))
            _ = try await store.pinAndCopySnapshot(
                BackupStart(backupID: backupID, reason: request.reason, setName: name, destinationDisplay: request.destinationDisplay, startedAt: startedAt),
                into: staging.appending(path: BackupSetFilesNames.database, directoryHint: .notDirectory), pagesPerStep: Self.pagesPerStep,
                shouldContinue: { copy in
                    progress(Progress(phase: .copyingDatabase, fraction: copy.fraction))
                    return !cancel.isCancelled
                },
                atFirstStep: { barriers?.reach(.bk2) }
            )
            let sealed = try await worker.run { try files.sealDatabase(in: staging) }
            let outcome = try await finish(
                Pipeline(request: request, chain: chain, staging: staging, backupID: backupID, name: name, startedAt: startedAt,
                         seal: sealed, resumed: false, reconciled: reconciled, volume: volume),
                store: store, cancel: cancel, progress: progress
            )
            return outcome
        } catch {
            throw await failed(error, request: request, chain: chain, backupID: backupID, store: store)
        }
    }

    // MARK: Pre-migration backup (section 4)

    /// A verified backup of a catalog that is about to migrate, read from a read-only open of
    /// its old schema (nothing live is written; no pins, no row). The caller holds the writer
    /// lock throughout, so nothing can change the catalog meanwhile. Exempt from rotation.
    public func preMigrationBackup(
        package: CatalogPackagePaths, catalogID: CatalogID, catalogName: String, destination: URL, destinationDisplay: String,
        cancel: BackupCancellation, progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Outcome {
        guard !busy else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "a backup is already running") }
        busy = true
        defer { busy = false }
        let files = services.files
        let request = Request(catalogID: catalogID, catalogName: catalogName, package: package, destination: destination,
                              destinationDisplay: destinationDisplay, reason: .preMigration)
        progress(Progress(phase: .preparing, fraction: 0))
        let databaseBytes = try await worker.run { () -> Int64 in
            let main = try files.fileSize(at: package.databaseURL) ?? 0
            let wal = try files.fileSize(at: URL(fileURLWithPath: package.databaseURL.path(percentEncoded: false) + "-wal")) ?? 0
            return main + wal
        }
        try requireSpace(at: destination, bytes: databaseBytes, what: "the pre-update backup")
        guard let chain = try await worker.run({
            try files.chain(in: destination, catalogID: catalogID, catalogName: catalogName, create: true)
        }) else { throw PhotoError(.ioFailure, safeDiagnostic: "the backup folder could not be created") }
        let reconciled = try await worker.run { () -> [String] in
            let trash = try files.finishTrash(in: chain)
            let stale = try files.cleanStaleStaging(in: chain, except: nil)
            return (trash.leftInPlace + stale.leftInPlace).map { "left in place: " + $0 }
        }
        let volume = try await probeVolume(chain, databaseBytes: databaseBytes, largestArtifact: 0)
        try await reach(.bk1)
        let backupID = BackupID()
        let startedAt = services.now()
        let name = BackupSetName(createdAt: try await setTime(in: chain, now: startedAt), backupID: backupID)
        let staging = try await worker.run { try files.prepareStaging(in: chain, backupID: backupID) }
        let barriers = services.barriers
        do {
            progress(Progress(phase: .copyingDatabase, fraction: 0))
            _ = try await services.maintenance.copyReadOnlySnapshot(
                of: package, into: staging.appending(path: BackupSetFilesNames.database, directoryHint: .notDirectory),
                pagesPerStep: Self.pagesPerStep,
                shouldContinue: { copy in
                    progress(Progress(phase: .copyingDatabase, fraction: copy.fraction))
                    return !cancel.isCancelled
                },
                atFirstStep: { barriers?.reach(.bk2) }
            )
            let sealed = try await worker.run { try files.sealDatabase(in: staging) }
            return try await finish(
                Pipeline(request: request, chain: chain, staging: staging, backupID: backupID, name: name, startedAt: startedAt,
                         seal: sealed, resumed: false, reconciled: reconciled, volume: volume),
                store: nil, cancel: cancel, progress: progress
            )
        } catch {
            throw await failed(error, request: request, chain: chain, backupID: backupID, store: nil)
        }
    }

    // MARK: Verification (section 2.3 step 7; restore section 3 step 2)

    /// The full independent verification of a set or staging folder, on fresh descriptors.
    /// `expectedBackupID`/`expectedCatalogID` are checked when given (a restore knows neither).
    ///
    /// `requireLockedModes`: whether artifacts must be 0444 when the manifest says the volume kept
    /// them. A backup run checks its own writing (true). A restore passes false: a set copied by the
    /// user to a disk without permission bits (exFAT) keeps every byte, which the hashes prove, but
    /// not its modes (measured in the S05b fix round, I4 on exFAT).
    public func verifySet(
        _ folder: URL, expectedBackupID: BackupID? = nil, expectedCatalogID: CatalogID? = nil, cancel: BackupCancellation = BackupCancellation(),
        requireLockedModes: Bool = true
    ) async throws -> VerifiedSet {
        let files = services.files
        let manifestBytes = try await worker.run { try files.readManifest(in: folder) }
        let manifest = try services.manifests.decode(manifestBytes)
        try await reach(.bk7)
        if let expectedBackupID, manifest.backupID != expectedBackupID {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup manifest names another backup")
        }
        if let parsed = BackupSetName(parsing: folder.lastPathComponent), parsed.backupID != manifest.backupID {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup folder name and its manifest disagree")
        }
        if let expectedCatalogID, manifest.sourceCatalogID != expectedCatalogID {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup belongs to another catalog")
        }
        let database = try await services.maintenance.inspectBackupDatabase(
            at: folder.appending(path: BackupSetFilesNames.database, directoryHint: .notDirectory)
        )
        var problems: [String] = []
        if database.catalogID != manifest.sourceCatalogID { problems.append("catalog ID") }
        if database.committedSequence != manifest.sourceCommittedSequence { problems.append("sequence") }
        if database.schemaVersion != manifest.sourceSchemaVersion || database.minimumReader != manifest.sourceMinReader
            || database.minimumWriter != manifest.sourceMinWriter { problems.append("versions") }
        if !database.integrityOK { problems.append("integrity_check") }
        if !database.foreignKeysOK { problems.append("foreign_key_check") }
        if database.headerVersions != [1, 1] { problems.append("journal mode") }
        let listHash = services.digester.sha256(of: BackupArtifactList.canonicalBytes(database.artifacts))
        let totalBytes = database.artifacts.reduce(Int64(0)) { $0 + $1.byteLength }
        if listHash != manifest.artifactListSHA256 || Int64(database.artifacts.count) != manifest.artifactCount
            || totalBytes != manifest.artifactTotalBytes { problems.append("artifact list") }
        guard problems.isEmpty else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup does not verify: " + problems.joined(separator: ", "))
        }
        let codecs = services.codecs
        let rows = database.artifacts
        let check = try await worker.run {
            try files.checkSetFiles(in: folder, rows: rows, codecs: codecs, lockedFileModes: requireLockedModes && manifest.volume.lockedFileModes,
                                    isCancelled: { cancel.isCancelled })
        }
        guard check.databaseSHA256 == manifest.databaseSHA256, check.databaseBytes == manifest.databaseByteLength else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup database does not match its manifest")
        }
        guard check.unexpectedEntries.isEmpty else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup set holds \(check.unexpectedEntries.count) unexpected entries: "
                + check.unexpectedEntries.prefix(5).joined(separator: ", "))
        }
        return VerifiedSet(manifest: manifest, manifestSHA256: services.digester.sha256(of: manifestBytes), database: database, files: check)
    }

    // MARK: Internals

    struct Pipeline: Sendable {
        let request: Request
        let chain: BackupChainLocation
        let staging: URL
        let backupID: BackupID
        let name: BackupSetName
        let startedAt: Date
        let seal: (sha256: SHA256Digest, bytes: Int64)
        let resumed: Bool
        let reconciled: [String]
        let volume: BackupVolumeCapabilities
    }

    /// The write probe in the chain's staging folder, and the file-size limit (FAT) against the
    /// largest file this set will hold; a volume that cannot hold the set is refused up front.
    private func probeVolume(_ chain: BackupChainLocation, databaseBytes: Int64, largestArtifact: Int64) async throws -> BackupVolumeCapabilities {
        let files = services.files
        let volume = try await worker.run { try files.probeVolume(at: chain.stagingURL) }
        if let limit = volume.maximumFileBytes, max(databaseBytes, largestArtifact) > limit {
            throw PhotoError(
                .unsupportedOperation, detail: .backupDestinationRefused(.fileSizeLimit),
                safeDiagnostic: "the backup location's file-size limit (\(limit) bytes) is below a catalog file (\(max(databaseBytes, largestArtifact)) bytes)"
            )
        }
        return volume
    }

    /// Steps 5–11, shared by new, resumed and pre-migration runs.
    private func finish(
        _ pipeline: Pipeline, store: (any BackupCatalogStore)?, cancel: BackupCancellation, progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Outcome {
        let files = services.files
        let request = pipeline.request
        try await reach(.bk3)
        // Step 5: the artifact list comes from the copy, never from the live database.
        let copy = try await services.maintenance.inspectBackupDatabase(
            at: pipeline.staging.appending(path: BackupSetFilesNames.database, directoryHint: .notDirectory)
        )
        guard copy.catalogID == request.catalogID, copy.integrityOK, copy.foreignKeysOK else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the database copy does not verify")
        }
        let previous = try await worker.run { () -> URL? in
            try files.listSets(in: pipeline.chain).last { $0.name.backupID != pipeline.backupID }?.url
        }
        let missing = try await worker.run { Self.bytesMissing(from: previous, rows: copy.artifacts) }
        try requireSpace(at: request.destination, bytes: missing, what: "the backup's files")
        progress(Progress(phase: .copyingArtifacts, fraction: 0))
        let barriers = services.barriers
        let rows = copy.artifacts
        let package = request.package
        let report = try await worker.run {
            try files.copyArtifacts(
                rows, into: pipeline.staging, livePackage: package, previousSet: previous, volume: pipeline.volume,
                isCancelled: { cancel.isCancelled },
                progress: { done, total in progress(Progress(phase: .copyingArtifacts, fraction: total > 0 ? Double(done) / Double(total) : 1)) },
                afterFirst: { barriers?.reach(.bk4) }
            )
        }
        try await reach(.bk5)
        if cancel.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "backup cancelled") }

        // Step 6: the manifest, written last.
        let manifest = BackupManifestRecord(
            backupID: pipeline.backupID, sourceCatalogID: request.catalogID, sourceCatalogName: Self.displayName(request.catalogName),
            sourceSchemaVersion: copy.schemaVersion, sourceMinReader: copy.minimumReader, sourceMinWriter: copy.minimumWriter,
            sourceCommittedSequence: copy.committedSequence, reason: request.reason, createdAtSeconds: pipeline.name.createdAtSeconds,
            appVersion: Self.token(services.appVersion), appBuild: Self.token(services.appBuild), databaseByteLength: pipeline.seal.bytes,
            databaseSHA256: pipeline.seal.sha256, artifactCount: report.count, artifactTotalBytes: report.totalBytes,
            artifactListSHA256: services.digester.sha256(of: BackupArtifactList.canonicalBytes(rows)), artifactsLinked: report.linked,
            artifactsCopied: report.copied, volume: pipeline.volume
        )
        let manifestBytes = try services.manifests.encode(manifest)
        _ = try await worker.run { try files.writeManifest(manifestBytes, into: pipeline.staging) }
        try await reach(.bk6)

        // Step 7: independent verification on fresh descriptors.
        progress(Progress(phase: .verifying, fraction: 0))
        let verified = try await verifySet(pipeline.staging, expectedBackupID: pipeline.backupID, expectedCatalogID: request.catalogID, cancel: cancel)

        // Step 8: the destination is the authority on whether a set exists (C-13).
        progress(Progress(phase: .finishing, fraction: 0))
        let setURL = try await worker.run {
            try files.publish(staging: pipeline.staging, in: pipeline.chain, as: pipeline.name, volume: pipeline.volume)
        }
        try await reach(.bk8)
        if !pipeline.volume.exclusiveRename {
            // Published by a plain rename: re-read the set under its final name before step 9.
            let republished = try await verifySet(setURL, expectedBackupID: pipeline.backupID, expectedCatalogID: request.catalogID, cancel: cancel)
            guard republished.manifestSHA256 == verified.manifestSHA256, republished.files.databaseSHA256 == verified.files.databaseSHA256 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the published backup set differs from the one verified in staging")
            }
        }

        // Step 9: the live row and the pin release, in one transaction.
        let finishedAt = services.now()
        if let store {
            try await store.completeBackup(BackupCompletion(
                backupID: pipeline.backupID, databaseBytes: verified.files.databaseBytes, databaseSHA256: verified.files.databaseSHA256,
                manifestSHA256: verified.manifestSHA256, artifactCount: Int64(rows.count), artifactBytes: report.totalBytes, finishedAt: finishedAt
            ))
        }

        // Step 10: retention, only after a successful step 9; never for a pre-migration run.
        var retired: [String] = []
        var unverified: [String] = []
        if let store, request.reason != .preMigration {
            progress(Progress(phase: .retention, fraction: 0))
            do {
                let policy = try await store.backupSettings().retention
                (retired, unverified) = try await applyRetention(
                    chain: pipeline.chain, catalogID: request.catalogID, policy: policy, mustKeep: pipeline.name, volume: pipeline.volume
                )
            } catch {
                // Retention never fails a verified backup; the next run tries again.
                unverified.append("retention failed: \((error as? PhotoError)?.code.rawValue ?? "error")")
            }
        }
        return Outcome(
            backupID: pipeline.backupID, setName: pipeline.name, setURL: setURL, sourceSequence: copy.committedSequence,
            sourceSchemaVersion: copy.schemaVersion, databaseBytes: verified.files.databaseBytes, databaseSHA256: verified.files.databaseSHA256,
            manifestSHA256: verified.manifestSHA256, artifactCount: Int64(rows.count), artifactBytes: report.totalBytes, linked: report.linked,
            copied: report.copied, resumed: pipeline.resumed, startedAt: pipeline.startedAt, finishedAt: finishedAt, retired: retired,
            unverifiedSets: unverified, reconciled: pipeline.reconciled
        )
    }

    enum Reconciliation {
        case finished(Outcome)
        case settled(String)
    }

    /// Section 2.5: settles a `running` row left by a crash.
    private func reconcile(
        _ row: BackupRunRecord, chain: BackupChainLocation?, request: Request, store: any BackupCatalogStore, cancel: BackupCancellation,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> Reconciliation {
        let files = services.files
        let id = row.backupID
        guard let chain, let name = BackupSetName(parsing: row.setName), name.backupID == id else {
            // The destination changed or is unreachable: the row is abandoned (its pins go);
            // its staging folder is removed when that destination is next reachable.
            try await store.endBackup(id, as: .abandoned, errorCode: nil, at: services.now())
            return .settled("abandoned \(id) (destination not reachable)")
        }
        // BK8: renamed into sets/ but the live row never said complete.
        if let published = try await worker.run({ try files.publishedSet(in: chain, backupID: id) }) {
            do {
                let verified = try await verifySet(published, expectedBackupID: id, expectedCatalogID: request.catalogID, cancel: cancel)
                let finishedAt = services.now()
                try await store.completeBackup(BackupCompletion(
                    backupID: id, databaseBytes: verified.files.databaseBytes, databaseSHA256: verified.files.databaseSHA256,
                    manifestSHA256: verified.manifestSHA256, artifactCount: verified.manifest.artifactCount,
                    artifactBytes: verified.manifest.artifactTotalBytes, finishedAt: finishedAt
                ))
                // Step 10 follows a successful step 9 here too (the crash came before it).
                var retired: [String] = []
                var unverified: [String] = []
                if row.reason != .preMigration {
                    do {
                        let policy = try await store.backupSettings().retention
                        let volume = try await worker.run { try files.probeVolume(at: chain.stagingURL) }
                        (retired, unverified) = try await applyRetention(
                            chain: chain, catalogID: request.catalogID, policy: policy, mustKeep: name, volume: volume
                        )
                    } catch {
                        unverified.append("retention failed: \((error as? PhotoError)?.code.rawValue ?? "error")")
                    }
                }
                return .finished(Outcome(
                    backupID: id, setName: name, setURL: published, sourceSequence: verified.manifest.sourceCommittedSequence,
                    sourceSchemaVersion: verified.manifest.sourceSchemaVersion, databaseBytes: verified.files.databaseBytes,
                    databaseSHA256: verified.files.databaseSHA256, manifestSHA256: verified.manifestSHA256,
                    artifactCount: verified.manifest.artifactCount, artifactBytes: verified.manifest.artifactTotalBytes,
                    linked: verified.manifest.artifactsLinked, copied: verified.manifest.artifactsCopied, resumed: true,
                    startedAt: row.startedAt, finishedAt: finishedAt, retired: retired, unverifiedSets: unverified,
                    reconciled: ["completed \(id) (BK8)"]
                ))
            } catch let error as PhotoError where error.code == .integrityFailure || error.code == .unsupportedFormat {
                // A published set that does not verify is never deleted automatically: reported.
                try await store.endBackup(id, as: .failed, errorCode: .integrityFailure, at: services.now())
                return .settled("failed \(id): its published set does not verify (left in place)")
            }
        }
        let staging = chain.stagingFolder(id)
        // BK3–BK7: the snapshot is complete when the seal matches; resume at step 5.
        if let seal = try await worker.run({ try files.checkDatabaseSeal(in: staging) }) {
            do {
                let volume = try await probeVolume(chain, databaseBytes: seal.bytes, largestArtifact: 0)
                let outcome = try await finish(
                    Pipeline(request: Request(catalogID: request.catalogID, catalogName: request.catalogName, package: request.package,
                                              destination: request.destination, destinationDisplay: row.destinationDisplay, reason: row.reason),
                             chain: chain, staging: staging, backupID: id, name: name, startedAt: row.startedAt, seal: seal, resumed: true,
                             reconciled: ["resumed \(id)"], volume: volume),
                    store: store, cancel: cancel, progress: progress
                )
                return .finished(outcome)
            } catch {
                throw await failed(error, request: request, chain: chain, backupID: id, store: store)
            }
        }
        // BK2 (or a crash before the seal): only this run's own staging folder is removed.
        let report = try await worker.run { try files.cleanStaging(in: chain, backupID: id) }
        try await store.endBackup(id, as: .abandoned, errorCode: nil, at: services.now())
        return .settled("abandoned \(id)" + (report.leftInPlace.isEmpty ? "" : "; left in place: " + report.leftInPlace.joined(separator: ", ")))
    }

    /// Cleans only this run's staging folder and ends its live row; returns the typed error.
    private func failed(
        _ error: any Error, request: Request, chain: BackupChainLocation, backupID: BackupID, store: (any BackupCatalogStore)?
    ) async -> PhotoError {
        let typed = Self.typed(error)
        let files = services.files
        // A set already published stays (the destination is authoritative; BK8 reconciles it).
        let published = (try? await worker.run { try files.publishedSet(in: chain, backupID: backupID) }) ?? nil
        if published == nil {
            _ = try? await worker.run { try files.cleanStaging(in: chain, backupID: backupID) }
            if let store, let running = try? await store.runningBackup(), running.backupID == backupID {
                let state: BackupRunState = typed.code == .cancelled ? .cancelled : .failed
                try? await store.endBackup(backupID, as: state, errorCode: state == .failed ? typed.code : nil, at: services.now())
            }
        }
        return typed
    }

    /// Section 2.6: rotate this chain's verified sets; unverified ones are reported, never deleted.
    func applyRetention(
        chain: BackupChainLocation, catalogID: CatalogID, policy: BackupRetentionPolicy, mustKeep: BackupSetName,
        volume: BackupVolumeCapabilities
    ) async throws -> (retired: [String], unverified: [String]) {
        let files = services.files
        let manifests = services.manifests
        let entries = try await worker.run { try files.listSets(in: chain) }
        var candidates: [RetentionPlanner.Candidate] = []
        for entry in entries {
            let candidate = try await worker.run { () -> RetentionPlanner.Candidate in
                guard let bytes = try? files.readManifest(in: entry.url), let manifest = try? manifests.decode(bytes),
                      manifest.sourceCatalogID == catalogID, manifest.backupID == entry.name.backupID,
                      let seal = try? files.checkDatabaseSeal(in: entry.url), seal.sha256 == manifest.databaseSHA256
                else {
                    return RetentionPlanner.Candidate(name: entry.name.rawValue, createdAt: entry.name.createdAt, reason: .manual, verified: false)
                }
                return RetentionPlanner.Candidate(name: entry.name.rawValue, createdAt: manifest.createdAt, reason: manifest.reason, verified: true)
            }
            candidates.append(candidate)
        }
        let plan = RetentionPlanner.plan(candidates, policy: policy, calendar: services.calendar, mustKeep: mustKeep.rawValue)
        var retired: [String] = []
        let barriers = services.barriers
        for name in plan.delete {
            guard let entry = entries.first(where: { $0.name.rawValue == name }) else { continue }
            _ = try await worker.run { try files.retire(entry, in: chain, volume: volume, afterRename: { barriers?.reach(.bk9) }) }
            retired.append(name)
        }
        return (retired, plan.unverified)
    }

    /// A new set's name time: now, or one second after the chain's newest set when that is not
    /// earlier (names have one-second resolution, and a set made in the same second as another
    /// would otherwise order by its random ID). Retention's "newest" is then always the set made
    /// last, as the independent verifier (V56) assumes; a clock set back keeps the order too.
    func setTime(in chain: BackupChainLocation, now: Date) async throws -> Date {
        let files = services.files
        let newest = try await worker.run { try files.listSets(in: chain).map(\.name.createdAt).max() }
        let whole = Date(timeIntervalSince1970: (now.timeIntervalSince1970).rounded(.down))
        guard let newest, newest >= whole else { return whole }
        return newest.addingTimeInterval(1)
    }

    private func reach(_ barrier: FaultBarrier) async throws {
        guard let barriers = services.barriers else { return }
        try await worker.run { barriers.reach(barrier) }
    }

    private func requireSpace(at destination: URL, bytes: Int64, what: String) throws {
        guard let free = services.files.freeBytes(at: destination) else { return }
        let needed = bytes + Self.spaceMargin
        guard free >= needed else {
            throw PhotoError(
                .diskFull, safeDiagnostic: "\(what) needs \(needed) bytes on the backup location; \(free) are free (nothing was written)"
            )
        }
    }

    /// Bytes of rows whose file the previous set does not already hold (they are copied, not linked).
    nonisolated static func bytesMissing(from previous: URL?, rows: [BackupArtifactRow]) -> Int64 {
        rows.reduce(Int64(0)) { total, row in
            guard let previous else { return total + row.byteLength }
            let hex = row.hash.hex
            let path = previous.appending(path: "artifacts", directoryHint: .isDirectory)
                .appending(path: String(hex.prefix(2)), directoryHint: .isDirectory)
                .appending(path: hex, directoryHint: .notDirectory).path(percentEncoded: false)
            return FileManager.default.fileExists(atPath: path) ? total : total + row.byteLength
        }
    }

    /// The manifest's display name rule (1…255 bytes, no slash or control character).
    nonisolated static func displayName(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && $0 != "/" && $0 != "\\" && !(0x80...0x9F).contains($0.value) }
            .map(Character.init)).trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { cleaned = "Catalog" }
        while cleaned.utf8.count > 255 { cleaned.removeLast() }
        return cleaned
    }

    /// A printable ASCII token (1…64, no spaces) for the manifest's app fields.
    nonisolated static func token(_ text: String) -> String {
        let bytes = text.utf8.filter { $0 > 0x20 && $0 < 0x7F }.prefix(64)
        return bytes.isEmpty ? "unknown" : String(decoding: bytes, as: UTF8.self)
    }

    nonisolated static func typed(_ error: any Error) -> PhotoError {
        if let typed = error as? PhotoError { return typed }
        if error is CancellationError { return PhotoError(.cancelled, safeDiagnostic: "backup cancelled") }
        return PhotoError(.ioFailure, safeDiagnostic: "backup failed: \(type(of: error))")
    }
}

/// File names inside a set, shared with PhotoFiles' layout (document 25: the application layer
/// knows the names, never the file operations).
enum BackupSetFilesNames {
    static let database = "catalog.sqlite"
}
