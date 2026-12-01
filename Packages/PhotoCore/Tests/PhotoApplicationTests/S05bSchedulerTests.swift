import Foundation
import os
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor backup scheduler (S05b brief sections 2.7 and 7; ADR-043 item 1): the overdue
/// banner (and its 24 h snooze), the clock offset of UI-test runs (C-8) touching only the overdue
/// predicate, Back Up Now without a destination, a completed run's status value, the
/// automatic run that waits for idle, overlapping storage cleanups, and Back Up Now queued
/// during the post-backup cleanup.
@MainActor
@Suite("S05b backup scheduler (fakes)", .serialized)
struct S05bSchedulerTests {
    final class Bookmarks: SourceAccess, @unchecked Sendable {
        final class Token: ScopedSourceAccess, @unchecked Sendable {
            let url: URL
            var didStartScope: Bool { false }
            init(url: URL) { self.url = url }
            func end() {}
        }
        func makeBookmark(for url: URL, readOnly: Bool) throws -> SourceBookmark {
            SourceBookmark(data: Data(url.path(percentEncoded: false).utf8), readOnly: readOnly)
        }
        func resolve(_ bookmark: SourceBookmark) throws -> ResolvedSourceBookmark {
            ResolvedSourceBookmark(url: URL(fileURLWithPath: String(decoding: bookmark.data, as: UTF8.self), isDirectory: true), wasStale: false,
                                   refreshed: nil)
        }
        func beginScopedAccess(to url: URL) -> any ScopedSourceAccess { Token(url: url) }
        func readOnlyFacts(of url: URL) throws -> SourceFileFacts { throw PhotoError(.unsupportedOperation, safeDiagnostic: "unused") }
    }

    final class Sweeper: ArtifactSweeping, @unchecked Sendable {
        func promotedFiles(in paths: CatalogPackagePaths) throws -> (files: [StorageGCPlanner.File], unexpected: Int) { ([], 0) }
        func removePromoted(_ hash: SHA256Digest, in paths: CatalogPackagePaths, notModifiedSince: Date) throws -> Bool { true }
    }

    /// Holds the first inventory (one storage cleanup) until released; later calls pass.
    final class GatedSweeper: ArtifactSweeping, @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var calls = 0
        var entered: Bool { lock.withLock { calls > 0 } }
        func promotedFiles(in paths: CatalogPackagePaths) throws -> (files: [StorageGCPlanner.File], unexpected: Int) {
            let first = lock.withLock { () -> Bool in
                calls += 1
                return calls == 1
            }
            if first { gate.wait() }
            return ([], 0)
        }
        func removePromoted(_ hash: SHA256Digest, in paths: CatalogPackagePaths, notModifiedSince: Date) throws -> Bool { true }
        func release() { gate.signal() }
    }

    final class Events {
        var kinds: [String] = []
    }

    /// Polls on the main actor until `condition` holds or the wall-clock deadline passes (the
    /// suite runs under machine load, so no iteration count stands in for time).
    static func settle(within seconds: TimeInterval = 30, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @MainActor struct Rig {
        let log = BackupCallLog()
        let values: Values
        let store: FakeBackupStore
        let scheduler: BackupScheduler
        let summary: CatalogSummary
        let paths: CatalogPackagePaths

        final class Values: @unchecked Sendable {
            var storage: [String: Any] = [:]
            var quiet = true
        }

        init(offsetHours: Double = 0, sweeper: any ArtifactSweeping = Sweeper()) throws {
            let values = Values()
            self.values = values
            let catalogID = CatalogID()
            let files = FakeBackupFiles(log: log)
            store = FakeBackupStore(log: log, catalogID: catalogID, artifacts: [])
            let runner = BackupRunner(services: BackupRunner.Services(
                files: files, maintenance: FakeMaintenance(log: log, catalogID: catalogID, artifacts: []), manifests: FakeManifestCodec(),
                digester: FakeDigester(), codecs: [:], appVersion: "0.1.0", appBuild: "1"
            ))
            scheduler = BackupScheduler(dependencies: BackupScheduler.Dependencies(
                runner: runner, optimizer: StorageOptimizer(sweeper: sweeper), files: files, bookmarks: Bookmarks(),
                preferences: BackupPreferenceAccess(read: { values.storage[$0] }, write: { values.storage[$0] = $1 }),
                overdueClockOffset: offsetHours * 3600, isQuiet: { values.quiet }, cleanupGate: { [] }
            ))
            summary = CatalogSummary(catalogID: catalogID, displayName: "Catalog", schemaVersion: try CatalogSchemaVersion(5),
                                     committedSequence: try CatalogSequence(42), mode: .writable)
            paths = try CatalogPackagePaths(packageURL: URL(fileURLWithPath: "/fake/Catalog.trcat", isDirectory: true))
        }

        func open() async {
            scheduler.catalogChanged(store: store, summary: summary, package: paths)
            await scheduler.reload()
        }
    }

    @Test("No set and changes older than 24 h: the overdue banner; Dismiss snoozes it for 24 h")
    func overdueBannerAndSnooze() async throws {
        let rig = try Rig()
        rig.values.storage["TRBackupUnbackedSince.\(rig.summary.catalogID)"] = Date().addingTimeInterval(-25 * 3600).timeIntervalSince1970
        rig.values.quiet = false
        await rig.open()
        await rig.scheduler.evaluate()
        #expect(rig.scheduler.banner?.kind == .overdue)
        #expect(rig.scheduler.banner?.message == "Catalog has not been backed up yet")
        #expect(rig.scheduler.banner?.actions == [.chooseLocation, .settings], "no destination yet: choose one")
        rig.scheduler.dismissBanner()
        #expect(rig.scheduler.banner == nil)
        await rig.scheduler.evaluate()
        #expect(rig.scheduler.banner == nil, "snoozed for 24 h")
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }

    @Test("C-8: the UI-test clock offset makes a 1-hour-old set with changes overdue; with no changes there is no banner")
    func clockOffset() async throws {
        let rig = try Rig(offsetHours: 25)
        let id = BackupID()
        let name = BackupSetName(createdAt: Date().addingTimeInterval(-3600), backupID: id)
        var record = rig.store.record(id, reason: .manual, state: .running, name: name, sequence: 41)
        rig.store.runs[id] = record
        try await rig.store.completeBackup(BackupCompletion(
            backupID: id, databaseBytes: 1, databaseSHA256: try SHA256Digest(bytes: [UInt8](repeating: 1, count: 32)),
            manifestSHA256: try SHA256Digest(bytes: [UInt8](repeating: 2, count: 32)), artifactCount: 0, artifactBytes: 0,
            finishedAt: Date().addingTimeInterval(-3600)
        ))
        rig.values.quiet = false
        await rig.open()
        await rig.scheduler.evaluate()
        #expect(rig.scheduler.banner?.message == "Catalog not backed up for 1 day")
        // No changes since the set: never overdue, whatever the clock says.
        record = try #require(rig.store.runs[id])
        rig.store.committed = 41
        await rig.scheduler.evaluate()
        #expect(rig.scheduler.banner == nil)
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }

    @Test("Back Up Now without a destination shows the choose-location banner and starts nothing")
    func noDestination() async throws {
        let rig = try Rig()
        await rig.open()
        rig.scheduler.backUpNow()
        #expect(rig.scheduler.banner?.kind == .noDestination)
        #expect(!rig.log.contains("pin") && !rig.scheduler.isRunning)
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }

    @Test("Back Up Now with a destination completes: status value names the backup and sequence; the notice says verified")
    func backUpNow() async throws {
        let rig = try Rig()
        rig.store.settings = try BackupSettings(destinationBookmark: Data("/fake/destination".utf8), destinationDisplay: "destination")
        await rig.open()
        rig.scheduler.backUpNow()
        #expect(rig.scheduler.isRunning)
        // The run ends with the post-backup storage cleanup (`state=optimizing`), so wait on the
        // wall clock for the settled value, not merely for the end of `.running`.
        let settled = await Self.settle {
            let value = rig.scheduler.accessibilityValue
            return value.hasPrefix("backup state=complete") || value.hasPrefix("backup state=failed")
        }
        #expect(settled, "settled within 30 s: \(rig.scheduler.accessibilityValue)")
        #expect(!rig.scheduler.isRunning)
        let outcome = try #require(rig.scheduler.lastOutcome)
        #expect(rig.scheduler.accessibilityValue == "backup state=complete id=\(outcome.backupID) seq=42")
        #expect(rig.scheduler.notice?.hasPrefix("Catalog backed up (verified) at ") == true, "the note says when (review F5)")
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }

    @Test("Two overlapping storage cleanups: the refused one never ends the running one's optimizing state")
    func overlappingCleanups() async throws {
        let sweeper = GatedSweeper()
        let rig = try Rig(sweeper: sweeper)
        await rig.open()
        let first = Task { @MainActor in await rig.scheduler.optimizeStorage() }
        let entered = await Self.settle { sweeper.entered }
        #expect(entered, "the first cleanup holds in its inventory")
        #expect(rig.scheduler.accessibilityValue == "backup state=optimizing")
        let second = await rig.scheduler.optimizeStorage(automatic: true)
        if case .failure(let refused) = second {
            #expect(refused.code == .resourceUnavailable)
        } else {
            Issue.record("the overlapping cleanup ran: \(second)")
        }
        #expect(rig.scheduler.accessibilityValue == "backup state=optimizing", "the refused cleanup left the first one's state alone")
        sweeper.release()
        let result = await first.value
        if case .failure(let error) = result { Issue.record("the first cleanup failed: \(error)") }
        #expect(rig.scheduler.accessibilityValue == "backup state=idle", "the owner restored idle")
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }

    @Test("Back Up Now during the post-backup cleanup is queued and runs after it (never silently dropped)")
    func backUpNowQueuedDuringCleanup() async throws {
        let sweeper = GatedSweeper()
        let rig = try Rig(sweeper: sweeper)
        let events = Events()
        rig.scheduler.onEvent = { kind, _ in events.kinds.append(kind) }
        rig.store.settings = try BackupSettings(destinationBookmark: Data("/fake/destination".utf8), destinationDisplay: "destination")
        await rig.open()
        rig.scheduler.backUpNow()
        let entered = await Self.settle { sweeper.entered }
        #expect(entered, "the post-backup cleanup holds in its inventory")
        let first = try #require(rig.scheduler.lastOutcome)
        #expect(rig.scheduler.accessibilityValue == "backup state=optimizing")
        rig.scheduler.backUpNow()
        rig.scheduler.backUpNow()
        #expect(rig.scheduler.isBackupQueued)
        #expect(rig.scheduler.accessibilityValue == "backup state=optimizing queued=1")
        #expect(rig.scheduler.chipText == "Optimizing storage… (backup queued)")
        sweeper.release()
        let settled = await Self.settle {
            !rig.scheduler.isBackupQueued && !rig.scheduler.isRunning
                && (rig.scheduler.lastFailure != nil || rig.scheduler.lastOutcome.map { $0.backupID != first.backupID } == true)
        }
        #expect(settled, "the queued backup ran within 30 s: \(rig.scheduler.accessibilityValue)")
        #expect(rig.scheduler.lastFailure == nil)
        #expect(events.kinds.filter { $0 == "backupQueued" }.count == 1, "one request queued, however many clicks")
        #expect(events.kinds.filter { $0 == "backupStarted" }.count == 2, "the queued request started a second run")
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }

    @Test("The automatic run waits for 60 s of idle and a quiet app; a read-only catalog never backs up")
    func automaticWaitsForIdle() async throws {
        let rig = try Rig()
        rig.store.settings = try BackupSettings(destinationBookmark: Data("/fake/destination".utf8), destinationDisplay: "destination")
        rig.values.storage["TRBackupUnbackedSince.\(rig.summary.catalogID)"] = Date().addingTimeInterval(-25 * 3600).timeIntervalSince1970
        await rig.open()
        rig.scheduler.noteActivity()
        await rig.scheduler.evaluate()
        #expect(!rig.scheduler.isRunning && !rig.log.contains("pin"), "not idle yet: only the banner")
        #expect(rig.scheduler.banner?.actions == [.backUpNow, .settings])
        let readOnly = CatalogSummary(catalogID: rig.summary.catalogID, displayName: "Catalog", schemaVersion: try CatalogSchemaVersion(5),
                                      committedSequence: try CatalogSequence(42), mode: .readOnly(.openInAnotherProcess))
        rig.scheduler.catalogChanged(store: rig.store, summary: readOnly, package: rig.paths)
        #expect(!rig.scheduler.isAvailable)
        rig.scheduler.backUpNow()
        #expect(!rig.scheduler.isRunning)
        rig.scheduler.catalogChanged(store: nil, summary: nil, package: nil)
    }
}
