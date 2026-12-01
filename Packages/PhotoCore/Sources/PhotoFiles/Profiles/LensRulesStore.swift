import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The app-wide lens rule book `<root>/LensRules.json` (S17b; S17 brief section 9 item 5; U-11),
/// behind ``LensRuleFiles``. `<root>` is `Application Support/TruongRoom`
/// (``defaultRoot(applicationSupport:uiTestRun:)``). The file is replaced atomically and durably
/// (temporary file in the same folder, F_FULLFSYNC, rename, folder flush), so a crash leaves the
/// old or the new rule book, never a mix. Nothing here interprets the bytes (PhotoParsers does).
public final class LensRulesStore: LensRuleFiles, Sendable {
    public static let fileName = "LensRules.json"
    public static let maximumBytes: Int64 = 512 * 1024

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `Application Support/TruongRoom`, or `…/TruongRoom/uitest-<run>` under the UI-test guard
    /// (S21c's `ExportSupportFolder` convention), so automated runs never touch the user's rules.
    public static func defaultRoot(applicationSupport: URL, uiTestRun: String?) -> URL {
        if let run = uiTestRun?.filter({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }), !run.isEmpty {
            return applicationSupport.appending(path: "TruongRoom/uitest-\(run)", directoryHint: .isDirectory)
        }
        return applicationSupport.appending(path: "TruongRoom", directoryHint: .isDirectory)
    }

    public var fileURL: URL { root.appending(path: Self.fileName, directoryHint: .notDirectory) }

    /// nil when there is no rule book yet; a file larger than 512 KiB is `integrityFailure`.
    public func read() throws(PhotoError) -> Data? {
        do {
            guard try lstatIfPresent(fileURL, operation: "stat lens rules") != nil else { return nil }
            return try PackageArtifactStore.readWhole(fileURL, operation: "read lens rules", limit: Self.maximumBytes)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read lens rules")
        }
    }

    public func replace(_ bytes: Data) throws(PhotoError) {
        guard !bytes.isEmpty, Int64(bytes.count) <= Self.maximumBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the lens rules are \(bytes.count) bytes; allowed 1...\(Self.maximumBytes)")
        }
        do {
            if try lstatIfPresent(root, operation: "stat lens rules folder") == nil {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileDurability.syncDirectory(root.deletingLastPathComponent(), operation: "flush lens rules folder")
            }
            try FileDurability.replaceAtomically(bytes, at: fileURL, temporaryDirectory: root, operation: "replace lens rules")
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "replace lens rules")
        }
    }
}
