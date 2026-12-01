import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The file side of catalog backups (S05b brief sections 2.1–2.5): destination policy, chain
/// layout, set writing, verification, publication, retention and cleanup. It only moves,
/// flushes and hashes bytes; the protocol order lives in PhotoApplication's BackupRunner.
///
/// Ownership rule ("a crashed backup resumes/cleans only its own state", document 30): cleanup
/// touches only `staging/<id>/` or `trash/<id>/` of this chain, and inside them only the fixed
/// set patterns — `catalog.sqlite{,-journal,-wal,-shm}`, `catalog.sqlite.sha256{,.tmp}`,
/// `backup-manifest.json{,.tmp}` and `artifacts/<ab>/<64 hex>{,.partial}`, plus the AppleDouble
/// `._` companions macOS writes for those names on exFAT/FAT. Anything else is left in place and
/// reported; other chains, sets and foreign files are never touched.
public struct BackupSetFiles: BackupDestinationAccess {
    public static let databaseName = "catalog.sqlite"
    public static let sealName = "catalog.sqlite.sha256"
    public static let manifestName = "backup-manifest.json"
    public static let artifactsName = "artifacts"
    /// The set's own file names. `-wal`/`-shm` (review F3): the snapshot copy is briefly in WAL
    /// mode before its switch to DELETE, so a crash in between leaves them in staging.
    static let fileNames: Set<String> = [
        databaseName, databaseName + "-journal", databaseName + "-wal", databaseName + "-shm", sealName, sealName + ".tmp",
        manifestName, manifestName + ".tmp",
    ]

    /// macOS metadata it writes by itself: AppleDouble `._<name>` companions on volumes without
    /// extended attributes (exFAT, FAT) and Finder's `.DS_Store`. Never part of a set's content;
    /// verification ignores them and cleanup may remove them with their owner.
    static func isSystemMetadata(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix(VolumeProbe.appleDoublePrefix)
    }
    public static let chunkSize = 1 << 20

    let policy: CatalogLocationPolicy
    /// `link(2)`, replaceable in DEBUG tests (T10: an injected EXDEV falls back to a copy).
    let linker: @Sendable (UnsafePointer<CChar>, UnsafePointer<CChar>) -> (result: Int32, error: Int32)

    public init(policy: CatalogLocationPolicy = CatalogLocationPolicy()) {
        self.policy = policy
        linker = { from, to in
            let result = link(from, to)
            return (result, result < 0 ? errno : 0)
        }
    }

    #if DEBUG
    /// Test-only: a replaced `link(2)` (compiled out of Release).
    public init(policy: CatalogLocationPolicy = CatalogLocationPolicy(), linker: @escaping @Sendable (String, String) -> Int32) {
        self.policy = policy
        self.linker = { from, to in
            let result = linker(String(cString: from), String(cString: to))
            return (result < 0 ? -1 : 0, result < 0 ? -result : 0)
        }
    }
    #endif

    // MARK: Destination policy (ADR-043 item 3; brief section 2.2)

    public func assess(destination: URL, catalogPackage: URL?) throws -> BackupDestinationAssessment {
        let folder = URL(fileURLWithPath: destination.standardizedFileURL.path(percentEncoded: false), isDirectory: true)
        guard let info = try lstatIfPresent(folder, operation: "inspect backup destination"), info.isDirectory else {
            return BackupDestinationAssessment(verdict: .refused(.notAFolder), facts: [:])
        }
        let components = folder.pathComponents
        if components.contains(where: { $0.lowercased().hasSuffix("." + CatalogPackagePaths.packageExtension) }) {
            return BackupDestinationAssessment(verdict: .refused(.insideCatalog), facts: [:])
        }
        if components.contains(BackupChainLocation.backupsFolderName) {
            return BackupDestinationAssessment(verdict: .refused(.insideBackupFolder), facts: [:])
        }
        let facts = try policy.observeFacts(at: folder)
        let evidence = facts.evidence
        if facts.volumeIsLocal == false || facts.mountIsLocal == false || (facts.volumeIsLocal == nil && facts.mountIsLocal == nil) {
            return BackupDestinationAssessment(verdict: .refused(.network), facts: evidence)
        }
        if facts.isUbiquitousItem == true || facts.isUnderCloudStorageRoot {
            return BackupDestinationAssessment(verdict: .refused(.cloudSynced), facts: evidence)
        }
        if facts.volumeIsReadOnly == true || facts.mountIsReadOnly == true {
            return BackupDestinationAssessment(verdict: .refused(.readOnlyVolume), facts: evidence)
        }
        // The write probe (review F1): what the volume can do, measured in a temporary folder.
        let volume: BackupVolumeCapabilities
        do {
            volume = try VolumeProbe.probe(in: folder)
        } catch let unsupported as VolumeProbe.Unsupported {
            var refused = evidence
            refused["probeFailedStep"] = unsupported.step
            refused["probeErrno"] = String(unsupported.errorNumber)
            return BackupDestinationAssessment(verdict: .refused(.unsupportedFilesystem), facts: refused)
        }
        var measured = evidence
        measured["volumeFormat"] = volume.format
        measured["volumeExclusiveRename"] = String(volume.exclusiveRename)
        measured["volumeHardLinks"] = String(volume.hardLinks)
        measured["volumeLockedFileModes"] = String(volume.lockedFileModes)
        measured["volumeFullFsync"] = String(volume.fullFsync)
        measured["volumeJournaled"] = String(volume.journaled)
        if let limit = volume.maximumFileBytes, let catalogPackage, let largest = try Self.largestCatalogFile(catalogPackage), largest > limit {
            measured["largestCatalogFile"] = String(largest)
            return BackupDestinationAssessment(verdict: .refused(.fileSizeLimit), facts: measured, volume: volume)
        }
        if let catalogPackage, let package = try lstatIfPresent(catalogPackage, operation: "inspect catalog package"),
           package.st_dev == info.st_dev {
            return BackupDestinationAssessment(verdict: .allowedSameVolume, facts: measured, volume: volume)
        }
        return BackupDestinationAssessment(verdict: .allowed, facts: measured, volume: volume)
    }

    public func probeVolume(at folder: URL) throws -> BackupVolumeCapabilities {
        do {
            return try VolumeProbe.probe(in: folder)
        } catch let unsupported as VolumeProbe.Unsupported {
            throw PhotoError(
                .unsupportedOperation, detail: .backupDestinationRefused(.unsupportedFilesystem),
                safeDiagnostic: "the backup location failed its write test at \(unsupported.step) (errno \(unsupported.errorNumber))"
            )
        }
    }

    /// The larger of the catalog database and its largest promoted file (the biggest single file a
    /// set will hold), or nil when the package cannot be read.
    static func largestCatalogFile(_ package: URL) throws -> Int64? {
        var largest: Int64 = 0
        let database = package.appending(path: databaseName, directoryHint: .notDirectory)
        if let info = try lstatIfPresent(database, operation: "inspect catalog database") { largest = Int64(info.st_size) }
        let artifacts = package.appending(path: artifactsName, directoryHint: .isDirectory)
        let manager = FileManager.default
        for shard in (try? manager.contentsOfDirectory(atPath: artifacts.path(percentEncoded: false))) ?? [] where isShardName(shard) {
            let folder = artifacts.appending(path: shard, directoryHint: .isDirectory)
            for name in (try? manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [] where isHex64(name) {
                if let info = try lstatIfPresent(folder.appending(path: name, directoryHint: .notDirectory), operation: "inspect artifact"),
                   info.isRegularFile {
                    largest = max(largest, Int64(info.st_size))
                }
            }
        }
        return largest
    }

    public func freeBytes(at url: URL) -> Int64? {
        var info = statfs()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return statfs(path, &info)
        }
        guard status == 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    public func fileSize(at url: URL) throws -> Int64? {
        guard let info = try lstatIfPresent(url, operation: "inspect file") else { return nil }
        guard info.isRegularFile else { throw PhotoError(.integrityFailure, safeDiagnostic: "expected a regular file") }
        return Int64(info.st_size)
    }

    // MARK: Chain layout (brief section 2.1)

    /// `<name> <uuid>`; the name loses slashes, colons and control characters (display only).
    static func chainFolderName(catalogID: CatalogID, catalogName: String) -> String {
        var name = String(catalogName.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && scalar != "/" && scalar != ":" && scalar != "\\"
        }.map(Character.init))
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name.hasPrefix(".") { name = "Catalog" }
        if name.count > 100 { name = String(name.prefix(100)) }
        return name + " " + catalogID.description
    }

    public func chain(in destination: URL, catalogID: CatalogID, catalogName: String, create: Bool) throws -> BackupChainLocation? {
        let root = destination.appending(path: BackupChainLocation.backupsFolderName, directoryHint: .isDirectory)
        let suffix = " " + catalogID.description
        // A linked backups folder is refused, not listed (it leads to another place's backups).
        try Self.requireRealFolderIfPresent(root)
        // A renamed catalog keeps its chain: match on the catalog ID suffix.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)) {
            let matches = names.sorted().filter { $0.hasSuffix(suffix) && !Self.isSystemMetadata($0) }
            for existing in matches {
                let chain = root.appending(path: existing, directoryHint: .isDirectory)
                if try Self.isRealFolder(chain) {
                    let location = BackupChainLocation(destination: destination, chain: chain)
                    if create { try ensureChainFolders(location) }
                    // Also without create: a run is resumed in these.
                    for folder in [location.setsURL, location.stagingURL, location.trashURL] { try Self.requireRealFolderIfPresent(folder) }
                    return location
                }
            }
            // Only something that is not a folder has this catalog's ID: never a second chain beside it.
            if let taken = matches.first { try Self.requireRealFolder(root.appending(path: taken, directoryHint: .isDirectory)) }
        }
        guard create else { return nil }
        try makeDirectory(root, parentToFlush: destination)
        let chain = root.appending(path: Self.chainFolderName(catalogID: catalogID, catalogName: catalogName), directoryHint: .isDirectory)
        try makeDirectory(chain, parentToFlush: root)
        let location = BackupChainLocation(destination: destination, chain: chain)
        try ensureChainFolders(location)
        return location
    }

    func ensureChainFolders(_ chain: BackupChainLocation) throws {
        for folder in [chain.setsURL, chain.stagingURL, chain.trashURL] {
            try makeDirectory(folder, parentToFlush: chain.chain)
        }
    }

    /// `mkdir` that accepts an existing directory; a new one flushes its parent.
    func makeDirectory(_ url: URL, parentToFlush parent: URL) throws {
        let made = try pathSyscall(url) { path in mkdir(path, 0o755) }
        if made.succeeded {
            try FileDurability.syncDirectory(parent, operation: "flush backup folder")
            return
        }
        guard made.errorNumber == EEXIST else {
            throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create backup folder")
        }
        try Self.requireRealFolder(url)
    }

    /// A folder itself, not a symlink to one: backups list, read, write and remove nothing through a
    /// link (it leads to a place the backup was not given; cleaning would remove files there).
    static func isRealFolder(_ url: URL) throws -> Bool {
        try lstatIfPresent(url, operation: "inspect backup folder")?.isDirectory == true
    }

    static func requireRealFolderIfPresent(_ url: URL) throws {
        if try lstatIfPresent(url, operation: "inspect backup folder") != nil { try requireRealFolder(url) }
    }

    static func requireRealFolder(_ url: URL) throws {
        guard let info = try lstatIfPresent(url, operation: "inspect backup folder") else {
            throw POSIXErrorMapping.error(errno: ENOENT, operation: "inspect backup folder")
        }
        guard info.isDirectory else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a backup folder name is taken by something that is not a folder")
        }
    }

    public func listSets(in chain: BackupChainLocation) throws -> [BackupSetEntry] {
        try Self.requireRealFolderIfPresent(chain.setsURL)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: chain.setsURL.path(percentEncoded: false))
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "list backup sets")
        }
        return try names.compactMap { name -> BackupSetEntry? in
            guard let parsed = BackupSetName(parsing: name) else { return nil }
            let url = chain.setsURL.appending(path: name, directoryHint: .isDirectory)
            guard let info = try lstatIfPresent(url, operation: "inspect backup set"), info.isDirectory else { return nil }
            return BackupSetEntry(name: parsed, url: url)
        }.sorted { $0.name < $1.name }
    }

    public func discoverSets(under folder: URL) throws -> [BackupSetEntry] {
        let manager = FileManager.default
        func isDirectory(_ url: URL) -> Bool {
            let info: stat? = (try? lstatIfPresent(url, operation: "inspect folder")) ?? nil
            return info?.isDirectory == true
        }
        let manifest: stat? = (try? lstatIfPresent(folder.appending(path: Self.manifestName), operation: "inspect set")) ?? nil
        if let name = BackupSetName(parsing: folder.lastPathComponent), manifest != nil {
            return [BackupSetEntry(name: name, url: folder)]
        }
        var chains: [URL] = []
        if isDirectory(folder.appending(path: "sets", directoryHint: .isDirectory)) {
            chains = [folder]
        } else {
            let root = folder.lastPathComponent == BackupChainLocation.backupsFolderName
                ? folder : folder.appending(path: BackupChainLocation.backupsFolderName, directoryHint: .isDirectory)
            // Below the folder the user chose no link is followed; one in the way is said, not passed over as "no sets".
            if root != folder { try Self.requireRealFolderIfPresent(root) }
            var linked: URL?
            for name in ((try? manager.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []).sorted()
            where !Self.isSystemMetadata(name) {
                let chain = root.appending(path: name, directoryHint: .isDirectory)
                if isDirectory(chain), isDirectory(chain.appending(path: "sets", directoryHint: .isDirectory)) { chains.append(chain) }
                var target = stat()
                if !isDirectory(chain), try pathSyscall(chain, { stat($0, &target) }).succeeded, target.isDirectory { linked = chain }
            }
            if chains.isEmpty, let linked { try Self.requireRealFolder(linked) }
        }
        var entries: [BackupSetEntry] = []
        for chain in chains {
            entries += try listSets(in: BackupChainLocation(destination: chain.deletingLastPathComponent().deletingLastPathComponent(), chain: chain))
        }
        return entries.sorted { $0.name < $1.name }
    }

    // MARK: Shared helpers

    /// SHA-256 and length of a regular file, streamed in 1 MiB chunks on a fresh descriptor
    /// (`O_NOFOLLOW`).
    static func hashFile(_ url: URL, operation: String, isCancelled: () -> Bool = { false }) throws -> (SHA256Digest, Int64) {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: operation) }
        defer { close(opened.value) }
        var info = stat()
        guard fstat(opened.value, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: operation) }
        guard info.isRegularFile else { throw PhotoError(.integrityFailure, safeDiagnostic: "\(operation): not a regular file") }
        let result = try StreamingSHA256.digest(readingFrom: opened.value, operation: operation, isCancelled: isCancelled)
        return (result.digest, result.byteCount)
    }

    /// Writes `data` to `<name>.tmp` (replacing this run's own leftover), flushes it, renames it
    /// to `<name>` and flushes the folder: the set's own atomic write (no other temp names).
    static func writeAtomically(_ data: Data, named name: String, in folder: URL, operation: String) throws {
        let temporary = folder.appending(path: name + ".tmp", directoryHint: .notDirectory)
        let destination = folder.appending(path: name, directoryHint: .notDirectory)
        _ = try pathSyscall(temporary) { path in unlink(path) }
        let opened = try pathSyscall(temporary) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "\(operation) create") }
        do {
            try FileDurability.writeAll(data, to: opened.value, operation: operation)
            try FileDurability.fullSync(fileDescriptor: opened.value, operation: operation)
        } catch {
            close(opened.value)
            _ = try? pathSyscall(temporary) { path in unlink(path) }
            throw error
        }
        guard close(opened.value) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) close") }
        let renamed = try pathSyscall(temporary, destination) { from, to in rename(from, to) }
        guard renamed.succeeded else { throw POSIXErrorMapping.error(errno: renamed.errorNumber, operation: "\(operation) rename") }
        try FileDurability.syncDirectory(folder, operation: operation)
    }

    static func isHex64(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func isShardName(_ name: String) -> Bool {
        name.utf8.count == 2 && name.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func artifactURL(in folder: URL, hash: SHA256Digest) -> URL {
        let hex = hash.hex
        return folder.appending(path: artifactsName, directoryHint: .isDirectory)
            .appending(path: String(hex.prefix(2)), directoryHint: .isDirectory)
            .appending(path: hex, directoryHint: .notDirectory)
    }
}
