import Foundation
import PhotoDomain

// File-side backup and restore contracts (S05b brief sections 2.1–2.5 and 3). PhotoFiles
// implements them; they only move, flush and hash bytes. Every path they touch is derived from
// a chain folder and a backup ID, and cleanup deletes only the fixed file patterns of a set
// ("a crashed backup resumes/cleans only its own state", document 30).
//
//     <destination>/TruongRoom Backups/<catalog name> <catalog-uuid>/
//       sets/<yyyyMMdd-HHmmss>Z-<backup-uuid>/   complete sets only (renamed in atomically)
//         catalog.sqlite  catalog.sqlite.sha256  artifacts/<ab>/<sha256> (0444)  backup-manifest.json
//       staging/<backup-uuid>/                   one in-progress set
//       trash/<backup-uuid>/                     a set being deleted by retention

/// The verdict on a chosen destination folder (ADR-043 item 3; brief section 2.2).
public struct BackupDestinationAssessment: Sendable, Hashable {
    public enum Verdict: Sendable, Hashable {
        case allowed
        /// The same volume as the catalog: allowed with "won't protect against a disk failure".
        case allowedSameVolume
        case refused(BackupDestinationRefusal)
    }

    public let verdict: Verdict
    /// Observed volume facts for evidence (no paths).
    public let facts: [String: String]
    /// What the write probe measured (nil when the folder was refused before probing).
    public let volume: BackupVolumeCapabilities?

    public init(verdict: Verdict, facts: [String: String], volume: BackupVolumeCapabilities? = nil) {
        self.verdict = verdict
        self.facts = facts
        self.volume = volume
    }
}

/// One catalog's chain folder at a destination.
public struct BackupChainLocation: Sendable, Hashable {
    public static let backupsFolderName = "TruongRoom Backups"
    public let destination: URL
    public let chain: URL

    public init(destination: URL, chain: URL) {
        self.destination = destination
        self.chain = chain
    }

    public var setsURL: URL { chain.appending(path: "sets", directoryHint: .isDirectory) }
    public var stagingURL: URL { chain.appending(path: "staging", directoryHint: .isDirectory) }
    public var trashURL: URL { chain.appending(path: "trash", directoryHint: .isDirectory) }

    public func stagingFolder(_ id: BackupID) -> URL { stagingURL.appending(path: id.description, directoryHint: .isDirectory) }
    public func setFolder(_ name: BackupSetName) -> URL { setsURL.appending(path: name.rawValue, directoryHint: .isDirectory) }
    public func trashFolder(_ id: BackupID) -> URL { trashURL.appending(path: id.description, directoryHint: .isDirectory) }
}

/// A set folder found at a destination.
public struct BackupSetEntry: Sendable, Hashable {
    public let name: BackupSetName
    public let url: URL

    public init(name: BackupSetName, url: URL) {
        self.name = name
        self.url = url
    }
}

/// What the artifact copy step did.
public struct ArtifactCopyReport: Sendable, Hashable {
    public let count: Int64
    public let totalBytes: Int64
    /// Files sharing an inode with the previous set (hard links; `st_nlink` > 1 at the end).
    public let linked: Int64
    public let copied: Int64
    /// Files already present (a resumed run), re-verified later.
    public let alreadyPresent: Int64
    /// `link()` refused (EXDEV/ENOTSUP/EPERM/EMLINK) and a copy was made instead.
    public let linkFallbacks: Int64

    public init(count: Int64, totalBytes: Int64, linked: Int64, copied: Int64, alreadyPresent: Int64, linkFallbacks: Int64) {
        self.count = count
        self.totalBytes = totalBytes
        self.linked = linked
        self.copied = copied
        self.alreadyPresent = alreadyPresent
        self.linkFallbacks = linkFallbacks
    }
}

/// The independent file-level check of one set (brief section 2.3 step 7), on fresh
/// descriptors with no cached hash.
public struct BackupSetFileCheck: Sendable, Hashable {
    public let databaseSHA256: SHA256Digest
    public let databaseBytes: Int64
    public let artifactsChecked: Int
    public let decodedByCodec: Int
    /// Entries that are not one of the set's file patterns (reported; the set fails).
    public let unexpectedEntries: [String]
    public let partials: Int

    public init(
        databaseSHA256: SHA256Digest, databaseBytes: Int64, artifactsChecked: Int, decodedByCodec: Int, unexpectedEntries: [String],
        partials: Int
    ) {
        self.databaseSHA256 = databaseSHA256
        self.databaseBytes = databaseBytes
        self.artifactsChecked = artifactsChecked
        self.decodedByCodec = decodedByCodec
        self.unexpectedEntries = unexpectedEntries
        self.partials = partials
    }
}

/// Cleanup of a run's own state: what was deleted and what was left (never deleted).
public struct BackupCleanupReport: Sendable, Hashable, Codable {
    public var removedFiles: Int
    public var removedFolders: Int
    /// Names (relative to the run's own folder) left in place because they match no pattern.
    public var leftInPlace: [String]

    public init(removedFiles: Int = 0, removedFolders: Int = 0, leftInPlace: [String] = []) {
        self.removedFiles = removedFiles
        self.removedFolders = removedFolders
        self.leftInPlace = leftInPlace
    }
}

/// File-side backup operations (PhotoFiles). All calls are blocking file-system work; the
/// application runs them on its dedicated backup worker, never on the main actor.
public protocol BackupDestinationAccess: Sendable {
    /// Destination policy (refuses network, cloud-synced, read-only, inside a catalog or a
    /// backups folder; same volume as `catalogPackage` → `allowedSameVolume`).
    ///
    /// It also probes the volume in a temporary folder inside `destination` (removed afterwards):
    /// a volume that cannot create, flush and rename files is `unsupportedFilesystem`; one whose
    /// file-size limit is below the catalog's database or largest mask is `fileSizeLimit`. The
    /// measured capabilities are returned in ``BackupDestinationAssessment/volume``.
    func assess(destination: URL, catalogPackage: URL?) throws -> BackupDestinationAssessment
    /// The write probe alone, in `folder` (a chain's staging folder at run time).
    func probeVolume(at folder: URL) throws -> BackupVolumeCapabilities
    /// Free bytes on the volume of `url` (statfs), or nil when unknown.
    func freeBytes(at url: URL) -> Int64?
    /// The size of a regular file, or nil when it does not exist.
    func fileSize(at url: URL) throws -> Int64?

    /// The chain folder (`create` makes `TruongRoom Backups/<name> <id>/{sets,staging,trash}`).
    func chain(in destination: URL, catalogID: CatalogID, catalogName: String, create: Bool) throws -> BackupChainLocation?
    /// Complete sets of the chain (names that parse; anything else is left alone), oldest first.
    func listSets(in chain: BackupChainLocation) throws -> [BackupSetEntry]
    /// Sets under a folder the user chose for restore: a destination, a chain or a set.
    func discoverSets(under folder: URL) throws -> [BackupSetEntry]

    /// `staging/<id>/` and an empty `catalog.sqlite` created exclusively (a new run).
    func prepareStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> URL
    /// Hashes the copied database, flushes it, writes `catalog.sqlite.sha256` (temp, flush,
    /// rename) as the "snapshot complete" marker and flushes the folder.
    func sealDatabase(in folder: URL) throws -> (sha256: SHA256Digest, bytes: Int64)
    /// BK3 resume: the marker exists and the database re-hashes to it, else nil.
    func checkDatabaseSeal(in folder: URL) throws -> (sha256: SHA256Digest, bytes: Int64)?
    /// Step 5: link from `previousSet` after re-hashing its file, else stream-copy the live
    /// artifact (1 MiB chunks, `.partial`, F_FULLFSYNC, 0444, exclusive rename); this set's own
    /// leftover `*.partial` files are removed first. A live file that is missing or does not
    /// hash to its row is `integrityFailure`. On a `volume` without hard links every file is
    /// copied; without permission bits nothing is locked; without exclusive rename the final
    /// name is checked absent immediately before a plain rename.
    func copyArtifacts(
        _ rows: [BackupArtifactRow], into folder: URL, livePackage: CatalogPackagePaths, previousSet: URL?,
        volume: BackupVolumeCapabilities, isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void, afterFirst: @escaping @Sendable () -> Void
    ) throws -> ArtifactCopyReport
    /// Writes `backup-manifest.json` (temp, flush, rename, folder flush); returns its SHA-256.
    func writeManifest(_ bytes: Data, into folder: URL) throws -> SHA256Digest
    /// Reads `backup-manifest.json` (a regular file of at most 1 MiB, no symlink).
    func readManifest(in folder: URL) throws -> Data
    /// The file-level verification of a set (fresh descriptors, no cached hashes). Artifacts must
    /// be 0444 when `lockedFileModes` (the manifest's record of the volume) is true.
    func checkSetFiles(
        in folder: URL, rows: [BackupArtifactRow], codecs: [String: any ArtifactFormatCodec], lockedFileModes: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> BackupSetFileCheck
    /// Step 8: `renamex_np(RENAME_EXCL)` from `staging/<id>` to `sets/<name>`; flushes both. On a
    /// volume without exclusive rename: the name (unique by construction) is checked absent
    /// immediately before a plain rename, and a taken name is a typed failure, never an overwrite.
    func publish(staging folder: URL, in chain: BackupChainLocation, as name: BackupSetName, volume: BackupVolumeCapabilities) throws -> URL
    /// BK8: the published set of this backup ID, if any.
    func publishedSet(in chain: BackupChainLocation, backupID: BackupID) throws -> URL?
    /// Removes only this run's own state in `staging/<id>/` (the fixed file patterns).
    func cleanStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> BackupCleanupReport
    /// Removes `staging/<uuid>/` folders of this chain that no running row owns (pattern-only).
    func cleanStaleStaging(in chain: BackupChainLocation, except running: BackupID?) throws -> BackupCleanupReport
    /// Retention: renames `sets/<name>` to `trash/<id>`, flushes, then deletes its pattern files.
    /// `afterRename` runs between the two (barrier BK9).
    func retire(
        _ set: BackupSetEntry, in chain: BackupChainLocation, volume: BackupVolumeCapabilities, afterRename: @escaping @Sendable () -> Void
    ) throws -> BackupCleanupReport
    /// BK9 recovery: finishes deleting `trash/<uuid>/` entries (pattern-only).
    func finishTrash(in chain: BackupChainLocation) throws -> BackupCleanupReport
}

/// File-side restore operations (PhotoFiles). The package itself is created through
/// ``CatalogPackageAccess`` (folder, writer lock, layout) and artifacts are staged and promoted
/// through the production ``ArtifactStoring``.
public protocol RestoreFileAccess: Sendable {
    /// Writes `staging/<restore-id>/RESTORE-IN-PROGRESS` (flushed) in the new package.
    func markRestoreInProgress(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws
    /// The restore ID of an incomplete restored package (marker present, no database), or nil.
    func incompleteRestore(at packageURL: URL) throws -> RestoreID?
    /// Copies every artifact of the set through the production store (stage, codec-validate,
    /// promote) with staging ID = the restore ID. Unknown format → `unsupportedFormat`.
    func restoreArtifacts(
        _ rows: [BackupArtifactRow], from setFolder: URL, into paths: CatalogPackagePaths, restoreID: RestoreID,
        codecs: [String: any ArtifactFormatCodec], isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> (count: Int, bytes: Int64)
    /// Copies the set's database to `staging/<restore-id>/catalog.sqlite.partial`, flushes it and
    /// re-hashes it against `expected`; returns its URL.
    func copyDatabase(from setFolder: URL, into paths: CatalogPackagePaths, restoreID: RestoreID, expected: SHA256Digest) throws -> URL
    /// `renamex_np(RENAME_EXCL)` of the finalized copy to `catalog.sqlite`; flushes the package.
    func installDatabase(_ partial: URL, into paths: CatalogPackagePaths) throws
    /// Removes the restore's own staging folder (marker included) after success.
    func finishRestore(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws
    /// Removes only what a restore writes (its staging folder, promoted `artifacts/<ab>/<hex>`
    /// files and empty shards, the database files, the manifest); unknown entries stay and are
    /// reported. The caller then discards the package folder and lock (CatalogPackageAccess).
    func discardIncompleteRestore(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws -> BackupCleanupReport
}

/// The promoted-orphan sweep's file half (PhotoFiles, ArtifactSweep).
public protocol ArtifactSweeping: Sendable {
    /// `artifacts/<ab>/<64 hex>` regular files with size and modification time, and the count
    /// of unexpected entries.
    func promotedFiles(in paths: CatalogPackagePaths) throws -> (files: [StorageGCPlanner.File], unexpected: Int)
    /// Unlinks one promoted file (no symlink following) and flushes its shard folder; removes
    /// the shard when it becomes empty. The file's age is re-checked first: a file modified at or
    /// after `notModifiedSince` (re-referenced since the plan, S05b review F2) is kept and the
    /// call returns false.
    func removePromoted(_ hash: SHA256Digest, in paths: CatalogPackagePaths, notModifiedSince: Date) throws -> Bool
}
