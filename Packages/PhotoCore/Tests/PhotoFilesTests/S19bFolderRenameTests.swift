import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// S19b disk step of the folder journal (S19 brief sections 5.1–5.2; acceptance B5, B7), on real
/// folders this test creates under TestWork (synthetic files; the real-use scenarios use APFS
/// clones of real photos): an exclusive rename that never replaces or merges, nothing reached
/// through a symbolic link, nothing deleted, a new subfolder, and the facts Locate Missing Folder
/// compares. Hashes and location keys are cross-checked with `/usr/bin/shasum`.
@Suite("S19b folder operations on disk: exclusive rename, no links followed, new subfolder, relocation facts", .serialized)
struct S19bFolderRenameTests {
    static let files: [(String, String)] = [
        ("top.CR3", "top"), ("trip/a.CR3", "photo a"), ("trip/b.CR3", "photo b"), ("trip/day1/c.CR3", "photo c"), ("trip2/f.CR3", "photo f"),
        ("é/g.CR3", "photo g"),
    ]

    /// `<workspace>/Photos` with the synthetic tree, and `<workspace>/Outside` next to it.
    static func tree(_ name: String) throws -> (workspace: TestWorkspace, root: URL, outside: URL) {
        let workspace = try TestWorkspace(name)
        let root = workspace.url("Photos", directory: true)
        for (path, content) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        let outside = workspace.url("Outside", directory: true)
        try FileManager.default.createDirectory(at: outside.appending(path: "inner"), withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outside.appending(path: "inner/o.CR3"))
        return (workspace, root, outside)
    }

    /// Every entry under `folder` (relative paths, sorted by bytes) with file contents.
    static func listing(_ folder: URL) throws -> [String] {
        let base = folder.path(percentEncoded: false)
        return try FileManager.default.subpathsOfDirectory(atPath: base).map { relative in
            let path = base + (base.hasSuffix("/") ? "" : "/") + relative
            var info = stat()
            guard lstat(path, &info) == 0 else { return relative + " ?" }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: return relative + "/"
            case S_IFLNK: return relative + " -> " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "?")
            default: return relative + " = " + (String(data: FileManager.default.contents(atPath: path) ?? Data(), encoding: .utf8) ?? "?")
            }
        }.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
    }

    static func shasum(_ data: Data, workspace: TestWorkspace) throws -> String {
        let file = workspace.url("hash-\(UUID().uuidString).bin")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return String(try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", file.path(percentEncoded: false)]).output.prefix(64))
    }

    /// SHA-256(volume UUID ‖ 0x00 ‖ NFC(real path)), computed without PhotoFiles.
    static func independentKey(_ url: URL, workspace: TestWorkspace) throws -> String {
        let resolved = try #require(realpath(url.path(percentEncoded: false), nil))
        defer { free(resolved) }
        let path = String(cString: resolved).precomposedStringWithCanonicalMapping
        let volume = try #require(try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        return try shasum(Data(volume.utf8) + Data([0]) + Data(path.utf8), workspace: workspace)
    }

    let operations = FolderOperations()

    @Test("B5/B7: a rename moves the folder and everything in it in one step; the barrier callback runs after the rename is on disk")
    func rename() throws {
        let t = try Self.tree("s19b-fs-rename")
        defer { t.workspace.remove() }
        let before = try Self.listing(t.root)
        #expect(operations.preflightRename(root: t.root, from: "trip", to: "journey") == nil)
        #expect(try Self.listing(t.root) == before, "a preflight changes nothing")
        var calls = 0
        var seenAtBarrier: [FolderEntryState] = []
        try operations.rename(root: t.root, from: "trip", to: "journey") {
            calls += 1
            seenAtBarrier = [(try? operations.entryState(root: t.root, relativePath: "trip")) ?? .other,
                             (try? operations.entryState(root: t.root, relativePath: "journey")) ?? .other]
        }
        #expect(calls == 1 && seenAtBarrier == [.absent, .folder], "F1 is reached with the rename already visible")
        let expected = before.map { $0.hasPrefix("trip/") ? "journey/" + $0.dropFirst("trip/".count) : $0 }
            .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        #expect(try Self.listing(t.root) == expected, "every entry moved with its bytes; nothing else changed")
        #expect(expected.contains("journey/day1/c.CR3 = photo c") && expected.contains("trip2/f.CR3 = photo f"))
        // A move: another parent inside the same root.
        #expect(operations.preflightRename(root: t.root, from: "journey/day1", to: "é/day1") == nil)
        try operations.rename(root: t.root, from: "journey/day1", to: "é/day1") {}
        #expect(try operations.entryState(root: t.root, relativePath: "é/day1") == .folder)
        #expect(try operations.entryState(root: t.root, relativePath: "journey/day1") == .absent)
        #expect(try Self.listing(t.root).contains("é/day1/c.CR3 = photo c"))
        #expect(try Self.listing(t.outside) == ["inner/", "inner/o.CR3 = outside"])
    }

    @Test("B7: refused before anything changes: the root itself, unsafe paths, bad names, a missing source, a file, an existing target, into itself")
    func refusals() throws {
        let t = try Self.tree("s19b-fs-refusals")
        defer { t.workspace.remove() }
        let before = try Self.listing(t.root)
        let cases: [(String, String, FolderOperationRefusal)] = [
            ("", "renamed", .rootFolder),
            ("trip", "../trip", .unsafePath),
            ("trip", "a//b", .unsafePath),
            ("../Outside/inner", "inner", .unsafePath),
            ("trip", ".hidden", .invalidName(.leadingDot)),
            ("trip", "trip:2", .invalidName(.forbiddenCharacter)),
            ("trip", " padded ", .invalidName(.forbiddenCharacter)),
            ("nowhere", "somewhere", .sourceMissing),
            ("nowhere/inner", "nowhere/other", .sourceMissing),
            ("top.CR3", "top2.CR3", .sourceNotAFolder),
            ("trip", "trip2", .targetExists),
            ("trip", "top.CR3", .targetExists),
            ("trip/day1", "nowhere/day1", .targetParentMissing),
            ("trip", "trip/day1/trip", .intoItself),
            ("trip", "trip", .intoItself),
        ]
        for (from, to, expected) in cases {
            #expect(operations.preflightRename(root: t.root, from: from, to: to) == expected, "\(from) → \(to)")
            let error = caughtPhotoError { try operations.rename(root: t.root, from: from, to: to) { Issue.record("the barrier ran for a refused rename") } }
            #expect(error?.code == .invalidInput, "\(from) → \(to): \(String(describing: error))")
            #expect((error?.detail == .targetExists) == (expected == .targetExists), "\(from) → \(to)")
        }
        #expect(try Self.listing(t.root) == before, "refusals change nothing")
        // A root that is not there.
        let gone = t.workspace.url("Gone", directory: true)
        #expect(operations.preflightRename(root: gone, from: "a", to: "b") == .sourceMissing)
        #expect(try operations.entryState(root: gone, relativePath: "") == .absent)
    }

    @Test("B7: nothing is reached through a symbolic link: a link is never renamed, never a parent, never followed out of the root")
    func symbolicLinks() throws {
        let t = try Self.tree("s19b-fs-links")
        defer { t.workspace.remove() }
        try FileManager.default.createSymbolicLink(atPath: t.root.appending(path: "escape").path(percentEncoded: false), withDestinationPath: "../Outside")
        try FileManager.default.createSymbolicLink(atPath: t.root.appending(path: "alias").path(percentEncoded: false), withDestinationPath: "trip2")
        try FileManager.default.createSymbolicLink(atPath: t.root.appending(path: "trip/linked.CR3").path(percentEncoded: false), withDestinationPath: "a.CR3")
        let before = try Self.listing(t.root)
        let outsideBefore = try Self.listing(t.outside)
        let cases: [(String, String)] = [
            ("escape", "renamed"),              // the link itself
            ("escape/inner", "escape/moved"),   // a folder outside, through the link
            ("escape/inner", "stolen"),         // moving a folder from outside into the root
            ("trip", "escape/trip"),            // moving a folder out of the root
            ("alias", "alias2"),                // a link to a folder inside the root is still a link
            ("alias/x", "alias/y"),
        ]
        for (from, to) in cases {
            #expect(operations.preflightRename(root: t.root, from: from, to: to) == .symbolicLink, "\(from) → \(to)")
            #expect(caughtPhotoError { try operations.rename(root: t.root, from: from, to: to) {} }?.code == .invalidInput, "\(from) → \(to)")
        }
        #expect(operations.preflightCreate(root: t.root, relativePath: "escape/new") == .symbolicLink)
        #expect(caughtPhotoError { try operations.createFolder(root: t.root, relativePath: "escape/new") {} }?.code == .invalidInput)
        #expect(try operations.entryState(root: t.root, relativePath: "escape") == .other, "a link is not a folder")
        #expect(try operations.entryState(root: t.root, relativePath: "escape/inner") == .other)
        #expect(try operations.fileFacts(root: t.root, relativePath: "escape/inner/o.CR3", hashContent: true, isCancelled: { false }) == nil)
        #expect(try operations.fileFacts(root: t.root, relativePath: "trip/linked.CR3", hashContent: false, isCancelled: { false }) == nil, "a linked file is not a file")
        #expect(try Self.listing(t.root) == before && (try Self.listing(t.outside)) == outsideBefore, "nothing changed inside or outside the root")
        // A folder that holds a link moves with it; the link is carried, never resolved.
        try operations.rename(root: t.root, from: "trip", to: "journey") {}
        #expect(try Self.listing(t.root).contains("journey/linked.CR3 -> a.CR3"))
        #expect(try Self.listing(t.outside) == outsideBefore)
    }

    @Test("B5: an existing target, even an empty folder rename(2) would replace, is never replaced or merged; a case-only rename is a rename")
    func exclusiveAndCaseOnly() throws {
        let t = try Self.tree("s19b-fs-exclusive")
        defer { t.workspace.remove() }
        // An empty folder would be silently replaced by rename(2). The plan refuses it, and the
        // rename itself is RENAME_EXCL for a target that appears after the plan (not reachable
        // from a test without a race; the DurabilityHost case creates the target at F0).
        try FileManager.default.createDirectory(at: t.root.appending(path: "journey"), withIntermediateDirectories: false)
        let before = try Self.listing(t.root)
        let error = caughtPhotoError { try operations.rename(root: t.root, from: "trip", to: "journey") { Issue.record("the barrier ran") } }
        #expect(error?.code == .invalidInput && error?.detail == .targetExists)
        #expect(try Self.listing(t.root) == before)

        var calls = 0
        #expect(operations.preflightRename(root: t.root, from: "trip", to: "Trip") == nil)
        try operations.rename(root: t.root, from: "trip", to: "Trip") { calls += 1 }
        let names = try FileManager.default.contentsOfDirectory(atPath: t.root.path(percentEncoded: false))
        #expect(calls == 1 && names.contains("Trip") && !names.contains("trip"), "the folder is spelled as typed: \(names)")
        #expect(try Self.listing(t.root).contains("Trip/day1/c.CR3 = photo c"))
        // Reconciliation reads exact spellings: only the new one is there, whatever the volume's
        // case sensitivity (a case-insensitive lookup of "trip" still finds the folder).
        #expect(try operations.exactEntryState(root: t.root, relativePath: "Trip") == .folder)
        #expect(try operations.exactEntryState(root: t.root, relativePath: "trip") == .absent)
        #expect(try operations.exactEntryState(root: t.root, relativePath: "Trip/day1") == .folder)
        #expect(try operations.exactEntryState(root: t.root, relativePath: "") == .folder)
        // Another folder under the other spelling's name is still "exists".
        let otherSpelling = try operations.entryState(root: t.root, relativePath: "TRIP")
        #expect(operations.preflightRename(root: t.root, from: "trip2", to: "TRIP") == .targetExists
            || otherSpelling == .absent, "refused on a case-insensitive volume")
    }

    @Test("B7: New Subfolder is one mkdir inside the root: its parent must exist, an existing name is refused, names are validated")
    func createFolder() throws {
        let t = try Self.tree("s19b-fs-create")
        defer { t.workspace.remove() }
        let before = try Self.listing(t.root)
        #expect(operations.preflightCreate(root: t.root, relativePath: "trip/selects") == nil)
        var calls = 0
        try operations.createFolder(root: t.root, relativePath: "trip/selects") { calls += 1 }
        let created = try operations.entryState(root: t.root, relativePath: "trip/selects")
        #expect(calls == 1 && created == .folder)
        #expect(Set(try Self.listing(t.root)) == Set(before + ["trip/selects/"]))
        let refusals: [(String, FolderOperationRefusal)] = [
            ("trip/selects", .targetExists), ("trip/a.CR3", .targetExists), ("nowhere/new", .targetParentMissing), ("top.CR3/new", .sourceNotAFolder),
            ("../new", .unsafePath), ("", .unsafePath), ("trip/.hidden", .invalidName(.leadingDot)), ("trip/a:b", .invalidName(.forbiddenCharacter)),
        ]
        let after = try Self.listing(t.root)
        for (path, expected) in refusals {
            #expect(operations.preflightCreate(root: t.root, relativePath: path) == expected, "\(path)")
            let error = caughtPhotoError { try operations.createFolder(root: t.root, relativePath: path) { Issue.record("the barrier ran") } }
            #expect(error?.code == .invalidInput && (error?.detail == .targetExists) == (expected == .targetExists), "\(path)")
        }
        #expect(try Self.listing(t.root) == after)
    }

    @Test("Locate Missing Folder facts: size, SHA-256 and location key of the file itself; the key follows a rename; folders are compared by identity")
    func relocationFacts() throws {
        let t = try Self.tree("s19b-fs-facts")
        defer { t.workspace.remove() }
        let facts = try #require(try operations.fileFacts(root: t.root, relativePath: "trip/day1/c.CR3", hashContent: true, isCancelled: { false }))
        #expect(facts.byteLength == 7)
        #expect(facts.contentHash?.hex == (try Self.shasum(Data("photo c".utf8), workspace: t.workspace)))
        #expect(facts.volumeUUID != nil && facts.volumeUUID == operations.volumeUUID(of: t.root))
        #expect(facts.locationKey.hex == (try Self.independentKey(t.root.appending(path: "trip/day1/c.CR3"), workspace: t.workspace)))
        #expect(try operations.derivedLocationKey(root: t.root, relativePath: "trip/day1/c.CR3") == facts.locationKey, "the derived key is the file's key")
        let unhashed = try #require(try operations.fileFacts(root: t.root, relativePath: "é/g.CR3", hashContent: false, isCancelled: { false }))
        #expect(unhashed.contentHash == nil && unhashed.byteLength == 7)
        #expect(unhashed.locationKey.hex == (try Self.independentKey(t.root.appending(path: "é/g.CR3"), workspace: t.workspace)), "NFC of the on-disk path")
        #expect(try operations.fileFacts(root: t.root, relativePath: "trip/missing.CR3", hashContent: true, isCancelled: { false }) == nil)
        #expect(try operations.fileFacts(root: t.root, relativePath: "nowhere/a.CR3", hashContent: true, isCancelled: { false }) == nil)
        #expect(try operations.fileFacts(root: t.root, relativePath: "trip/day1", hashContent: false, isCancelled: { false }) == nil, "a folder is not a file")
        #expect(try operations.fileFacts(root: t.root, relativePath: "../Outside/inner/o.CR3", hashContent: false, isCancelled: { false }) == nil)
        #expect(caughtPhotoError { _ = try operations.derivedLocationKey(root: t.root, relativePath: "../x") }?.code == .invalidInput)

        // After a rename the file's key is the key of its new path (what the finish command stores).
        try operations.rename(root: t.root, from: "trip", to: "journey") {}
        let moved = try #require(try operations.fileFacts(root: t.root, relativePath: "journey/day1/c.CR3", hashContent: true, isCancelled: { false }))
        #expect(moved.locationKey != facts.locationKey && moved.contentHash == facts.contentHash && moved.byteLength == facts.byteLength)
        #expect(moved.locationKey.hex == (try Self.independentKey(t.root.appending(path: "journey/day1/c.CR3"), workspace: t.workspace)))
        #expect(try operations.derivedLocationKey(root: t.root, relativePath: "journey/day1/c.CR3") == moved.locationKey)
        // The key a missing file would have (a catalogued file that is offline during a rename).
        #expect(try operations.derivedLocationKey(root: t.root, relativePath: "journey/day1/absent.CR3")
            != (try operations.derivedLocationKey(root: t.root, relativePath: "journey/day1/c.CR3")))

        // Where a chosen folder lies: inside the root (by on-disk path), the root itself, or outside.
        #expect(operations.relativePath(of: t.root.appending(path: "journey/day1", directoryHint: .isDirectory), inside: t.root) == "journey/day1")
        #expect(operations.relativePath(of: t.root, inside: t.root) == "")
        #expect(operations.relativePath(of: t.outside, inside: t.root) == nil)
        #expect(operations.relativePath(of: t.root, inside: t.root.appending(path: "journey", directoryHint: .isDirectory)) == nil)
        #expect(operations.relativePath(of: t.root.appending(path: "nowhere", directoryHint: .isDirectory), inside: t.root) == nil)
        #expect(operations.isSameFolder(t.root, t.workspace.url("Photos", directory: true)))
        #expect(!operations.isSameFolder(t.root, t.outside) && !operations.isSameFolder(t.root, t.root.appending(path: "top.CR3")))
        #expect(try operations.entryState(root: t.root, relativePath: "") == .folder)
        #expect(try operations.entryState(root: t.root, relativePath: "top.CR3") == .other)
        #expect(try operations.entryState(root: t.root, relativePath: "a//b") == .other)
        #expect(try operations.entryState(root: t.root, relativePath: "journey/day1/nothing/deeper") == .absent)
    }
}
