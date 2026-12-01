import Darwin
import Foundation
import os
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// S21c file tests (S21 brief sections 4 and 5.1): the content-addressed export asset store and the
/// watermark folder, including hostile files (C6: an oversize or bomb image is refused **before**
/// any decode). The inspector here is a recording stand-in that reads a PNG's IHDR itself, so the
/// test sees the order of the store's calls; the real inspector (PhotoParsers + ImageIO) is tested
/// in PhotoImagingTests.
@Suite("S21c export asset store and watermark files", .serialized)
struct S21cExportAssetStoreTests {
    static let fixtures = repositoryRoot.appending(path: "Tests/Fixtures/watermark", directoryHint: .isDirectory)

    /// Records every call; `inspectHeader` reads the PNG IHDR (no decode), `verifyDecodes` only records.
    final class RecordingInspector: ExportAssetInspector, Sendable {
        let calls = OSAllocatedUnfairLock<[String]>(initialState: [])

        func inspectHeader(_ bytes: Data) throws -> ExportAssetHeader {
            calls.withLock { $0.append("header") }
            let data = [UInt8](bytes)
            guard data.count >= 33, data[0] == 0x89, data[1] == 0x50 else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "not a PNG")
            }
            func u32(_ offset: Int) -> Int { Int(data[offset]) << 24 | Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3]) }
            let width = u32(16), height = u32(20)
            guard width * height <= WatermarkLimits.maximumAssetHeaderPixels else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the image declares more than 64 megapixels and was not opened")
            }
            return ExportAssetHeader(format: .png, width: width, height: height, bitDepth: Int(data[24]), hasAlpha: data[25] == 6,
                                     hasICCProfile: false, declaresSRGB: false, orientation: 1)
        }

        func verifyDecodes(_ bytes: Data, header: ExportAssetHeader) throws {
            calls.withLock { $0.append("decode") }
        }
    }

    static func store(_ workspace: TestWorkspace) -> (FileExportAssetStore, RecordingInspector) {
        let inspector = RecordingInspector()
        return (FileExportAssetStore(root: workspace.url("Export", directory: true), inspector: inspector), inspector)
    }

    static func fixture(_ name: String) -> URL { fixtures.appending(path: name) }

    // MARK: Import

    @Test("Import: header, then one decode, then the copy is named by its SHA-256; importing the same bytes again finds the same asset; reads verify the hash")
    func importAndRead() throws {
        let workspace = try TestWorkspace("s21c-assets-import")
        defer { workspace.remove() }
        let (store, inspector) = Self.store(workspace)
        let source = Self.fixture("images/logo-400x120-alpha-ramp.png")
        let facts = try store.importAsset(from: source)
        let bytes = try Data(contentsOf: source)
        #expect(facts.sha256 == StreamingSHA256.digest(of: bytes).hex && facts.byteCount == bytes.count)
        #expect(facts.header.width == 400 && facts.header.height == 120 && facts.reference.format == .png)
        #expect(inspector.calls.withLock { $0 } == ["header", "decode"], "the header is judged before the one decode")
        let stored = store.folder.appending(path: "\(facts.sha256).png")
        #expect(FileManager.default.fileExists(atPath: stored.path(percentEncoded: false)))
        #expect(try store.read(sha256: facts.sha256) == bytes && store.contains(sha256: facts.sha256))
        // Same bytes again: the same asset, nothing overwritten, no temporary left behind.
        let again = try store.importAsset(from: source)
        #expect(again == facts)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.folder.path(percentEncoded: false))
        #expect(names == ["\(facts.sha256).png"], "one asset, no hidden temporary: \(names)")
        // The original file is never changed.
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test("C6: a header declaring 10 gigapixels or 81 MP is refused before any decode; 25 MP passes the header ceiling but not the 16 MP working limit, still before decode",
          arguments: ["hostile/bomb-100000x100000.png", "hostile/bomb-9000x9000.png", "hostile/large-5000x5000.png"])
    func bombsNeverReachDecode(name: String) throws {
        let workspace = try TestWorkspace("s21c-assets-bomb")
        defer { workspace.remove() }
        let (store, inspector) = Self.store(workspace)
        let error = caughtPhotoError { _ = try store.importAsset(from: Self.fixture(name)) }
        #expect(error?.code == .invalidInput, "\(name): \(String(describing: error))")
        #expect(!inspector.calls.withLock { $0 }.contains("decode"), "\(name): never decoded")
        let folder = store.folder.path(percentEncoded: false)
        let stored = FileManager.default.fileExists(atPath: folder) ? try FileManager.default.contentsOfDirectory(atPath: folder) : []
        #expect(stored.isEmpty, "nothing stored")
    }

    @Test("Hostile files: over 20 MB (from fstat, never read), empty, a symbolic link, a folder and a missing file are refused with typed errors and store nothing")
    func hostileFiles() throws {
        let workspace = try TestWorkspace("s21c-assets-hostile")
        defer { workspace.remove() }
        let (store, inspector) = Self.store(workspace)
        // A sparse 21 MB file: fstat reports its size without the bytes being written or read.
        let big = workspace.url("big.png")
        FileManager.default.createFile(atPath: big.path(percentEncoded: false), contents: try Data(contentsOf: Self.fixture("images/white-100x100-opaque.png")))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(WatermarkLimits.maximumAssetBytes + 1))
        try handle.close()
        #expect(caughtPhotoError { _ = try store.importAsset(from: big) }?.code == .invalidInput)
        let empty = Self.fixture("hostile/empty.png")
        #expect(caughtPhotoError { _ = try store.importAsset(from: empty) }?.code == .invalidInput)
        let link = workspace.url("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: Self.fixture("images/white-100x100-opaque.png"))
        let linkError = caughtPhotoError { _ = try store.importAsset(from: link) }
        #expect(linkError?.code == .invalidInput && linkError?.safeDiagnostic.contains("symbolic link") == true)
        let folder = workspace.url("folder.png", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(caughtPhotoError { _ = try store.importAsset(from: folder) } != nil)
        #expect(caughtPhotoError { _ = try store.importAsset(from: workspace.url("missing.png")) }?.code == .sourceUnavailable)
        #expect(caughtPhotoError { _ = try store.importAsset(from: Self.fixture("hostile/not-an-image.gif")) }?.code == .unsupportedFormat)
        #expect(inspector.calls.withLock { $0 }.allSatisfy { $0 == "header" }, "no hostile file was decoded")
    }

    @Test("Reads: a missing asset is sourceUnavailable (“watermark image missing”), changed bytes are integrityFailure, a malformed hash is invalidInput")
    func readFailures() throws {
        let workspace = try TestWorkspace("s21c-assets-read")
        defer { workspace.remove() }
        let (store, _) = Self.store(workspace)
        let missing = caughtPhotoError { _ = try store.read(sha256: String(repeating: "a", count: 64)) }
        #expect(missing?.code == .sourceUnavailable && missing?.safeDiagnostic == WatermarkErrors.imageMissing)
        #expect(!store.contains(sha256: String(repeating: "a", count: 64)))
        #expect(caughtPhotoError { _ = try store.read(sha256: "../../etc") }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try store.read(sha256: String(repeating: "A", count: 64)) }?.code == .invalidInput)
        let facts = try store.importAsset(from: Self.fixture("images/white-100x100-opaque.png"))
        let stored = store.folder.appending(path: "\(facts.sha256).png")
        chmod(stored.path(percentEncoded: false), 0o644)
        var bytes = try Data(contentsOf: stored)
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: stored)
        #expect(caughtPhotoError { _ = try store.read(sha256: facts.sha256) }?.code == .integrityFailure, "a changed asset is never drawn")
    }

    // MARK: Watermark files

    /// A plain JSON stand-in for the strict codec (PhotoImaging's StrictWatermarkFileCodec is tested there).
    struct PlainCodec: WatermarkFileCodec {
        struct Shape: Codable {
            let id: String
            let name: String
            let schema: Int
            let spec: WatermarkSpec
        }

        func decode(_ bytes: Data) throws -> WatermarkRecord {
            guard let shape = try? JSONDecoder().decode(Shape.self, from: bytes), shape.schema == 1 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "it is damaged")
            }
            return WatermarkRecord(id: shape.id, name: shape.name, spec: shape.spec)
        }

        func encode(_ record: WatermarkRecord) throws -> Data {
            try CanonicalJSON.encode(Shape(id: record.id, name: record.name, schema: 1, spec: record.spec))
        }
    }

    @Test("Watermark folder: atomic saves (no temporary left), listing by name, unreadable files listed with a reason and never rewritten or deleted, delete removes exactly one file")
    func watermarkFolder() throws {
        let workspace = try TestWorkspace("s21c-watermark-files")
        defer { workspace.remove() }
        let store = FileWatermarkStore(root: workspace.url("Export", directory: true), codec: PlainCodec())
        #expect(try store.list().isEmpty, "no folder yet: nothing listed, nothing created")
        #expect(!FileManager.default.fileExists(atPath: store.folderURL.path(percentEncoded: false)))
        let first = WatermarkRecord.new(name: "Zeta", spec: .defaultTextSpec)
        let second = WatermarkRecord.new(name: "alpha", spec: .defaultTextSpec.with(anchor: .topLeft))
        try store.save(first)
        try store.save(second)
        #expect(try store.list().compactMap(\.record?.name) == ["alpha", "Zeta"])
        // Update in place.
        let updated = WatermarkRecord(id: first.id, name: "Zeta", spec: first.spec.with(opacity: 80))
        try store.save(updated)
        #expect(try store.list().first { $0.record?.id == first.id }?.record?.spec.opacity == 80)
        // A damaged file and a file whose id is not its name are listed and left alone.
        let damaged = store.folderURL.appending(path: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6.trwatermark.json")
        try Data("{not json".utf8).write(to: damaged)
        let renamed = store.folderURL.appending(path: "1f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6.trwatermark.json")
        try Data(contentsOf: store.folderURL.appending(path: "\(second.id).trwatermark.json")).write(to: renamed)
        let entries = try store.list()
        #expect(entries.count == 4 && entries.filter { $0.record == nil }.count == 2)
        #expect(entries.filter { $0.record == nil }.allSatisfy { $0.problem != nil })
        #expect(try Data(contentsOf: damaged) == Data("{not json".utf8), "an unreadable file is never rewritten")
        // Invalid records are refused before anything is written.
        #expect(caughtPhotoError { try store.save(WatermarkRecord(id: "bad", name: "x", spec: .defaultTextSpec)) }?.code == .invalidInput)
        #expect(caughtPhotoError { try store.save(WatermarkRecord.new(name: "x", spec: .defaultTextSpec.with(opacity: 0))) }?.code == .invalidInput)
        // Delete removes exactly that file.
        try store.delete(id: second.id)
        #expect(try store.list().compactMap(\.record?.id) == [first.id])
        #expect(FileManager.default.fileExists(atPath: damaged.path(percentEncoded: false)))
        #expect(caughtPhotoError { try store.delete(id: second.id) }?.code == .sourceUnavailable)
        #expect(caughtPhotoError { try store.delete(id: "../x") }?.code == .invalidInput)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.folderURL.path(percentEncoded: false))
        #expect(!names.contains { $0.hasPrefix(".") }, "no temporary is left: \(names)")
    }

    @Test("The export folder: Application Support/TruongRoom/Export, or a run-scoped uitest-<run>/Export under the UI-test guard")
    func supportFolder() {
        let support = URL(fileURLWithPath: "/tmp/support", isDirectory: true)
        #expect(ExportSupportFolder.root(applicationSupport: support, uiTestRun: nil).path(percentEncoded: false).hasSuffix("support/TruongRoom/Export/"))
        #expect(ExportSupportFolder.root(applicationSupport: support, uiTestRun: "20261002T120000Z").path(percentEncoded: false)
            .hasSuffix("support/TruongRoom/uitest-20261002T120000Z/Export/"))
        #expect(ExportSupportFolder.root(applicationSupport: support, uiTestRun: "../..").path(percentEncoded: false)
            .hasSuffix("support/TruongRoom/Export/"), "a run name without letters or digits falls back to the normal folder")
    }
}
