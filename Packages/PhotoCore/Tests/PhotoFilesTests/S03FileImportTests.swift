import Darwin
import Foundation
import os
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// S03 file-system side of import: discovery (WF-01, WF-19), location keys, verified Copy
/// transfer (I6 file-level, I8 on-disk collisions, I13 real ENOSPC), partial cleanup and
/// "sources are never changed".
@Suite("S03 files: discovery, location keys, verified copy", .serialized)
struct S03FileImportTests {
    let access = FileImportAccess()

    private func write(_ bytes: Int, seed: UInt8, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = [UInt8](repeating: 0, count: bytes)
        for index in data.indices { data[index] = UInt8(truncatingIfNeeded: index &* 31 &+ Int(seed)) }
        try Data(data).write(to: url)
    }

    private func shasum(_ url: URL) throws -> String {
        String(try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", url.path(percentEncoded: false)]).output.prefix(64))
    }

    // MARK: Discovery

    @Test("Discovery is recursive, skips hidden files, reports links/others, never follows links, chunks ≤ N")
    func discovery() throws {
        let workspace = try TestWorkspace("s03-discover")
        defer { workspace.remove() }
        let root = workspace.url("card", directory: true)
        try write(100, seed: 1, to: root.appending(path: "DCIM/IMG_0001.CR3"))
        try write(100, seed: 2, to: root.appending(path: "DCIM/img_0002.cr3"))
        try write(10, seed: 3, to: root.appending(path: "DCIM/IMG_0002.JPG"))
        try write(10, seed: 4, to: root.appending(path: "IMG_0001.xmp"))
        try write(10, seed: 5, to: root.appending(path: "notes.txt"))
        try write(10, seed: 6, to: root.appending(path: ".hidden.CR3"))
        try FileManager.default.createDirectory(at: root.appending(path: "Empty"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link.CR3"), withDestinationURL: root.appending(path: "DCIM/IMG_0001.CR3"))
        var chunks: [[DiscoveredFile]] = []
        try access.enumerate(sourceRoot: root, chunkSize: 2, isCancelled: { false }) { chunks.append($0) }
        #expect(chunks.allSatisfy { $0.count <= 2 })
        let files = Dictionary(uniqueKeysWithValues: chunks.flatMap { $0 }.map { ($0.relativePath, $0) })
        #expect(Set(files.keys) == ["DCIM/IMG_0001.CR3", "DCIM/img_0002.cr3", "DCIM/IMG_0002.JPG", "IMG_0001.xmp", "notes.txt", "link.CR3"])
        #expect(files["DCIM/IMG_0001.CR3"]?.fileClass == .raw && files["DCIM/IMG_0001.CR3"]?.byteLength == 100)
        #expect(files["DCIM/img_0002.cr3"]?.fileClass == .raw)
        #expect(files["DCIM/IMG_0002.JPG"]?.fileClass == .rendered)
        #expect(files["IMG_0001.xmp"]?.fileClass == .sidecar)
        #expect(files["notes.txt"]?.fileClass == .other)
        #expect(files["link.CR3"]?.fileClass == .symlink)
        #expect(files.values.allSatisfy { $0.modificationNanoseconds != nil })

        let preflight = try access.preflight(sourceRoot: root, destinationRoot: nil, isCancelled: { false })
        #expect(preflight.rawCount == 2 && preflight.fileCount == 6 && preflight.rawBytes == 200)

        let cancelled = #expect(throws: PhotoError.self) {
            try access.enumerate(sourceRoot: root, chunkSize: 1, isCancelled: { true }) { _ in }
        }
        #expect(cancelled?.code == .cancelled)
    }

    // MARK: Location keys

    @Test("Location keys: stable per file, equal for case-variant spellings on a case-insensitive volume, distinct otherwise")
    func locationKeys() throws {
        let workspace = try TestWorkspace("s03-keys")
        defer { workspace.remove() }
        let a = workspace.url("Folder/IMG_A.CR3")
        let b = workspace.url("Folder/IMG_B.CR3")
        try write(4096, seed: 7, to: a)
        try write(4096, seed: 7, to: b)
        let factsA = try access.readFacts(of: a, hashContent: true, isCancelled: { false })
        let again = try access.readFacts(of: a, hashContent: false, isCancelled: { false })
        let factsB = try access.readFacts(of: b, hashContent: true, isCancelled: { false })
        #expect(factsA.locationKey == again.locationKey)
        #expect(factsA.locationKey != factsB.locationKey, "identical bytes, different locations")
        #expect(factsA.contentHash == factsB.contentHash)
        #expect(factsA.contentHash?.hex == (try shasum(a)))
        #expect(again.contentHash == nil)
        let caseInsensitive = (try? workspace.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames == false
        if caseInsensitive {
            let variant = try access.readFacts(of: workspace.url("folder/img_a.cr3"), hashContent: false, isCancelled: { false })
            #expect(variant.locationKey == factsA.locationKey, "F_GETPATH reports the on-disk spelling")
        }
        let missing = #expect(throws: PhotoError.self) { try access.readFacts(of: workspace.url("nope.CR3"), hashContent: false, isCancelled: { false }) }
        #expect(missing?.code == .sourceUnavailable)
    }

    // MARK: Verified copy

    @Test("Copy: byte copy and same-volume clone both verify by re-reading; the source is unchanged; no partial remains")
    func verifiedCopy() throws {
        let workspace = try TestWorkspace("s03-copy")
        defer { workspace.remove() }
        let source = workspace.url("src/IMG_1.CR3")
        try write((3 << 20) + 17, seed: 9, to: source)
        let sourceBefore = try FileFingerprint.of(source.path(percentEncoded: false))
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let command = CommandID()
        let expected = try SHA256Digest(hex: try shasum(source))

        let copied = try access.transfer(
            source: source, expectedHash: expected, destinationRoot: destination, relativePath: "2026/2026-06-21/IMG_1.CR3",
            partialName: ImportPaths.partialName(commandID: command), allowClone: false, isCancelled: { false }
        )
        #expect(copied.method == .copied)
        #expect(copied.facts.contentHash == expected)
        #expect(try shasum(destination.appending(path: "2026/2026-06-21/IMG_1.CR3")) == expected.hex)

        let cloned = try access.transfer(
            source: source, expectedHash: nil, destinationRoot: destination, relativePath: "clone/IMG_1.CR3",
            partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: true, isCancelled: { false }
        )
        #expect(cloned.method == .cloned, "same APFS volume")
        #expect(cloned.facts.contentHash == expected)
        #expect(try FileFingerprint.of(source.path(percentEncoded: false)) == sourceBefore, "source bytes, time and xattrs unchanged")
        let leftovers = FileManager.default.enumerator(atPath: destination.path(percentEncoded: false))?
            .compactMap { $0 as? String }.filter { $0.hasSuffix(".partial") } ?? []
        #expect(leftovers.isEmpty)
    }

    @Test("I8: an existing destination file is never replaced (RENAME_EXCL → targetExists) and stays byte-identical")
    func neverOverwrites() throws {
        let workspace = try TestWorkspace("s03-exists")
        defer { workspace.remove() }
        let source = workspace.url("src/IMG_1.CR3")
        try write(5000, seed: 1, to: source)
        let destination = workspace.url("dest", directory: true)
        let existing = destination.appending(path: "IMG_1.CR3")
        try write(123, seed: 2, to: existing)
        let before = try shasum(existing)
        #expect(try access.occupancy(root: destination, relativePath: "IMG_1.CR3") == .regularFile)
        #expect(try access.occupancy(root: destination, relativePath: "img_1.cr3") != .absent, "case-insensitive volume")
        let error = #expect(throws: PhotoError.self) {
            _ = try access.transfer(
                source: source, expectedHash: nil, destinationRoot: destination, relativePath: "IMG_1.CR3",
                partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: false, isCancelled: { false }
            )
        }
        #expect(error?.detail == .targetExists)
        #expect(try shasum(existing) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path(percentEncoded: false)) == ["IMG_1.CR3"])
    }

    @Test("Verification failure (expected hash differs) and cancellation leave no final file and no partial")
    func failuresCleanUp() throws {
        let workspace = try TestWorkspace("s03-fail")
        defer { workspace.remove() }
        let source = workspace.url("src/IMG_1.CR3")
        try write(4 << 20, seed: 3, to: source)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let wrong = try SHA256Digest(bytes: [UInt8](repeating: 1, count: 32))
        let mismatch = #expect(throws: PhotoError.self) {
            _ = try access.transfer(
                source: source, expectedHash: wrong, destinationRoot: destination, relativePath: "a/IMG_1.CR3",
                partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: false, isCancelled: { false }
            )
        }
        #expect(mismatch?.code == .integrityFailure && mismatch?.detail == .transferVerificationFailed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.appending(path: "a").path(percentEncoded: false)).isEmpty)

        let calls = CallCounter()
        let cancelled = #expect(throws: PhotoError.self) {
            _ = try access.transfer(
                source: source, expectedHash: nil, destinationRoot: destination, relativePath: "b/IMG_1.CR3",
                partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: false,
                isCancelled: { calls.increment() > 2 }
            )
        }
        #expect(cancelled?.code == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.appending(path: "b").path(percentEncoded: false)).isEmpty)
    }

    @Test("I6 (file level): a verified file left at the reserved name by a crash is adopted, never copied again")
    func adoptAfterCrash() throws {
        let workspace = try TestWorkspace("s03-adopt")
        defer { workspace.remove() }
        let source = workspace.url("src/IMG_1.CR3")
        try write(70_000, seed: 4, to: source)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let command = CommandID()
        // The crash window: copy + rename done, catalog commit not done.
        let first = try access.transfer(
            source: source, expectedHash: nil, destinationRoot: destination, relativePath: "2026/IMG_1.CR3",
            partialName: ImportPaths.partialName(commandID: command), allowClone: false, isCancelled: { false }
        )
        // A partial of the same command from an earlier attempt is removed; nothing else is.
        let partial = destination.appending(path: "2026/\(ImportPaths.partialName(commandID: command))")
        try Data("stale".utf8).write(to: partial)
        #expect(try access.removeOwnPartial(destinationRoot: destination, relativePath: "2026/IMG_1.CR3", partialName: ImportPaths.partialName(commandID: command)))
        #expect(!FileManager.default.fileExists(atPath: partial.path(percentEncoded: false)))
        let firstHash = try #require(first.facts.contentHash)
        let adopted = try #require(try access.adoptExisting(destinationRoot: destination, relativePath: "2026/IMG_1.CR3", expectedHash: firstHash, isCancelled: { false }))
        #expect(adopted.method == .adopted && adopted.facts.locationKey == first.facts.locationKey)
        #expect(try access.adoptExisting(destinationRoot: destination, relativePath: "2026/IMG_1.CR3", expectedHash: try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32)), isCancelled: { false }) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.appending(path: "2026").path(percentEncoded: false)) == ["IMG_1.CR3"], "no (2) copy")
        // Removal refuses anything that is not the own-partial pattern.
        #expect(throws: PhotoError.self) {
            _ = try access.removeOwnPartial(destinationRoot: destination, relativePath: "2026/IMG_1.CR3", partialName: "IMG_1.CR3")
        }
        #expect(FileManager.default.fileExists(atPath: destination.appending(path: "2026/IMG_1.CR3").path(percentEncoded: false)))
    }

    @Test("I13: Copy onto a full 64 MiB APFS disk image fails with diskFull, removes its partial, and the volume is detached")
    func diskFull() throws {
        let workspace = try TestWorkspace("s03-enospc")
        defer { workspace.remove() }
        let volume = try DisposableVolume(workspace: workspace, fileSystem: "APFS", megabytes: 64)
        defer { volume.detach() }
        let small = workspace.url("src/small.CR3")
        let big = workspace.url("src/big.CR3")
        try write(1 << 20, seed: 5, to: small)
        try write(96 << 20, seed: 6, to: big)
        let ok = try access.transfer(
            source: small, expectedHash: nil, destinationRoot: volume.mountPoint, relativePath: "2026/small.CR3",
            partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: true, isCancelled: { false }
        )
        #expect(ok.method == .copied, "another volume: a real byte copy, never a clone")
        let error = #expect(throws: PhotoError.self) {
            _ = try access.transfer(
                source: big, expectedHash: nil, destinationRoot: volume.mountPoint, relativePath: "2026/big.CR3",
                partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: true, isCancelled: { false }
            )
        }
        #expect(error?.code == .diskFull, "\(String(describing: error))")
        let entries = try FileManager.default.contentsOfDirectory(atPath: volume.mountPoint.appending(path: "2026").path(percentEncoded: false))
        #expect(entries == ["small.CR3"], "the other item is fine; no partial left: \(entries)")
        #expect(try shasum(volume.mountPoint.appending(path: "2026/small.CR3")) == (try shasum(small)))
    }

    @Test("MUST-FIX 3: destination free space falls back past a 0 important-usage figure; unknown stays unknown")
    func freeSpace() throws {
        #expect(FileImportAccess.chooseFreeBytes(importantUsage: 5_000, available: 9_000, statfs: 8_000) == 5_000)
        #expect(FileImportAccess.chooseFreeBytes(importantUsage: 0, available: 9_000, statfs: 8_000) == 9_000, "0 is not trusted")
        #expect(FileImportAccess.chooseFreeBytes(importantUsage: nil, available: nil, statfs: 8_000) == 8_000)
        #expect(FileImportAccess.chooseFreeBytes(importantUsage: 0, available: 0, statfs: 0) == 0, "statfs says the volume is full")
        #expect(FileImportAccess.chooseFreeBytes(importantUsage: 0, available: nil, statfs: nil) == nil, "unknown, never 0")
        let workspace = try TestWorkspace("s03-free")
        defer { workspace.remove() }
        let free = try #require(FileImportAccess.freeBytes(at: workspace.root))
        #expect(free > 1 << 30, "this Mac's internal volume has space: \(free)")
        let source = workspace.url("card", directory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let preflight = try access.preflight(sourceRoot: source, destinationRoot: workspace.root, isCancelled: { false })
        #expect((preflight.destinationFreeBytes ?? 0) > 0)
        #expect(preflight.sameVolume == true)
    }

    @Test("The content digester equals shasum; the baseline recipe golden hash is b2962631…dd3e")
    func digester() throws {
        let golden = #"{"acceptedArtifacts":[],"graphVersion":1,"maskRoots":[],"operations":[],"profileDependencies":[],"providerConfig":{"decoderSelection":"providerDefault","kind":"cameraRaw"},"schemaVersion":1,"sourceAssetID":"00112233-4455-6677-8899-aabbccddeeff"}"#
        let asset = try AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")
        let bytes = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))
        #expect(String(decoding: bytes, as: UTF8.self) == golden)
        #expect(SHA256ContentDigester().sha256(of: bytes).hex == "b29626318e7bf7491d0a8db1c6fd57b8634d3e7598335e98482c33e37079dd3e")
    }
}

/// A thread-safe counter for cancellation callbacks.
final class CallCounter: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)

    func increment() -> Int {
        value.withLock { count in
            count += 1
            return count
        }
    }
}
