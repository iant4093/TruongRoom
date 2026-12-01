import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The file half of the promoted-orphan GC (S05b brief section 5). PhotoCatalog marks R and
/// re-checks each candidate under the writer; only then does it call ``removePromoted(_:in:)``,
/// still inside that writer transaction, so no commit can reference a file between the check
/// and the unlink. Only `artifacts/<ab>/<64 hex>` regular files are ever removed; anything else
/// in `artifacts/` is counted as unexpected and left alone; `staging/` and `recovery/` are not
/// touched here.
public struct PackageArtifactSweep: ArtifactSweeping {
    public init() {}

    public func promotedFiles(in paths: CatalogPackagePaths) throws -> (files: [StorageGCPlanner.File], unexpected: Int) {
        var files: [StorageGCPlanner.File] = []
        var unexpected = 0
        let manager = FileManager.default
        for shard in ((try? manager.contentsOfDirectory(atPath: paths.artifactsURL.path(percentEncoded: false))) ?? []).sorted() {
            let shardURL = paths.artifactsURL.appending(path: shard, directoryHint: .isDirectory)
            guard BackupSetFiles.isShardName(shard), let info = try lstatIfPresent(shardURL, operation: "inspect artifact shard"),
                  info.isDirectory
            else {
                unexpected += 1
                continue
            }
            for name in ((try? manager.contentsOfDirectory(atPath: shardURL.path(percentEncoded: false))) ?? []).sorted() {
                let url = shardURL.appending(path: name, directoryHint: .notDirectory)
                guard BackupSetFiles.isHex64(name), name.hasPrefix(shard), let hash = try? SHA256Digest(hex: name),
                      let fileInfo = try lstatIfPresent(url, operation: "inspect artifact"), fileInfo.isRegularFile
                else {
                    unexpected += 1
                    continue
                }
                let modified = Double(fileInfo.st_mtimespec.tv_sec) + Double(fileInfo.st_mtimespec.tv_nsec) / 1e9
                files.append(StorageGCPlanner.File(
                    hash: hash, byteLength: Int64(fileInfo.st_size), modified: Date(timeIntervalSince1970: modified)
                ))
            }
        }
        return (files, unexpected)
    }

    public func removePromoted(_ hash: SHA256Digest, in paths: CatalogPackagePaths, notModifiedSince cutoff: Date) throws -> Bool {
        let url = PackageArtifactStore.promotedURL(paths, hash: hash)
        guard let info = try lstatIfPresent(url, operation: "inspect artifact"), info.isRegularFile else { return false }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        guard modified < cutoff.timeIntervalSince1970 else { return false }
        let removed = try pathSyscall(url) { path in unlink(path) }
        guard removed.succeeded || removed.errorNumber == ENOENT else {
            throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove unreferenced artifact")
        }
        let shard = url.deletingLastPathComponent()
        try FileDurability.syncDirectory(shard, operation: "flush artifact shard")
        if try BackupSetFiles.removeEmptyFolder(shard) {
            try FileDurability.syncDirectory(paths.artifactsURL, operation: "flush artifacts folder")
        }
        return true
    }
}
