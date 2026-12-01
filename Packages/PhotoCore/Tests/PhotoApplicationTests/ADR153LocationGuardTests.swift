import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-153: the restore and migration use cases ask the location guard before they read or write
/// anything; without one (every normal launch) they behave as before.
@Suite("ADR-153 location guard in restore and migration")
struct ADR153LocationGuardTests {
    private final class SpyRestoreFiles: RestoreFileAccess, @unchecked Sendable {
        var calls: [String] = []
        struct NotUsed: Error {}
        func markRestoreInProgress(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws { calls.append("mark"); throw NotUsed() }
        func incompleteRestore(at packageURL: URL) throws -> RestoreID? { calls.append("incompleteRestore"); return nil }
        func restoreArtifacts(
            _ rows: [BackupArtifactRow], from setFolder: URL, into paths: CatalogPackagePaths, restoreID: RestoreID,
            codecs: [String: any ArtifactFormatCodec], isCancelled: @escaping @Sendable () -> Bool,
            progress: @escaping @Sendable (Int, Int) -> Void
        ) throws -> (count: Int, bytes: Int64) { calls.append("artifacts"); throw NotUsed() }
        func copyDatabase(from setFolder: URL, into paths: CatalogPackagePaths, restoreID: RestoreID, expected: SHA256Digest) throws -> URL {
            calls.append("database"); throw NotUsed()
        }
        func installDatabase(_ partial: URL, into paths: CatalogPackagePaths) throws { calls.append("install") }
        func finishRestore(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws { calls.append("finish") }
        func discardIncompleteRestore(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws -> BackupCleanupReport {
            calls.append("discard"); throw NotUsed()
        }
    }

    private let refused = PhotoError(.unsupportedOperation, safeDiagnostic: "UI-test mode: refused")
    private let package = URL(fileURLWithPath: "/fake/Other.trcat", isDirectory: true)

    private func restore(_ rig: S05bRunnerTests.Rig, _ spy: SpyRestoreFiles, _ access: FakePackageAccess, guarded: Bool) -> RestoreCoordinator {
        let error = refused
        let refuse: CatalogLocationGuard = { _ in throw error }
        return RestoreCoordinator(
            runner: rig.runner, files: rig.files, restoreFiles: spy, packageAccess: access, maintenance: rig.maintenance,
            manifests: rig.codec, codecs: [:], locationGuard: guarded ? refuse : nil
        )
    }

    @Test("Restore, the incomplete-restore check and its removal are refused before any file or backup call")
    func restoreRefused() async throws {
        let rig = try S05bRunnerTests.Rig()
        let spy = SpyRestoreFiles()
        let calls = CallLog()
        let coordinator = restore(rig, spy, FakePackageAccess(log: calls), guarded: true)
        let set = URL(fileURLWithPath: "/fake/set", isDirectory: true)
        let first = await caughtPhotoErrorAsync {
            _ = try await coordinator.restore(set: set, to: package, openCatalog: nil, cancel: BackupCancellation(), progress: { _, _ in })
        }
        let second = await caughtPhotoErrorAsync { _ = try await coordinator.incompleteRestore(at: package) }
        let third = await caughtPhotoErrorAsync { _ = try await coordinator.removeIncompleteRestore(at: package) }
        for error in [first, second, third] { #expect(error?.safeDiagnostic == refused.safeDiagnostic) }
        #expect(spy.calls.isEmpty)
        #expect(calls.all.isEmpty)
        #expect(rig.log.all.isEmpty)
    }

    @Test("Without a guard the same calls reach the files (control)")
    func restoreUnguarded() async throws {
        let rig = try S05bRunnerTests.Rig()
        let spy = SpyRestoreFiles()
        let coordinator = restore(rig, spy, FakePackageAccess(log: CallLog()), guarded: false)
        #expect(try await coordinator.incompleteRestore(at: package) == nil)
        let error = await caughtPhotoErrorAsync { _ = try await coordinator.removeIncompleteRestore(at: package) }
        #expect(error?.code == .invalidInput)
        #expect(spy.calls == ["incompleteRestore", "incompleteRestore"])
    }

    @Test("Migration's inspection is refused before the database is opened; without a guard it reads")
    func inspectGuarded() async throws {
        let rig = try S05bRunnerTests.Rig()
        let sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: FakeStoreFactory(log: CallLog()))
        let error = refused
        let counting = CatalogMaintenanceProxy(rig.maintenance)
        let guarded = MigrationCoordinator(sessions: sessions, runner: rig.runner, maintenance: counting, files: rig.files,
                                           locationGuard: { _ in throw error })
        #expect(await caughtPhotoErrorAsync { _ = try await guarded.inspect(package) }?.safeDiagnostic == refused.safeDiagnostic)
        #expect(counting.inspections == 0)
        let plain = MigrationCoordinator(sessions: sessions, runner: rig.runner, maintenance: counting, files: rig.files)
        _ = try await plain.inspect(package)
        #expect(counting.inspections == 1)
    }
}

/// Counts inspections; everything else goes to the fake.
private final class CatalogMaintenanceProxy: CatalogMaintenance, @unchecked Sendable {
    let base: FakeMaintenance
    var inspections = 0
    init(_ base: FakeMaintenance) { self.base = base }
    func inspect(_ paths: CatalogPackagePaths) async throws -> CatalogInspectionFacts {
        inspections += 1
        return try await base.inspect(paths)
    }
    func copyReadOnlySnapshot(
        of paths: CatalogPackagePaths, into databaseURL: URL, pagesPerStep: Int32, shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool,
        atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult {
        try await base.copyReadOnlySnapshot(of: paths, into: databaseURL, pagesPerStep: pagesPerStep, shouldContinue: shouldContinue, atFirstStep: atFirstStep)
    }
    func migrate(_ paths: CatalogPackagePaths, lease: any CatalogWriterLease, backup: PreMigrationRecord) async throws -> CatalogMigrationResult {
        try await base.migrate(paths, lease: lease, backup: backup)
    }
    func inspectBackupDatabase(at url: URL) async throws -> BackupDatabaseFacts { try await base.inspectBackupDatabase(at: url) }
    func finalizeRestoredDatabase(at url: URL, _ finalization: RestoreFinalization) async throws -> RestoreFinalizationResult {
        try await base.finalizeRestoredDatabase(at: url, finalization)
    }
    func settleInstalledDatabase(at url: URL) async throws { try await base.settleInstalledDatabase(at: url) }
}
