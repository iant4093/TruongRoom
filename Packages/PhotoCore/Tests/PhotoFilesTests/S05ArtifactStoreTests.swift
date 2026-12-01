import Darwin
import Foundation
import os
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// T16 (S05 brief section 4.3): the content-addressed artifact store and the staging sweep,
/// plus the UI-test disk-image allowance of the location policy (C5-5). The codec here is a
/// test container (`test.checksum`: payload + 4-byte sum); the real mask container follows
/// Q07.R15.
@Suite("S05 artifact store, staging sweep and disk-image allowance", .serialized)
struct S05ArtifactStoreTests {
    /// A test container: payload then a 4-byte little-endian byte sum; empty is invalid.
    struct ChecksumCodec: ArtifactFormatCodec {
        let formatID = "test.checksum"
        let formatVersion: UInt32 = 1

        static func encode(_ payload: [UInt8]) -> Data {
            let sum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
            return Data(payload + withUnsafeBytes(of: sum.littleEndian) { Array($0) })
        }

        func validate(_ bytes: Data) throws {
            guard bytes.count > 4 else { throw PhotoError(.integrityFailure, safeDiagnostic: "too short") }
            let payload = bytes.prefix(bytes.count - 4)
            let stored = bytes.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            guard payload.reduce(UInt32(0), { $0 &+ UInt32($1) }) == stored else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "checksum mismatch")
            }
        }
    }

    func package(_ workspace: TestWorkspace) throws -> CatalogPackagePaths {
        let url = workspace.url("Artifacts.trcat", directory: true)
        for folder in ["", "artifacts", "staging", "recovery"] {
            try FileManager.default.createDirectory(at: url.appending(path: folder), withIntermediateDirectories: true)
        }
        return try CatalogPackagePaths(packageURL: url)
    }

    func shasum(_ url: URL) throws -> String {
        String(try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", url.path(percentEncoded: false)]).output.prefix(64))
    }

    @Test("Stage → promote: content address, 0444, staging cleared, independent SHA-256; verify-on-read")
    func stageAndPromote() throws {
        let workspace = try TestWorkspace("s05-artifacts")
        defer { workspace.remove() }
        let paths = try package(workspace)
        let boundaries = OSAllocatedUnfairLock<[ArtifactBoundary]>(initialState: [])
        let store = PackageArtifactStore(paths: paths) { boundary, _ in boundaries.withLock { $0.append(boundary) } }
        let bytes = ChecksumCodec.encode(Array(0..<200).map { UInt8($0 % 251) })
        let command = CommandID()
        let staged = try store.stage(bytes, commandID: command, ordinal: 0, codec: ChecksumCodec())
        #expect(FileManager.default.fileExists(atPath: staged.stagingURL.path(percentEncoded: false)))
        let promoted = try store.promote(staged)
        #expect(promoted.outcome == .promoted && promoted.byteLength == Int64(bytes.count))
        let destination = PackageArtifactStore.promotedURL(paths, hash: staged.hash)
        #expect(destination.deletingLastPathComponent().lastPathComponent == String(staged.hash.hex.prefix(2)))
        #expect(try shasum(destination) == staged.hash.hex, "independent SHA-256 of the promoted bytes")
        let mode = try FileManager.default.attributesOfItem(atPath: destination.path(percentEncoded: false))[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o444)
        #expect(!FileManager.default.fileExists(atPath: staged.stagingURL.path(percentEncoded: false)))
        #expect(boundaries.withLock { $0 } == [.stagedUnflushed, .stagedFlushed, .renamedBeforeDirectoryFlush, .promoted])
        #expect(try store.read(hash: staged.hash, byteLength: staged.byteLength, codec: ChecksumCodec()) == bytes)
        try store.discardStaging(commandID: command)
        #expect(!FileManager.default.fileExists(atPath: PackageArtifactStore.stagingFolder(paths, commandID: command).path(percentEncoded: false)))
        let inventory = try store.inventory()
        #expect(inventory.promoted == [ArtifactInventory.Entry(hash: staged.hash, byteLength: staged.byteLength)])
    }

    @Test("EEXIST with equal bytes deduplicates; a different file at the address is integrityFailure and both are kept")
    func dedupeAndMismatch() throws {
        let workspace = try TestWorkspace("s05-artifacts-dedupe")
        defer { workspace.remove() }
        let paths = try package(workspace)
        let store = PackageArtifactStore(paths: paths)
        let bytes = ChecksumCodec.encode([1, 2, 3, 4, 5])
        _ = try store.promote(try store.stage(bytes, commandID: CommandID(), ordinal: 0, codec: ChecksumCodec()))
        let again = try store.stage(bytes, commandID: CommandID(), ordinal: 0, codec: ChecksumCodec())
        #expect(try store.promote(again).outcome == .deduplicated)
        #expect(!FileManager.default.fileExists(atPath: again.stagingURL.path(percentEncoded: false)))

        // Plant a different file at another payload's address, then promote that payload.
        let other = ChecksumCodec.encode([9, 9, 9, 9, 9, 9])
        let staged = try store.stage(other, commandID: CommandID(), ordinal: 0, codec: ChecksumCodec())
        let destination = PackageArtifactStore.promotedURL(paths, hash: staged.hash)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not the same bytes".utf8).write(to: destination)
        let error = caughtPhotoError { _ = try store.promote(staged) }
        #expect(error?.code == .integrityFailure)
        #expect(FileManager.default.fileExists(atPath: staged.stagingURL.path(percentEncoded: false)), "the staged copy is kept")
        #expect(try String(contentsOf: destination, encoding: .utf8) == "not the same bytes", "never overwritten")
        // Reading an address whose bytes differ is integrityFailure, never a substitute value.
        let read = caughtPhotoError { _ = try store.read(hash: staged.hash, byteLength: staged.byteLength, codec: ChecksumCodec()) }
        #expect(read?.code == .integrityFailure)
        let missing = caughtPhotoError { _ = try store.read(hash: S05Digest.make(3), byteLength: 9, codec: ChecksumCodec()) }
        #expect(missing?.code == .integrityFailure)
    }

    @Test("A codec rejection writes nothing; injected faults at every step surface typed errors and never promote")
    func faults() throws {
        let workspace = try TestWorkspace("s05-artifacts-faults")
        defer { workspace.remove() }
        let paths = try package(workspace)
        let plain = PackageArtifactStore(paths: paths)
        let corrupt = Data([1, 2, 3, 4, 5, 6, 7, 8])
        #expect(caughtPhotoError { _ = try plain.stage(corrupt, commandID: CommandID(), ordinal: 0, codec: ChecksumCodec()) }?.code == .integrityFailure)
        #expect(try plain.inventory().stagingFolders == 0, "nothing written for rejected bytes")

        let bytes = ChecksumCodec.encode([4, 3, 2, 1])
        for step in PackageArtifactStore.Step.allCases where step != .readPromoted {
            let store = PackageArtifactStore(paths: paths) { current in
                if current == step { throw POSIXErrorMapping.error(errno: step == .flushFile ? EIO : ENOSPC, operation: "injected") }
            }
            let command = CommandID()
            do {
                let staged = try store.stage(bytes, commandID: command, ordinal: 0, codec: ChecksumCodec())
                _ = try store.promote(staged)
                Issue.record("step \(step.rawValue) did not fail")
            } catch let error as PhotoError {
                #expect(error.code == (step == .flushFile ? .ioFailure : .diskFull), "\(step.rawValue): \(error)")
            }
            try? plain.discardStaging(commandID: command)
        }
    }

    @Test("Staging sweep: only command folders older than 24 h; manifest temp files and young folders stay")
    func sweep() throws {
        let workspace = try TestWorkspace("s05-sweep")
        defer { workspace.remove() }
        let paths = try package(workspace)
        let old = paths.stagingURL.appending(path: CommandID().description, directoryHint: .isDirectory)
        let young = paths.stagingURL.appending(path: CommandID().description, directoryHint: .isDirectory)
        for folder in [old, young] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appending(path: "0.partial"))
        }
        let manifestTemp = paths.stagingURL.appending(path: ".catalog-manifest.json.\(UUID().uuidString.lowercased()).tmp")
        try Data("{}".utf8).write(to: manifestTemp)
        let notACommand = paths.stagingURL.appending(path: "Some Folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: notACommand, withIntermediateDirectories: true)
        let past = Date().addingTimeInterval(-25 * 3600)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: old.path(percentEncoded: false))
        let report = try PackageArtifactStore.sweepStaging(paths, olderThan: 24 * 3600, now: Date())
        #expect(report.removedFolders == 1 && report.keptYoungFolders == 1 && report.otherEntries == 2 && report.failures == 0)
        #expect(!FileManager.default.fileExists(atPath: old.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: young.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: manifestTemp.path(percentEncoded: false)), "manifest temp files are never touched")
        #expect(FileManager.default.fileExists(atPath: notACommand.path(percentEncoded: false)))
    }

    // Batch B1-I (orchestrator decision 4): a Lightroom import's staged catalog copy is not this sweep's.
    @Test("Staging sweep: an old <uuid>/lr folder (a Lightroom import's staged copy) is left alone and is not a failure")
    func sweepLeavesLightroomStaging() throws {
        let workspace = try TestWorkspace("s05-sweep-lr")
        defer { workspace.remove() }
        let paths = try package(workspace)
        let run = paths.stagingURL.appending(path: CommandID().description, directoryHint: .isDirectory)
        let staged = run.appending(path: "lr", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: staged.appending(path: "catalog.lrcat"))
        let past = Date().addingTimeInterval(-25 * 3600)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: run.path(percentEncoded: false))
        let report = try PackageArtifactStore.sweepStaging(paths, olderThan: 24 * 3600, now: Date())
        #expect(report.failures == 0 && report.removedFolders == 0 && report.otherEntries == 1, "left to the Lightroom import's own sweep and Discard")
        #expect(FileManager.default.fileExists(atPath: staged.appending(path: "catalog.lrcat").path(percentEncoded: false)))
        #expect(PackageArtifactStore.lightroomStagedFolderName == LightroomStaging.stagedFolderName)
    }

    @Test("C5-5: the disk-image allowance accepts only this run's …/TestWork/…/ui-runs/<run>/full-mnt mount point")
    func diskImageAllowance() {
        let run = "run-20261001-1"
        let good = "/Volumes/Data/x/TestWork/S05/ui-runs/\(run)/full-mnt"
        #expect(CatalogLocationPolicy.uiTestDiskImageMountPoint(good, runName: run)?.lastPathComponent == "full-mnt")
        #expect(CatalogLocationPolicy.uiTestDiskImageMountPoint(good, runName: "other") == nil)
        #expect(CatalogLocationPolicy.uiTestDiskImageMountPoint("/Volumes/Photos/ui-runs/\(run)/full-mnt", runName: run) == nil)
        #expect(CatalogLocationPolicy.uiTestDiskImageMountPoint("relative/TestWork/ui-runs/\(run)/full-mnt", runName: run) == nil)
        #expect(CatalogLocationPolicy.uiTestDiskImageMountPoint(nil, runName: run) == nil)

        let policy = CatalogLocationPolicy(realHomeDirectory: URL(fileURLWithPath: "/Users/test"),
                                           uiTestDiskImageMountPoint: URL(fileURLWithPath: good))
        var image = VolumeFacts(volumeIsLocal: true, volumeIsInternal: false, volumeIsRemovable: false, volumeIsEjectable: true,
                                volumeIsReadOnly: false, fileSystemType: "apfs", mountIsLocal: true, mountIsReadOnly: false,
                                isUbiquitousItem: false, mountPoint: good)
        #expect(policy.evaluate(image, intent: .createWritable).verdict == .allowed)
        image.mountPoint = "/Volumes/Untitled"
        #expect(policy.evaluate(image, intent: .createWritable).verdict == .refused(.externalVolume), "any other external volume stays refused")
        let normal = CatalogLocationPolicy(realHomeDirectory: URL(fileURLWithPath: "/Users/test"))
        image.mountPoint = good
        #expect(normal.evaluate(image, intent: .createWritable).verdict == .refused(.externalVolume), "no allowance in a normal launch")
    }
}

enum S05Digest {
    static func make(_ byte: UInt8) -> SHA256Digest {
        try! SHA256Digest(bytes: [UInt8](repeating: byte, count: 32))
    }
}
