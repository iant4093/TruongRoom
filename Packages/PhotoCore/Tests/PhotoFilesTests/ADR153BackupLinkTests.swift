import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// Backups in a normal launch: a symlink where a backup folder should be is never followed. Before this fix
/// cleaning removed another set's files behind a linked `staging/<id>` or `trash/<id>` (ADR-153 follow-up
/// review, F2). Everything is in a temporary folder; the canary is a whole published set elsewhere.
@Suite("Backups follow no symlink", .serialized)
struct ADR153BackupLinkTests {
    private typealias Base = S05bBackupFilesTests

    private struct Fixture {
        let workspace: TestWorkspace
        let live: Base.Live
        let files = BackupSetFiles()
        let destination: URL
        let catalogID = CatalogID()
        let chain: BackupChainLocation
        /// A complete set in another folder, as it would be in another backup.
        let canary: URL
        let canaryBefore: [String]

        init(_ name: String) throws {
            workspace = try TestWorkspace(name)
            live = try Base.live(workspace, count: 2)
            destination = workspace.url("dest", directory: true)
            let elsewhere = workspace.url("elsewhere", directory: true)
            for folder in [destination, elsewhere] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            chain = try #require(try files.chain(in: destination, catalogID: catalogID, catalogName: "C", create: true))
            let other = try #require(try files.chain(in: elsewhere, catalogID: CatalogID(), catalogName: "Other", create: true))
            canary = try Self.backUp(files, live, into: other)
            canaryBefore = Self.tree(canary)
        }

        /// One backup run's file steps, in the runner's order; the published set.
        static func backUp(_ files: BackupSetFiles, _ live: Base.Live, into chain: BackupChainLocation, previous: URL? = nil) throws -> URL {
            let id = BackupID()
            let staging = try Base.sealedSet(files, chain: chain, id: id)
            _ = try files.copyArtifacts(live.rows, into: staging, livePackage: live.paths, previousSet: previous, volume: .apfs,
                                        isCancelled: { false }, progress: { _, _ in }, afterFirst: {})
            _ = try files.writeManifest(Data("{}".utf8), into: staging)
            let check = try files.checkSetFiles(in: staging, rows: live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false })
            #expect(check.unexpectedEntries.isEmpty && check.partials == 0)
            return try files.publish(staging: staging, in: chain, as: BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_300_000), backupID: id),
                                     volume: .apfs)
        }

        /// Every entry with its kind, mode, size, inode and link count.
        static func tree(_ folder: URL) -> [String] {
            let base = folder.path(percentEncoded: false)
            return ((try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []).sorted().map { path in
                var info = stat()
                return lstat(base + "/" + path, &info) == 0 ? "\(path) \(info.st_mode) \(info.st_size) \(info.st_ino) \(info.st_nlink)" : path + " gone"
            }
        }

        func canaryIntact() -> Bool { !canaryBefore.isEmpty && Self.tree(canary) == canaryBefore }

        func link(_ url: URL, to target: URL) throws {
            let made = symlink(target.path(percentEncoded: false), url.path(percentEncoded: false).trimmingSuffix("/"))
            #expect(made == 0, "planted link: \(errno)")
        }

        func isLink(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path(percentEncoded: false).trimmingSuffix("/"), &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
        }

        /// The runner's next backup: tidies, then a whole set; what it reports as left in place.
        func nextBackup() throws -> [String] {
            let trash = try files.finishTrash(in: chain)
            let stale = try files.cleanStaleStaging(in: chain, except: nil)
            let set = try Self.backUp(files, live, into: chain)
            #expect(try files.listSets(in: chain).map(\.url).contains(set))
            return trash.leftInPlace + stale.leftInPlace
        }

        func replace(_ folder: URL, byLinkTo target: URL) throws {
            try FileManager.default.removeItem(at: folder)
            try link(folder, to: target)
        }
    }

    @Test("A linked trash/<id>: nothing behind it is removed, it is reported, and the next backup works")
    func linkedTrashEntry() throws {
        let f = try Fixture("link-trash")
        defer { f.workspace.remove() }
        let id = BackupID()
        try f.link(f.chain.trashFolder(id), to: f.canary)
        for _ in 1...2 {
            let report = try? f.files.finishTrash(in: f.chain)
            let canarySurvived = f.canaryIntact()
            #expect(canarySurvived, "the canary set is untouched, whatever was reported")
            #expect(report?.leftInPlace == [id.description] && report?.removedFiles == 0 && report?.removedFolders == 0)
        }
        #expect(try f.nextBackup() == [id.description])
        #expect(f.canaryIntact() && f.isLink(f.chain.trashFolder(id)))
    }

    @Test("A linked staging/<id>: nothing behind it is removed or resumed, it is reported, and the next backup works")
    func linkedStagingEntry() throws {
        let f = try Fixture("link-staging")
        defer { f.workspace.remove() }
        let id = BackupID()
        let staging = f.chain.stagingFolder(id)
        try f.link(staging, to: f.canary)
        // A `running` row of that ID would resume here, write through the link and publish the link.
        #expect(try f.files.checkDatabaseSeal(in: staging) == nil, "not a run to resume")
        let own = try? f.files.cleanStaging(in: f.chain, backupID: id)
        let canarySurvived = f.canaryIntact()
        #expect(canarySurvived, "the canary set is untouched, whatever was reported")
        #expect(own?.leftInPlace == [id.description] && own?.removedFiles == 0 && own?.removedFolders == 0)
        let stale = try? f.files.cleanStaleStaging(in: f.chain, except: nil)
        #expect(stale?.leftInPlace == [id.description] && stale?.removedFiles == 0)
        let name = BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_300_001), backupID: id)
        #expect(caughtPhotoError { _ = try f.files.publish(staging: staging, in: f.chain, as: name, volume: .apfs) }?.code == .integrityFailure)
        #expect(f.isLink(staging) && f.canaryIntact())
        #expect(try f.nextBackup() == [id.description])
        #expect(f.canaryIntact() && f.isLink(staging))
    }

    @Test("A linked write-probe folder: its fixed names behind the link stay; it is reported, and the next backup works")
    func linkedProbe() throws {
        let f = try Fixture("link-probe")
        defer { f.workspace.remove() }
        let outside = f.workspace.url("outside", directory: true)
        for name in ["a", "b", "c", "d"] { try Base.write("keep", to: outside.appending(path: name)) }
        let name = VolumeProbe.folderPrefix + UUID().uuidString.lowercased()
        try f.link(f.chain.stagingURL.appending(path: name, directoryHint: .isDirectory), to: outside)
        #expect(try f.files.cleanStaleStaging(in: f.chain, except: nil).leftInPlace == [name])
        #expect(Base.names(outside) == ["a", "b", "c", "d"])
        #expect(try f.nextBackup() == [name])
        #expect(Base.names(outside) == ["a", "b", "c", "d"])
    }

    @Test("A linked sets, staging or trash folder is refused by every operation, also without create; nothing behind it changes")
    func linkedChainFolders() throws {
        let f = try Fixture("link-chain")
        defer { f.workspace.remove() }
        let other = BackupChainLocation(destination: f.workspace.url("elsewhere", directory: true),
                                        chain: f.canary.deletingLastPathComponent().deletingLastPathComponent())
        let id = try #require(BackupSetName(parsing: f.canary.lastPathComponent)).backupID
        // The other chain's own staging and trash hold a set of that ID, too.
        for folder in [other.stagingFolder(id), other.trashFolder(id)] { try FileManager.default.copyItem(at: f.canary, to: folder) }
        let before = Fixture.tree(other.chain)
        for folder in [f.chain.setsURL, f.chain.stagingURL, f.chain.trashURL] { try f.replace(folder, byLinkTo: other.chain.appending(path: folder.lastPathComponent)) }
        #expect(throws: PhotoError.self) { _ = try f.files.listSets(in: f.chain) }
        #expect(throws: PhotoError.self) { _ = try f.files.publishedSet(in: f.chain, backupID: id) }
        #expect(throws: PhotoError.self) { _ = try f.files.cleanStaging(in: f.chain, backupID: id) }
        #expect(throws: PhotoError.self) { _ = try f.files.cleanStaleStaging(in: f.chain, except: nil) }
        #expect(throws: PhotoError.self) { _ = try f.files.finishTrash(in: f.chain) }
        #expect(throws: PhotoError.self) { _ = try f.files.chain(in: f.destination, catalogID: f.catalogID, catalogName: "C", create: true) }
        #expect(throws: PhotoError.self) { _ = try f.files.chain(in: f.destination, catalogID: f.catalogID, catalogName: "C", create: false) }
        #expect(throws: PhotoError.self) { _ = try f.files.prepareStaging(in: f.chain, backupID: BackupID()) }
        let name = BackupSetName(createdAt: Date(timeIntervalSince1970: 1_759_300_002), backupID: id)
        #expect(throws: PhotoError.self) { _ = try f.files.publish(staging: f.chain.stagingFolder(id), in: f.chain, as: name, volume: .apfs) }
        #expect(Fixture.tree(other.chain) == before && f.canaryIntact())
        // The links gone, a backup works again.
        for folder in [f.chain.setsURL, f.chain.stagingURL, f.chain.trashURL] { #expect(unlink(folder.path(percentEncoded: false).trimmingSuffix("/")) == 0) }
        _ = try f.files.chain(in: f.destination, catalogID: f.catalogID, catalogName: "C", create: true)
        #expect(try f.nextBackup() == [])
    }

    @Test("A linked “TruongRoom Backups” or chain folder is refused, never listed, followed or written below")
    func linkedChain() throws {
        let f = try Fixture("link-root")
        defer { f.workspace.remove() }
        let elsewhere = f.workspace.url("elsewhere", directory: true)
        // Another place whose backups hold a chain of this very catalog.
        let chain = try #require(try f.files.chain(in: elsewhere, catalogID: f.catalogID, catalogName: "C", create: true))
        _ = try Fixture.backUp(f.files, f.live, into: chain)
        let before = Fixture.tree(elsewhere)
        let second = f.workspace.url("second", directory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try f.link(second.appending(path: BackupChainLocation.backupsFolderName), to: elsewhere.appending(path: BackupChainLocation.backupsFolderName))
        for create in [false, true] {
            #expect(caughtPhotoError { _ = try f.files.chain(in: second, catalogID: f.catalogID, catalogName: "C", create: create) }?.code == .integrityFailure)
            #expect(caughtPhotoError { _ = try f.files.chain(in: second, catalogID: CatalogID(), catalogName: "New", create: create) }?.code == .integrityFailure)
        }
        #expect(caughtPhotoError { _ = try f.files.discoverSets(under: second) }?.code == .integrityFailure, "said, not \"no sets\"")
        // A linked chain below a real backups folder: refused while it is the only one, whatever the catalog is called now.
        let third = f.workspace.url("third", directory: true)
        let root = third.appending(path: BackupChainLocation.backupsFolderName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try f.link(root.appending(path: "A C \(f.catalogID)"), to: chain.chain)
        for name in ["A C", "Renamed"] {
            for create in [false, true] {
                #expect(caughtPhotoError { _ = try f.files.chain(in: third, catalogID: f.catalogID, catalogName: name, create: create) }?.code == .integrityFailure)
            }
        }
        #expect(caughtPhotoError { _ = try f.files.discoverSets(under: third) }?.code == .integrityFailure)
        #expect(Base.names(root) == ["A C \(f.catalogID)"], "nothing was made beside it")
        // Beside a real chain the link is passed over.
        let real = root.appending(path: "B C \(f.catalogID)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        #expect(try f.files.chain(in: third, catalogID: f.catalogID, catalogName: "C", create: true)?.chain.lastPathComponent == real.lastPathComponent)
        // A link to a set beside real sets is no set.
        try f.link(real.appending(path: "sets").appending(path: f.canary.lastPathComponent), to: f.canary)
        #expect(try f.files.listSets(in: BackupChainLocation(destination: third, chain: real)).isEmpty)
        #expect(try f.files.discoverSets(under: third).isEmpty)
        #expect(Fixture.tree(elsewhere) == before && f.canaryIntact())
        // The controls: real folders are found.
        #expect(try f.files.discoverSets(under: elsewhere).count == 2)
        #expect(try f.files.discoverSets(under: chain.chain).count == 1)
        #expect(try f.files.discoverSets(under: f.canary).map(\.url) == [f.canary])
    }

    @Test("copyArtifacts: a linked shard in staging or in the previous set is not written to, cleaned or linked from")
    func linkedShardsWhenCopying() throws {
        let f = try Fixture("link-copy")
        defer { f.workspace.remove() }
        let hex = f.live.rows[0].hash.hex
        let outside = f.workspace.url("outside", directory: true)
        try Base.write("keep", to: outside.appending(path: hex + ".partial"))
        for linkAll in [false, true] {
            let staging = try Base.sealedSet(f.files, chain: f.chain)
            let artifacts = staging.appending(path: BackupSetFiles.artifactsName, directoryHint: .isDirectory)
            if linkAll {
                try f.link(artifacts, to: outside)
            } else {
                try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
                try f.link(artifacts.appending(path: String(hex.prefix(2))), to: outside)
            }
            let error = caughtPhotoError {
                _ = try f.files.copyArtifacts(f.live.rows, into: staging, livePackage: f.live.paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                              progress: { _, _ in }, afterFirst: {})
            }
            #expect(error?.code == .integrityFailure, "\(String(describing: error))")
            #expect(Base.names(outside) == [hex + ".partial"], "\(linkAll)")
            let id = try BackupID(string: staging.lastPathComponent)
            #expect(try !f.files.cleanStaging(in: f.chain, backupID: id).leftInPlace.isEmpty, "reported")
            #expect(Base.names(outside) == [hex + ".partial"])
        }
        #expect(try f.nextBackup().count == 2, "the next backup works and reports both")

        // The previous set: a linked shard, a linked artifacts folder. Copied from the catalog, not linked from there.
        for linkAll in [false, true] {
            let previous = try Fixture.backUp(f.files, f.live, into: f.chain)
            let artifacts = previous.appending(path: BackupSetFiles.artifactsName, directoryHint: .isDirectory)
            let target = f.canary.appending(path: BackupSetFiles.artifactsName, directoryHint: .isDirectory)
            let shard = String(hex.prefix(2))
            try linkAll ? f.replace(artifacts, byLinkTo: target)
                : f.replace(artifacts.appending(path: shard, directoryHint: .isDirectory), byLinkTo: target.appending(path: shard, directoryHint: .isDirectory))
            let set = try Fixture.backUp(f.files, f.live, into: f.chain, previous: previous)
            var info = stat()
            let copied = BackupSetFiles.artifactURL(in: set, hash: f.live.rows[0].hash).path(percentEncoded: false)
            #expect(lstat(copied, &info) == 0 && info.st_nlink == 1, "not a link to what is behind the symlink")
            #expect(f.canaryIntact())
        }
    }

    @Test("checkSetFiles: a set whose artifacts or shard is a link is not verified")
    func linkedPartsWhenChecking() throws {
        let f = try Fixture("link-check")
        defer { f.workspace.remove() }
        func check(_ set: URL) throws -> BackupSetFileCheck {
            try f.files.checkSetFiles(in: set, rows: f.live.rows, codecs: [:], lockedFileModes: true, isCancelled: { false })
        }
        let shard = String(f.live.rows[0].hash.hex.prefix(2))
        for linkAll in [false, true] {
            let set = try Fixture.backUp(f.files, f.live, into: f.chain)
            _ = try check(set)
            let artifacts = set.appending(path: BackupSetFiles.artifactsName, directoryHint: .isDirectory)
            let target = f.canary.appending(path: BackupSetFiles.artifactsName, directoryHint: .isDirectory)
            try linkAll ? f.replace(artifacts, byLinkTo: target)
                : f.replace(artifacts.appending(path: shard, directoryHint: .isDirectory), byLinkTo: target.appending(path: shard, directoryHint: .isDirectory))
            #expect(caughtPhotoError { _ = try check(set) }?.code == .integrityFailure)
            // Retired, the link itself is left and reported, what it leads to is not touched.
            let entry = BackupSetEntry(name: try #require(BackupSetName(parsing: set.lastPathComponent)), url: set)
            #expect(try !f.files.retire(entry, in: f.chain, volume: .apfs, afterRename: {}).leftInPlace.isEmpty)
            #expect(f.canaryIntact())
        }
        // A folder that is gone (a disk pulled out) is not a corrupt one.
        try FileManager.default.removeItem(at: f.chain.stagingURL)
        #expect(caughtPhotoError { _ = try f.files.prepareStaging(in: f.chain, backupID: BackupID()) }?.code == .sourceUnavailable)
    }

    @Test("retire: a linked trash/<id> of the same ID is not emptied; the set stays")
    func linkedTrashOfTheSetBeingRetired() throws {
        let f = try Fixture("link-retire")
        defer { f.workspace.remove() }
        let set = try Fixture.backUp(f.files, f.live, into: f.chain)
        let name = try #require(BackupSetName(parsing: set.lastPathComponent))
        try f.link(f.chain.trashFolder(name.backupID), to: f.canary)
        #expect(throws: PhotoError.self) { _ = try f.files.retire(BackupSetEntry(name: name, url: set), in: f.chain, volume: .apfs, afterRename: {}) }
        #expect(f.canaryIntact())
        #expect(try f.files.listSets(in: f.chain).map(\.url) == [set])
        #expect(try f.nextBackup() == [name.backupID.description])
    }

    @Test("An incomplete restore: a linked staging or artifacts folder is left and reported, nothing behind it is removed")
    func linkedRestoreFolders() throws {
        let f = try Fixture("link-restore")
        defer { f.workspace.remove() }
        let created = try CatalogPackageFileAccess().createPackage(at: f.workspace.url("Restored.trcat", directory: true))
        defer { created.lease.release() }
        let outside = f.workspace.url("outside", directory: true)
        try Base.write("keep", to: outside.appending(path: PackageRestoreFiles.markerName))
        let id = RestoreID()
        try f.link(PackageRestoreFiles.stagingFolder(created.paths, id), to: outside)
        try f.replace(created.paths.artifactsURL, byLinkTo: f.canary.appending(path: BackupSetFiles.artifactsName, directoryHint: .isDirectory))
        let report = try PackageRestoreFiles().discardIncompleteRestore(created.paths, restoreID: id)
        #expect(report.leftInPlace == ["staging/\(id)", "artifacts"] && report.removedFiles == 0 && report.removedFolders == 0)
        #expect(Base.names(outside) == [PackageRestoreFiles.markerName] && f.canaryIntact())
        // The package's whole staging folder is the link.
        let package = f.workspace.url("outside-package", directory: true)
        let inner = package.appending(path: id.description, directoryHint: .isDirectory)
        try Base.write("keep", to: inner.appending(path: PackageRestoreFiles.markerName))
        try f.replace(created.paths.stagingURL, byLinkTo: package)
        let again = try PackageRestoreFiles().discardIncompleteRestore(created.paths, restoreID: id)
        #expect(again.leftInPlace == ["staging/\(id)", "artifacts"])
        #expect(Base.names(inner) == [PackageRestoreFiles.markerName])
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}
