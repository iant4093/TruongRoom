import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The app-wide camera defaults `<root>/CameraDefaults.json` (S18b; S18 brief section 3.3), behind
/// ``CameraDefaultsFiles``. `<root>` is `Application Support/TruongRoom`, or its `uitest-<run>`
/// folder under the UI-test guard (``LensRulesStore/defaultRoot(applicationSupport:uiTestRun:)``:
/// automated runs never touch the user's defaults). The file is replaced atomically and durably
/// (temporary file in the same folder, F_FULLFSYNC, rename, folder flush), so a crash leaves the
/// old or the new defaults, never a mix. Nothing here interprets the bytes (PhotoParsers does).
public final class CameraDefaultsStore: CameraDefaultsFiles, Sendable {
    public static let fileName = "CameraDefaults.json"
    public static let maximumBytes: Int64 = Int64(CameraDefaults.maximumByteCount)

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var fileURL: URL { root.appending(path: Self.fileName, directoryHint: .notDirectory) }

    /// nil when there is no file yet; a file larger than the limit is `integrityFailure`.
    public func read() throws(PhotoError) -> Data? {
        do {
            guard try lstatIfPresent(fileURL, operation: "stat camera defaults") != nil else { return nil }
            return try PackageArtifactStore.readWhole(fileURL, operation: "read camera defaults", limit: Self.maximumBytes)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read camera defaults")
        }
    }

    public func replace(_ bytes: Data) throws(PhotoError) {
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the camera defaults are \(bytes.count) bytes; allowed 1...\(Self.maximumBytes)")
        }
        do {
            if try lstatIfPresent(root, operation: "stat camera defaults folder") == nil {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileDurability.syncDirectory(root.deletingLastPathComponent(), operation: "flush camera defaults folder")
            }
            try FileDurability.replaceAtomically(bytes, at: fileURL, temporaryDirectory: root, operation: "replace camera defaults")
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "replace camera defaults")
        }
    }
}
