import Foundation
import PhotoDomain

/// Facts about an export destination folder (S06 brief 4.2 "Refused destinations", 4.3, 4.4).
public struct OutputDestinationFacts: Sendable, Hashable {
    public let displayName: String
    public let volumeUUID: String?
    /// `statfs` `f_fstypename` ("apfs", "hfs", "exfat", …).
    public let fileSystem: String
    public let isLocal: Bool
    public let isReadOnly: Bool
    public let availableBytes: Int64
    public let capacityBytes: Int64

    public init(displayName: String, volumeUUID: String?, fileSystem: String, isLocal: Bool, isReadOnly: Bool, availableBytes: Int64,
                capacityBytes: Int64) {
        self.displayName = displayName
        self.volumeUUID = volumeUUID
        self.fileSystem = fileSystem
        self.isLocal = isLocal
        self.isReadOnly = isReadOnly
        self.availableBytes = availableBytes
        self.capacityBytes = capacityBytes
    }

    /// S06 qualifies local APFS and HFS+ destinations only (C6-13; S21 qualifies removable
    /// media).
    public var isQualified: Bool { isLocal && !isReadOnly && (fileSystem == "apfs" || fileSystem == "hfs") }

    /// Why this destination is refused, or nil.
    public var refusal: String? {
        if !isLocal { return "Export needs a folder on this Mac; network folders are not supported." }
        if isReadOnly { return "This disk is read-only." }
        if fileSystem != "apfs" && fileSystem != "hfs" {
            return "This disk format can't guarantee safe export names; export to an APFS folder."
        }
        return nil
    }
}

/// The outcome of an exclusive rename (`renameatx_np(…, RENAME_EXCL)`).
public enum OutputPromotion: Sendable, Hashable {
    case promoted
    /// `EEXIST`: the name was taken after preflight; allocate the next suffix and try again.
    case nameTaken
    /// `ENOTSUP`/`EINVAL`: this file system cannot rename exclusively (exFAT…).
    case unsupported
}

/// One item attempt's own temporary file, open for writing in the destination folder
/// (`.truongroom-export-<token>-a<attempt>.partial`, created `O_EXCL|O_NOFOLLOW`).
public protocol OutputTemporaryFile: OutputByteSink {
    var folder: URL { get }
    var name: String { get }
    var url: URL { get }
}

/// Destination-side file operations of export (PhotoFiles' `AtomicOutputWriter`; S06 brief 4.1).
/// The only removal it performs is `unlink` of the job's own temporaries (an allowlist test
/// enforces it). Every call blocks: callers run it on a file worker, never on the main actor.
public protocol OutputFileAccess: Sendable {
    func destinationFacts(_ folder: URL) throws -> OutputDestinationFacts
    /// True when `folder` is `package` or inside it (refused: never export into a catalog).
    func isInside(_ folder: URL, package: URL) -> Bool
    /// The names in `folder` (one bounded listing, hidden names included); throws
    /// `resourceUnavailable` beyond `limit`.
    func existingNames(in folder: URL, limit: Int) throws -> [String]
    /// Creates this attempt's temporary exclusively.
    func createTemporary(in folder: URL, name: String) throws -> any OutputTemporaryFile
    /// Reopens the temporary read-only and streams SHA-256 (verification; S06 brief 4.1 step 4).
    func digestTemporary(_ temporary: any OutputTemporaryFile) throws -> (digest: SHA256Digest, bytes: Int64)
    /// `fsync` + `F_FULLFSYNC`, then `close`; both checked (APFS can report ENOSPC late).
    func flushAndClose(_ temporary: any OutputTemporaryFile) throws
    /// `renameatx_np(temp, final, RENAME_EXCL)` in the same folder. Never overwrites.
    func promote(_ temporary: any OutputTemporaryFile, to finalName: String) throws -> OutputPromotion
    /// Reconcile at open: the same exclusive rename of a temporary left by a crash.
    func promoteLeftover(temporaryName: String, to finalName: String, in folder: URL) throws -> OutputPromotion
    /// Flushes the folder so the rename is durable.
    func syncFolder(_ folder: URL) throws
    /// Closes (if open) and unlinks this attempt's own temporary. Never throws.
    func discard(_ temporary: any OutputTemporaryFile)
    /// Unlinks the export temporaries in `folder` whose token is in `tokens` (Resume/Discard).
    func removeOwnTemporaries(in folder: URL, tokens: Set<UUID>) throws -> Int
    /// SHA-256 and size of a regular file `name` in `folder`, or nil when absent.
    func fileFacts(name: String, in folder: URL) throws -> (digest: SHA256Digest, bytes: Int64)?
}
