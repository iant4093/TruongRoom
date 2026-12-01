import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The backup protocol's order and its crash-point handling (S05b brief sections 2.3, 2.5 and 2.6)
/// on in-memory fakes: preflight writes nothing; pins before the copy; the manifest last; the
/// set verified before it is published and completed; a failure cleans only its own staging and
/// ends its row; BK8 completes a published set, BK3+ resumes, BK2 abandons; retention only after
/// a completed run and never for a pre-migration backup. The real layers are covered in
/// PhotoFilesTests/PhotoCatalogTests and end to end by the DurabilityHost (I1–I4).
@Suite("S05b backup runner protocol (fakes)", .serialized)
struct S05bRunnerTests {
    struct Rig {
        let log = BackupCallLog()
        let catalogID = CatalogID()
        let files: FakeBackupFiles
        let store: FakeBackupStore
        let maintenance: FakeMaintenance
        let runner: BackupRunner
        let paths: CatalogPackagePaths
        let codec: FakeManifestCodec

        init(artifacts count: Int = 3, now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_759_320_000) }) throws {
            let rows = try (0..<count).map { index in
                BackupArtifactRow(hash: try SHA256Digest(bytes: [UInt8](repeating: UInt8(index + 1), count: 32)), byteLength: 100,
                                  formatID: "pealpha", formatVersion: 1)
            }
            files = FakeBackupFiles(log: log)
            store = FakeBackupStore(log: log, catalogID: catalogID, artifacts: rows)
            maintenance = FakeMaintenance(log: log, catalogID: catalogID, artifacts: rows)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let codec = FakeManifestCodec()
            self.codec = codec
            runner = BackupRunner(services: BackupRunner.Services(
                files: files, maintenance: maintenance, manifests: codec, digester: FakeDigester(), codecs: [:],
                appVersion: "0.1.0", appBuild: "1", now: now, calendar: calendar
            ))
            paths = try CatalogPackagePaths(packageURL: URL(fileURLWithPath: "/fake/Catalog.trcat", isDirectory: true))
        }

        func request(_ reason: BackupReason = .manual) -> BackupRunner.Request {
            BackupRunner.Request(catalogID: catalogID, catalogName: "Catalog", package: paths, destination: files.destination,
                                 destinationDisplay: "Disk", reason: reason)
        }

        func run(_ reason: BackupReason = .manual) async throws -> BackupRunner.Outcome {
            try await runner.run(request(reason), store: store, cancel: BackupCancellation(), progress: { _ in })
        }
    }

    static func index(_ log: [String], _ prefix: String) -> Int {
        log.firstIndex { $0.hasPrefix(prefix) } ?? -1
    }

    @Test("A run: preflight, chain, tidy, staging, pins + copy, seal, artifacts, manifest, verification, publish, complete, retention — in that order")
    func order() async throws {
        let rig = try Rig()
        let outcome = try await rig.run()
        let log = rig.log.all
        let steps = ["chain(create: false)", "chain(create: true)", "finishTrash", "cleanStaleStaging", "prepareStaging", "pin", "seal",
                     "copyArtifacts", "writeManifest", "checkSetFiles", "publish", "complete"]
        let positions = steps.map { Self.index(log, $0) }
        #expect(!positions.contains(-1), "\(log)")
        #expect(positions == positions.sorted(), "steps out of order: \(log)")
        #expect(outcome.sourceSequence == 42 && outcome.artifactCount == 3 && !outcome.resumed)
        #expect(rig.store.runs[outcome.backupID]?.state == .complete)
        #expect(rig.files.sets.count == 1 && rig.files.staging.isEmpty)
        // A second run links from the first set.
        _ = try await rig.run()
        #expect(rig.log.all.contains("copyArtifacts(previous: true)"))
    }

    @Test("F1: on a volume without exclusive rename or hard links the set is published by a plain rename, re-verified by its final name, and the manifest records the volume")
    func exFATLikeVolume() async throws {
        let rig = try Rig()
        rig.files.volume = BackupVolumeCapabilities(
            format: "exfat", exclusiveRename: false, hardLinks: false, lockedFileModes: false, fullFsync: true, journaled: false
        )
        let first = try await rig.run()
        let second = try await rig.run()
        let log = rig.log.all
        #expect(log.contains("probe") && log.contains("publish(plain)") && !log.contains("publish"), "\(log)")
        // Each run verifies in staging and again under the final name after the plain publish.
        let checks = log.filter { $0 == "checkSetFiles" }.count
        #expect(checks == 4, "two runs × (staging + published): \(checks)")
        #expect(second.linked == 0 && second.copied == second.artifactCount, "no hard links: every artifact copied")
        _ = first
        let record = try rig.codec.decode(try rig.files.readManifest(in: rig.files.chainLocation.setFolder(second.setName)))
        #expect(record.volume.format == "exfat" && !record.volume.lockedFileModes && !record.volume.exclusiveRename)
    }

    @Test("F1: a volume whose file-size limit is below the catalog database is refused before anything is staged")
    func fileSizeLimit() async throws {
        let rig = try Rig()
        rig.files.volume = BackupVolumeCapabilities(
            format: "msdos", exclusiveRename: false, hardLinks: false, lockedFileModes: false, fullFsync: true, journaled: false,
            maximumFileBytes: 1000
        )
        let error = await caughtPhotoErrorAsync { _ = try await rig.run() }
        #expect(error?.code == .unsupportedOperation && error?.detail == .backupDestinationRefused(.fileSizeLimit), "\(String(describing: error))")
        #expect(!rig.log.contains("prepareStaging") && !rig.log.contains("pin"))
    }

    @Test("Preflight: a destination without room fails with diskFull before anything is written or pinned")
    func preflightDiskFull() async throws {
        let rig = try Rig()
        rig.files.free = 1 << 20
        let error = await caughtPhotoErrorAsync { _ = try await rig.run() }
        #expect(error?.code == .diskFull)
        #expect(!rig.log.contains("chain(create: true)") && !rig.log.contains("prepareStaging") && !rig.log.contains("pin"))
        #expect(rig.store.runs.isEmpty)
    }

    @Test("A failure after the pins cleans only this run's staging and ends its row failed with the code; nothing is published")
    func failureCleansOwnState() async throws {
        let rig = try Rig()
        rig.files.copyError = PhotoError(.diskFull, safeDiagnostic: "ENOSPC")
        let error = await caughtPhotoErrorAsync { _ = try await rig.run() }
        #expect(error?.code == .diskFull)
        let run = try #require(rig.store.runs.values.first)
        #expect(run.state == .failed && run.errorCode == "diskFull")
        #expect(rig.log.contains("cleanStaging(\(run.backupID))") && !rig.log.contains("publish"))
        #expect(rig.files.staging.isEmpty && rig.files.sets.isEmpty)
    }

    @Test("Cancel during the copy ends the row cancelled (not failed) and cleans its staging")
    func cancel() async throws {
        let rig = try Rig()
        let cancel = BackupCancellation()
        let error = await caughtPhotoErrorAsync {
            _ = try await rig.runner.run(rig.request(), store: rig.store, cancel: cancel, progress: { step in
                if step.phase == .copyingDatabase { cancel.cancel() }
            })
        }
        #expect(error?.code == .cancelled)
        let run = try #require(rig.store.runs.values.first)
        #expect(run.state == .cancelled && run.errorCode == nil)
        #expect(rig.log.contains("cleanStaging(\(run.backupID))") && rig.files.staging.isEmpty)
    }

    @Test("BK8: a running row whose set is already published is verified and completed (no new staging)")
    func reconcilePublished() async throws {
        let rig = try Rig()
        let first = try await rig.run()
        // Rewind the live row to running, as a crash between the rename and the live update leaves it.
        let name = first.setName
        rig.store.runs[first.backupID] = rig.store.record(first.backupID, reason: .manual, state: .running, name: name, sequence: 42)
        let before = rig.log.all.filter { $0 == "prepareStaging" }.count
        let outcome = try await rig.run()
        #expect(outcome.backupID == first.backupID && outcome.resumed && outcome.reconciled.first?.contains("BK8") == true)
        #expect(rig.store.runs[first.backupID]?.state == .complete)
        #expect(rig.log.all.filter { $0 == "prepareStaging" }.count == before, "no new run")
    }

    @Test("BK3–BK7: a sealed staging folder resumes at the artifact step with the same backup ID; BK2: no seal → abandoned and a new run")
    func reconcileStaging() async throws {
        let rig = try Rig()
        _ = try await rig.files.chain(in: rig.files.destination, catalogID: rig.catalogID, catalogName: "Catalog", create: true)
        let resumedID = BackupID()
        let name = BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_300_000), backupID: resumedID)
        rig.store.runs[resumedID] = rig.store.record(resumedID, reason: .scheduled, state: .running, name: name, sequence: 42)
        let staging = try rig.files.prepareStaging(in: rig.files.chainLocation, backupID: resumedID)
        _ = try rig.files.sealDatabase(in: staging)
        let outcome = try await rig.run()
        #expect(outcome.backupID == resumedID && outcome.resumed && outcome.setName == name)
        #expect(rig.store.runs[resumedID]?.state == .complete)

        let abandonedID = BackupID()
        rig.store.runs[abandonedID] = rig.store.record(abandonedID, reason: .manual, state: .running,
                                                       name: BackupSetName(createdAt: Date(), backupID: abandonedID), sequence: 42)
        _ = try rig.files.prepareStaging(in: rig.files.chainLocation, backupID: abandonedID)
        let next = try await rig.run()
        #expect(rig.store.runs[abandonedID]?.state == .abandoned)
        #expect(rig.log.contains("cleanStaging(\(abandonedID))"))
        #expect(next.backupID != abandonedID && rig.store.runs[next.backupID]?.state == .complete)
        #expect(next.reconciled.contains { $0.hasPrefix("abandoned \(abandonedID)") })
    }

    @Test("A running row at an unreachable destination is abandoned before a new run")
    func reconcileElsewhere() async throws {
        let rig = try Rig()
        let id = BackupID()
        rig.store.runs[id] = rig.store.record(id, reason: .manual, state: .running, name: BackupSetName(createdAt: Date(), backupID: id), sequence: 1)
        _ = try await rig.run()
        #expect(rig.store.runs[id]?.state == .abandoned)
    }

    @Test("Retention after each completed run keeps the newest per day (UTC here); the run's own set is never retired")
    func retention() async throws {
        let clock = BackupTestClock(start: Date(timeIntervalSince1970: 1_759_320_000))
        let rig = try Rig(now: { clock.now() })
        for _ in 0..<3 {
            _ = try await rig.run()
            clock.advance(3600)
        }
        #expect(rig.files.sets.count == 1, "three runs on one day keep the newest")
        #expect(rig.log.all.filter { $0.hasPrefix("retire(") }.count == 2)
        clock.advance(86400)
        _ = try await rig.run()
        #expect(rig.files.sets.count == 2, "a new day keeps one more")
    }

    @Test("Two runs in the same second: the second set's name is one second later, so retention keeps the set made last")
    func sameSecondNamesStayOrdered() async throws {
        let rig = try Rig()
        let first = try await rig.run()
        let second = try await rig.run()
        #expect(second.setName.createdAtSeconds == first.setName.createdAtSeconds + 1)
        #expect(rig.files.sets.count == 1 && rig.files.sets.keys.contains(second.setName), "the newest of the day is the one made last")
    }

    @Test("A pre-migration backup reads the old schema read-only, writes no live row and is never rotated")
    func preMigration() async throws {
        let rig = try Rig()
        rig.maintenance.schema = 3
        let outcome = try await rig.runner.preMigrationBackup(
            package: rig.paths, catalogID: rig.catalogID, catalogName: "Old", destination: rig.files.destination, destinationDisplay: "Disk",
            cancel: BackupCancellation(), progress: { _ in }
        )
        #expect(outcome.sourceSchemaVersion == 3 && outcome.sourceSequence == 42)
        #expect(rig.log.contains("readOnlyCopy") && !rig.log.contains("pin") && !rig.log.contains("complete"))
        #expect(!rig.log.contains("retire(") && rig.store.runs.isEmpty)
        #expect(rig.files.sets.count == 1)
    }

    @Test("Verification refuses a set whose manifest names another catalog or whose database differs")
    func verificationRefusals() async throws {
        let rig = try Rig()
        let outcome = try await rig.run()
        let set = rig.files.chainLocation.setFolder(outcome.setName)
        _ = try await rig.runner.verifySet(set, expectedBackupID: outcome.backupID, expectedCatalogID: rig.catalogID)
        let other = await caughtPhotoErrorAsync { _ = try await rig.runner.verifySet(set, expectedCatalogID: CatalogID()) }
        #expect(other?.code == .integrityFailure)
        rig.maintenance.sequence = 41
        let changed = await caughtPhotoErrorAsync { _ = try await rig.runner.verifySet(set) }
        #expect(changed?.code == .integrityFailure && changed?.safeDiagnostic.contains("sequence") == true)
    }

    @Test("Manifest display name and app tokens are sanitized (no slash, control characters or spaces)")
    func sanitizing() {
        #expect(BackupRunner.displayName("My/Cat\u{7}alog ") == "MyCatalog")
        #expect(BackupRunner.displayName("") == "Catalog")
        #expect(BackupRunner.token("0.1 beta") == "0.1beta" && BackupRunner.token("") == "unknown")
    }
}

final class BackupTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(start: Date) { current = start }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}
