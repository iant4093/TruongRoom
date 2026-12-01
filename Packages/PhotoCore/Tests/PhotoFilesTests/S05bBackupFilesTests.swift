import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// S05b file-side tests (brief sections 2.1–2.6, 3 and 5): the destination policy, the chain
/// layout, the database seal, artifact copies and links (T10: an injected EXDEV falls back to a
/// copy and the counts say so), the independent set check, publication, retention's trash, T7
/// cleanup ownership (sentinels survive), T9 real ENOSPC on a bounded image, restore files and the
/// promoted-orphan sweep.
@Suite("S05b backup files: policy, sets, cleanup ownership, restore files, sweep", .serialized)
struct S05bBackupFilesTests {
    /// A test format: the first byte must be 0x42.
    struct TestCodec: ArtifactFormatCodec {
        var formatID: String { "test.blob" }
        var formatVersion: UInt32 { 1 }
        func validate(_ bytes: Data) throws {
            guard bytes.first == 0x42 else { throw PhotoError(.integrityFailure, safeDiagnostic: "not a test blob") }
        }
    }

    struct Live {
        let paths: CatalogPackagePaths
        let rows: [BackupArtifactRow]
    }

    /// A package with `count` promoted artifacts written through the production store.
    static func live(_ workspace: TestWorkspace, count: Int, size: Int = 3000) throws -> Live {
        let access = CatalogPackageFileAccess()
        let created = try access.createPackage(at: workspace.url("Live.trcat", directory: true))
        defer { created.lease.release() }
        let store = PackageArtifactStore(paths: created.paths)
        var rows: [BackupArtifactRow] = []
        for index in 0..<count {
            var bytes = Data([0x42])
            bytes.append(contentsOf: (0..<(size - 1)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) })
            let staged = try store.stage(bytes, commandID: CommandID(), ordinal: 0, codec: TestCodec())
            let promoted = try store.promote(staged)
            try store.discardStaging(commandID: staged.commandID)
            rows.append(BackupArtifactRow(hash: promoted.hash, byteLength: promoted.byteLength, formatID: "test.blob", formatVersion: 1))
        }
        return Live(paths: created.paths, rows: rows.sorted())
    }

    static func names(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
    }

    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    static func sealedSet(_ files: BackupSetFiles, chain: BackupChainLocation, id: BackupID = BackupID()) throws -> URL {
        let staging = try files.prepareStaging(in: chain, backupID: id)
        // A stand-in database: the file layer only hashes and flushes it.
        try Data("SQLite format 3\u{0}stand-in".utf8).write(to: staging.appending(path: "catalog.sqlite"))
        _ = try files.sealDatabase(in: staging)
        return staging
    }

    // MARK: Destination policy

    @Test("Policy: a folder inside a catalog or a backups folder, a file and a missing path are refused; the catalog's own volume warns")
    func destinationPolicy() throws {
        let workspace = try TestWorkspace("s05b-policy")
        defer { workspace.remove() }
        let files = BackupSetFiles()
        let destination = workspace.url("Backups Here", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let package = workspace.url("Live.trcat", directory: true)
        try FileManager.default.createDirectory(at: package.appending(path: "inner"), withIntermediateDirectories: true)
        #expect(try files.assess(destination: destination, catalogPackage: package).verdict == .allowedSameVolume)
        #expect(try files.assess(destination: destination, catalogPackage: nil).verdict == .allowed)
        #expect(try files.assess(destination: package.appending(path: "inner"), catalogPackage: nil).verdict == .refused(.insideCatalog))
        let backups = destination.appending(path: "TruongRoom Backups/x", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        #expect(try files.assess(destination: backups, catalogPackage: nil).verdict == .refused(.insideBackupFolder))
        let file = workspace.url("file.txt")
        try Self.write("x", to: file)
        #expect(try files.assess(destination: file, catalogPackage: nil).verdict == .refused(.notAFolder))
        #expect(try files.assess(destination: workspace.url("missing", directory: true), catalogPackage: nil).verdict == .refused(.notAFolder))
        #expect(files.freeBytes(at: destination) ?? 0 > 0)
    }

    @Test("Policy: iCloud/File Provider roots of the real home are refused as cloud-synced (path facts only, nothing written)")
    func cloudRefused() throws {
        let workspace = try TestWorkspace("s05b-policy-cloud")
        defer { workspace.remove() }
        // A fake home whose Library/CloudStorage holds the destination.
        let home = workspace.url("home", directory: true)
        let cloud = home.appending(path: "Library/CloudStorage/Dropbox/Backups", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let files = BackupSetFiles(policy: CatalogLocationPolicy(realHomeDirectory: home))
        #expect(try files.assess(destination: cloud, catalogPackage: nil).verdict == .refused(.cloudSynced))
    }

    // MARK: Chain, seal, artifacts, check, publish

    @Test("A set: chain folders, seal, artifacts copied 0444 then linked from the previous set (counts from the files), independent check, publish")
    func writeAndPublish() throws {
        let workspace = try TestWorkspace("s05b-set")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 3)
        let files = BackupSetFiles()
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let catalogID = CatalogID()
        #expect(try files.chain(in: destination, catalogID: catalogID, catalogName: "My/Cat:alog", create: false) == nil)
        let chain = try #require(try files.chain(in: destination, catalogID: catalogID, catalogName: "My/Cat:alog", create: true))
        #expect(chain.chain.lastPathComponent == "MyCatalog \(catalogID)", "no slash or colon in the chain name")
        #expect(Self.names(chain.chain) == ["sets", "staging", "trash"])

        let firstID = BackupID()
        let first = try Self.sealedSet(files, chain: chain, id: firstID)
        let seal = try #require(try files.checkDatabaseSeal(in: first))
        let reports = ProgressLog()
        let report = try files.copyArtifacts(live.rows, into: first, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                             progress: { done, total in reports.append("\(done)/\(total)") }, afterFirst: { reports.append("first") })
        #expect(report.count == 3 && report.copied == 3 && report.linked == 0 && report.totalBytes == 9000)
        #expect(Array(reports.all.prefix(2)) == ["first", "1/3"] && reports.all.last == "3/3")
        for row in live.rows {
            let info = try #require(try lstatIfPresent(BackupSetFiles.artifactURL(in: first, hash: row.hash), operation: "t"))
            #expect(info.st_mode & 0o777 == 0o444)
        }
        _ = try files.writeManifest(Data("{}".utf8), into: first)
        let check = try files.checkSetFiles(in: first, rows: live.rows, codecs: ["test.blob": TestCodec()], lockedFileModes: true, isCancelled: { false })
        #expect(check.unexpectedEntries.isEmpty && check.partials == 0 && check.decodedByCodec == 3 && check.databaseSHA256 == seal.sha256)
        let name = BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_300_000), backupID: firstID)
        let published = try files.publish(staging: first, in: chain, as: name, volume: .apfs)
        #expect(try files.publishedSet(in: chain, backupID: firstID) == published)
        #expect(Self.names(chain.stagingURL).isEmpty)

        // The next set links every unchanged file from the previous one after re-hashing it.
        let second = try Self.sealedSet(files, chain: chain)
        let linked = try files.copyArtifacts(live.rows, into: second, livePackage: live.paths, previousSet: published, volume: .apfs, isCancelled: { false },
                                             progress: { _, _ in }, afterFirst: {})
        #expect(linked.linked == 3 && linked.copied == 0 && linked.linkFallbacks == 0)
        #expect(try files.listSets(in: chain).map(\.name) == [name])
    }

    @Test("T10: an injected EXDEV from link() falls back to a full copy and the counts record copies")
    func linkFallback() throws {
        let workspace = try TestWorkspace("s05b-exdev")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 2)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let plain = BackupSetFiles()
        let chain = try #require(try plain.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let first = try Self.sealedSet(plain, chain: chain)
        _ = try plain.copyArtifacts(live.rows, into: first, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false }, progress: { _, _ in },
                                    afterFirst: {})
        let attempts = ProgressLog()
        let failing = BackupSetFiles(linker: { _, _ in
            attempts.append("link")
            return -EXDEV
        })
        let second = try Self.sealedSet(failing, chain: chain)
        let report = try failing.copyArtifacts(live.rows, into: second, livePackage: live.paths, previousSet: first, volume: .apfs, isCancelled: { false },
                                               progress: { _, _ in }, afterFirst: {})
        #expect(attempts.all.count == 2, "a link was attempted for each file")
        #expect(report.linkFallbacks == 2 && report.copied == 2 && report.linked == 0)
        let check = try failing.checkSetFiles(in: second, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false })
        #expect(check.unexpectedEntries.isEmpty)
    }

    @Test("A live artifact that is missing or does not match its row fails the copy with integrityFailure (the catalog is reported, not fixed)")
    func liveIntegrity() throws {
        let workspace = try TestWorkspace("s05b-live-integrity")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 1)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let staging = try Self.sealedSet(files, chain: chain)
        let wrong = BackupArtifactRow(hash: live.rows[0].hash, byteLength: live.rows[0].byteLength + 1, formatID: "test.blob", formatVersion: 1)
        let error = caughtPhotoError {
            _ = try files.copyArtifacts([wrong], into: staging, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                        progress: { _, _ in }, afterFirst: {})
        }
        #expect(error?.code == .integrityFailure)
        let missing = BackupArtifactRow(hash: try SHA256Digest(hex: String(repeating: "ab", count: 32)), byteLength: 5, formatID: "test.blob",
                                        formatVersion: 1)
        #expect(caughtPhotoError {
            _ = try files.copyArtifacts([missing], into: staging, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                        progress: { _, _ in }, afterFirst: {})
        }?.code == .integrityFailure)
        // The live file is untouched (still read-only, same bytes).
        let livePath = PackageArtifactStore.promotedURL(live.paths, hash: live.rows[0].hash)
        let mode = try lstatIfPresent(livePath, operation: "t")?.st_mode ?? 0
        #expect(mode & 0o777 == 0o444)
    }

    @Test("The independent check rejects an extra file, a .partial, a wrong mode, a wrong seal and a failed decode")
    func checkRejects() throws {
        let workspace = try TestWorkspace("s05b-check")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 2)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let set = try Self.sealedSet(files, chain: chain)
        _ = try files.copyArtifacts(live.rows, into: set, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false }, progress: { _, _ in },
                                    afterFirst: {})
        _ = try files.writeManifest(Data("{}".utf8), into: set)
        try Self.write("x", to: set.appending(path: "notes.txt"))
        #expect(try files.checkSetFiles(in: set, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false }).unexpectedEntries == ["notes.txt"])
        try FileManager.default.removeItem(at: set.appending(path: "notes.txt"))
        let partial = URL(fileURLWithPath: BackupSetFiles.artifactURL(in: set, hash: live.rows[0].hash).path(percentEncoded: false) + ".partial")
        try Self.write("p", to: partial)
        #expect(try files.checkSetFiles(in: set, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false }).partials == 1)
        try FileManager.default.removeItem(at: partial)
        let artifact = BackupSetFiles.artifactURL(in: set, hash: live.rows[1].hash)
        chmod(artifact.path(percentEncoded: false), 0o644)
        #expect(caughtPhotoError { _ = try files.checkSetFiles(in: set, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false }) }?.code == .integrityFailure)
        chmod(artifact.path(percentEncoded: false), 0o444)
        struct Rejecting: ArtifactFormatCodec {
            var formatID: String { "test.blob" }
            var formatVersion: UInt32 { 1 }
            func validate(_ bytes: Data) throws { throw PhotoError(.integrityFailure, safeDiagnostic: "no") }
        }
        #expect(caughtPhotoError {
            _ = try files.checkSetFiles(in: set, rows: live.rows, codecs: ["test.blob": Rejecting()], lockedFileModes: true, isCancelled: { false })
        }?.code == .integrityFailure)
        try Data("0000".utf8).write(to: set.appending(path: "catalog.sqlite.sha256"))
        #expect(caughtPhotoError { _ = try files.checkSetFiles(in: set, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false }) }?.code == .integrityFailure)
        #expect(try files.checkDatabaseSeal(in: set) == nil, "a seal that does not match means the snapshot is not complete")
    }

    // MARK: T7 cleanup ownership

    @Test("T7: cleanup removes only this run's pattern files; sentinels (other chain, foreign files, other sets, unknown entries) survive")
    func cleanupOwnership() throws {
        let workspace = try TestWorkspace("s05b-t7")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 2)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "Mine", create: true))
        let other = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "Other", create: true))
        // Sentinels.
        let foreign = destination.appending(path: "TruongRoom Backups/readme.txt")
        try Self.write("user file", to: foreign)
        let otherStaging = try Self.sealedSet(files, chain: other)
        let olderID = BackupID()
        let olderStaging = try Self.sealedSet(files, chain: chain, id: olderID)
        _ = try files.copyArtifacts(live.rows, into: olderStaging, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                    progress: { _, _ in }, afterFirst: {})
        let older = try files.publish(staging: olderStaging, in: chain,
                                      as: BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_000_000), backupID: olderID), volume: .apfs)
        let strayInChain = chain.stagingURL.appending(path: "not-a-uuid")
        try Self.write("stray", to: strayInChain)

        let runID = BackupID()
        let run = try Self.sealedSet(files, chain: chain, id: runID)
        _ = try files.copyArtifacts(live.rows, into: run, livePackage: live.paths, previousSet: older, volume: .apfs, isCancelled: { false }, progress: { _, _ in },
                                    afterFirst: {})
        try Self.write("p", to: URL(fileURLWithPath: BackupSetFiles.artifactURL(in: run, hash: live.rows[0].hash).path(percentEncoded: false) + ".partial"))
        try Self.write("t", to: run.appending(path: "backup-manifest.json.tmp"))
        let unknown = run.appending(path: "user-notes.txt")
        try Self.write("keep me", to: unknown)

        let report = try files.cleanStaging(in: chain, backupID: runID)
        #expect(report.leftInPlace == ["user-notes.txt"], "an unknown entry inside the run's folder is left and reported")
        #expect(report.removedFiles >= 5)
        #expect(FileManager.default.fileExists(atPath: unknown.path(percentEncoded: false)))
        #expect(Self.names(run) == ["user-notes.txt"], "everything else of the run is gone")
        for sentinel in [foreign, strayInChain, otherStaging.appending(path: "catalog.sqlite"), older.appending(path: "catalog.sqlite")] {
            #expect(FileManager.default.fileExists(atPath: sentinel.path(percentEncoded: false)), "\(sentinel.lastPathComponent) survives")
        }
        // The older set's linked files kept their bytes (hard links: only names were removed).
        for row in live.rows {
            let path = BackupSetFiles.artifactURL(in: older, hash: row.hash)
            #expect(FileManager.default.fileExists(atPath: path.path(percentEncoded: false)))
        }
        // Stale staging of this chain: only UUID-named folders, pattern-only; the stray file stays.
        try FileManager.default.removeItem(at: unknown)
        let staleID = BackupID()
        _ = try Self.sealedSet(files, chain: chain, id: staleID)
        let stale = try files.cleanStaleStaging(in: chain, except: nil)
        #expect(stale.leftInPlace.contains("not-a-uuid"))
        #expect(!FileManager.default.fileExists(atPath: chain.stagingFolder(staleID).path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: otherStaging.path(percentEncoded: false)), "another chain's staging is never touched")
    }

    @Test("Retention's retire: rename into trash, then pattern-only deletion; finishTrash completes an interrupted one (BK9)")
    func retireAndTrash() throws {
        let workspace = try TestWorkspace("s05b-trash")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 1)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let id = BackupID()
        let staging = try Self.sealedSet(files, chain: chain, id: id)
        _ = try files.copyArtifacts(live.rows, into: staging, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false }, progress: { _, _ in },
                                    afterFirst: {})
        let name = BackupSetName(createdAt: Date(), backupID: id)
        let set = try files.publish(staging: staging, in: chain, as: name, volume: .apfs)
        let renamed = ProgressLog()
        let report = try files.retire(BackupSetEntry(name: name, url: set), in: chain, volume: .apfs, afterRename: { renamed.append("bk9") })
        #expect(renamed.all == ["bk9"] && report.leftInPlace.isEmpty)
        #expect(Self.names(chain.setsURL).isEmpty && Self.names(chain.trashURL).isEmpty)
        // An interrupted retire: files left in trash/<id> are finished; a foreign entry stays.
        let id2 = BackupID()
        let trash2 = chain.trashFolder(id2)
        try Self.write("db", to: trash2.appending(path: "catalog.sqlite"))
        try Self.write("x", to: chain.trashURL.appending(path: "foreign.txt"))
        let finished = try files.finishTrash(in: chain)
        #expect(!FileManager.default.fileExists(atPath: trash2.path(percentEncoded: false)))
        #expect(finished.leftInPlace == ["foreign.txt"])
    }

    @Test("Discovery: a destination, a chain and one set folder each list the set; foreign folders are ignored")
    func discovery() throws {
        let workspace = try TestWorkspace("s05b-discover")
        defer { workspace.remove() }
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let id = BackupID()
        let staging = try Self.sealedSet(files, chain: chain, id: id)
        _ = try files.writeManifest(Data("{}".utf8), into: staging)
        let name = BackupSetName(createdAt: Date(), backupID: id)
        let set = try files.publish(staging: staging, in: chain, as: name, volume: .apfs)
        try FileManager.default.createDirectory(at: chain.setsURL.appending(path: "Holiday photos"), withIntermediateDirectories: true)
        for folder in [destination, destination.appending(path: "TruongRoom Backups"), chain.chain, set] {
            #expect(try files.discoverSets(under: folder).map(\.name) == [name], "\(folder.lastPathComponent)")
        }
    }

    // MARK: T9 real ENOSPC

    @Test("T9: a full destination volume fails the artifact copy with diskFull (errno ENOSPC); only the run's own files are removed by cleanup")
    func destinationFull() throws {
        let workspace = try TestWorkspace("s05b-t9")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 4, size: 2 << 20)
        let volume = try DisposableVolume(workspace: workspace, fileSystem: "APFS", megabytes: 20)
        defer { volume.detach() }
        let files = BackupSetFiles()
        #expect(try files.assess(destination: volume.mountPoint, catalogPackage: live.paths.packageURL).verdict == .allowed,
                "an external disk (image) is an allowed backup destination")
        let chain = try #require(try files.chain(in: volume.mountPoint, catalogID: CatalogID(), catalogName: "C", create: true))
        let id = BackupID()
        let staging = try Self.sealedSet(files, chain: chain, id: id)
        let fill = try volume.fill()
        #expect(fill == ENOSPC)
        let error = caughtPhotoError {
            _ = try files.copyArtifacts(live.rows, into: staging, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                        progress: { _, _ in }, afterFirst: {})
        }
        #expect(error?.code == .diskFull, "\(String(describing: error))")
        try FileManager.default.removeItem(at: volume.mountPoint.appending(path: "filler.bin"))
        let report = try files.cleanStaging(in: chain, backupID: id)
        #expect(report.leftInPlace.isEmpty)
        #expect(Self.names(chain.stagingURL).isEmpty)
    }

    // MARK: Restore files

    @Test("Restore files: marker, artifacts through the production store, a re-hashed database copy, install; an incomplete package is recognized and removed")
    func restoreFiles() throws {
        let workspace = try TestWorkspace("s05b-restore-files")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 2)
        let destination = workspace.url("dest", directory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let files = BackupSetFiles()
        let chain = try #require(try files.chain(in: destination, catalogID: CatalogID(), catalogName: "C", create: true))
        let set = try Self.sealedSet(files, chain: chain)
        _ = try files.copyArtifacts(live.rows, into: set, livePackage: live.paths, previousSet: nil, volume: .apfs, isCancelled: { false }, progress: { _, _ in },
                                    afterFirst: {})
        let seal = try #require(try files.checkDatabaseSeal(in: set))

        let access = CatalogPackageFileAccess()
        let restore = PackageRestoreFiles()
        let created = try access.createPackage(at: workspace.url("Restored.trcat", directory: true))
        let restoreID = RestoreID()
        try restore.markRestoreInProgress(created.paths, restoreID: restoreID)
        #expect(try restore.incompleteRestore(at: created.paths.packageURL) == restoreID)
        let copied = try restore.restoreArtifacts(live.rows, from: set, into: created.paths, restoreID: restoreID,
                                                  codecs: ["test.blob": TestCodec()], isCancelled: { false }, progress: { _, _ in })
        #expect(copied.count == 2)
        let unknown = BackupArtifactRow(hash: live.rows[0].hash, byteLength: live.rows[0].byteLength, formatID: "other.format", formatVersion: 1)
        #expect(caughtPhotoError {
            _ = try restore.restoreArtifacts([unknown], from: set, into: created.paths, restoreID: restoreID, codecs: ["test.blob": TestCodec()],
                                             isCancelled: { false }, progress: { _, _ in })
        }?.code == .unsupportedFormat)
        #expect(caughtPhotoError {
            _ = try restore.copyDatabase(from: set, into: created.paths, restoreID: restoreID, expected: try SHA256Digest(hex: String(repeating: "0", count: 64)))
        }?.code == .integrityFailure, "a copy that does not re-hash to the manifest is refused (and removed)")
        let partial = try restore.copyDatabase(from: set, into: created.paths, restoreID: restoreID, expected: seal.sha256)

        // Interrupted here (no catalog.sqlite yet): only this restore's own state is removed.
        try Self.write("keep", to: created.paths.artifactsURL.appending(path: "zz/user.txt"))
        let report = try restore.discardIncompleteRestore(created.paths, restoreID: restoreID)
        #expect(report.leftInPlace == ["artifacts/zz"], "an unexpected shard is reported, never deleted")
        #expect(!FileManager.default.fileExists(atPath: partial.path(percentEncoded: false)))
        for row in live.rows {
            #expect(!FileManager.default.fileExists(atPath: PackageArtifactStore.promotedURL(created.paths, hash: row.hash).path(percentEncoded: false)))
        }
        #expect(FileManager.default.fileExists(atPath: set.appending(path: "catalog.sqlite").path(percentEncoded: false)), "the set is untouched")
        created.lease.release()

        // A complete restore installs the database exclusively and removes its marker.
        let second = try access.createPackage(at: workspace.url("Restored2.trcat", directory: true))
        defer { second.lease.release() }
        let id2 = RestoreID()
        try restore.markRestoreInProgress(second.paths, restoreID: id2)
        let partial2 = try restore.copyDatabase(from: set, into: second.paths, restoreID: id2, expected: seal.sha256)
        try restore.installDatabase(partial2, into: second.paths)
        try restore.finishRestore(second.paths, restoreID: id2)
        #expect(try restore.incompleteRestore(at: second.paths.packageURL) == nil)
        #expect(Self.names(second.paths.stagingURL).isEmpty)
        #expect(caughtPhotoError { try restore.installDatabase(partial2, into: second.paths) } != nil, "never replaces a database")
    }

    // MARK: Sweep

    @Test("Sweep files: inventory reports unexpected entries; removing a promoted file flushes and drops an empty shard")
    func sweepFiles() throws {
        let workspace = try TestWorkspace("s05b-sweep")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 2)
        try Self.write("x", to: live.paths.artifactsURL.appending(path: "zz/odd.txt"))
        let sweep = PackageArtifactSweep()
        let inventory = try sweep.promotedFiles(in: live.paths)
        #expect(Set(inventory.files.map(\.hash)) == Set(live.rows.map(\.hash)))
        #expect(inventory.unexpected == 1)
        #expect(inventory.files.allSatisfy { Date().timeIntervalSince($0.modified) < 3600 })
        let target = live.rows[0].hash
        #expect(try sweep.removePromoted(target, in: live.paths, notModifiedSince: Date().addingTimeInterval(60)))
        #expect(!FileManager.default.fileExists(atPath: PackageArtifactStore.promotedURL(live.paths, hash: target).path(percentEncoded: false)))
        #expect(try sweep.removePromoted(target, in: live.paths, notModifiedSince: Date().addingTimeInterval(60)) == false)  // already gone: no error
        #expect(try sweep.promotedFiles(in: live.paths).files.map(\.hash) == [live.rows[1].hash])
    }

    @Test("A deduplicated promotion refreshes the existing file's modification time (the GC grace protects a re-referenced file)")
    func dedupeRefreshesGrace() throws {
        let workspace = try TestWorkspace("s05b-dedupe")
        defer { workspace.remove() }
        let live = try Self.live(workspace, count: 1)
        let path = PackageArtifactStore.promotedURL(live.paths, hash: live.rows[0].hash).path(percentEncoded: false)
        var old = [timeval(tv_sec: 1_700_000_000, tv_usec: 0), timeval(tv_sec: 1_700_000_000, tv_usec: 0)]
        #expect(utimes(path, &old) == 0)
        let store = PackageArtifactStore(paths: live.paths)
        var bytes = Data([0x42])
        bytes.append(contentsOf: (0..<2999).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let staged = try store.stage(bytes, commandID: CommandID(), ordinal: 0, codec: TestCodec())
        #expect(try store.promote(staged).outcome == .deduplicated)
        let modified = try #require(try lstatIfPresent(URL(fileURLWithPath: path), operation: "t")).st_mtimespec.tv_sec
        #expect(Date().timeIntervalSince1970 - Double(modified) < 600)
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) { lock.lock(); entries.append(entry); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
}
