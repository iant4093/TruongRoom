import Foundation
import Testing
import PhotoApplication
import PhotoDomain

/// Review MUST-FIX 1/2 (folder identity and overlap on real folders) and N8 (report text).
@Suite("S03 folder identity, overlap refusal and report text", .serialized)
struct S03FolderAndTextTests {
    /// `<root>/Packages/PhotoCore/Tests/PhotoApplicationTests/…` → a TestWork folder.
    static func workspace(_ name: String) throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appending(path: "TestWork/S03/package-tests/\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("Real folders: equality, containment both ways, a symlink alias and siblings")
    func realFolders() throws {
        let base = try Self.workspace("folders")
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appending(path: "card", directoryHint: .isDirectory)
        let inside = source.appending(path: "DCIM/out", directoryHint: .isDirectory)
        let sibling = base.appending(path: "dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let alias = base.appending(path: "alias-to-card", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        let aliasInside = alias.appending(path: "DCIM/out", directoryHint: .isDirectory)

        #expect(FolderIdentity.same(source, source.appending(path: "DCIM/..", directoryHint: .isDirectory)))
        #expect(FolderIdentity.same(source, alias), "a symlink spelling is the same folder")
        #expect(!FolderIdentity.same(source, sibling))
        #expect(FolderIdentity.contains(source, inside))
        #expect(FolderIdentity.contains(source, aliasInside), "containment through a symlink spelling")
        #expect(!FolderIdentity.contains(inside, source))
        #expect(!FolderIdentity.overlaps(source, sibling))

        #expect(throws: PhotoError.self) { try ImportCoordinator.requireSeparate(source: source, destination: inside) }
        #expect(throws: PhotoError.self) { try ImportCoordinator.requireSeparate(source: inside, destination: source) }
        #expect(throws: PhotoError.self) { try ImportCoordinator.requireSeparate(source: source, destination: alias) }
        #expect(throws: PhotoError.self) { try ImportCoordinator.requireSeparate(source: alias, destination: inside) }
        try ImportCoordinator.requireSeparate(source: source, destination: sibling)
    }

    @Test("Containment always terminates, whatever the URL form (regression: an unbounded parent walk at the root)")
    func boundedWalk() throws {
        let base = try Self.workspace("walk")
        defer { try? FileManager.default.removeItem(at: base) }
        let forms: [URL] = [
            URL(fileURLWithPath: "/"), URL(string: "file:///")!, URL(string: "file:///Users/")!,
            URL(fileURLWithPath: "x/y", relativeTo: URL(fileURLWithPath: "/tmp/", isDirectory: true)),
            URL(string: "file:///Volumes/Nope/a/../b/")!, base, base.appending(path: "missing/deeper", directoryHint: .isDirectory),
            // NSOpenPanel returns NSURL-bridged URLs, whose deletingLastPathComponent() goes
            // "/" → "/../" → "/../../" … and never converges: the c77108e run's runaway.
            NSURL(fileURLWithPath: "/", isDirectory: true) as URL,
            NSURL(fileURLWithPath: base.path(percentEncoded: false), isDirectory: true) as URL,
            NSURL(fileURLWithPath: "/Volumes/Nope/dest", isDirectory: true) as URL,
        ]
        let start = ContinuousClock.now
        for outer in forms {
            for inner in forms {
                _ = FolderIdentity.contains(outer, inner)
                _ = FolderIdentity.same(outer, inner)
            }
        }
        #expect(ContinuousClock.now - start < .seconds(10), "every check terminates quickly")
        #expect(FolderIdentity.ancestors(of: "/a/b/c") == ["/a/b/c", "/a/b", "/a", "/"])
        #expect(FolderIdentity.ancestors(of: "/") == ["/"])
        #expect(FolderIdentity.contains(URL(fileURLWithPath: "/"), base), "everything is inside /")
        #expect(!FolderIdentity.contains(base, URL(fileURLWithPath: "/")))
    }

    @Test("Report text is human-readable; truncation is stated")
    func reportText() {
        // S19d-1: JPEG, HEIC, TIFF and PNG import now; this reason is left for other image formats.
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "renderedFormat")
            == "This image format isn't supported (JPEG, HEIC/HEIF, TIFF, PNG and camera RAW are)")
        #expect(ImportOutcomeText.reason(code: nil, detail: "duplicateContent") == "Identical to a photo already in the catalog")
        #expect(ImportOutcomeText.reason(code: "diskFull", detail: nil) == "Not enough space at the destination")
        #expect(ImportOutcomeText.reason(code: nil, detail: nil) == nil)
        #expect(ImportOutcomeText.state(.transferError) == "Transfer error")
        #expect(ImportOutcomeText.truncationNote(shown: 2000, total: 2000) == nil)
        #expect(ImportOutcomeText.truncationNote(shown: 2000, total: 2345)?.hasPrefix("Showing the first 2") == true)
    }
}
