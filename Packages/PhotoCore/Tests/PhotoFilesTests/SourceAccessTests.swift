import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// Real R7 RAW sources for F3/F4, given explicitly as `TR_REAL_SOURCES` (colon-separated
/// read-only paths, set by `Scripts/test-unit.sh --real-sources`). Never guessed: without the
/// variable these tests are skipped and reported NOT RUN.
let realSourcePaths: [String] = (ProcessInfo.processInfo.environment["TR_REAL_SOURCES"] ?? "")
    .split(separator: ":").map(String.init).filter { !$0.isEmpty }

/// Size, modification time, extended attribute names and SHA-256 of a file (read-only).
struct FileFingerprint: Equatable {
    let size: Int64
    let modificationSeconds: Int
    let modificationNanoseconds: Int
    let xattrNames: [String]
    let sha256: String

    static func of(_ path: String) throws -> FileFingerprint {
        var info = stat()
        guard stat(path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        var names: [String] = []
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            let read = listxattr(path, &buffer, size, XATTR_NOFOLLOW)
            names = buffer.prefix(max(0, read)).split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }.sorted()
        }
        let shasum = try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", path])
        return FileFingerprint(
            size: Int64(info.st_size),
            modificationSeconds: info.st_mtimespec.tv_sec,
            modificationNanoseconds: info.st_mtimespec.tv_nsec,
            xattrNames: names,
            sha256: String(shasum.output.prefix(64))
        )
    }
}

@Suite("Source access: streaming hash, read-only open, bookmarks")
struct SourceAccessTests {
    let access = SecurityScopedSourceAccess()

    @Test("SHA-256 test vectors (\"abc\" and empty input)")
    func testVectors() throws {
        #expect(StreamingSHA256.digest(of: Data("abc".utf8)).hex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(StreamingSHA256.digest(of: Data()).hex == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test("Streaming hash over >1 MiB chunks equals shasum -a 256; the file is unchanged")
    func streamingMatchesShasum() throws {
        let workspace = try TestWorkspace("hash")
        defer { workspace.remove() }
        let file = workspace.url("data.bin")
        var bytes = [UInt8](repeating: 0, count: (3 << 20) + 12345)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 2654435761 >> 7) }
        try Data(bytes).write(to: file)
        let before = try FileFingerprint.of(file.path(percentEncoded: false))
        let facts = try access.readOnlyFacts(of: file)
        #expect(facts.sha256.hex == before.sha256)
        #expect(facts.byteLength == Int64(bytes.count))
        #expect(try FileFingerprint.of(file.path(percentEncoded: false)) == before)
    }

    @Test("Read-only open refuses symlinks, directories and missing files with typed errors")
    func readOnlyOpenErrors() throws {
        let workspace = try TestWorkspace("ro-errors")
        defer { workspace.remove() }
        let target = workspace.url("target.bin")
        try Data("x".utf8).write(to: target)
        let link = workspace.url("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(caughtPhotoError { _ = try access.readOnlyFacts(of: link) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try access.readOnlyFacts(of: workspace.root) }?.code == .unsupportedFormat)
        #expect(caughtPhotoError { _ = try access.readOnlyFacts(of: workspace.url("missing.bin")) }?.code == .sourceUnavailable)
    }

    @Test("Bookmark → resolve → move → stale → refresh (unsandboxed test process; sandboxed proof is the Release app)")
    func bookmarkLifecycle() throws {
        let workspace = try TestWorkspace("bookmark")
        defer { workspace.remove() }
        let folder = workspace.url("sources", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appending(path: "photo.bin")
        try Data("pixels".utf8).write(to: file)

        let bookmark = try access.makeBookmark(for: file, readOnly: true)
        #expect(bookmark.readOnly)
        let first = try access.resolve(bookmark)
        #expect(first.url.standardizedFileURL.resolvingSymlinksInPath() == file.standardizedFileURL.resolvingSymlinksInPath())

        let moved = workspace.url("moved", directory: true)
        try FileManager.default.moveItem(at: folder, to: moved)
        let second = try access.resolve(bookmark)
        #expect(second.url.lastPathComponent == "photo.bin")
        #expect(second.url.deletingLastPathComponent().lastPathComponent == "moved")
        if second.wasStale {
            let refreshed = try #require(second.refreshed)
            let third = try access.resolve(refreshed)
            #expect(!third.wasStale)
            #expect(third.url.deletingLastPathComponent().lastPathComponent == "moved")
        }
        let scope = access.beginScopedAccess(to: second.url)
        scope.end()
        scope.end() // balanced and idempotent

        try FileManager.default.removeItem(at: moved)
        #expect(caughtPhotoError { _ = try access.resolve(bookmark) }?.code == .sourceUnavailable)
    }

    @Test(
        "F3/F4: real R7 RAW clones — read-only open + streamed hash equal shasum; originals and clones unchanged",
        .enabled(if: realSourcePaths.count >= 2, "set TR_REAL_SOURCES (Scripts/test-unit.sh --real-sources) — NOT RUN otherwise")
    )
    func realRAWClones() throws {
        let workspace = try TestWorkspace("real-sources")
        defer { workspace.remove() }
        let clones = workspace.url("sources", directory: true)
        try FileManager.default.createDirectory(at: clones, withIntermediateDirectories: false)
        for original in realSourcePaths.prefix(2) {
            let originalURL = URL(fileURLWithPath: original)
            // Refuse an output root equal to or nested in the original's folder (document 25).
            let originalFolder = originalURL.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
            #expect(!clones.standardizedFileURL.path(percentEncoded: false).hasPrefix(originalFolder))
            let originalBefore = try FileFingerprint.of(original)

            let clone = clones.appending(path: originalURL.lastPathComponent)
            let copy = try ExternalProcess.run("/bin/cp", ["-c", original, clone.path(percentEncoded: false)])
            #expect(copy.status == 0, "APFS clone failed: \(copy.output)")
            let cloneBefore = try FileFingerprint.of(clone.path(percentEncoded: false))
            #expect(cloneBefore.sha256 == originalBefore.sha256)

            let bookmark = try access.makeBookmark(for: clone, readOnly: true)
            let resolved = try access.resolve(bookmark)
            let scope = access.beginScopedAccess(to: resolved.url)
            let facts = try access.readOnlyFacts(of: resolved.url)
            scope.end()
            #expect(facts.sha256.hex == cloneBefore.sha256, "streamed hash equals shasum -a 256")
            #expect(facts.byteLength == cloneBefore.size)
            #expect(facts.volumeUUID != nil)

            #expect(try FileFingerprint.of(clone.path(percentEncoded: false)) == cloneBefore, "clone unchanged")
            #expect(try FileFingerprint.of(original) == originalBefore, "original unchanged")
        }
    }
}
