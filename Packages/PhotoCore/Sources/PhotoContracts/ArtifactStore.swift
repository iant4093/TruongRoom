import Foundation
import PhotoDomain

// The content-addressed artifact store (documents 21/26/30; S05 brief section 4.3). PhotoFiles
// implements it and only moves, flushes and hashes bytes; a format codec (the mask container
// chosen by Q07.R15, or a test container) validates them. Order of one command:
// stage (write, flush, verify length, SHA-256 and a full decode) → promote (exclusive rename
// into `artifacts/<ab>/<sha256>`, read-only, directory flushes) → one catalog transaction
// that references the promoted bytes → acknowledgement.

/// Validates the bytes of one artifact format (the whole file, with bounded allocation).
/// Corrupt bytes are `integrityFailure`, never a substitute value (document 30: never an
/// all-zero mask).
public protocol ArtifactFormatCodec: Sendable {
    var formatID: String { get }
    var formatVersion: UInt32 { get }
    func validate(_ bytes: Data) throws
}

/// Bytes written and flushed into `staging/<command-uuid>/<ordinal>.partial`, verified, and not
/// yet referenced.
public struct StagedArtifact: Sendable, Hashable {
    public let commandID: CommandID
    public let ordinal: Int
    public let stagingURL: URL
    public let hash: SHA256Digest
    public let byteLength: Int64
    public let formatID: String
    public let formatVersion: UInt32

    public init(commandID: CommandID, ordinal: Int, stagingURL: URL, hash: SHA256Digest, byteLength: Int64, formatID: String, formatVersion: UInt32) {
        self.commandID = commandID
        self.ordinal = ordinal
        self.stagingURL = stagingURL
        self.hash = hash
        self.byteLength = byteLength
        self.formatID = formatID
        self.formatVersion = formatVersion
    }
}

public struct PromotedArtifact: Sendable, Hashable {
    public enum Outcome: String, Sendable, Hashable, Codable {
        /// Renamed into place.
        case promoted
        /// Identical bytes were already in place (EEXIST with an equal hash); the staged copy was removed.
        case deduplicated
    }

    public let hash: SHA256Digest
    public let byteLength: Int64
    public let formatID: String
    public let formatVersion: UInt32
    public let outcome: Outcome

    public init(hash: SHA256Digest, byteLength: Int64, formatID: String, formatVersion: UInt32, outcome: Outcome) {
        self.hash = hash
        self.byteLength = byteLength
        self.formatID = formatID
        self.formatVersion = formatVersion
        self.outcome = outcome
    }
}

/// The named artifact boundaries of the crash qualification (S05 brief section 5.1, A1–A4;
/// A5/A6 are the catalog transaction before and after COMMIT). Reported to an observer only by
/// the test-only DurabilityHost; production passes none.
public enum ArtifactBoundary: String, Sendable, Hashable, CaseIterable {
    case stagedUnflushed = "A1"
    case stagedFlushed = "A2"
    case renamedBeforeDirectoryFlush = "A3"
    case promoted = "A4"
}

/// The staging sweep at writable open (S05 brief section 4.3, C5-15): only
/// `staging/<command-uuid>/` folders older than the grace period are removed. Anything else in
/// `staging/` (the manifest's `.catalog-manifest.json.*.tmp` files) is reported, never touched.
public struct StagingSweepReport: Sendable, Hashable, Codable {
    public var removedFolders: Int
    public var keptYoungFolders: Int
    public var otherEntries: Int
    public var failures: Int

    public init(removedFolders: Int = 0, keptYoungFolders: Int = 0, otherEntries: Int = 0, failures: Int = 0) {
        self.removedFolders = removedFolders
        self.keptYoungFolders = keptYoungFolders
        self.otherEntries = otherEntries
        self.failures = failures
    }
}

/// What lies in `artifacts/` and `staging/` (for the orphan report; promoted orphans are
/// reported, never swept, until the backup slice adds pins; C5-15).
public struct ArtifactInventory: Sendable, Hashable {
    public struct Entry: Sendable, Hashable {
        public let hash: SHA256Digest
        public let byteLength: Int64

        public init(hash: SHA256Digest, byteLength: Int64) {
            self.hash = hash
            self.byteLength = byteLength
        }
    }

    public let promoted: [Entry]
    /// Entries in `artifacts/` that are not `<ab>/<64 hex>` files.
    public let unexpectedEntries: Int
    public let stagingFolders: Int

    public init(promoted: [Entry], unexpectedEntries: Int, stagingFolders: Int) {
        self.promoted = promoted
        self.unexpectedEntries = unexpectedEntries
        self.stagingFolders = stagingFolders
    }
}

public protocol ArtifactStoring: Sendable {
    /// Writes `bytes` with `O_CREAT|O_EXCL|O_NOFOLLOW`, flushes them, re-reads and verifies
    /// length, SHA-256 and a full decode by `codec`.
    func stage(_ bytes: Data, commandID: CommandID, ordinal: Int, codec: any ArtifactFormatCodec) throws -> StagedArtifact
    /// `renamex_np(RENAME_EXCL)` into `artifacts/<ab>/<hex>`, `chmod 0444`, directory flushes.
    /// An existing file with the same hash is deduplicated; a different file at that name is
    /// `integrityFailure` and both are kept.
    func promote(_ staged: StagedArtifact) throws -> PromotedArtifact
    /// Reads a promoted artifact, hashing the whole file before any decode is exposed.
    func read(hash: SHA256Digest, byteLength: Int64, codec: any ArtifactFormatCodec) throws -> Data
    /// Removes this command's own staging folder (after commit or failure).
    func discardStaging(commandID: CommandID) throws
    func sweepStaging(olderThan grace: TimeInterval, now: Date) throws -> StagingSweepReport
    func inventory() throws -> ArtifactInventory
}
