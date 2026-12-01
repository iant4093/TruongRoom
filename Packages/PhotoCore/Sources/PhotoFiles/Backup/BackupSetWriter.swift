import CryptoKit
import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

// CryptoKit also declares `SHA256Digest`; this file spells out the catalog's PhotoDomain type.

/// Writing, publishing, retiring and cleaning sets (S05b brief sections 2.3–2.6).
extension BackupSetFiles {
    // MARK: Staging and the database seal (steps 3–4)

    public func prepareStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> URL {
        let folder = chain.stagingFolder(backupID)
        try Self.requireRealFolder(chain.stagingURL)
        let made = try pathSyscall(folder) { path in mkdir(path, 0o755) }
        guard made.succeeded else {
            throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create backup staging folder")
        }
        try FileDurability.syncDirectory(chain.stagingURL, operation: "flush backup staging")
        let database = folder.appending(path: Self.databaseName, directoryHint: .notDirectory)
        let created = try pathSyscall(database) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard created.succeeded else {
            throw POSIXErrorMapping.error(errno: created.errorNumber, operation: "create backup database file")
        }
        close(created.value)
        try FileDurability.syncDirectory(folder, operation: "flush backup staging folder")
        return folder
    }

    public func sealDatabase(in folder: URL) throws -> (sha256: PhotoDomain.SHA256Digest, bytes: Int64) {
        let database = folder.appending(path: Self.databaseName, directoryHint: .notDirectory)
        let opened = try pathSyscall(database) { path in open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open backup database") }
        defer { close(opened.value) }
        // SQLite closed the copy with synchronous FULL and fullfsync; flush once more on this
        // descriptor before the marker says "complete".
        try FileDurability.fullSync(fileDescriptor: opened.value, operation: "flush backup database")
        let hashed = try StreamingSHA256.digest(readingFrom: opened.value, operation: "hash backup database")
        guard hashed.byteCount > 0 else { throw PhotoError(.integrityFailure, safeDiagnostic: "the backup database copy is empty") }
        try Self.writeAtomically(Data(hashed.digest.hex.utf8), named: Self.sealName, in: folder, operation: "write backup database seal")
        return (hashed.digest, hashed.byteCount)
    }

    public func checkDatabaseSeal(in folder: URL) throws -> (sha256: PhotoDomain.SHA256Digest, bytes: Int64)? {
        // A link is no staging folder to resume in and no set of this chain.
        guard try Self.isRealFolder(folder) else { return nil }
        let seal = folder.appending(path: Self.sealName, directoryHint: .notDirectory)
        guard try lstatIfPresent(seal, operation: "inspect backup seal") != nil else { return nil }
        let text = try PackageArtifactStore.readWhole(seal, operation: "read backup seal", limit: 64)
        guard let expected = try? PhotoDomain.SHA256Digest(hex: String(decoding: text, as: UTF8.self)) else { return nil }
        let database = folder.appending(path: Self.databaseName, directoryHint: .notDirectory)
        guard try lstatIfPresent(database, operation: "inspect backup database") != nil else { return nil }
        let (actual, bytes) = try Self.hashFile(database, operation: "re-hash backup database")
        return actual == expected ? (actual, bytes) : nil
    }

    // MARK: Artifacts (step 5)

    public func copyArtifacts(
        _ rows: [BackupArtifactRow], into folder: URL, livePackage: CatalogPackagePaths, previousSet: URL?,
        volume: BackupVolumeCapabilities, isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void, afterFirst: @escaping @Sendable () -> Void
    ) throws -> ArtifactCopyReport {
        let artifacts = folder.appending(path: Self.artifactsName, directoryHint: .isDirectory)
        try makeDirectory(artifacts, parentToFlush: folder)
        try removeOwnPartials(in: artifacts)
        // The previous set's files are linked from its own folders only.
        func previousShard(_ hex: String) throws -> Bool {
            guard let previousSet else { return false }
            let previousArtifacts = previousSet.appending(path: Self.artifactsName, directoryHint: .isDirectory)
            return try Self.isRealFolder(previousArtifacts)
                && Self.isRealFolder(previousArtifacts.appending(path: String(hex.prefix(2)), directoryHint: .isDirectory))
        }
        var dirtyShards = Set<String>()
        var present: Int64 = 0
        var fallbacks: Int64 = 0
        var total: Int64 = 0
        var first = true
        for (index, row) in rows.sorted().enumerated() {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "backup cancelled during the artifact copy") }
            total += row.byteLength
            let hex = row.hash.hex
            let shard = artifacts.appending(path: String(hex.prefix(2)), directoryHint: .isDirectory)
            let destination = shard.appending(path: hex, directoryHint: .notDirectory)
            if try lstatIfPresent(shard, operation: "inspect backup artifact shard") != nil { try Self.requireRealFolder(shard) }
            if try lstatIfPresent(destination, operation: "inspect backup artifact") != nil {
                // A resumed run: verification re-hashes it (step 7).
                present += 1
                progress(index + 1, rows.count)
                continue
            }
            let shardMade = try pathSyscall(shard) { path in mkdir(path, 0o755) }
            if shardMade.succeeded {
                try FileDurability.syncDirectory(artifacts, operation: "flush backup artifacts folder")
            } else if shardMade.errorNumber != EEXIST {
                throw POSIXErrorMapping.error(errno: shardMade.errorNumber, operation: "create backup artifact shard")
            }
            var linked = false
            if let previousSet, volume.hardLinks, try previousShard(hex) {
                let source = Self.artifactURL(in: previousSet, hash: row.hash)
                if let info = try lstatIfPresent(source, operation: "inspect previous set artifact"), info.isRegularFile,
                   Int64(info.st_size) == row.byteLength {
                    // Only after re-hashing the source: one corrupt inode must not spread.
                    let (digest, length) = try Self.hashFile(source, operation: "re-hash previous set artifact", isCancelled: isCancelled)
                    if digest == row.hash, length == row.byteLength {
                        let outcome = try withFileSystemPath(source) { from in
                            try withFileSystemPath(destination) { to in linker(from, to) }
                        }
                        if outcome.result == 0 {
                            linked = true
                        } else if [EXDEV, ENOTSUP, EPERM, EMLINK, EOPNOTSUPP].contains(outcome.error) {
                            fallbacks += 1
                        } else {
                            throw POSIXErrorMapping.error(errno: outcome.error, operation: "link backup artifact")
                        }
                    }
                }
            }
            if !linked {
                try copyLiveArtifact(row, from: PackageArtifactStore.promotedURL(livePackage, hash: row.hash), to: destination,
                                     volume: volume, isCancelled: isCancelled)
            }
            dirtyShards.insert(String(hex.prefix(2)))
            if first {
                first = false
                afterFirst()
            }
            progress(index + 1, rows.count)
        }
        for shard in dirtyShards.sorted() {
            try FileDurability.syncDirectory(artifacts.appending(path: shard, directoryHint: .isDirectory), operation: "flush backup artifact shard")
        }
        try FileDurability.syncDirectory(artifacts, operation: "flush backup artifacts folder")
        // Counted from the files, so a resumed run reports the same numbers: a file that shares
        // its inode with the previous set is linked; any other is a copy.
        var linkedCount: Int64 = 0
        for row in rows {
            let url = Self.artifactURL(in: folder, hash: row.hash)
            if let info = try lstatIfPresent(url, operation: "inspect backup artifact"), info.st_nlink > 1 { linkedCount += 1 }
        }
        return ArtifactCopyReport(
            count: Int64(rows.count), totalBytes: total, linked: linkedCount, copied: Int64(rows.count) - linkedCount,
            alreadyPresent: present, linkFallbacks: fallbacks
        )
    }

    /// Streams the live artifact into `<hex>.partial` (1 MiB chunks, hashed while reading),
    /// flushes it, makes it 0444 (when the volume keeps modes) and renames it into place without
    /// ever replacing an existing name.
    func copyLiveArtifact(
        _ row: BackupArtifactRow, from source: URL, to destination: URL, volume: BackupVolumeCapabilities = .apfs, isCancelled: () -> Bool
    ) throws {
        let input = try pathSyscall(source) { path in open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard input.succeeded else {
            if input.errorNumber == ENOENT {
                // The live catalog is reported, never "fixed" (brief section 2.3 step 5).
                throw PhotoError(.integrityFailure, safeDiagnostic: "a catalog artifact recorded in the database is missing")
            }
            throw POSIXErrorMapping.error(errno: input.errorNumber, operation: "open catalog artifact")
        }
        defer { close(input.value) }
        let partial = URL(fileURLWithPath: destination.path(percentEncoded: false) + ".partial")
        let output = try pathSyscall(partial) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard output.succeeded else { throw POSIXErrorMapping.error(errno: output.errorNumber, operation: "create backup artifact") }
        var finished = false
        defer {
            if !finished { _ = try? pathSyscall(partial) { path in unlink(path) } }
        }
        var hasher = SHA256()
        var copied: Int64 = 0
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        do {
            while true {
                if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "backup cancelled during an artifact copy") }
                let count = read(input.value, buffer.baseAddress, Self.chunkSize)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: "read catalog artifact")
                }
                if count == 0 { break }
                let chunk = UnsafeRawBufferPointer(rebasing: buffer[0..<count])
                hasher.update(bufferPointer: chunk)
                var offset = 0
                while offset < count {
                    let written = write(output.value, chunk.baseAddress!.advanced(by: offset), count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw POSIXErrorMapping.error(errno: errno, operation: "write backup artifact")
                    }
                    offset += written
                }
                copied += Int64(count)
            }
            guard copied == row.byteLength, StreamingSHA256.makeDigest(hasher.finalize()) == row.hash else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a catalog artifact does not match its recorded hash or length")
            }
            try FileDurability.fullSync(fileDescriptor: output.value, operation: "flush backup artifact")
            if volume.lockedFileModes {
                guard fchmod(output.value, 0o444) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "make backup artifact read-only") }
            }
        } catch {
            close(output.value)
            throw error
        }
        guard close(output.value) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "close backup artifact") }
        try Self.renameNoReplace(partial, to: destination, volume: volume, operation: "rename backup artifact")
        finished = true
    }

    /// Renames without ever replacing an existing entry: `renamex_np(RENAME_EXCL)` where the volume
    /// supports it; elsewhere the target (a name unique by construction) is checked absent
    /// immediately before a plain `rename`, and a taken name is `integrityFailure`.
    static func renameNoReplace(_ source: URL, to destination: URL, volume: BackupVolumeCapabilities, operation: String) throws {
        if volume.exclusiveRename {
            let renamed = try pathSyscall(source, destination) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
            guard renamed.succeeded else { throw POSIXErrorMapping.error(errno: renamed.errorNumber, operation: operation) }
            return
        }
        if try lstatIfPresent(destination, operation: "\(operation): check the name is free") != nil {
            throw PhotoError(.integrityFailure, safeDiagnostic: "\(operation): the name is already taken (nothing was replaced)")
        }
        let renamed = try pathSyscall(source, destination) { from, to in rename(from, to) }
        guard renamed.succeeded else { throw POSIXErrorMapping.error(errno: renamed.errorNumber, operation: operation) }
    }

    /// BK4 resume: removes this set's own `artifacts/<ab>/<hex>.partial` files.
    func removeOwnPartials(in artifacts: URL) throws {
        let manager = FileManager.default
        for shard in ((try? manager.contentsOfDirectory(atPath: artifacts.path(percentEncoded: false))) ?? []) where Self.isShardName(shard) {
            let shardURL = artifacts.appending(path: shard, directoryHint: .isDirectory)
            guard try Self.isRealFolder(shardURL) else { continue }  // refused when a file would go there
            for name in ((try? manager.contentsOfDirectory(atPath: shardURL.path(percentEncoded: false))) ?? [])
            where name.hasSuffix(".partial") && Self.isHex64(String(name.dropLast(".partial".count))) {
                let removed = try pathSyscall(shardURL.appending(path: name, directoryHint: .notDirectory)) { path in unlink(path) }
                guard removed.succeeded || removed.errorNumber == ENOENT else {
                    throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove partial backup artifact")
                }
            }
        }
    }

    // MARK: Manifest (step 6)

    public func writeManifest(_ bytes: Data, into folder: URL) throws -> PhotoDomain.SHA256Digest {
        guard bytes.count <= 1 << 20 else { throw PhotoError(.invalidInput, safeDiagnostic: "a backup manifest is larger than 1 MiB") }
        try Self.writeAtomically(bytes, named: Self.manifestName, in: folder, operation: "write backup manifest")
        return StreamingSHA256.digest(of: bytes)
    }

    // MARK: Publication (step 8) and retention (section 2.6)

    public func publish(staging folder: URL, in chain: BackupChainLocation, as name: BackupSetName, volume: BackupVolumeCapabilities) throws -> URL {
        let destination = chain.setFolder(name)
        for url in [folder, chain.stagingURL, chain.setsURL] { try Self.requireRealFolder(url) }
        try Self.renameNoReplace(folder, to: destination, volume: volume, operation: "publish backup set")
        try FileDurability.syncDirectory(chain.setsURL, operation: "flush backup sets")
        try FileDurability.syncDirectory(chain.stagingURL, operation: "flush backup staging")
        return destination
    }

    public func publishedSet(in chain: BackupChainLocation, backupID: BackupID) throws -> URL? {
        try listSets(in: chain).first { $0.name.backupID == backupID }?.url
    }

    public func cleanStaging(in chain: BackupChainLocation, backupID: BackupID) throws -> BackupCleanupReport {
        let folder = chain.stagingFolder(backupID)
        try Self.requireRealFolderIfPresent(chain.stagingURL)
        guard try lstatIfPresent(folder, operation: "inspect backup staging") != nil else { return BackupCleanupReport() }
        guard try Self.isRealFolder(folder) else { return BackupCleanupReport(leftInPlace: [folder.lastPathComponent]) }
        var report = try Self.removeSetPatterns(in: folder)
        if report.leftInPlace.isEmpty, try Self.removeEmptyFolder(folder) { report.removedFolders += 1 }
        try FileDurability.syncDirectory(chain.stagingURL, operation: "flush backup staging")
        return report
    }

    public func cleanStaleStaging(in chain: BackupChainLocation, except running: BackupID?) throws -> BackupCleanupReport {
        var total = BackupCleanupReport()
        try Self.requireRealFolderIfPresent(chain.stagingURL)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: chain.stagingURL.path(percentEncoded: false))) ?? []
        for name in names.sorted() where !Self.isSystemMetadata(name) {
            // A link (or a file) is nothing of ours to clean: reported, and the rest goes on.
            let ours = VolumeProbe.isProbeFolderName(name) || (try? BackupID(string: name)) != nil
            let url = chain.stagingURL.appending(path: name, directoryHint: .isDirectory)
            if ours, try lstatIfPresent(url, operation: "inspect backup staging") != nil, try !Self.isRealFolder(url) {
                total.leftInPlace.append(name)
                continue
            }
            if VolumeProbe.isProbeFolderName(name) {
                // A write probe interrupted by a crash: only its own fixed names are removed.
                if VolumeProbe.removeStale(chain.stagingURL.appending(path: name, directoryHint: .isDirectory)) { total.removedFolders += 1 }
                continue
            }
            guard let id = try? BackupID(string: name), name == id.description, id != running else {
                if (try? BackupID(string: name)) == nil { total.leftInPlace.append(name) }
                continue
            }
            let report = try cleanStaging(in: chain, backupID: id)
            total.removedFiles += report.removedFiles
            total.removedFolders += report.removedFolders
            total.leftInPlace += report.leftInPlace.map { name + "/" + $0 }
        }
        return total
    }

    public func retire(
        _ set: BackupSetEntry, in chain: BackupChainLocation, volume: BackupVolumeCapabilities, afterRename: @escaping @Sendable () -> Void
    ) throws -> BackupCleanupReport {
        let trash = chain.trashFolder(set.name.backupID)
        for url in [set.url, chain.trashURL] { try Self.requireRealFolder(url) }
        if try lstatIfPresent(trash, operation: "inspect backup trash") != nil {
            _ = try finishTrash(in: chain)
        }
        try Self.renameNoReplace(set.url, to: trash, volume: volume, operation: "move backup set to trash")
        try FileDurability.syncDirectory(chain.setsURL, operation: "flush backup sets")
        try FileDurability.syncDirectory(chain.trashURL, operation: "flush backup trash")
        afterRename()
        var report = try Self.removeSetPatterns(in: trash)
        if report.leftInPlace.isEmpty, try Self.removeEmptyFolder(trash) { report.removedFolders += 1 }
        try FileDurability.syncDirectory(chain.trashURL, operation: "flush backup trash")
        return report
    }

    public func finishTrash(in chain: BackupChainLocation) throws -> BackupCleanupReport {
        var total = BackupCleanupReport()
        try Self.requireRealFolderIfPresent(chain.trashURL)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: chain.trashURL.path(percentEncoded: false))) ?? []
        for name in names.sorted() where !Self.isSystemMetadata(name) {
            guard let id = try? BackupID(string: name), name == id.description else {
                total.leftInPlace.append(name)
                continue
            }
            let folder = chain.trashFolder(id)
            guard try Self.isRealFolder(folder) else {
                total.leftInPlace.append(name)
                continue
            }
            let report = try Self.removeSetPatterns(in: folder)
            total.removedFiles += report.removedFiles
            total.leftInPlace += report.leftInPlace.map { name + "/" + $0 }
            if report.leftInPlace.isEmpty, try Self.removeEmptyFolder(folder) { total.removedFolders += 1 }
        }
        if total.removedFiles > 0 || total.removedFolders > 0 {
            try FileDurability.syncDirectory(chain.trashURL, operation: "flush backup trash")
        }
        return total
    }

    // MARK: Pattern-only deletion

    /// Deletes only the set's fixed file patterns inside `folder` (never recursing elsewhere,
    /// never following a symlink, `folder` itself included); returns what it left in place.
    static func removeSetPatterns(in folder: URL) throws -> BackupCleanupReport {
        try requireRealFolder(folder)
        var report = BackupCleanupReport()
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for name in names.sorted() {
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            guard let info = try lstatIfPresent(url, operation: "inspect backup entry") else { continue }
            if isOwnedMetadata(name, owned: { fileNames.contains($0) || $0 == artifactsName }), info.isRegularFile {
                try unlinkOwned(url)
                report.removedFiles += 1
            } else if fileNames.contains(name), info.isRegularFile {
                try unlinkOwned(url)
                report.removedFiles += 1
            } else if name == artifactsName, info.isDirectory {
                let artifacts = folder.appending(path: artifactsName, directoryHint: .isDirectory)
                for shard in ((try? manager.contentsOfDirectory(atPath: artifacts.path(percentEncoded: false))) ?? []).sorted() {
                    let shardURL = artifacts.appending(path: shard, directoryHint: .isDirectory)
                    if isOwnedMetadata(shard, owned: isShardName),
                       let metadata = try lstatIfPresent(shardURL, operation: "inspect backup metadata"), metadata.isRegularFile {
                        try unlinkOwned(shardURL)
                        report.removedFiles += 1
                        continue
                    }
                    guard isShardName(shard), let shardInfo = try lstatIfPresent(shardURL, operation: "inspect backup shard"),
                          shardInfo.isDirectory
                    else {
                        report.leftInPlace.append(artifactsName + "/" + shard)
                        continue
                    }
                    var shardClean = true
                    for file in ((try? manager.contentsOfDirectory(atPath: shardURL.path(percentEncoded: false))) ?? []).sorted() {
                        let fileURL = shardURL.appending(path: file, directoryHint: .notDirectory)
                        let ownedName: (String) -> Bool = { name in
                            let base = name.hasSuffix(".partial") ? String(name.dropLast(".partial".count)) : name
                            return isHex64(base) && base.hasPrefix(shard)
                        }
                        if isOwnedMetadata(file, owned: ownedName),
                           let metadata = try lstatIfPresent(fileURL, operation: "inspect backup metadata"), metadata.isRegularFile {
                            try unlinkOwned(fileURL)
                            report.removedFiles += 1
                            continue
                        }
                        let base = file.hasSuffix(".partial") ? String(file.dropLast(".partial".count)) : file
                        guard isHex64(base), base.hasPrefix(shard),
                              let fileInfo = try lstatIfPresent(fileURL, operation: "inspect backup artifact"), fileInfo.isRegularFile
                        else {
                            report.leftInPlace.append(artifactsName + "/" + shard + "/" + file)
                            shardClean = false
                            continue
                        }
                        try unlinkOwned(fileURL)
                        report.removedFiles += 1
                    }
                    if shardClean, try removeEmptyFolder(shardURL) { report.removedFolders += 1 }
                }
                if try removeEmptyFolder(artifacts) { report.removedFolders += 1 }
            } else {
                report.leftInPlace.append(name)
            }
        }
        return report
    }

    /// `.DS_Store`, or the AppleDouble `._<name>` companion of a name this set owns.
    static func isOwnedMetadata(_ name: String, owned: (String) -> Bool) -> Bool {
        if name == ".DS_Store" { return true }
        guard name.hasPrefix(VolumeProbe.appleDoublePrefix) else { return false }
        return owned(String(name.dropFirst(VolumeProbe.appleDoublePrefix.count)))
    }

    static func unlinkOwned(_ url: URL) throws {
        let removed = try pathSyscall(url) { path in unlink(path) }
        guard removed.succeeded || removed.errorNumber == ENOENT else {
            throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove backup file")
        }
    }

    /// `rmdir` (only an empty folder can go); true when removed or already gone.
    static func removeEmptyFolder(_ url: URL) throws -> Bool {
        let removed = try pathSyscall(url) { path in rmdir(path) }
        if removed.succeeded || removed.errorNumber == ENOENT {
            // Its AppleDouble companion in the parent (exFAT/FAT), if macOS wrote one.
            let companion = url.deletingLastPathComponent()
                .appending(path: VolumeProbe.appleDoublePrefix + url.lastPathComponent, directoryHint: .notDirectory)
            if let info = try lstatIfPresent(companion, operation: "inspect folder metadata"), info.isRegularFile { try unlinkOwned(companion) }
            return true
        }
        if removed.errorNumber == ENOTEMPTY || removed.errorNumber == EEXIST { return false }
        throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove backup folder")
    }
}
