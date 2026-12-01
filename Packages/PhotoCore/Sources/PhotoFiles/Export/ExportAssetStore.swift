import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The app-owned, content-addressed store of watermark images (S21c; S21 brief 4 and 5.1):
/// `<root>/Assets/<sha256>.png|jpg`, where `<root>` is the container's
/// `Application Support/TruongRoom/Export` (a run-scoped folder under the UI-test guard).
///
/// An import is judged **before anything is decoded** (the lesson of ADR-042's bounded readers):
/// 1. the chosen path is opened without following a symbolic link and must be a regular file of
///    1 byte…20 MB (from `fstat`, before reading);
/// 2. at most that many bytes are read (a file that grows while being read is refused);
/// 3. the inspector reads the **header** (PNG `IHDR` and the chunks before `IDAT`, or the JPEG frame
///    header): format, and at most 64 MP, then this build's working limit (16 MP, 8192 px a side);
/// 4. only then is the image decoded once, at the header's size, to prove it is a whole image;
/// 5. its SHA-256 names it. The file is written to a hidden temporary, fully synced, and moved in
///    with an exclusive rename (`RENAME_EXCL`); the folder is synced. Importing the same bytes
///    again finds the existing asset (verified by hash). Nothing is ever overwritten.
///
/// Reads verify the bytes against the name, so an asset changed on disk is `integrityFailure`
/// and a missing one is `sourceUnavailable` ("watermark image missing"). Assets are never deleted
/// in Beta 1: a queued job may still need one, and they are small (S21 brief 5.1).
public struct FileExportAssetStore: ExportAssetStore {
    public static let folderName = "Assets"
    public static let extensions = ["png", "jpg"]

    public let root: URL
    private let inspector: any ExportAssetInspector

    public init(root: URL, inspector: any ExportAssetInspector) {
        self.root = root
        self.inspector = inspector
    }

    public var folder: URL { root.appending(path: Self.folderName, directoryHint: .isDirectory) }

    static func fileExtension(_ format: WatermarkImageReference.Format) -> String {
        switch format {
        case .png: "png"
        case .jpeg: "jpg"
        }
    }

    static func isHashName(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // MARK: Import

    public func importAsset(from url: URL) throws -> ExportAssetFacts {
        let bytes = try Self.readBounded(url, maximum: WatermarkLimits.maximumAssetBytes, operation: "watermark image read")
        // Header first: format and size, before any pixel is decoded.
        let header = try inspector.inspectHeader(bytes)
        guard header.width * header.height <= WatermarkLimits.maximumAssetPixels, header.width <= WatermarkLimits.maximumAssetSide,
              header.height <= WatermarkLimits.maximumAssetSide
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "watermark images are limited to 8192 pixels a side and 16 megapixels in this build "
                             + "(this one is \(header.width) × \(header.height))")
        }
        try inspector.verifyDecodes(bytes, header: header)
        let digest = StreamingSHA256.digest(of: bytes).hex
        let facts = ExportAssetFacts(sha256: digest, byteCount: bytes.count, header: header)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: "\(digest).\(Self.fileExtension(header.format))", directoryHint: .notDirectory)
        if try lstatIfPresent(destination, operation: "watermark asset lookup") != nil {
            // Already imported: the stored bytes must be the same (content addressing).
            _ = try read(sha256: digest)
            return facts
        }
        try Self.writeExclusive(bytes, to: destination, folder: folder)
        return facts
    }

    /// Reads at most `maximum` bytes of a regular file opened without following a symbolic link.
    /// The size comes from `fstat` before reading; a file that changes size while being read is refused.
    static func readBounded(_ url: URL, maximum: Int, operation: String) throws -> Data {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            if opened.errorNumber == ELOOP {
                throw PhotoError(.invalidInput, safeDiagnostic: "\(operation): a symbolic link was chosen; choose the image file itself")
            }
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: operation)
        }
        let fd = opened.value
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) fstat") }
        guard info.isRegularFile else { throw PhotoError(.invalidInput, safeDiagnostic: "\(operation): not a regular file") }
        let size = Int(info.st_size)
        guard size > 0 else { throw PhotoError(.invalidInput, safeDiagnostic: "\(operation): the file is empty") }
        guard size <= maximum else {
            throw PhotoError(.invalidInput, safeDiagnostic: "\(operation): the file is \(size) bytes; at most \(maximum) are allowed")
        }
        var data = Data(count: size + 1)
        var total = 0
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            while total < size + 1 {
                let count = Darwin.read(fd, base.advanced(by: total), size + 1 - total)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) read")
                }
                if count == 0 { break }
                total += count
            }
        }
        guard total == size else { throw PhotoError(.invalidInput, safeDiagnostic: "\(operation): the file changed while it was read") }
        data.removeLast()
        return data
    }

    /// Hidden temporary in the folder → full sync → `renamex_np(…, RENAME_EXCL)` → folder sync.
    /// `EEXIST` means another import of the same bytes won: that asset is verified instead.
    static func writeExclusive(_ bytes: Data, to destination: URL, folder: URL) throws {
        let temporary = folder.appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString.lowercased()).tmp", directoryHint: .notDirectory)
        let opened = try pathSyscall(temporary) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "watermark asset create temporary") }
        let fd = opened.value
        var moved = false
        defer {
            if !moved { _ = try? pathSyscall(temporary) { path in unlink(path) } }
        }
        do {
            try FileDurability.writeAll(bytes, to: fd, operation: "watermark asset write")
            try FileDurability.fullSync(fileDescriptor: fd, operation: "watermark asset")
        } catch {
            close(fd)
            throw error
        }
        guard close(fd) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "watermark asset close") }
        let renamed = try pathSyscall(temporary, destination) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
        if !renamed.succeeded {
            if renamed.errorNumber == EEXIST { return }
            throw POSIXErrorMapping.error(errno: renamed.errorNumber, operation: "watermark asset rename")
        }
        moved = true
        try FileDurability.syncDirectory(folder, operation: "watermark asset")
    }

    // MARK: Read

    public func read(sha256: String) throws -> Data {
        guard Self.isHashName(sha256) else { throw PhotoError(.invalidInput, safeDiagnostic: "watermark image hash is not 64 lowercase hex digits") }
        for ext in Self.extensions {
            let url = folder.appending(path: "\(sha256).\(ext)", directoryHint: .notDirectory)
            guard try lstatIfPresent(url, operation: "watermark asset lookup") != nil else { continue }
            let bytes = try Self.readBounded(url, maximum: WatermarkLimits.maximumAssetBytes, operation: "watermark asset read")
            guard StreamingSHA256.digest(of: bytes).hex == sha256 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the stored watermark image does not match its hash")
            }
            return bytes
        }
        throw PhotoError(.sourceUnavailable, safeDiagnostic: WatermarkErrors.imageMissing)
    }

    public func contains(sha256: String) -> Bool {
        guard Self.isHashName(sha256) else { return false }
        return Self.extensions.contains { ext in
            ((try? lstatIfPresent(folder.appending(path: "\(sha256).\(ext)", directoryHint: .notDirectory), operation: "watermark asset lookup"))
                .flatMap { $0 })?.isRegularFile == true
        }
    }
}
