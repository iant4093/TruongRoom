import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// An exFAT disk image attached by hdiutil. exFAT cannot be mounted at a custom mount point
/// (measured: "no mountable file systems"), so it mounts under /Volumes with a unique name; it is
/// always detached by the test.
final class ExFATVolume {
    let image: URL
    let mountPoint: URL

    init(workspace: TestWorkspace, megabytes: Int = 64) throws {
        let name = "TRX" + String(UUID().uuidString.prefix(6))
        image = workspace.url("exfat-\(name).dmg")
        let create = try ExternalProcess.run("/usr/bin/hdiutil", [
            "create", "-size", "\(megabytes)m", "-fs", "ExFAT", "-volname", name, "-type", "UDIF", image.path(percentEncoded: false),
        ])
        guard create.status == 0 else { throw DisposableVolume.VolumeError.hdiutil("create", create.output) }
        let attach = try ExternalProcess.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", image.path(percentEncoded: false)])
        guard attach.status == 0, let line = attach.output.split(separator: "\n").last(where: { $0.contains("/Volumes/") }),
              let range = line.range(of: "/Volumes/")
        else { throw DisposableVolume.VolumeError.hdiutil("attach", attach.output) }
        mountPoint = URL(fileURLWithPath: String(line[range.lowerBound...]).trimmingCharacters(in: .whitespaces), isDirectory: true)
    }

    /// Detaches and waits until the image is gone from `hdiutil info`: exFAT is served by an FSKit
    /// extension whose teardown can outlive `hdiutil detach`, and a disk image created while it still
    /// holds the device node hung `newfs_apfs` in a later test (measured in the S05b fix round).
    func detach() {
        var result = try? ExternalProcess.run("/usr/bin/hdiutil", ["detach", mountPoint.path(percentEncoded: false)])
        if result?.status != 0 {
            result = try? ExternalProcess.run("/usr/bin/hdiutil", ["detach", "-force", mountPoint.path(percentEncoded: false)])
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            let info = (try? ExternalProcess.run("/usr/bin/hdiutil", ["info"]))?.output ?? ""
            if !info.contains(image.lastPathComponent) { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 2)
    }
}

/// The S05b review fixes at the file layer: F1 (destination capabilities are probed, and exFAT
/// works with the same verification), F2 (the sweep re-checks a file's age before unlinking) and
/// F3 (crash cleanup removes the copy's `-wal`/`-shm`).
@Suite("S05b review fixes: volume probe, exFAT sets, sweep re-check, sidecar cleanup", .serialized)
struct S05bReviewFixTests {
    typealias Base = S05bBackupFilesTests

    static func manifestBytes(_ id: BackupID) -> Data { Data("{\"backupID\":\"\(id)\"}".utf8) }

    @Test("F1: the probe on APFS measures every guarantee; it leaves nothing behind")
    func probeAPFS() throws {
        let workspace = try TestWorkspace("s05b-probe-apfs")
        defer { workspace.remove() }
        let folder = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let volume = try BackupSetFiles().probeVolume(at: folder)
        #expect(volume.format == "apfs" && volume.isComplete && volume.maximumFileBytes == nil, "\(volume)")
        #expect(Base.names(folder).isEmpty, "no probe folder left: \(Base.names(folder))")
        let assessment = try BackupSetFiles().assess(destination: folder, catalogPackage: nil)
        #expect(assessment.volume == volume && assessment.facts["volumeFormat"] == "apfs")
    }

    @Test("F1: on a real exFAT disk image the probe measures its limits, and a set is written, verified, published, protected from overwrite, retired and cleaned with no leftovers")
    func exFATSet() throws {
        let workspace = try TestWorkspace("s05b-exfat")
        defer { workspace.remove() }
        let live = try Base.live(workspace, count: 3)
        let disk = try ExFATVolume(workspace: workspace)
        defer { disk.detach() }
        let files = BackupSetFiles()
        let assessment = try files.assess(destination: disk.mountPoint, catalogPackage: live.paths.packageURL)
        #expect(assessment.verdict == .allowed, "exFAT is a supported destination (user decision): \(assessment.verdict)")
        let volume = try #require(assessment.volume)
        #expect(volume.format == "exfat", "\(volume)")
        #expect(!volume.exclusiveRename && !volume.hardLinks && !volume.lockedFileModes && !volume.journaled, "\(volume)")
        #expect(BackupFailureText.destinationNote(volume) != nil)
        #expect(Base.names(disk.mountPoint).filter { $0.hasPrefix(".TruongRoom-probe-") || $0.hasPrefix("._.TruongRoom-probe-") }.isEmpty,
                "the probe left nothing: \(Base.names(disk.mountPoint))")

        let chain = try #require(try files.chain(in: disk.mountPoint, catalogID: CatalogID(), catalogName: "C", create: true))
        // A first set: copied (no links), not locked, published by a plain rename.
        let firstID = BackupID()
        let first = try Base.sealedSet(files, chain: chain, id: firstID)
        let copied = try files.copyArtifacts(live.rows, into: first, livePackage: live.paths, previousSet: nil, volume: volume,
                                             isCancelled: { false }, progress: { _, _ in }, afterFirst: {})
        #expect(copied.copied == 3 && copied.linked == 0)
        _ = try files.writeManifest(Self.manifestBytes(firstID), into: first)
        let check = try files.checkSetFiles(in: first, rows: live.rows, codecs: ["test.blob": Base.TestCodec()], lockedFileModes: false,
                                            isCancelled: { false })
        #expect(check.unexpectedEntries.isEmpty && check.decodedByCodec == 3, "AppleDouble companions are not set content: \(check.unexpectedEntries)")
        #expect(caughtPhotoError {
            _ = try files.checkSetFiles(in: first, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false })
        }?.code == .integrityFailure, "a set that claims locked modes must have them")
        let firstName = BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_400_000), backupID: firstID)
        let published = try files.publish(staging: first, in: chain, as: firstName, volume: volume)
        #expect(try files.listSets(in: chain).map(\.name) == [firstName])

        // A name that is taken is a typed failure, never an overwrite.
        let other = try Base.sealedSet(files, chain: chain, id: BackupID())
        let before = try Data(contentsOf: published.appending(path: "catalog.sqlite.sha256"))
        let taken = caughtPhotoError { _ = try files.publish(staging: other, in: chain, as: firstName, volume: volume) }
        #expect(taken?.code == .integrityFailure, "\(String(describing: taken))")
        #expect(try Data(contentsOf: published.appending(path: "catalog.sqlite.sha256")) == before, "the published set is unchanged")

        // A second set: the previous set's files are not linked (no hard links), every file copied.
        let secondID = BackupID()
        let second = try Base.sealedSet(files, chain: chain, id: secondID)
        let again = try files.copyArtifacts(live.rows, into: second, livePackage: live.paths, previousSet: published, volume: volume,
                                            isCancelled: { false }, progress: { _, _ in }, afterFirst: {})
        #expect(again.linked == 0 && again.copied == 3)

        // Crash cleanup of a staging folder (the copy's sidecars included) and retention leave nothing.
        try Data("wal".utf8).write(to: other.appending(path: "catalog.sqlite-wal"))
        try Data("shm".utf8).write(to: other.appending(path: "catalog.sqlite-shm"))
        let cleaned = try files.cleanStaleStaging(in: chain, except: secondID)
        #expect(cleaned.leftInPlace.isEmpty, "\(cleaned.leftInPlace)")
        let renamed = RenameFlag()
        let retired = try files.retire(BackupSetEntry(name: firstName, url: published), in: chain, volume: volume, afterRename: { renamed.set() })
        #expect(renamed.value && retired.leftInPlace.isEmpty, "\(retired.leftInPlace)")
        #expect(Base.names(chain.trashURL).isEmpty, "trash empty (AppleDouble companions included): \(Base.names(chain.trashURL))")
        _ = try files.cleanStaging(in: chain, backupID: secondID)
        #expect(Base.names(chain.stagingURL).isEmpty, "staging empty: \(Base.names(chain.stagingURL))")
        #expect(try files.listSets(in: chain).isEmpty)
    }

    @Test("F3: a crash between the snapshot copy and its switch to DELETE leaves -wal/-shm in staging; cleanup removes them with the set's other files")
    func sidecarsCleaned() throws {
        let workspace = try TestWorkspace("s05b-f3")
        defer { workspace.remove() }
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let id = BackupID()
        let staging = try files.prepareStaging(in: chain, backupID: id)
        // The copy is in WAL mode while the backup API runs (it copies the live header).
        try Data(repeating: 7, count: 4096).write(to: staging.appending(path: "catalog.sqlite-wal"))
        try Data(repeating: 8, count: 32768).write(to: staging.appending(path: "catalog.sqlite-shm"))
        let report = try files.cleanStaleStaging(in: chain, except: nil)
        #expect(report.leftInPlace.isEmpty, "\(report.leftInPlace)")
        #expect(report.removedFiles == 3 && report.removedFolders == 1, "\(report)")
        #expect(Base.names(chain.stagingURL).isEmpty)
    }

    @Test("F2: the sweep re-checks a file's age immediately before unlinking: a refreshed old orphan is kept, an untouched one removed")
    func refreshedOrphanKept() throws {
        let workspace = try TestWorkspace("s05b-f2-sweep")
        defer { workspace.remove() }
        let live = try Base.live(workspace, count: 2)
        let old = Date().addingTimeInterval(-48 * 3600)
        for row in live.rows {
            let path = PackageArtifactStore.promotedURL(live.paths, hash: row.hash).path(percentEncoded: false)
            var times = [timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0), timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0)]
            #expect(utimes(path, &times) == 0)
        }
        let sweep = PackageArtifactSweep()
        let planned = try sweep.promotedFiles(in: live.paths).files
        #expect(planned.allSatisfy { $0.modified < Date().addingTimeInterval(-24 * 3600) }, "both look like old orphans when planned")
        // A new reference arrives after the plan: the store refreshes the file (dedupe path).
        let refreshed = live.rows[0].hash
        #expect(utimes(PackageArtifactStore.promotedURL(live.paths, hash: refreshed).path(percentEncoded: false), nil) == 0)
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        #expect(try sweep.removePromoted(refreshed, in: live.paths, notModifiedSince: cutoff) == false, "the refreshed file is kept")
        #expect(FileManager.default.fileExists(atPath: PackageArtifactStore.promotedURL(live.paths, hash: refreshed).path(percentEncoded: false)))
        #expect(try sweep.removePromoted(live.rows[1].hash, in: live.paths, notModifiedSince: cutoff), "the untouched orphan is removed")
        #expect(!FileManager.default.fileExists(atPath: PackageArtifactStore.promotedURL(live.paths, hash: live.rows[1].hash).path(percentEncoded: false)))
    }
}

final class RenameFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
