import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// S21d file-side tests (S21 brief 6.2 T21-10 durability half, T21-12 file half; D1, D3):
/// the preset folder's atomic, compare-and-swap writes and its listing of files it cannot read;
/// subfolders made with `mkdirat` that never follow a symlink; permission refusals; collisions
/// against APFS clones of a real file (copy-on-write, so the clones cost no space).
@Suite("S21d preset files and output subfolders", .serialized)
struct S21dPresetFilesTests {
    static let id = UUID(uuidString: "00000001-0000-4000-8000-000000000001")!
    static var fileName: String { ExportPreset.fileName(for: id) }

    static func names(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted()
    }

    @Test("D1: create is exclusive, replace and remove are compare-and-swap on the bytes read; nothing else is ever written or removed")
    func compareAndSwap() throws {
        let workspace = try TestWorkspace("s21d-presets-cas")
        defer { workspace.remove() }
        let store = ExportPresetFiles(folder: workspace.url("Presets", directory: true))
        #expect(try store.list().isEmpty, "a missing folder lists nothing (and is not created by reading)")
        let first = Data(#"{"a":1}"#.utf8)
        try store.create(fileName: Self.fileName, bytes: first)
        #expect(caughtPhotoError { try store.create(fileName: Self.fileName, bytes: Data("x".utf8)) }?.code == .invalidInput,
                "RENAME_EXCL: an existing preset is never overwritten by a create")
        let listed = try #require(try store.list().first)
        #expect(listed.bytes == first && listed.contentHash == StreamingSHA256.digest(of: first) && listed.problem == nil)
        let second = Data(#"{"a":2}"#.utf8)
        try store.replace(fileName: Self.fileName, bytes: second, expecting: StreamingSHA256.digest(of: first))
        // Someone else changed the file since it was read: nothing is written.
        #expect(caughtPhotoError {
            try store.replace(fileName: Self.fileName, bytes: Data(#"{"a":3}"#.utf8), expecting: StreamingSHA256.digest(of: first))
        }?.code == .staleGeneration)
        #expect(try Data(contentsOf: store.fileURL(Self.fileName)) == second)
        #expect(caughtPhotoError { try store.remove(fileName: Self.fileName, expecting: StreamingSHA256.digest(of: first)) }?.code == .staleGeneration)
        try store.remove(fileName: Self.fileName, expecting: StreamingSHA256.digest(of: second))
        #expect(Self.names(store.folderURL) == [ExportPresetFiles.lockName], "no temporaries left behind; only the lock file stays")
        #expect(caughtPhotoError { try store.create(fileName: "../escape.trexport.json", bytes: first) }?.code == .invalidInput)
        #expect(caughtPhotoError { try store.create(fileName: "notes.txt", bytes: first) }?.code == .invalidInput)
    }

    @Test("D1: the listing reports files it cannot read (too large, not a regular file) and ignores names that are not presets")
    func unreadableFiles() throws {
        let workspace = try TestWorkspace("s21d-presets-unreadable")
        defer { workspace.remove() }
        let folder = workspace.url("Presets", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let big = ExportPreset.fileName(for: UUID(uuidString: "00000002-0000-4000-8000-000000000002")!)
        try Data(count: ExportPreset.maximumBytes + 1).write(to: folder.appending(path: big))
        let link = ExportPreset.fileName(for: UUID(uuidString: "00000003-0000-4000-8000-000000000003")!)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: link), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let damaged = ExportPreset.fileName(for: UUID(uuidString: "00000004-0000-4000-8000-000000000004")!)
        try Data("{not json".utf8).write(to: folder.appending(path: damaged))
        try Data("x".utf8).write(to: folder.appending(path: "README.txt"))
        try Data("x".utf8).write(to: folder.appending(path: ".preset.left-over.tmp"))
        let records = try ExportPresetFiles(folder: folder).list()
        #expect(records.map(\.fileName) == [big, link, damaged].sorted())
        #expect(records.first { $0.fileName == big }?.problem == "larger than 256 KiB")
        #expect(records.first { $0.fileName == link }?.problem == "not a regular file", "a symlink is never followed")
        #expect(records.first { $0.fileName == damaged }?.bytes == Data("{not json".utf8), "damaged bytes are read; the codec judges them")
        // A write sweeps only its own temporaries; the damaged file stays byte-identical.
        let store = ExportPresetFiles(folder: folder)
        try store.create(fileName: Self.fileName, bytes: Data("{}".utf8))
        #expect(!Self.names(folder).contains(".preset.left-over.tmp"))
        #expect(try Data(contentsOf: folder.appending(path: damaged)) == Data("{not json".utf8))
        #expect(Self.names(folder).contains("README.txt"))
    }

    @Test("D3: subfolders are made component by component; an existing folder is reused; a symlink or a file in the way is refused")
    func subfolders() throws {
        let workspace = try TestWorkspace("s21d-subfolders")
        defer { workspace.remove() }
        let root = workspace.url("Exports", directory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let access = OutputRootAccess()
        #expect(try access.existingSubfolder("2026/Trip", in: root) == nil, "nothing is created when only asked")
        let made = try access.prepareSubfolder("2026/Trip", in: root)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: made.path(percentEncoded: false), isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(try access.prepareSubfolder("2026/Trip", in: root).standardizedFileURL == made.standardizedFileURL, "EEXIST of a directory is fine")
        #expect(try access.existingSubfolder("2026/Trip", in: root) != nil)
        // A symlink planted where the subfolder goes (pointing outside) is refused, never followed.
        let outside = workspace.url("Outside", directory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Web"), withDestinationURL: outside)
        #expect(caughtPhotoError { _ = try access.prepareSubfolder("Web", in: root) }?.code == .permissionDenied)
        #expect(caughtPhotoError { _ = try access.prepareSubfolder("Web/Inner", in: root) }?.code == .permissionDenied)
        #expect(Self.names(outside).isEmpty, "nothing was created through the link")
        try Data("x".utf8).write(to: root.appending(path: "Masters"))
        #expect(caughtPhotoError { _ = try access.prepareSubfolder("Masters", in: root) }?.code == .permissionDenied)
        #expect(caughtPhotoError { _ = try access.prepareSubfolder("../Outside", in: root) }?.code == .invalidInput)
        #expect(access.isSameFolder(root, URL(fileURLWithPath: root.path(percentEncoded: false) + "/2026/..")))
        #expect(!access.isSameFolder(root, outside))
    }

    @Test("D3: a read-only destination refuses the subfolder with permissionDenied; nothing is created")
    func readOnlyFolder() throws {
        let workspace = try TestWorkspace("s21d-readonly")
        defer { workspace.remove() }
        let root = workspace.url("Locked", directory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        chmod(root.path(percentEncoded: false), 0o555)
        defer { chmod(root.path(percentEncoded: false), 0o755) }
        #expect(caughtPhotoError { _ = try OutputRootAccess().prepareSubfolder("Web", in: root) }?.code == .permissionDenied)
        #expect(Self.names(root).isEmpty)
    }

    @Test("D5: names collide with APFS clones of a real file (case- and normalization-insensitive); the listing sees every clone")
    func clonesCollide() throws {
        let workspace = try TestWorkspace("s21d-clones")
        defer { workspace.remove() }
        let folder = workspace.url("Exports/Web", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = workspace.url("source.bin")
        try Data((0..<65_536).map { UInt8($0 % 251) }).write(to: source)
        for name in ["IMG_0001.jpg", "img_0002.JPG", "Cafe\u{301}.jpg"] {
            let status = try pathSyscall(source, folder.appending(path: name)) { from, to in clonefile(from, to, 0) }
            #expect(status.succeeded, "APFS clone of \(name)")
        }
        let listed = Set(try AtomicOutputWriter().existingNames(in: folder, limit: 1000).map(OutputNaming.collisionKey))
        #expect(listed.contains(OutputNaming.collisionKey("IMG_0002.jpg")) && listed.contains(OutputNaming.collisionKey("Caf\u{E9}.JPG")))
        let allocated = OutputNaming.allocate(stem: "IMG_0001", fileExtension: "jpg") { listed.contains($0) }
        #expect(allocated?.name == "IMG_0001-2.jpg" && allocated?.suffix == 2)
        // The original clones stay byte-identical (export never writes over a file).
        #expect(try Data(contentsOf: folder.appending(path: "IMG_0001.jpg")) == Data(contentsOf: source))
    }
}
