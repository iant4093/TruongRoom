import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Reading and independently checking a set's files (S05b brief section 2.3 step 7; section 3
/// step 2). Every read uses a fresh descriptor with `O_NOFOLLOW`; nothing cached from writing is
/// trusted. A set is external bytes when restored, so every bound is checked before allocation.
extension BackupSetFiles {
    public func readManifest(in folder: URL) throws -> Data {
        let url = folder.appending(path: Self.manifestName, directoryHint: .notDirectory)
        do {
            return try PackageArtifactStore.readWhole(url, operation: "read backup manifest", limit: 1 << 20)
        } catch let error as PhotoError where error.code == .sourceUnavailable {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the backup set has no manifest")
        }
    }

    public func checkSetFiles(
        in folder: URL, rows: [BackupArtifactRow], codecs: [String: any ArtifactFormatCodec], lockedFileModes: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> BackupSetFileCheck {
        // macOS's own metadata (AppleDouble `._*` on exFAT/FAT, Finder's `.DS_Store`) is ignored:
        // a regular file of that name is never set content and is never restored.
        func isMetadata(_ url: URL, _ name: String, _ info: stat) -> Bool { Self.isSystemMetadata(name) && info.isRegularFile }
        let manager = FileManager.default
        // Nothing is read through a link: not the set, its artifacts folder or a shard.
        let artifacts = folder.appending(path: Self.artifactsName, directoryHint: .isDirectory)
        let shards = Set(rows.map { String($0.hash.hex.prefix(2)) }).sorted().map { artifacts.appending(path: $0, directoryHint: .isDirectory) }
        for url in [folder, artifacts] + shards where try lstatIfPresent(url, operation: "inspect backup folder") != nil {
            try Self.requireRealFolder(url)
        }
        var unexpected: [String] = []
        var partials = 0
        // Top level: exactly the set's own names (no temp files after completion).
        let allowed: Set<String> = [Self.databaseName, Self.sealName, Self.manifestName, Self.artifactsName]
        for name in ((try? manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted() {
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            guard let info = try lstatIfPresent(url, operation: "inspect backup entry") else { continue }
            if isMetadata(url, name, info) { continue }
            let kindOK = name == Self.artifactsName ? info.isDirectory : info.isRegularFile
            if !allowed.contains(name) || !kindOK { unexpected.append(name) }
        }
        // The database and its seal.
        let database = folder.appending(path: Self.databaseName, directoryHint: .notDirectory)
        let (databaseHash, databaseBytes) = try Self.hashFile(database, operation: "hash backup database", isCancelled: isCancelled)
        let seal = folder.appending(path: Self.sealName, directoryHint: .notDirectory)
        if try lstatIfPresent(seal, operation: "inspect backup seal") != nil {
            let text = try PackageArtifactStore.readWhole(seal, operation: "read backup seal", limit: 64)
            guard String(decoding: text, as: UTF8.self) == databaseHash.hex else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the backup database does not match its seal")
            }
        }
        // Every listed artifact: a regular 0444 file of the recorded size and hash; registered
        // formats decode completely (PEALPHA, ADR-042), one file in memory at a time.
        var decoded = 0
        let expected = Set(rows.map(\.hash.hex))
        for row in rows.sorted() {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "backup verification cancelled") }
            let url = Self.artifactURL(in: folder, hash: row.hash)
            guard let info = try lstatIfPresent(url, operation: "inspect backup artifact") else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact is missing")
            }
            guard info.isRegularFile, Int64(info.st_size) == row.byteLength else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact is not a regular file of its recorded size")
            }
            // Locked read-only where the volume keeps permission bits (the manifest records whether it does).
            guard !lockedFileModes || info.st_mode & 0o777 == 0o444 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact is not read-only (0444)")
            }
            if let codec = codecs[row.formatID] {
                guard codec.formatVersion == row.formatVersion else {
                    throw PhotoError(.unsupportedFormat, safeDiagnostic: "a backup artifact has an unsupported format version")
                }
                let bytes = try PackageArtifactStore.readWhole(url, operation: "read backup artifact", limit: row.byteLength)
                guard Int64(bytes.count) == row.byteLength, StreamingSHA256.digest(of: bytes) == row.hash else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact's bytes differ from its content address")
                }
                do {
                    try codec.validate(bytes)
                } catch {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact does not decode as \(row.formatID)")
                }
                decoded += 1
            } else {
                let (digest, length) = try Self.hashFile(url, operation: "hash backup artifact", isCancelled: isCancelled)
                guard digest == row.hash, length == row.byteLength else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact's bytes differ from its content address")
                }
            }
        }
        // No extra or partial entries under artifacts/.
        for shard in ((try? manager.contentsOfDirectory(atPath: artifacts.path(percentEncoded: false))) ?? []).sorted() {
            let shardURL = artifacts.appending(path: shard, directoryHint: .isDirectory)
            if let info = try lstatIfPresent(shardURL, operation: "inspect backup entry"), isMetadata(shardURL, shard, info) { continue }
            guard Self.isShardName(shard), let info = try lstatIfPresent(shardURL, operation: "inspect backup shard"), info.isDirectory else {
                unexpected.append(Self.artifactsName + "/" + shard)
                continue
            }
            for name in ((try? manager.contentsOfDirectory(atPath: shardURL.path(percentEncoded: false))) ?? []).sorted() {
                let entryURL = shardURL.appending(path: name, directoryHint: .notDirectory)
                if let info = try lstatIfPresent(entryURL, operation: "inspect backup entry"), isMetadata(entryURL, name, info) { continue }
                if name.hasSuffix(".partial") {
                    partials += 1
                    unexpected.append(Self.artifactsName + "/" + shard + "/" + name)
                } else if !expected.contains(name) || !name.hasPrefix(shard) {
                    unexpected.append(Self.artifactsName + "/" + shard + "/" + name)
                }
            }
        }
        return BackupSetFileCheck(
            databaseSHA256: databaseHash, databaseBytes: databaseBytes, artifactsChecked: rows.count, decodedByCodec: decoded,
            unexpectedEntries: unexpected, partials: partials
        )
    }
}
