import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// T11 (S06 brief 4.1, 6.2): the atomic output writer — exclusive temporaries, verification by
/// reopen, flush, exclusive rename (EEXIST → the caller's next suffix, never an overwrite),
/// removal of the job's own temporaries only, the source allowlist, and a real ENOSPC on a
/// ≤ 64 MiB disposable APFS image (always detached).
@Suite("S06 atomic output writer (T11)", .serialized)
struct S06AtomicWriterTests {
    let writer = AtomicOutputWriter()

    func folder(_ workspace: TestWorkspace) throws -> URL {
        let url = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("T11: O_EXCL temporaries; reopen digest; flush; exclusive rename; the final name holds the verified bytes")
    func happyPath() throws {
        let workspace = try TestWorkspace("s06-writer-happy")
        defer { workspace.remove() }
        let folder = try folder(workspace)
        let token = UUID()
        let name = OutputNaming.partialName(itemToken: token, attempt: 0)
        let temporary = try writer.createTemporary(in: folder, name: name)
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        #expect(payload.withUnsafeBytes { temporary.write($0) })
        #expect(temporary.bytesWritten == Int64(payload.count) && temporary.firstError == nil)
        // A second temporary with the same name is refused (O_EXCL).
        #expect(caughtPhotoError { _ = try writer.createTemporary(in: folder, name: name) }?.detail == .targetExists)
        let digest = try writer.digestTemporary(temporary)
        #expect(digest.bytes == Int64(payload.count))
        #expect(digest.digest.hex == (try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", temporary.url.path(percentEncoded: false)]).output.prefix(64)).description)
        try writer.flushAndClose(temporary)
        #expect(try writer.promote(temporary, to: "IMG_0001.jpg") == .promoted)
        try writer.syncFolder(folder)
        let final = folder.appending(path: "IMG_0001.jpg")
        #expect(try Data(contentsOf: final) == payload)
        #expect(!FileManager.default.fileExists(atPath: temporary.url.path(percentEncoded: false)), "the temporary became the final file")
        #expect(try writer.fileFacts(name: "IMG_0001.jpg", in: folder)?.digest == digest.digest)
        #expect(try writer.fileFacts(name: "absent.jpg", in: folder) == nil)
    }

    @Test("T11: EEXIST at the rename reports nameTaken and leaves the existing file byte-identical; a case-variant name collides too")
    func neverOverwrites() throws {
        let workspace = try TestWorkspace("s06-writer-eexist")
        defer { workspace.remove() }
        let folder = try folder(workspace)
        let existing = Data("someone else's photo".utf8)
        try existing.write(to: folder.appending(path: "IMG_0002.JPG"))
        let temporary = try writer.createTemporary(in: folder, name: OutputNaming.partialName(itemToken: UUID(), attempt: 1))
        _ = Data("ours".utf8).withUnsafeBytes { temporary.write($0) }
        try writer.flushAndClose(temporary)
        #expect(try writer.promote(temporary, to: "IMG_0002.JPG") == .nameTaken)
        #expect(try writer.promote(temporary, to: "img_0002.jpg") == .nameTaken, "APFS is case-insensitive by default")
        #expect(try Data(contentsOf: folder.appending(path: "IMG_0002.JPG")) == existing)
        #expect(try writer.promote(temporary, to: "IMG_0002-2.jpg") == .promoted)
        #expect(caughtPhotoError { _ = try writer.promote(temporary, to: ".hidden") }?.code == .invalidInput, "refused final names")
    }

    @Test("T11: discard and Resume/Discard cleanup remove only this job's own temporaries; other files stay")
    func ownTemporariesOnly() throws {
        let workspace = try TestWorkspace("s06-writer-cleanup")
        defer { workspace.remove() }
        let folder = try folder(workspace)
        let mine = UUID()
        let theirs = UUID()
        for (token, attempt) in [(mine, 0), (mine, 1), (theirs, 0)] {
            let temporary = try writer.createTemporary(in: folder, name: OutputNaming.partialName(itemToken: token, attempt: attempt))
            try writer.flushAndClose(temporary)
        }
        try Data("x".utf8).write(to: folder.appending(path: ".truongroom-\(CommandID()).partial")) // import's pattern: never export's
        try Data("x".utf8).write(to: folder.appending(path: "IMG_0003.jpg"))
        let removed = try writer.removeOwnTemporaries(in: folder, tokens: [mine])
        #expect(removed == 2)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))
        #expect(left.contains(OutputNaming.partialName(itemToken: theirs, attempt: 0)) && left.contains("IMG_0003.jpg") && left.count == 3)
        let temporary = try writer.createTemporary(in: folder, name: OutputNaming.partialName(itemToken: UUID(), attempt: 0))
        writer.discard(temporary)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) == left)
        #expect(caughtPhotoError { _ = try writer.createTemporary(in: folder, name: "IMG_0004.jpg") }?.code == .invalidInput,
                "only the export temporary pattern can be created")
    }

    @Test("T11: refused destinations: inside the catalog package; facts report APFS, local, writable")
    func destinationFacts() throws {
        let workspace = try TestWorkspace("s06-writer-facts")
        defer { workspace.remove() }
        let folder = try folder(workspace)
        let facts = try writer.destinationFacts(folder)
        #expect(facts.fileSystem == "apfs" && facts.isLocal && !facts.isReadOnly && facts.isQualified && facts.refusal == nil)
        #expect(facts.availableBytes > 0 && facts.capacityBytes >= facts.availableBytes)
        let package = workspace.url("My.trcat", directory: true)
        try FileManager.default.createDirectory(at: package.appending(path: "exports"), withIntermediateDirectories: true)
        #expect(writer.isInside(package.appending(path: "exports"), package: package))
        #expect(writer.isInside(package, package: package))
        #expect(!writer.isInside(folder, package: package))
        let exfat = OutputDestinationFacts(displayName: "Card", volumeUUID: nil, fileSystem: "exfat", isLocal: true, isReadOnly: false,
                                           availableBytes: 1, capacityBytes: 1)
        #expect(!exfat.isQualified && exfat.refusal?.contains("APFS") == true)
        #expect(try writer.existingNames(in: folder, limit: 10).isEmpty)
        for index in 0..<12 { try Data().write(to: folder.appending(path: "f\(index)")) }
        #expect(caughtPhotoError { _ = try writer.existingNames(in: folder, limit: 10) }?.code == .resourceUnavailable, "one bounded listing")
    }

    @Test("T11: a real ENOSPC while writing on a ≤ 64 MiB APFS image is diskFull; the temporary is removed; nothing final appears")
    func realDiskFull() throws {
        let workspace = try TestWorkspace("s06-writer-enospc")
        defer { workspace.remove() }
        let volume = try DisposableVolume(workspace: workspace, fileSystem: "APFS", megabytes: 64)
        defer { volume.detach() }
        let folder = volume.mountPoint
        let temporary = try writer.createTemporary(in: folder, name: OutputNaming.partialName(itemToken: UUID(), attempt: 0))
        let chunk = Data(repeating: 0x5a, count: 1 << 20)
        var accepted = true
        var written = 0
        while accepted, written < 200 {
            accepted = chunk.withUnsafeBytes { temporary.write($0) }
            written += 1
        }
        #expect(!accepted, "the 64 MiB volume refuses a 200 MiB output")
        #expect(temporary.firstError?.code == .diskFull, "\(String(describing: temporary.firstError))")
        #expect(caughtPhotoError { try writer.flushAndClose(temporary) }?.code == .diskFull, "the first error stays")
        writer.discard(temporary)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            .filter { !$0.hasPrefix(".") || OutputNaming.isOwnPartialName($0) }
        #expect(left.isEmpty, "no partial and no final file: \(left)")
    }

    @Test("T11: the export owner paths call no removal API except the allowlisted own-temporary unlinks")
    func removalAllowlist() throws {
        let owners = ["Packages/PhotoCore/Sources/PhotoFiles/Output", "Packages/PhotoCore/Sources/PhotoApplication/Export",
                      "Packages/PhotoCore/Sources/PhotoImaging/Output", "Packages/PhotoCore/Sources/PhotoCatalog/Export", "AppMac/Features/Export"]
        let pattern = try Regex(#"\b(unlink|unlinkat|rmdir|removeItem|trashItem|ftruncate|truncate|removefile)\s*\("#)
        var hits: [String] = []
        var allowlisted = 0
        for owner in owners {
            let folder = repositoryRoot.appending(path: owner, directoryHint: .isDirectory)
            guard let enumerator = FileManager.default.enumerator(atPath: folder.path(percentEncoded: false)) else { continue }
            while let relative = enumerator.nextObject() as? String {
                guard relative.hasSuffix(".swift") else { continue }
                let text = try String(contentsOf: folder.appending(path: relative), encoding: .utf8)
                for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                where line.contains(pattern) && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    if line.contains("export-removal-allowlist") { allowlisted += 1 } else { hits.append("\(owner)/\(relative):\(number + 1)") }
                }
            }
        }
        #expect(hits.isEmpty, "\(hits)")
        #expect(allowlisted == 2, "the two own-temporary unlinks of AtomicOutputWriter")
    }
}
