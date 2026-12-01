import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// A bounded disposable disk image mounted under TestWork (document 26: "Test real ENOSPC
/// using a disposable bounded volume, not by filling the user's disk"). Always detached.
final class DisposableVolume {
    let image: URL
    let mountPoint: URL

    init(workspace: TestWorkspace, fileSystem: String, megabytes: Int = 20) throws {
        image = workspace.url("volume-\(fileSystem.lowercased().filter(\.isLetter)).dmg")
        mountPoint = workspace.url("mnt-\(fileSystem.lowercased().filter(\.isLetter))", directory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let create = try Self.hdiutil([
            "create", "-size", "\(megabytes)m", "-fs", fileSystem, "-volname", "TRS02Test", "-type", "UDIF",
            image.path(percentEncoded: false),
        ], cleanUp: image)
        guard create.status == 0 else { throw VolumeError.hdiutil("create", create.output) }
        let attach = try Self.hdiutil([
            "attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path(percentEncoded: false),
            image.path(percentEncoded: false),
        ], cleanUp: nil)
        guard attach.status == 0 else { throw VolumeError.hdiutil("attach", attach.output) }
    }

    /// How often `hdiutil` is retried after the transient "Operation not permitted" (B1-H unit-3: `hdiutil create` failed once
    /// with it under load and passed alone, diskimage-1.log). Only that error is retried; every retry is logged.
    static let transientRetries = 3

    /// Runs `hdiutil` and retries, at most `transientRetries` times with a growing pause, only when it fails with
    /// "Operation not permitted"; `cleanUp` (a half-created image) is removed before each retry. Any other result is returned.
    static func hdiutil(_ arguments: [String], cleanUp: URL?) throws -> (status: Int32, output: String) {
        var result = try ExternalProcess.run("/usr/bin/hdiutil", arguments)
        var retry = 0
        while result.status != 0, result.output.contains("Operation not permitted"), retry < transientRetries {
            retry += 1
            print("DiskImageTests: hdiutil \(arguments.first ?? "") failed with \"Operation not permitted\" (exit \(result.status)); retry \(retry) of \(transientRetries)")
            if let cleanUp { try? FileManager.default.removeItem(at: cleanUp) }
            Thread.sleep(forTimeInterval: Double(retry))
            result = try ExternalProcess.run("/usr/bin/hdiutil", arguments)
        }
        if retry > 0 { print("DiskImageTests: hdiutil \(arguments.first ?? "") after \(retry) retr\(retry == 1 ? "y" : "ies"): exit \(result.status)") }
        return result
    }

    func detach() {
        var result = try? ExternalProcess.run("/usr/bin/hdiutil", ["detach", mountPoint.path(percentEncoded: false)])
        if result?.status != 0 {
            result = try? ExternalProcess.run("/usr/bin/hdiutil", ["detach", "-force", mountPoint.path(percentEncoded: false)])
        }
    }

    /// Fills the volume with a filler file until writes fail with ENOSPC.
    func fill() throws -> Int32 {
        let filler = mountPoint.appending(path: "filler.bin").path(percentEncoded: false)
        let fd = open(filler, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw VolumeError.hdiutil("open filler", String(errno)) }
        defer { close(fd) }
        var lastError: Int32 = 0
        for chunkSize in [1 << 20, 1 << 16, 1 << 12, 512] {
            let chunk = [UInt8](repeating: 0xa5, count: chunkSize)
            while true {
                let written = write(fd, chunk, chunk.count)
                if written < 0 { lastError = errno; break }
                if written < chunk.count { break }
            }
        }
        fsync(fd)
        return lastError
    }

    enum VolumeError: Error { case hdiutil(String, String) }
}

@Suite("Disposable disk images: location refusal and real ENOSPC", .serialized)
struct DiskImageTests {
    @Test("APFS and HFS+ disk images are refused for writable catalogs; nothing is created")
    func diskImagesRefused() throws {
        let workspace = try TestWorkspace("dmg-refusal")
        defer { workspace.remove() }
        for fileSystem in ["APFS", "HFS+"] {
            let volume = try DisposableVolume(workspace: workspace, fileSystem: fileSystem)
            defer { volume.detach() }
            let target = volume.mountPoint.appending(path: "New.trcat", directoryHint: .isDirectory)
            let assessment = try CatalogLocationPolicy().assess(target, intent: .createWritable)
            #expect(assessment.verdict == .refused(.externalVolume), "\(fileSystem): \(assessment.facts)")
            #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))

            #if DEBUG
            // With the test-only external-volume override, HFS+ is still refused as unqualified.
            let override = CatalogLocationPolicy(
                realHomeDirectory: CatalogLocationPolicy.realHomeDirectory(), allowingExternalVolumesForTesting: true
            )
            let overridden = try override.assess(target, intent: .createWritable)
            #expect(overridden.verdict == (fileSystem == "APFS" ? .allowed : .refused(.unqualifiedFilesystem)), "\(overridden.facts)")
            #endif
        }
    }

    @Test("Real ENOSPC while writing the manifest is diskFull; no manifest and no temp file remain")
    func manifestDiskFull() throws {
        let workspace = try TestWorkspace("dmg-enospc-files")
        defer { workspace.remove() }
        let volume = try DisposableVolume(workspace: workspace, fileSystem: "APFS")
        defer { volume.detach() }
        let access = CatalogPackageFileAccess()
        let created = try access.createPackage(at: volume.mountPoint.appending(path: "Full.trcat", directoryHint: .isDirectory))
        defer { created.lease.release() }
        let fillError = try volume.fill()
        #expect(fillError == ENOSPC, "filler stopped with errno \(fillError)")

        let error = caughtPhotoError {
            try access.writeManifest(CatalogManifest(catalogID: CatalogID()), to: created.paths, lease: created.lease)
        }
        #expect(error?.code == .diskFull, "got \(String(describing: error))")
        #expect(!FileManager.default.fileExists(atPath: created.paths.manifestURL.path(percentEncoded: false)))
        let staging = try FileManager.default.contentsOfDirectory(atPath: created.paths.stagingURL.path(percentEncoded: false))
        #expect(staging.isEmpty, "temporary manifest removed: \(staging)")
    }
}
