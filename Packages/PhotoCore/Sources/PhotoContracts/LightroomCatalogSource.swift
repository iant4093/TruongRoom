import Foundation
import PhotoDomain

/// Contracts of the Lightroom catalog import preview (S23a; S23 brief sections 2 and 4, C23-8):
/// PhotoFiles stages a private copy and checks the source, PhotoCatalog reads the staged copy
/// with a hardened read-only SQLite connection and returns plain Domain records, and
/// PhotoApplication orchestrates. None of these protocols has an operation that writes to, or
/// opens SQLite on, a Lightroom file the user chose.

/// A private copy of a Lightroom catalog (and its write-ahead log, when it had a non-empty
/// one) in a staging folder of the app. Only this copy is ever opened by SQLite.
public struct LightroomStagedCatalog: Sendable, Hashable {
    /// `<staging root>/<uuid>/lr`: holds only files this app created.
    public let folder: URL
    /// The staged catalog file inside ``folder``.
    public let catalogURL: URL
    public let openMode: LightroomStagedOpenMode
    /// The chosen file's name (display only).
    public let catalogFileName: String
    /// The source files as they were copied: sizes and SHA-256 of the catalog and, when
    /// staged, its write-ahead log. The source hashed to the same values before and after
    /// the copy.
    public let sourceFiles: [LightroomSourceFile]

    public init(folder: URL, catalogURL: URL, openMode: LightroomStagedOpenMode, catalogFileName: String, sourceFiles: [LightroomSourceFile]) {
        self.folder = folder
        self.catalogURL = catalogURL
        self.openMode = openMode
        self.catalogFileName = catalogFileName
        self.sourceFiles = sourceFiles
    }
}

/// Source checks, staging and read-only file facts (implemented by PhotoFiles).
///
/// Every source file is opened `O_RDONLY | O_NOFOLLOW`. The only files created or removed are
/// the app's own, inside the staging root.
public protocol LightroomSourceStaging: Sendable {
    /// Checks the catalog and its siblings, then copies it into a new folder under
    /// `stagingRoot`.
    ///
    /// Refusals are `PhotoError`s with a ``PhotoErrorDetail/lightroomSource(_:)`` detail:
    /// a `.lock` sibling, a non-empty `-journal`, not an SQLite file, or a source that changed
    /// while it was copied (retried once). `diskFull` when the copy would not leave the margin
    /// free; `cancelled` when `isCancelled` turns true. A failed or cancelled staging leaves
    /// nothing behind.
    func stage(catalog: URL, stagingRoot: URL, isCancelled: @escaping @Sendable () -> Bool) throws -> LightroomStagedCatalog

    /// Hashes the source again (the files named by `staged.sourceFiles`), for the "source
    /// unchanged" check after a read. Also refuses nothing: a lock that appeared meanwhile only
    /// shows as changed bytes, if any.
    func currentSourceFiles(catalog: URL, like staged: LightroomStagedCatalog, isCancelled: @escaping @Sendable () -> Bool) throws -> [LightroomSourceFile]

    /// Removes the staged files this app created (the catalog copy, its `-wal`/`-shm`) and the
    /// two folders, if they are then empty. Never follows symlinks; never touches the source.
    func removeStaging(_ staged: LightroomStagedCatalog)

    /// Removes staging folders left by an earlier run under `stagingRoot` (a crash during a
    /// preview). Only `<uuid>/lr` folders holding this app's own file names are removed.
    func removeAbandonedStaging(in stagingRoot: URL)

    /// Batch B1-I (S23b): the same under a catalog's own `staging/`, where other commands stage
    /// too: only a `<uuid>` folder that holds an `lr` folder is this app's Lightroom staging, the
    /// run folders named in `keeping` (the staged copies imports can still resume from) are left,
    /// and so is a folder changed within `grace` seconds (an import that is staging right now).
    func removeAbandonedStaging(in stagingRoot: URL, keeping runFolderNames: Set<String>, olderThan grace: TimeInterval)

    /// Batch B1-I (Discard): removes the staged copy `<stagingRoot>/<runFolderName>/lr` of a discarded import at
    /// once: only when the name is a UUID, the folder holds an `lr` folder and only this app's own file names.
    func removeDiscardedStaging(in stagingRoot: URL, runFolderName: String)

    /// True when a folder exists at `url` and is readable (a `stat`, nothing is opened).
    /// Callers check ``MountedVolumeSnapshot/allowsProbe(atPath:)`` first: a recorded path whose volume is not
    /// mounted is never looked at (ADR-129 item 6(e)).
    func folderExists(at url: URL) -> Bool

    /// The mounted volumes, read once from the mounted-volume list (`getfsstat` with `MNT_NOWAIT`): no lookup on any
    /// path, so no automount, network connection or system dialog (ADR-129 item 6(e)).
    func mountedVolumes() -> MountedVolumeSnapshot

    /// Which recorded paths may be looked at without a consent prompt (ADR-129 item 6(g)).
    func recordedPathAccess() -> RecordedPathAccess

    /// True when this run may not look at the folder at all (a UI-test run's location check, ADR-153); asked before any
    /// look. False in every normal launch.
    func refusesFolder(at url: URL) -> Bool

    /// How many of `relativePaths` are regular files under `folder` (`lstat` only; unsafe
    /// relative paths count as missing).
    func existingFileCount(in folder: URL, relativePaths: [String]) -> Int
}

extension LightroomSourceStaging {
    public func refusesFolder(at url: URL) -> Bool { false }
    /// Test fakes that stage nothing have nothing to sweep.
    public func removeAbandonedStaging(in stagingRoot: URL, keeping runFolderNames: Set<String>, olderThan grace: TimeInterval) {}
    public func removeDiscardedStaging(in stagingRoot: URL, runFolderName: String) {}
}

/// Opens staged catalogs (implemented by PhotoCatalog, the only GRDB importer).
public protocol LightroomCatalogSourceFactory: Sendable {
    /// Opens the staged copy read-only with the hardening of S23 brief section 2.7, reads the
    /// version and checks the schema.
    ///
    /// Throws `unsupportedFormat` with `.lightroomSource(.notADatabase)`,
    /// `.lightroomSource(.notALightroomCatalog)` or `.lightroomSource(.unsupportedVersion)`.
    func open(_ staged: LightroomStagedCatalog) throws -> any LightroomCatalogSource
}

/// A read-only, bounded view of one staged Lightroom catalog. Every method is synchronous and
/// blocking: callers run it on a worker, never on the main actor. Methods return plain Domain
/// records; no row, statement or cursor leaves the implementation.
public protocol LightroomCatalogSource: Sendable {
    var version: LightroomCatalogVersion { get }
    /// Families skipped because a required table or column is missing.
    var skippedFamilies: [LightroomSchemaFamily] { get }

    /// SQLite's `quick_check` on the staged copy; false means damaged. Interruptible.
    func passesIntegrityCheck() throws -> Bool

    /// The counts that come from whole-table aggregates: photos, flags, ratings, labels,
    /// folders, collections, keywords, stacks, metadata, history and snapshot totals, and the
    /// "not imported" families. Develop and mask counts come from ``photoPage(after:limit:)``.
    func organizationCounts() throws -> [LightroomPreviewEntry]

    /// Root folders with their folder and photo counts, ordered by `id_local` (at most 10,000).
    func roots() throws -> [LightroomRootRecord]

    /// The next page of photos with `id_local > after`, ordered by `id_local`, each with its
    /// parsed develop settings. `limit` is at most 32 (document 26).
    func photoPage(after idLocal: Int64, limit: Int) throws -> [LightroomPhotoScanRecord]

    /// The next page of one root's original files with `id_local > after`.
    func filePage(inRoot rootID: Int64, after idLocal: Int64, limit: Int) throws -> [LightroomFileRecord]

    /// One photo's history steps in stored order, decoded and parsed (at most 10,000).
    func historySteps(forImage idLocal: Int64) throws -> [LightroomHistoryStepRecord]

    /// Interrupts a running call from another thread (cancellation); that call throws `cancelled`.
    func interrupt()

    /// Closes the connection. Idempotent.
    func close()
}

/// The develop-settings classifier seam (S23a ↔ S22a).
///
/// S23's develop-settings classification reuses the preset classifier of S22a (the crs field
/// table, per-field outcomes and the process-version rule, in state-document mode). S22a is
/// built in parallel, so S23a only defines this contract: at integration an adapter over S22a's
/// classifier conforms to it and the composition root passes it to the preview. Without one,
/// the preview reports "not evaluated" instead of outcomes.
public protocol LightroomDevelopClassifying: Sendable {
    /// Names the classifier and its capability set in the report (for example
    /// "crs field table v1 / Beta 1 operations").
    var classifierIdentity: String { get }

    /// Classifies one photo's current settings. Pure and non-blocking; called off the main actor.
    func classify(_ document: LightroomDevelopDocument) -> LightroomDevelopClassification
}
