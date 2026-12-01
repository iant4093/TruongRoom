import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// ADR-153 item 6: what a UI-test run may read imports from and write to. The composition root makes
/// one only under the UI-test guard; a normal launch has none.
public struct UITestLocationGuard: Sendable {
    /// The run's own disk image, mounted outside the root (exFAT has no custom mount point): for
    /// backup destinations and restore sources only.
    public struct Volume: Sendable, Hashable {
        let name: String
        let uuid: String

        /// - Parameters: the mount point, exactly `/Volumes/<name>`, and the volume's UUID. Both or nothing.
        public init?(mountPoint: String?, uuid: String?) {
            guard let mountPoint, let parts = CatalogRootGuard.components(mountPoint), parts.count == 2, parts[0] == "Volumes",
                  mountPoint == "/Volumes/" + parts[1], let uuid, UUID(uuidString: uuid) != nil
            else { return nil }
            self.name = parts[1]
            self.uuid = uuid
        }
    }

    public let catalogs: CatalogRootGuard
    private let backupVolume: Volume?
    /// Told of every refusal, with the text that names the arguments. Callers turn some refusals into
    /// "unavailable" or "offline"; this is what makes them visible as refusals (the review's P3).
    private let onRefusal: (@Sendable (String) -> Void)?

    public init(catalogs: CatalogRootGuard, backupVolume: Volume?, onRefusal: (@Sendable (String) -> Void)? = nil) {
        self.catalogs = catalogs
        self.backupVolume = backupVolume
        self.onRefusal = onRefusal
    }

    /// The same checks, also those of ``catalogs``, telling `onRefusal`.
    public func reporting(to onRefusal: @escaping @Sendable (String) -> Void) -> UITestLocationGuard {
        var catalogs = catalogs
        catalogs.onRefusal = onRefusal
        return UITestLocationGuard(catalogs: catalogs, backupVolume: backupVolume, onRefusal: onRefusal)
    }

    private func reported(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            onRefusal?((error as? PhotoError)?.safeDiagnostic ?? "UI-test mode: a location was refused")
            throw error
        }
    }

    public func check(_ url: URL) throws { try reported { try catalogs.checkLocation(url) } }

    /// The same for a folder that something is only looked up in: it may be the root itself.
    func checkLookup(_ folder: URL) throws { try reported { try catalogs.checkLocation(folder, orRoot: true) } }

    /// Whether a place is inside the root, without telling anyone (a question, not a use).
    public func isInside(_ url: URL) -> Bool { (try? catalogs.checkLocation(url)) != nil }

    /// Inside the root, or on the named volume: text under its mount point, that folder is the mount
    /// point of a mounted volume with the named UUID, and the resolved path is on that mount.
    public func checkBackup(_ url: URL) throws {
        try reported {
            do {
                try checkBackupPlace(url)
            } catch let error as PhotoError {
                throw PhotoError(error.code, safeDiagnostic: error.safeDiagnostic + Self.backupArguments)
            }
        }
    }

    /// What a refused backup place names besides the root.
    static let backupArguments = "; backups also: -TRUITestBackupVolume and -TRUITestBackupVolumeUUID"

    private static func bytes(_ text: String, inside folder: String) -> Bool {
        text.utf8.elementsEqual(folder.utf8) || text.utf8.starts(with: folder.utf8 + [UInt8(ascii: "/")])
    }

    private static func mountPoint(_ info: inout statfs) -> [UInt8] {
        withUnsafeBytes(of: &info.f_mntonname) { Array($0.prefix { $0 != 0 }) }
    }

    private func checkBackupPlace(_ url: URL) throws {
        guard let backupVolume, url.isFileURL, let parts = CatalogRootGuard.components(url.path(percentEncoded: false)),
              parts.count >= 2, parts[0] == "Volumes", Array(parts[1].utf8) == Array(backupVolume.name.utf8)
        else { return try catalogs.checkLocation(url) }
        let mount = "/Volumes/" + backupVolume.name
        var info = statfs()
        guard statfs(mount, &info) == 0, Self.mountPoint(&info) == Array(mount.utf8),
              let uuid = try? URL(fileURLWithPath: mount, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              uuid.caseInsensitiveCompare(backupVolume.uuid) == .orderedSame
        else { throw CatalogRootGuard.refusal("the named backup volume is not mounted there") }
        guard let found = CatalogRootGuard.nearest("/" + parts.joined(separator: "/"), beyondUnreadable: true) else {
            throw CatalogRootGuard.refusal("the location could not be resolved")
        }
        var place = statfs()
        guard Self.bytes(found.resolved, inside: mount), statfs(found.resolved, &place) == 0, Self.mountPoint(&place) == Array(mount.utf8)
        else { throw CatalogRootGuard.refusal("the location is not on the named backup volume") }
    }

    /// The checks as the use cases take them.
    public var backupGuard: CatalogLocationGuard { { url in try checkBackup(url) } }
}

/// The import files of a UI-test run: source folders and every destination inside the allowed root.
public struct RootGuardedImportFileAccess: ImportFileAccess {
    private let base: any ImportFileAccess
    private let locations: UITestLocationGuard

    public init(base: any ImportFileAccess, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func preflight(sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool) throws -> ImportPreflight {
        try locations.check(sourceRoot)
        if let destinationRoot { try locations.check(destinationRoot) }
        return try base.preflight(sourceRoot: sourceRoot, destinationRoot: destinationRoot, isCancelled: isCancelled)
    }

    public func enumerate(
        sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool, deliver: ([DiscoveredFile]) throws -> Void
    ) throws {
        try locations.check(sourceRoot)
        try base.enumerate(sourceRoot: sourceRoot, chunkSize: chunkSize, isCancelled: isCancelled, deliver: deliver)
    }

    /// Each file by its resolved path: a symlink on the way inside a checked folder leads nowhere
    /// else. Also the renderers' reads of catalogued originals.
    public func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts {
        try locations.check(url)
        return try base.readFacts(of: url, hashContent: hashContent, isCancelled: isCancelled)
    }

    /// The folder a destination file is in: `transfer` follows no symlink below its root, these three would.
    private func checkFolder(of relativePath: String, under root: URL, check: (URL) throws -> Void) throws {
        try check(root)
        // Refused by the file access itself, before any look.
        guard ImportPaths.isSafeRelativePath(relativePath) else { return }
        try check(root.appending(path: relativePath, directoryHint: .notDirectory).deletingLastPathComponent())
    }

    /// The folder may be the root itself: Synchronize Folder asks whether a source folder is still in its parent.
    public func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy {
        try checkFolder(of: relativePath, under: root, check: locations.checkLookup)
        return try base.occupancy(root: root, relativePath: relativePath)
    }

    public func transfer(
        source: URL, expectedHash: SHA256Digest?, destinationRoot: URL, relativePath: String,
        partialName: String, allowClone: Bool, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> TransferResult {
        try locations.check(source)
        try locations.check(destinationRoot)
        return try base.transfer(
            source: source, expectedHash: expectedHash, destinationRoot: destinationRoot, relativePath: relativePath,
            partialName: partialName, allowClone: allowClone, isCancelled: isCancelled
        )
    }

    public func adoptExisting(
        destinationRoot: URL, relativePath: String, expectedHash: SHA256Digest, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> TransferResult? {
        try checkFolder(of: relativePath, under: destinationRoot, check: locations.check)
        return try base.adoptExisting(
            destinationRoot: destinationRoot, relativePath: relativePath, expectedHash: expectedHash, isCancelled: isCancelled
        )
    }

    public func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool {
        try checkFolder(of: relativePath, under: destinationRoot, check: locations.check)
        return try base.removeOwnPartial(destinationRoot: destinationRoot, relativePath: relativePath, partialName: partialName)
    }
}

/// The image headers of a UI-test run: a file outside is not read.
public struct RootGuardedSourceMetadataReader: SourceMetadataReader {
    private let base: any SourceMetadataReader
    private let locations: UITestLocationGuard

    public init(base: any SourceMetadataReader, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func readMetadata(at url: URL) -> SourceMetadataResult {
        (try? locations.check(url)) == nil ? .unsupported(.unreadable) : base.readMetadata(at: url)
    }
}

/// The export's reads of an original's headers in a UI-test run: of a file outside, none.
public struct RootGuardedOutputMetadataReader: OutputMetadataReader {
    private let base: any OutputMetadataReader
    private let locations: UITestLocationGuard

    public init(base: any OutputMetadataReader, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata {
        (try? locations.check(url)) == nil ? .requiredOnly(software: software) : base.read(sourceAt: url, policy: policy, software: software)
    }

    public func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
        (try? locations.check(url)) == nil ? .requiredOnly(software: software) : base.read(sourceAt: url, settings: settings, software: software)
    }
}

/// The sidecars of a UI-test run.
public struct RootGuardedSidecarFileReading: SidecarFileReading {
    private let base: any SidecarFileReading
    private let locations: UITestLocationGuard

    public init(base: any SidecarFileReading, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func readSidecar(at url: URL, maximumBytes: Int) throws -> SidecarFileBytes {
        guard (try? locations.check(url)) != nil else { throw SidecarFileReadError(.unreadable) }
        return try base.readSidecar(at: url, maximumBytes: maximumBytes)
    }
}

/// The export files of a UI-test run.
public struct RootGuardedOutputFileAccess: OutputFileAccess {
    private let base: any OutputFileAccess
    private let locations: UITestLocationGuard

    public init(base: any OutputFileAccess, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func destinationFacts(_ folder: URL) throws -> OutputDestinationFacts {
        try locations.check(folder)
        return try base.destinationFacts(folder)
    }

    public func isInside(_ folder: URL, package: URL) -> Bool { base.isInside(folder, package: package) }

    public func existingNames(in folder: URL, limit: Int) throws -> [String] {
        try locations.check(folder)
        return try base.existingNames(in: folder, limit: limit)
    }

    public func createTemporary(in folder: URL, name: String) throws -> any OutputTemporaryFile {
        try locations.check(folder)
        return try base.createTemporary(in: folder, name: name)
    }

    public func digestTemporary(_ temporary: any OutputTemporaryFile) throws -> (digest: SHA256Digest, bytes: Int64) {
        try base.digestTemporary(temporary)
    }

    public func flushAndClose(_ temporary: any OutputTemporaryFile) throws { try base.flushAndClose(temporary) }

    public func promote(_ temporary: any OutputTemporaryFile, to finalName: String) throws -> OutputPromotion {
        try base.promote(temporary, to: finalName)
    }

    public func promoteLeftover(temporaryName: String, to finalName: String, in folder: URL) throws -> OutputPromotion {
        try locations.check(folder)
        return try base.promoteLeftover(temporaryName: temporaryName, to: finalName, in: folder)
    }

    public func syncFolder(_ folder: URL) throws {
        try locations.check(folder)
        try base.syncFolder(folder)
    }

    public func discard(_ temporary: any OutputTemporaryFile) { base.discard(temporary) }

    public func removeOwnTemporaries(in folder: URL, tokens: Set<UUID>) throws -> Int {
        try locations.check(folder)
        return try base.removeOwnTemporaries(in: folder, tokens: tokens)
    }

    public func fileFacts(name: String, in folder: URL) throws -> (digest: SHA256Digest, bytes: Int64)? {
        try locations.check(folder)
        return try base.fileFacts(name: name, in: folder)
    }
}

/// The export subfolders of a UI-test run.
public struct RootGuardedOutputRootAccess: OutputRootAccessing {
    private let base: any OutputRootAccessing
    private let locations: UITestLocationGuard

    public init(base: any OutputRootAccessing, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    private func check(_ root: URL) throws(PhotoError) {
        do {
            try locations.check(root)
        } catch {
            throw error as? PhotoError ?? CatalogRootGuard.refusal("the location could not be checked")
        }
    }

    public func prepareSubfolder(_ subpath: String, in root: URL) throws(PhotoError) -> URL {
        try check(root)
        return try base.prepareSubfolder(subpath, in: root)
    }

    public func existingSubfolder(_ subpath: String, in root: URL) throws(PhotoError) -> URL? {
        try check(root)
        return try base.existingSubfolder(subpath, in: root)
    }

    public func isSameFolder(_ first: URL, _ second: URL) -> Bool { base.isSameFolder(first, second) }
}

/// The folder operations of a UI-test run (rename, move and new subfolder are writes).
public struct RootGuardedFolderFileAccess: FolderFileAccess {
    private let base: any FolderFileAccess
    private let locations: UITestLocationGuard

    public init(base: any FolderFileAccess, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func entryState(root: URL, relativePath: String) throws -> FolderEntryState {
        try base.entryState(root: root, relativePath: relativePath)
    }

    public func exactEntryState(root: URL, relativePath: String) throws -> FolderEntryState {
        try base.exactEntryState(root: root, relativePath: relativePath)
    }

    public func preflightRename(root: URL, from: String, to: String) -> FolderOperationRefusal? {
        base.preflightRename(root: root, from: from, to: to)
    }

    public func rename(root: URL, from: String, to: String, afterRename: () -> Void) throws {
        try locations.check(root)
        try base.rename(root: root, from: from, to: to, afterRename: afterRename)
    }

    public func preflightCreate(root: URL, relativePath: String) -> FolderOperationRefusal? {
        base.preflightCreate(root: root, relativePath: relativePath)
    }

    public func createFolder(root: URL, relativePath: String, afterCreate: () -> Void) throws {
        try locations.check(root)
        try base.createFolder(root: root, relativePath: relativePath, afterCreate: afterCreate)
    }

    public func fileFacts(root: URL, relativePath: String, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> FolderFileFacts? {
        try base.fileFacts(root: root, relativePath: relativePath, hashContent: hashContent, isCancelled: isCancelled)
    }

    public func derivedLocationKey(root: URL, relativePath: String) throws -> PhotoDomain.SHA256Digest {
        try base.derivedLocationKey(root: root, relativePath: relativePath)
    }

    public func relativePath(of inner: URL, inside outer: URL) -> String? { base.relativePath(of: inner, inside: outer) }
    public func isSameFolder(_ a: URL, _ b: URL) -> Bool { base.isSameFolder(a, b) }
    public func volumeUUID(of url: URL) -> String? { base.volumeUUID(of: url) }
}

/// The backup files of a UI-test run: destinations and restore sources inside the allowed root, or
/// on the run's named volume.
public struct RootGuardedBackupDestinationAccess: BackupDestinationAccess {
    private let base: any BackupDestinationAccess
    private let locations: UITestLocationGuard

    public init(base: any BackupDestinationAccess, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func assess(destination: URL, catalogPackage: URL?) throws -> BackupDestinationAssessment {
        try locations.checkBackup(destination)
        return try base.assess(destination: destination, catalogPackage: catalogPackage)
    }

    public func probeVolume(at folder: URL) throws -> BackupVolumeCapabilities {
        try locations.checkBackup(folder)
        return try base.probeVolume(at: folder)
    }

    public func freeBytes(at url: URL) -> Int64? { base.freeBytes(at: url) }
    public func fileSize(at url: URL) throws -> Int64? { try base.fileSize(at: url) }

    public func chain(in destination: URL, catalogID: CatalogID, catalogName: String, create: Bool) throws -> BackupChainLocation? {
        try locations.checkBackup(destination)
        return try base.chain(in: destination, catalogID: catalogID, catalogName: catalogName, create: create)
    }

    public func listSets(in chain: BackupChainLocation) throws -> [BackupSetEntry] {
        try locations.checkBackup(chain.chain)
        return try base.listSets(in: chain)
    }

    public func discoverSets(under folder: URL) throws -> [BackupSetEntry] {
        try locations.checkBackup(folder)
        return try base.discoverSets(under: folder)
    }

    public func prepareStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> URL {
        try locations.checkBackup(chain.chain)
        return try base.prepareStaging(in: chain, backupID: backupID)
    }

    public func sealDatabase(in folder: URL) throws -> (sha256: SHA256Digest, bytes: Int64) {
        try locations.checkBackup(folder)
        return try base.sealDatabase(in: folder)
    }

    public func checkDatabaseSeal(in folder: URL) throws -> (sha256: SHA256Digest, bytes: Int64)? {
        try locations.checkBackup(folder)
        return try base.checkDatabaseSeal(in: folder)
    }

    public func copyArtifacts(
        _ rows: [BackupArtifactRow], into folder: URL, livePackage: CatalogPackagePaths, previousSet: URL?,
        volume: BackupVolumeCapabilities, isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void, afterFirst: @escaping @Sendable () -> Void
    ) throws -> ArtifactCopyReport {
        try locations.checkBackup(folder)
        return try base.copyArtifacts(
            rows, into: folder, livePackage: livePackage, previousSet: previousSet, volume: volume, isCancelled: isCancelled,
            progress: progress, afterFirst: afterFirst
        )
    }

    public func writeManifest(_ bytes: Data, into folder: URL) throws -> SHA256Digest {
        try locations.checkBackup(folder)
        return try base.writeManifest(bytes, into: folder)
    }

    public func readManifest(in folder: URL) throws -> Data {
        try locations.checkBackup(folder)
        return try base.readManifest(in: folder)
    }

    public func checkSetFiles(
        in folder: URL, rows: [BackupArtifactRow], codecs: [String: any ArtifactFormatCodec], lockedFileModes: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> BackupSetFileCheck {
        try locations.checkBackup(folder)
        return try base.checkSetFiles(in: folder, rows: rows, codecs: codecs, lockedFileModes: lockedFileModes, isCancelled: isCancelled)
    }

    public func publish(staging folder: URL, in chain: BackupChainLocation, as name: BackupSetName, volume: BackupVolumeCapabilities) throws -> URL {
        try locations.checkBackup(folder)
        try locations.checkBackup(chain.chain)
        return try base.publish(staging: folder, in: chain, as: name, volume: volume)
    }

    public func publishedSet(in chain: BackupChainLocation, backupID: BackupID) throws -> URL? {
        try locations.checkBackup(chain.chain)
        return try base.publishedSet(in: chain, backupID: backupID)
    }

    public func cleanStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> BackupCleanupReport {
        try locations.checkBackup(chain.chain)
        return try base.cleanStaging(in: chain, backupID: backupID)
    }

    public func cleanStaleStaging(in chain: BackupChainLocation, except running: BackupID?) throws -> BackupCleanupReport {
        try locations.checkBackup(chain.chain)
        return try base.cleanStaleStaging(in: chain, except: running)
    }

    public func retire(
        _ set: BackupSetEntry, in chain: BackupChainLocation, volume: BackupVolumeCapabilities, afterRename: @escaping @Sendable () -> Void
    ) throws -> BackupCleanupReport {
        try locations.checkBackup(chain.chain)
        try locations.checkBackup(set.url)
        return try base.retire(set, in: chain, volume: volume, afterRename: afterRename)
    }

    public func finishTrash(in chain: BackupChainLocation) throws -> BackupCleanupReport {
        try locations.checkBackup(chain.chain)
        return try base.finishTrash(in: chain)
    }
}
