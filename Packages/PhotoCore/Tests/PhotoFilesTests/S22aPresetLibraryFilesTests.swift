import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// S22a: the durable files of the shared develop-preset library (`PresetLibraryFiles`):
/// atomic manifest replace with compare-and-swap under a lock, content-addressed immutable
/// sources with a verified re-read, staging folders, and the load-time sweep. SHA-256 values are
/// cross-checked with `/usr/bin/shasum`, and the lock with a second process (python3).
@Suite("S22a preset library files", .serialized)
struct S22aPresetLibraryFilesTests {
    func shasum(_ url: URL) throws -> String {
        String(try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", url.path(percentEncoded: false)]).output.prefix(64))
    }

    func mode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? NSNumber)?.intValue
    }

    func inode(_ url: URL) throws -> UInt64 {
        (try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    }

    func names(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    static func digest(_ data: Data) -> SHA256Digest { StreamingSHA256.digest(of: data) }

    @Test("An absent library reads as nil and sweeps as nothing; neither creates a folder")
    func absent() throws {
        let workspace = try TestWorkspace("s22a-presets-absent")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        #expect(try files.readManifest() == nil)
        #expect(try files.sweep(referenced: []) == PresetLibrarySweep(removedSources: 0, removedStagingFolders: 0))
        #expect(!exists(root))
        let missing = caughtPhotoError { _ = try files.readSource(Self.digest(Data("x".utf8))) }
        #expect(missing?.code == .sourceUnavailable)
        #expect(missing?.safeDiagnostic.contains(workspace.root.lastPathComponent) == false, "no path in the diagnostic")
    }

    @Test("Manifest replace: atomic, private folders, compare-and-swap (a stale or missing expectation writes nothing)")
    func manifestReplace() throws {
        let workspace = try TestWorkspace("s22a-presets-manifest")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        let manifest = root.appending(path: PresetLibraryFiles.manifestName)
        let first = Data(#"{"format":"app.truongroom.develop-presets","formatVersion":1,"presets":[],"sequence":0}"#.utf8)
        try files.replaceManifest(first, expecting: nil)
        #expect(try files.readManifest() == first)
        #expect(try shasum(manifest) == Self.digest(first).hex, "independent SHA-256 of the manifest on disk")
        #expect(try mode(root) == 0o700 && mode(root.appending(path: "sources")) == 0o700 && mode(root.appending(path: "staging")) == 0o700)
        #expect(names(root) == ["library.json", "library.lock", "sources", "staging"], "no temporary file is left")

        let second = Data(#"{"format":"app.truongroom.develop-presets","formatVersion":1,"presets":[],"sequence":1}"#.utf8)
        // The caller read nothing (nil) but a manifest exists: refused.
        #expect(caughtPhotoError { try files.replaceManifest(second, expecting: nil) }?.code == .staleGeneration)
        // The caller read other bytes: refused.
        #expect(caughtPhotoError { try files.replaceManifest(second, expecting: Self.digest(second)) }?.code == .staleGeneration)
        #expect(try files.readManifest() == first, "a refused replace writes nothing")
        let inodeBefore = try inode(manifest)
        try files.replaceManifest(second, expecting: Self.digest(first))
        #expect(try files.readManifest() == second)
        #expect(try inode(manifest) != inodeBefore, "replaced by rename, never rewritten in place")
        #expect(names(root) == ["library.json", "library.lock", "sources", "staging"])

        #expect(caughtPhotoError { try files.replaceManifest(Data(), expecting: Self.digest(second)) }?.code == .invalidInput)
        #expect(try files.readManifest() == second)
    }

    @Test("A manifest replace waits for another process's lock and then proceeds")
    func manifestLock() throws {
        let workspace = try TestWorkspace("s22a-presets-lock")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        let first = Data("{\"sequence\":0}".utf8)
        try files.replaceManifest(first, expecting: nil)
        let lock = root.appending(path: PresetLibraryFiles.lockName)
        let holder = try ExternalProcess.python([flockTool, "hold", lock.path(percentEncoded: false)])
        defer { holder.killHard() }
        let line = try #require(holder.readLine())
        #expect(line.hasPrefix("LOCKED"))
        // SIGKILL of this test's own child after 0.6 s releases the lock.
        let pid = holder.pid
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { kill(pid, SIGKILL) }
        let clock = ContinuousClock()
        let start = clock.now
        try files.replaceManifest(Data("{\"sequence\":1}".utf8), expecting: Self.digest(first))
        let waited = clock.now - start
        #expect(waited >= .milliseconds(400), "the replace waited for the lock (\(waited))")
        #expect(try files.readManifest() == Data("{\"sequence\":1}".utf8))
    }

    @Test("Sources: content-addressed, read-only, verified on write and on read, idempotent, repaired when damaged")
    func sources() throws {
        let workspace = try TestWorkspace("s22a-presets-sources")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        let bytes = Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8)
        let hash = Self.digest(bytes)
        let other = Self.digest(Data("other".utf8))
        #expect(caughtPhotoError { try files.writeSource(bytes, hash: other) }?.code == .invalidInput, "the bytes must hash to the given name")
        #expect(caughtPhotoError { try files.writeSource(Data(), hash: Self.digest(Data())) }?.code == .invalidInput)
        #expect(!exists(root), "a refused write creates nothing")

        try files.writeSource(bytes, hash: hash)
        let stored = PresetLibraryFiles.sourceURL(root: root, hash: hash)
        #expect(stored.lastPathComponent == hash.hex + ".xmp" && stored.deletingLastPathComponent().lastPathComponent == "sources")
        #expect(try shasum(stored) == hash.hex, "independent SHA-256 of the stored bytes")
        #expect(try mode(stored) == 0o444)
        #expect(try files.readSource(hash) == bytes)
        #expect(names(root.appending(path: "sources")) == [hash.hex + ".xmp"], "no temporary file is left")

        // The same bytes again: kept, not rewritten.
        let inodeBefore = try inode(stored)
        try files.writeSource(bytes, hash: hash)
        #expect(try inode(stored) == inodeBefore)

        // Damage behind the storage's back: a read is refused, and a new write repairs the file.
        chmod(stored.path(percentEncoded: false), 0o644)
        var damaged = bytes
        damaged[0] ^= 0x01
        try damaged.write(to: stored)
        #expect(caughtPhotoError { _ = try files.readSource(hash) }?.code == .integrityFailure)
        try files.writeSource(bytes, hash: hash)
        #expect(try files.readSource(hash) == bytes && mode(stored) == 0o444)
        #expect(caughtPhotoError { _ = try files.readSource(other) }?.code == .sourceUnavailable)
    }

    @Test("Staging folders: private, one per import, removed with their contents; nothing else can be removed through the storage")
    func staging() throws {
        let workspace = try TestWorkspace("s22a-presets-staging")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        let first = try files.makeStagingFolder()
        let second = try files.makeStagingFolder()
        #expect(first != second && UUID(uuidString: first.lastPathComponent) != nil)
        #expect(first.deletingLastPathComponent().lastPathComponent == "staging")
        #expect(try mode(first) == 0o700)
        try FileManager.default.createDirectory(at: first.appending(path: "u0"), withIntermediateDirectories: true)
        try Data("staged".utf8).write(to: first.appending(path: "u0/0000.xmp"))
        try files.removeStagingFolder(first)
        #expect(!exists(first) && exists(second))
        try files.removeStagingFolder(first) // already gone: no error

        let keep = root.appending(path: "sources", directoryHint: .isDirectory)
        for refused in [root, keep, root.appending(path: "staging", directoryHint: .isDirectory),
                        root.appending(path: "staging/not-a-uuid", directoryHint: .isDirectory),
                        workspace.url(UUID().uuidString, directory: true), first.appending(path: "..", directoryHint: .isDirectory)] {
            #expect(caughtPhotoError { try files.removeStagingFolder(refused) }?.code == .invalidInput, "\(refused.lastPathComponent)")
        }
        #expect(exists(root) && exists(keep) && exists(second))
    }

    @Test("Sweep: every staging folder, every source no manifest entry names, and interrupted temporaries go; the rest stays")
    func sweep() throws {
        let workspace = try TestWorkspace("s22a-presets-sweep")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        let manifest = Data("{\"sequence\":3}".utf8)
        try files.replaceManifest(manifest, expecting: nil)
        let kept = Data("kept".utf8), orphanA = Data("orphan a".utf8), orphanB = Data("orphan b".utf8)
        for bytes in [kept, orphanA, orphanB] { try files.writeSource(bytes, hash: Self.digest(bytes)) }
        let sourcesFolder = root.appending(path: "sources", directoryHint: .isDirectory)
        // Leftovers of interrupted writes, and a file that is not ours.
        try Data("partial".utf8).write(to: sourcesFolder.appending(path: ".\(Self.digest(kept).hex).xmp.0000.tmp"))
        try Data("partial".utf8).write(to: root.appending(path: ".library.json.0000.tmp"))
        try Data("note".utf8).write(to: sourcesFolder.appending(path: "notes.txt"))
        let stagingA = try files.makeStagingFolder()
        _ = try files.makeStagingFolder()
        try Data("staged".utf8).write(to: stagingA.appending(path: "0000.xmp"))

        let swept = try files.sweep(referenced: [Self.digest(kept)])
        #expect(swept == PresetLibrarySweep(removedSources: 2, removedStagingFolders: 2))
        #expect(names(sourcesFolder) == [Self.digest(kept).hex + ".xmp", "notes.txt"].sorted())
        #expect(names(root.appending(path: "staging")).isEmpty)
        #expect(names(root) == ["library.json", "library.lock", "sources", "staging"])
        #expect(try files.readManifest() == manifest && files.readSource(Self.digest(kept)) == kept)
        #expect(try files.sweep(referenced: [Self.digest(kept)]) == PresetLibrarySweep(removedSources: 0, removedStagingFolders: 0), "idempotent")
    }

    @Test("A manifest over the size bound is refused on read and on write")
    func bounds() throws {
        let workspace = try TestWorkspace("s22a-presets-bounds")
        defer { workspace.remove() }
        let root = workspace.url("DevelopPresets", directory: true)
        let files = PresetLibraryFiles(root: root)
        let tooLarge = Data(count: Int(PresetLibraryFiles.maximumManifestBytes) + 1)
        #expect(caughtPhotoError { try files.replaceManifest(tooLarge, expecting: nil) }?.code == .invalidInput)
        #expect(caughtPhotoError { try files.writeSource(Data(count: Int(PresetLibraryFiles.maximumSourceBytes) + 1), hash: Self.digest(Data())) }?.code == .invalidInput)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try tooLarge.write(to: root.appending(path: PresetLibraryFiles.manifestName))
        #expect(caughtPhotoError { _ = try files.readManifest() } != nil, "an oversized manifest is not read into memory")
    }
}
