import Foundation
import PhotoContracts
import PhotoDomain

/// Restore a backup set to a **new** package with a **new** catalog ID (S05b brief section 3;
/// ADR-043 item 5; C-6). Never in place: the source set and every existing catalog stay
/// untouched. Caches are absent by construction (the new ID has no preview or thumbnail
/// entries). Originals are not part of a backup; photos whose files are missing show as offline.
///
/// Order: verify the set (the full step-7 checks; a newer format is refused) → create the
/// package with the S02 creation order (folder, location policy, `catalog.lock`, layout) → mark
/// `staging/<restore-id>/RESTORE-IN-PROGRESS` → stage, validate and promote every artifact
/// through the production artifact store → copy the database to a `.partial`, re-hash it →
/// finalize it privately (new ID, running rows abandoned, `restored` event) → rename it to
/// `catalog.sqlite` → write the manifest → remove the marker. A failure removes only what this
/// restore wrote, then the package; a crash before the rename leaves an incomplete package that
/// ``removeIncompleteRestore(at:)`` removes on request.
public actor RestoreCoordinator {
    public struct Candidate: Sendable, Hashable {
        public let name: BackupSetName
        public let url: URL
        public let catalogName: String?
        public let schemaVersion: Int64?
        public let photoCount: Int?
        public let bytes: Int64?
        public let reason: BackupReason?
        /// Nil when the summary reads; otherwise why the set cannot be restored.
        public let problem: PhotoErrorCode?
        public let newerFormat: Bool
    }

    public struct Outcome: Sendable, Hashable {
        public let packageURL: URL
        public let catalogID: CatalogID
        public let sourceCatalogID: CatalogID
        public let sourceBackupID: BackupID
        public let schemaVersion: Int64
        public let artifactCount: Int
        public let artifactBytes: Int64
        public let lineageRecorded: Bool
        public static let originalsNote = "Originals were not part of this backup; photos whose files are missing show as offline."
    }

    public enum Phase: String, Sendable { case verifying, copyingArtifacts, copyingDatabase, finishing }

    let runner: BackupRunner
    let files: any BackupDestinationAccess
    let restoreFiles: any RestoreFileAccess
    let packageAccess: any CatalogPackageAccess
    let maintenance: any CatalogMaintenance
    let manifests: any BackupManifestCodec
    let codecs: [String: any ArtifactFormatCodec]
    let now: @Sendable () -> Date
    let locationGuard: CatalogLocationGuard?
    let worker = BlockingWorker(label: "app.truongroom.restore")

    public init(
        runner: BackupRunner, files: any BackupDestinationAccess, restoreFiles: any RestoreFileAccess, packageAccess: any CatalogPackageAccess,
        maintenance: any CatalogMaintenance, manifests: any BackupManifestCodec, codecs: [String: any ArtifactFormatCodec],
        locationGuard: CatalogLocationGuard? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.files = files
        self.restoreFiles = restoreFiles
        self.packageAccess = packageAccess
        self.maintenance = maintenance
        self.manifests = manifests
        self.codecs = codecs
        self.now = now
        self.locationGuard = locationGuard
    }

    /// The sets under a chosen folder (a destination, a chain or one set), newest first, with a
    /// light summary (manifest and database facts). The full verification runs at restore.
    public func candidates(under folder: URL) async throws -> [Candidate] {
        let files = self.files
        let entries = try await worker.run { try files.discoverSets(under: folder) }
        var result: [Candidate] = []
        for entry in entries.reversed() {
            do {
                let bytes = try await worker.run { try files.readManifest(in: entry.url) }
                let manifest = try manifests.decode(bytes)
                let database = try await maintenance.inspectBackupDatabase(
                    at: entry.url.appending(path: BackupSetFilesNames.database, directoryHint: .notDirectory)
                )
                result.append(Candidate(
                    name: entry.name, url: entry.url, catalogName: manifest.sourceCatalogName, schemaVersion: manifest.sourceSchemaVersion,
                    photoCount: database.assetCount, bytes: manifest.databaseByteLength + manifest.artifactTotalBytes, reason: manifest.reason,
                    problem: nil, newerFormat: false
                ))
            } catch {
                let typed = BackupRunner.typed(error)
                result.append(Candidate(
                    name: entry.name, url: entry.url, catalogName: nil, schemaVersion: nil, photoCount: nil, bytes: nil, reason: nil,
                    problem: typed.code, newerFormat: typed.code == .unsupportedFormat
                ))
            }
        }
        return result
    }

    /// Restores `set` into a new package at `packageURL` (it must not exist).
    public func restore(
        set: URL, to packageURL: URL, openCatalog: URL?, cancel: BackupCancellation, progress: @escaping @Sendable (Phase, Double) -> Void
    ) async throws -> Outcome {
        try locationGuard?(packageURL)
        let target = try CatalogPackagePaths(packageURL: packageURL)
        try Self.requireOutside(target.packageURL, set: set, openCatalog: openCatalog)
        progress(.verifying, 0)
        let verified = try await runner.verifySet(set, cancel: cancel, requireLockedModes: false)
        let packageAccess = self.packageAccess
        let restoreFiles = self.restoreFiles
        let created = try await worker.run { () -> CreatedCatalogPackage in
            let created = try packageAccess.createPackage(at: target.packageURL)
            do {
                let assessment = try packageAccess.assessLocation(of: created.paths.packageURL, intent: .createWritable)
                switch assessment.verdict {
                case .allowed:
                    return created
                case .refused(let kind), .readOnlyOnly(let kind):
                    throw PhotoError(
                        .unsupportedOperation, detail: .unsupportedLocation(kind),
                        safeDiagnostic: "a restored catalog is not supported at this location (\(kind.rawValue))"
                    )
                }
            } catch {
                try? packageAccess.discardFailedCreation(created)
                throw error
            }
        }
        let restoreID = RestoreID()
        do {
            try await worker.run { try restoreFiles.markRestoreInProgress(created.paths, restoreID: restoreID) }
            progress(.copyingArtifacts, 0)
            let rows = verified.database.artifacts
            let codecs = self.codecs
            let copied = try await worker.run {
                try restoreFiles.restoreArtifacts(
                    rows, from: set, into: created.paths, restoreID: restoreID, codecs: codecs, isCancelled: { cancel.isCancelled },
                    progress: { done, total in progress(.copyingArtifacts, total > 0 ? Double(done) / Double(total) : 1) }
                )
            }
            progress(.copyingDatabase, 0)
            let expected = verified.manifest.databaseSHA256
            let partial = try await worker.run {
                try restoreFiles.copyDatabase(from: set, into: created.paths, restoreID: restoreID, expected: expected)
            }
            if cancel.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "restore cancelled") }
            progress(.finishing, 0)
            let newID = CatalogID()
            let finalized = try await maintenance.finalizeRestoredDatabase(at: partial, RestoreFinalization(
                newCatalogID: newID, restoreID: restoreID, sourceCatalogID: verified.manifest.sourceCatalogID,
                sourceBackupID: verified.manifest.backupID, sourceSequence: verified.manifest.sourceCommittedSequence, recordedAt: now()
            ))
            try await worker.run { try restoreFiles.installDatabase(partial, into: created.paths) }
            try await maintenance.settleInstalledDatabase(at: created.paths.databaseURL)
            try await worker.run {
                try packageAccess.writeManifest(CatalogManifest(catalogID: newID), to: created.paths, lease: created.lease)
                try restoreFiles.finishRestore(created.paths, restoreID: restoreID)
            }
            created.lease.release()
            return Outcome(
                packageURL: created.paths.packageURL, catalogID: newID, sourceCatalogID: verified.manifest.sourceCatalogID,
                sourceBackupID: verified.manifest.backupID, schemaVersion: finalized.schemaVersion, artifactCount: copied.count,
                artifactBytes: copied.bytes, lineageRecorded: finalized.lineageRecorded
            )
        } catch {
            _ = try? await worker.run { try restoreFiles.discardIncompleteRestore(created.paths, restoreID: restoreID) }
            _ = try? await worker.run { try packageAccess.discardFailedCreation(created) }
            throw BackupRunner.typed(error)
        }
    }

    /// The restore ID when `packageURL` is an incomplete restored package (marker, no database).
    public func incompleteRestore(at packageURL: URL) async throws -> RestoreID? {
        try locationGuard?(packageURL)
        let restoreFiles = self.restoreFiles
        return try await worker.run { try restoreFiles.incompleteRestore(at: packageURL) }
    }

    /// Removes an incomplete restored package — only what a restore writes, then the package
    /// folder and lock. Refused unless the restore marker is present and there is no database.
    public func removeIncompleteRestore(at packageURL: URL) async throws -> BackupCleanupReport {
        try locationGuard?(packageURL)
        let restoreFiles = self.restoreFiles
        let packageAccess = self.packageAccess
        return try await worker.run {
            guard let restoreID = try restoreFiles.incompleteRestore(at: packageURL) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "this package is not an incomplete restored catalog")
            }
            let paths = try CatalogPackagePaths(packageURL: packageURL)
            let lease = try packageAccess.acquireWriterLease(for: paths)
            let report = try restoreFiles.discardIncompleteRestore(paths, restoreID: restoreID)
            guard report.leftInPlace.isEmpty else {
                lease.release()
                return report
            }
            try packageAccess.discardFailedCreation(CreatedCatalogPackage(paths: paths, lease: lease))
            return report
        }
    }

    /// The new package may not be inside the set's chain, the open catalog or any package.
    static func requireOutside(_ target: URL, set: URL, openCatalog: URL?) throws {
        let targetPath = target.standardizedFileURL.path(percentEncoded: false)
        let chain = set.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        func inside(_ path: String, _ folder: String) -> Bool {
            let base = folder.hasSuffix("/") ? folder : folder + "/"
            return path.hasPrefix(base)
        }
        if inside(targetPath, chain) || target.pathComponents.contains(BackupChainLocation.backupsFolderName) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a restored catalog cannot be created inside a backup folder")
        }
        if let openCatalog, inside(targetPath, openCatalog.standardizedFileURL.path(percentEncoded: false)) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a restored catalog cannot be created inside the open catalog")
        }
        if target.deletingLastPathComponent().pathComponents.contains(where: { $0.lowercased().hasSuffix(".trcat") }) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a restored catalog cannot be created inside another catalog")
        }
    }
}
