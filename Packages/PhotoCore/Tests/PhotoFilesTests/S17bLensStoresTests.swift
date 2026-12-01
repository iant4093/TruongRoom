import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// S17b: the byte stores of the imported lens profiles (`ImportedLensProfileStore`) and the lens
/// rule book (`LensRulesStore`): bounded enumeration of the user's choice (no symbolic link
/// followed, depth ≤ 6, ≤ 1,000 entries, `.lcp` only), the 8 MiB read bound, content-addressed
/// durable copies, and atomic durable replacement of index.json and LensRules.json that leaves no
/// temporary file behind. Every folder is a disposable one under the temporary directory.
@Suite("S17b lens profile and rule stores", .serialized)
struct S17bLensStoresTests {
    /// A disposable folder under FileManager's temporary directory (never the repository).
    struct Scratch {
        let root: URL

        init(_ name: String) throws {
            root = FileManager.default.temporaryDirectory
                .appending(path: "S17bLensStores-\(name)-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func url(_ relative: String, directory: Bool = false) -> URL {
            root.appending(path: relative, directoryHint: directory ? .isDirectory : .notDirectory)
        }

        func write(_ relative: String, _ text: String) throws {
            let url = url(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func remove() {
            if let enumerator = FileManager.default.enumerator(atPath: root.path(percentEncoded: false)) {
                while let relative = enumerator.nextObject() as? String {
                    chmod(root.appending(path: relative).path(percentEncoded: false), 0o755)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    func names(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
    }

    static func hex(_ data: Data) -> String { StreamingSHA256.digest(of: data).hex }

    @Test("A chosen folder: its .lcp files (any case) are candidates, other files are ignored, a link is refused unfollowed, a folder deeper than 6 is refused unread")
    func folderEnumeration() throws {
        let scratch = try Scratch("enumerate")
        defer { scratch.remove() }
        try scratch.write("chosen/a.lcp", "<a/>")
        try scratch.write("chosen/B.LCP", "<b/>")
        try scratch.write("chosen/notes.txt", "not a profile")
        try scratch.write("elsewhere/target.lcp", "<t/>")
        try FileManager.default.createSymbolicLink(
            at: scratch.url("chosen/linked.lcp"), withDestinationURL: scratch.url("elsewhere/target.lcp")
        )
        // d1/…/d6/deep.lcp is at depth 7 (a file directly in the chosen folder is at depth 1).
        try scratch.write("chosen/d1/d2/d3/d4/d5/d6/deep.lcp", "<d/>")
        try scratch.write("chosen/d1/d2/d3/d4/d5/ok.lcp", "<ok/>")
        let store = ImportedLensProfileStore(root: scratch.url("store", directory: true))
        let result = store.candidates(from: [scratch.url("chosen", directory: true)])
        #expect(result.files.map(\.lastPathComponent).sorted() == ["B.LCP", "a.lcp", "ok.lcp"])
        let rejected = result.rejected.map { "\($0.fileName):\($0.reason.rawValue)" }.sorted()
        #expect(rejected == ["d6:tooDeep", "linked.lcp:symlink"])
        #expect(!result.files.contains { $0.lastPathComponent == "target.lcp" || $0.lastPathComponent == "notes.txt" })
        #expect(!FileManager.default.fileExists(atPath: scratch.url("store").path(percentEncoded: false)), "listing writes nothing")
    }

    @Test("Chosen files: a non-.lcp file is notLCP, a link is symlink, a missing file is unreadable, a file over 8 MiB is tooLarge before it is read")
    func chosenFiles() throws {
        let scratch = try Scratch("chosen")
        defer { scratch.remove() }
        try scratch.write("p.lcp", "<p/>")
        try scratch.write("p.xmp", "<x/>")
        try FileManager.default.createSymbolicLink(at: scratch.url("l.lcp"), withDestinationURL: scratch.url("p.lcp"))
        let big = scratch.url("big.lcp")
        #expect(FileManager.default.createFile(atPath: big.path(percentEncoded: false), contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(ImportedLensProfileStore.maximumProfileBytes) + 1)
        try handle.close()
        let store = ImportedLensProfileStore(root: scratch.url("store", directory: true))
        let result = store.candidates(from: ["p.lcp", "p.xmp", "l.lcp", "missing.lcp", "big.lcp"].map { scratch.url($0) })
        #expect(result.files.map(\.lastPathComponent) == ["p.lcp"])
        #expect(result.rejected.map { "\($0.fileName):\($0.reason.rawValue)" } == ["p.xmp:notLCP", "l.lcp:symlink", "missing.lcp:unreadable", "big.lcp:tooLarge"])
        // The read bound is also checked by read() itself, before reading.
        let tooLarge = caughtPhotoError { _ = try store.read(candidate: big) }
        #expect(tooLarge?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try store.read(candidate: scratch.url("l.lcp")) }?.code == .sourceUnavailable)
        #expect(try store.read(candidate: scratch.url("p.lcp")) == Data("<p/>".utf8))
    }

    @Test("More than 1,000 entries: the walk stops with one tooManyFiles rejection")
    func entryBound() throws {
        let scratch = try Scratch("bound")
        defer { scratch.remove() }
        let folder = scratch.url("many", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<1_005 {
            #expect(FileManager.default.createFile(atPath: folder.appending(path: String(format: "%04d.lcp", index)).path(percentEncoded: false), contents: Data("x".utf8)))
        }
        let result = ImportedLensProfileStore(root: scratch.url("store", directory: true)).candidates(from: [folder])
        #expect(result.files.count == ImportedLensProfileStore.maximumEntries - 1, "the chosen folder itself counts as one entry")
        #expect(result.rejected.count == 1 && result.rejected.first?.reason == .tooManyFiles)
    }

    @Test("Stored copies are named by their SHA-256, read-only, verified on read; a wrong hash or a non-hex name is refused; remove keeps the others")
    func storedCopies() throws {
        let scratch = try Scratch("copies")
        defer { scratch.remove() }
        let root = scratch.url("LensProfiles", directory: true)
        let store = ImportedLensProfileStore(root: root)
        let one = Data("<profile one/>".utf8), two = Data("<profile two/>".utf8)
        try store.store(profile: one, sha256: Self.hex(one))
        try store.store(profile: two, sha256: Self.hex(two))
        try store.store(profile: one, sha256: Self.hex(one))
        #expect(names(root.appending(path: "imported")) == [Self.hex(one) + ".lcp", Self.hex(two) + ".lcp"].sorted(), "no temporary file is left")
        let mode = (try FileManager.default.attributesOfItem(atPath: root.appending(path: "imported/\(Self.hex(one)).lcp").path(percentEncoded: false))[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o444)
        #expect(try store.readProfile(sha256: Self.hex(one)) == one)
        #expect(caughtPhotoError { try store.store(profile: one, sha256: Self.hex(two)) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try store.readProfile(sha256: "../index") }?.code == .invalidInput)
        #expect(caughtPhotoError { try store.removeProfile(sha256: Self.hex(one).uppercased()) }?.code == .invalidInput)
        try store.removeProfile(sha256: Self.hex(one))
        try store.removeProfile(sha256: Self.hex(one))
        #expect(try store.readProfile(sha256: Self.hex(one)) == nil && (try store.readProfile(sha256: Self.hex(two))) == two)
    }

    @Test("index.json: absent reads nil; a replace round-trips the exact bytes, atomically, with no temporary file left and nothing else in the folder")
    func indexRoundTrip() throws {
        let scratch = try Scratch("index")
        defer { scratch.remove() }
        let root = scratch.url("LensProfiles", directory: true)
        let store = ImportedLensProfileStore(root: root)
        #expect(try store.readIndex() == nil)
        let entry = try ImportedLensProfileEntry(
            sha256: String(repeating: "0", count: 64), lensName: "L", displayName: "L", cameraMake: "M", cameraModel: nil, subProfileCount: 1,
            importedAt: 1, sourceFileName: "x.lcp"
        )
        let first = try ImportedLensProfileIndex.empty.encoded()
        let second = try ImportedLensProfileIndex(entries: [entry]).encoded()
        try store.replaceIndex(first)
        try store.replaceIndex(second)
        #expect(try store.readIndex() == second)
        #expect(names(root) == ["imported", "index.json"])
        #expect(!String(decoding: second, as: UTF8.self).contains(scratch.root.path(percentEncoded: false)))
        #expect(caughtPhotoError { try store.replaceIndex(Data()) }?.code == .invalidInput)
    }

    @Test("LensRules.json: absent reads nil; a durable replace round-trips and leaves no temporary file; reads are bounded to 512 KiB")
    func rulesStore() throws {
        let scratch = try Scratch("rules")
        defer { scratch.remove() }
        let root = scratch.url("TruongRoom", directory: true)
        let store = LensRulesStore(root: root)
        #expect(try store.read() == nil)
        let bytes = try LensRules.empty.encoded()
        try store.replace(bytes)
        try store.replace(bytes)
        #expect(try store.read() == bytes)
        #expect(names(root) == ["LensRules.json"])
        #expect(caughtPhotoError { try store.replace(Data(count: Int(LensRulesStore.maximumBytes) + 1)) }?.code == .invalidInput)
        // A file grown past the bound by something else is refused on read, never loaded.
        try Data(count: Int(LensRulesStore.maximumBytes) + 1).write(to: store.fileURL)
        #expect(caughtPhotoError { _ = try store.read() }?.code == .integrityFailure)
    }

    @Test("Default roots: Application Support/TruongRoom[/LensProfiles], or a run-scoped uitest-<run> folder under the UI-test guard")
    func defaultRoots() {
        let support = URL(fileURLWithPath: "/tmp/support", isDirectory: true)
        #expect(ImportedLensProfileStore.defaultRoot(applicationSupport: support, uiTestRun: nil).path(percentEncoded: false).hasSuffix("support/TruongRoom/LensProfiles/"))
        #expect(ImportedLensProfileStore.defaultRoot(applicationSupport: support, uiTestRun: "20261003T010203Z").path(percentEncoded: false)
            .hasSuffix("support/TruongRoom/uitest-20261003T010203Z/LensProfiles/"))
        #expect(ImportedLensProfileStore.defaultRoot(applicationSupport: support, uiTestRun: "../..").path(percentEncoded: false).hasSuffix("support/TruongRoom/LensProfiles/"))
        #expect(LensRulesStore.defaultRoot(applicationSupport: support, uiTestRun: nil).path(percentEncoded: false).hasSuffix("support/TruongRoom/"))
        #expect(LensRulesStore.defaultRoot(applicationSupport: support, uiTestRun: "r1").appending(path: LensRulesStore.fileName).path(percentEncoded: false)
            .hasSuffix("support/TruongRoom/uitest-r1/LensRules.json"))
    }
}
