import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// S19d-1 file-system side: the import estimate counts rendered-format candidates with their
/// bytes, and the read-only sibling probe the RAW-companion rule uses (`occupancy` under the
/// source root: an `lstat`, never an open, never a write).
@Suite("S19d-1 files: rendered candidates in the estimate, RAW sibling probe", .serialized)
struct S19d1FileImportTests {
    let access = FileImportAccess()

    private func write(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    @Test("Preflight: rendered candidates are counted with their bytes; a Copy needs room for RAW and rendered files")
    func preflightCountsRendered() throws {
        let workspace = try TestWorkspace("s19d1-preflight")
        defer { workspace.remove() }
        let root = workspace.url("card", directory: true)
        try write(100, to: root.appending(path: "DCIM/IMG_0001.CR3"))
        try write(40, to: root.appending(path: "DCIM/IMG_0001.JPG"))
        try write(30, to: root.appending(path: "DCIM/phone.heic"))
        try write(20, to: root.appending(path: "scan.tif"))
        try write(10, to: root.appending(path: "notes.txt"))
        let preflight = try access.preflight(sourceRoot: root, destinationRoot: nil, isCancelled: { false })
        #expect(preflight.rawCount == 1 && preflight.rawBytes == 100)
        #expect(preflight.renderedCount == 3 && preflight.renderedBytes == 90)
        #expect(preflight.photoCandidateBytes == 190 && preflight.fileCount == 5 && preflight.totalBytes == 200)
        let legacy = ImportPreflight(countsByClass: [.raw: 2], rawBytes: 50, totalBytes: 50, destinationFreeBytes: nil, sameVolume: nil)
        #expect(legacy.renderedBytes == 0 && legacy.renderedCount == 0 && legacy.photoCandidateBytes == 50)
    }

    @Test("The RAW sibling probe finds a regular RAW file beside a JPEG, not a link, a folder or a file elsewhere, and changes nothing")
    func siblingProbe() throws {
        let workspace = try TestWorkspace("s19d1-sibling")
        defer { workspace.remove() }
        let root = workspace.url("card", directory: true)
        try write(100, to: root.appending(path: "DCIM/IMG_0001.CR3"))
        try write(40, to: root.appending(path: "DCIM/IMG_0001.JPG"))
        try write(40, to: root.appending(path: "DCIM/IMG_0002.JPG"))
        try write(40, to: root.appending(path: "other/IMG_0003.JPG"))
        try write(100, to: root.appending(path: "DCIM/IMG_0003.CR3"))
        try FileManager.default.createDirectory(at: root.appending(path: "DCIM/IMG_0004.CR3"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "DCIM/IMG_0005.CR3"), withDestinationURL: root.appending(path: "DCIM/IMG_0001.CR3"))
        let before = try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
        #expect(try access.occupancy(root: root, relativePath: "DCIM/IMG_0001.CR3") == .regularFile, "the RAW of the pair")
        #expect(try access.occupancy(root: root, relativePath: "DCIM/IMG_0002.CR3") == .absent, "a standalone JPEG has no RAW sibling")
        #expect(try access.occupancy(root: root, relativePath: "other/IMG_0003.CR3") == .absent, "a RAW in another folder is not a sibling")
        #expect(try access.occupancy(root: root, relativePath: "DCIM/IMG_0004.CR3") == .other, "a folder is not a RAW file")
        #expect(try access.occupancy(root: root, relativePath: "DCIM/IMG_0005.CR3") == .other, "a symbolic link is never followed")
        #expect(throws: PhotoError.self) { _ = try access.occupancy(root: root, relativePath: "../escape.CR3") }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted() == before, "nothing was created or removed")
    }
}
