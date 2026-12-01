import Foundation
import PhotoDomain

/// One file found by discovery, before any of its bytes are read.
public struct DiscoveredFile: Sendable, Hashable {
    /// Path relative to the source root, `/`-separated, as the file system spells it.
    public let relativePath: String
    public let byteLength: Int64
    public let modificationNanoseconds: Int64?
    public let fileClass: ImportFileClass

    public init(relativePath: String, byteLength: Int64, modificationNanoseconds: Int64?, fileClass: ImportFileClass) {
        self.relativePath = relativePath
        self.byteLength = byteLength
        self.modificationNanoseconds = modificationNanoseconds
        self.fileClass = fileClass
    }
}

/// The import sheet's estimate (document 33: "estimated count/space"). Nothing is persisted.
public struct ImportPreflight: Sendable, Hashable {
    public let countsByClass: [ImportFileClass: Int]
    public let rawBytes: Int64
    public let totalBytes: Int64
    /// Free bytes on the Copy destination's volume (important-usage capacity), when known.
    public let destinationFreeBytes: Int64?
    /// True when the source and destination are on the same volume (Copy may clone; C-10).
    public let sameVolume: Bool?
    /// S19d-1: bytes of the JPEG/HEIC/TIFF/PNG… candidates (by extension). A standalone one
    /// imports as a photo; the companion of a RAW and unsupported formats are reported.
    public let renderedBytes: Int64

    public init(countsByClass: [ImportFileClass: Int], rawBytes: Int64, totalBytes: Int64, destinationFreeBytes: Int64?, sameVolume: Bool?,
                renderedBytes: Int64 = 0) {
        self.countsByClass = countsByClass
        self.rawBytes = rawBytes
        self.totalBytes = totalBytes
        self.destinationFreeBytes = destinationFreeBytes
        self.sameVolume = sameVolume
        self.renderedBytes = renderedBytes
    }

    public var fileCount: Int { countsByClass.values.reduce(0, +) }
    public var rawCount: Int { countsByClass[.raw] ?? 0 }
    /// Files with a rendered-format extension (photo candidates since S19d-1).
    public var renderedCount: Int { countsByClass[.rendered] ?? 0 }
    /// The most a Copy import can need: every RAW and every rendered candidate.
    public var photoCandidateBytes: Int64 { rawBytes + renderedBytes }
}

/// Facts about an original read through one read-only open (`O_RDONLY | O_NOFOLLOW`).
public struct SourceReadFacts: Sendable, Hashable {
    public let byteLength: Int64
    public let modificationNanoseconds: Int64?
    public let volumeUUID: String?
    /// SHA-256 of `volumeUUID ‖ 0x00 ‖ NFC(on-disk path from F_GETPATH)` (brief 3.1).
    public let locationKey: SHA256Digest
    /// SHA-256 of the content, when it was hashed.
    public let contentHash: SHA256Digest?

    public init(byteLength: Int64, modificationNanoseconds: Int64?, volumeUUID: String?, locationKey: SHA256Digest, contentHash: SHA256Digest?) {
        self.byteLength = byteLength
        self.modificationNanoseconds = modificationNanoseconds
        self.volumeUUID = volumeUUID
        self.locationKey = locationKey
        self.contentHash = contentHash
    }
}

/// How a Copy item's destination file came to exist.
public enum TransferMethod: String, Sendable, Hashable, Codable {
    /// A byte copy (cross-volume, or clone unavailable).
    case copied
    /// An APFS clone on the same volume (disclosed in the report; C-10).
    case cloned
    /// A verified file left at the reserved name by an interrupted earlier attempt.
    case adopted
}

/// The verified destination file of a Copy item.
public struct TransferResult: Sendable, Hashable {
    public let relativePath: String
    public let facts: SourceReadFacts
    public let method: TransferMethod

    public init(relativePath: String, facts: SourceReadFacts, method: TransferMethod) {
        self.relativePath = relativePath
        self.facts = facts
        self.method = method
    }
}

/// What occupies a planned destination name.
public enum DestinationOccupancy: Sendable, Hashable {
    case absent
    case regularFile
    /// A directory, link or other object: never used or replaced.
    case other
}

/// File-system work of an import (implemented by PhotoFiles). Blocking calls: run them on
/// the import worker, never on the main actor. Sources are only ever opened read-only;
/// nothing here writes under a source root. The only removal is of the app's own
/// `.partial` files in a Copy destination.
public protocol ImportFileAccess: Sendable {
    /// Streams a count of the source folder in O(1) memory (hidden files and package
    /// contents skipped), plus the destination's free space. Persists nothing.
    func preflight(sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool) throws -> ImportPreflight

    /// Lazily enumerates the source folder recursively, delivering chunks of at most
    /// `chunkSize` files. Symbolic links are reported, never followed.
    func enumerate(
        sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool,
        deliver: ([DiscoveredFile]) throws -> Void
    ) throws

    /// Opens a file read-only, reads its location key, size and time, and (when
    /// `hashContent`) streams its SHA-256 in 1 MiB chunks.
    func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts

    func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy

    /// Copies (or, when `allowClone` and on the same volume, clones) `source` to a new
    /// `.partial` file in the destination folder, flushes it with `F_FULLFSYNC`, re-opens
    /// and re-hashes it independently, requires the hash to equal `expectedHash` (when
    /// given) and to the hash read from the source while copying, then renames it
    /// exclusively (`RENAME_EXCL`) to `relativePath` and flushes the folder. On any failure
    /// or cancellation its own `.partial` is removed and nothing else is touched.
    func transfer(
        source: URL, expectedHash: SHA256Digest?, destinationRoot: URL, relativePath: String,
        partialName: String, allowClone: Bool, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> TransferResult

    /// Re-hashes an existing file at a reserved name; returns it as `adopted` when its
    /// content equals `expectedHash`, else nil. Never changes the file.
    func adoptExisting(destinationRoot: URL, relativePath: String, expectedHash: SHA256Digest, isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult?

    /// Removes `<folder of relativePath>/<partialName>` if it exists and `partialName` is
    /// the app's own `.partial` pattern. Returns true when a file was removed.
    func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool
}
