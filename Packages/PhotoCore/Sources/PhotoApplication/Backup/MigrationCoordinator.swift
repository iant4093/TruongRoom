import Foundation
import PhotoContracts
import PhotoDomain

/// The verified-backup migration of v1–v4 catalogs (S05b brief section 4; document 30
/// "Migration uses a verified backup, validates required disk headroom, executes schema changes
/// in a transaction where supported, and leaves version unchanged until complete"; ADR-043
/// item 5). Under the writer lock held throughout (no edit can start, so no pins are needed):
///
/// 1. a pre-migration backup from a read-only open of the old schema, verified and renamed into
///    `sets/` before any schema change (exempt from rotation);
/// 2. headroom: free space ≥ 2 × (database + WAL) + 64 MiB, else `diskFull` and nothing changes;
/// 3. the registered migrations, one GRDB transaction per version (C-5): a failed or killed step
///    leaves the previous version, which is again `pendingMigration` (the prompt reappears);
/// 4. the `migrated` event and the pre-migration set's `complete` row (schema 5).
///
/// The factory's open-time gate is unchanged: writable opens of older catalogs are still refused
/// with `migrationRequiresBackup`; this coordinator is the only path that migrates.
public actor MigrationCoordinator {
    public enum Phase: String, Sendable { case backingUp, verifying, updating }

    public struct Outcome: Sendable, Hashable {
        public let fromVersion: Int64
        public let toVersion: Int64
        public let backup: BackupRunner.Outcome
    }

    public static let headroomMargin: Int64 = 64 << 20

    let sessions: CatalogSessionController
    let runner: BackupRunner
    let maintenance: any CatalogMaintenance
    let files: any BackupDestinationAccess
    let locationGuard: CatalogLocationGuard?
    let worker = BlockingWorker(label: "app.truongroom.migration")
    /// The verified pre-migration set of the last attempt (offered for restore after a failure).
    public private(set) var lastPreMigrationSet: URL?

    public init(
        sessions: CatalogSessionController, runner: BackupRunner, maintenance: any CatalogMaintenance, files: any BackupDestinationAccess,
        locationGuard: CatalogLocationGuard? = nil
    ) {
        self.sessions = sessions
        self.runner = runner
        self.maintenance = maintenance
        self.files = files
        self.locationGuard = locationGuard
    }

    /// Version facts of a package (read-only; nothing is written).
    public func inspect(_ packageURL: URL) async throws -> CatalogInspectionFacts {
        try locationGuard?(packageURL)
        return try await maintenance.inspect(try CatalogPackagePaths(packageURL: packageURL))
    }

    private func perform(
        _ packageURL: URL, destination: URL, destinationDisplay: String, cancel: BackupCancellation,
        progress: @escaping @Sendable (Phase, Double) -> Void
    ) async throws -> Outcome {
        let runner = self.runner
        let maintenance = self.maintenance
        let files = self.files
        let worker = self.worker
        let result = try await sessions.withExclusiveLease(for: packageURL) { paths, lease -> (Outcome, URL) in
            let facts = try await maintenance.inspect(paths)
            guard facts.state == .pendingMigration else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the catalog does not need an update (schema \(facts.schemaVersion))")
            }
            let backup = try await runner.preMigrationBackup(
                package: paths, catalogID: facts.catalogID, catalogName: paths.displayName, destination: destination,
                destinationDisplay: destinationDisplay, cancel: cancel,
                progress: { step in
                    progress(step.phase == .verifying || step.phase == .finishing ? .verifying : .backingUp, step.fraction)
                }
            )
            // From here on a verified pre-migration set exists: every failure carries it, so the
            // UI can offer to restore it (RU-5 headroom: "Restore Backup to a New Location…").
            do {
                guard backup.sourceSequence == facts.committedSequence.rawValue, backup.sourceSchemaVersion == facts.schemaVersion else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "the pre-update backup does not hold the catalog's current state")
                }
                // Headroom on the catalog's volume (conservative for future table rebuilds).
                let needed = try await worker.run { () -> (Int64, Int64?) in
                    let main = try files.fileSize(at: paths.databaseURL) ?? 0
                    let wal = try files.fileSize(at: URL(fileURLWithPath: paths.databaseURL.path(percentEncoded: false) + "-wal")) ?? 0
                    return (2 * (main + wal) + MigrationCoordinator.headroomMargin, files.freeBytes(at: paths.packageURL))
                }
                if let free = needed.1, free < needed.0 {
                    throw PhotoError(.diskFull, safeDiagnostic: "not enough space to update safely: \(needed.0) bytes needed, \(free) free")
                }
                if cancel.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "update cancelled before any change") }
                progress(.updating, 0)
                let record = PreMigrationRecord(
                    backupID: backup.backupID, setName: backup.setName, destinationDisplay: destinationDisplay,
                    sourceSequence: backup.sourceSequence, sourceSchemaVersion: backup.sourceSchemaVersion, databaseBytes: backup.databaseBytes,
                    databaseSHA256: backup.databaseSHA256, manifestSHA256: backup.manifestSHA256, artifactCount: backup.artifactCount,
                    artifactBytes: backup.artifactBytes, startedAt: backup.startedAt, finishedAt: backup.finishedAt
                )
                let migrated = try await maintenance.migrate(paths, lease: lease, backup: record)
                return (Outcome(fromVersion: migrated.fromVersion, toVersion: migrated.toVersion, backup: backup), backup.setURL)
            } catch {
                throw MigrationFailure(error: BackupRunner.typed(error), backupSet: backup.setURL)
            }
        }
        lastPreMigrationSet = result.1
        return result.0
    }

    /// Backs up, checks headroom and migrates. On a failure after the verified backup, the set is
    /// kept in ``lastPreMigrationSet`` so the UI can offer to restore it; the error is typed.
    public func migrate(
        _ packageURL: URL, destination: URL, destinationDisplay: String, cancel: BackupCancellation,
        progress: @escaping @Sendable (Phase, Double) -> Void
    ) async throws -> Outcome {
        lastPreMigrationSet = nil
        do {
            return try await perform(packageURL, destination: destination, destinationDisplay: destinationDisplay, cancel: cancel, progress: progress)
        } catch let failure as MigrationFailure {
            lastPreMigrationSet = failure.backupSet
            throw failure.error
        } catch {
            throw BackupRunner.typed(error)
        }
    }
}

/// A failed schema step after a verified pre-migration backup (the set can be restored).
struct MigrationFailure: Error {
    let error: PhotoError
    let backupSet: URL
}

/// The text of the migration prompt (S05b brief section 7.5), pure so it is unit-tested.
public enum MigrationPromptText {
    public static func title(catalogName: String) -> String {
        "“\(catalogName)” was made by an earlier version of TruongRoom."
    }

    public static func message(from: Int64, to: Int64) -> String {
        "It uses catalog format \(from). Updating it to format \(to) first makes a verified backup. "
            + "The update can’t be undone except by restoring that backup. "
            + BackupFailureText.originalsNote
    }

    public static func failure(_ error: PhotoError) -> String {
        switch error.code {
        case .diskFull: "There isn’t enough space to update the catalog safely. It was not changed."
        case .cancelled: "The update was cancelled. The catalog was not changed."
        default: "The update did not complete. The catalog was left at its previous format or unchanged; its backup is verified."
        }
    }
}
