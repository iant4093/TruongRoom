import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// S23a: source checks and staging of a Lightroom catalog (S23 brief section 2; A2, A14).
/// The "catalogs" here are byte files with the SQLite header: staging never interprets a
/// catalog, it refuses, copies and hashes. Everything stays in a TestWork folder.
@Suite("S23a Lightroom staging", .serialized)
struct S23aLightroomStagingTests {
    let staging = LightroomStaging()

    /// A catalog-shaped file: the SQLite header and `size` pseudo-random bytes.
    @discardableResult
    static func writeCatalog(_ url: URL, size: Int = 300_000, seed: UInt8 = 7) throws -> Data {
        var bytes = Data("SQLite format 3".utf8) + Data([0])
        bytes.append(contentsOf: (0..<(size - 16)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        return bytes
    }

    struct Fixture {
        let workspace: TestWorkspace
        let catalog: URL
        let stagingRoot: URL
        let bytes: Data

        init(_ name: String) throws {
            workspace = try TestWorkspace("s23a-staging-\(name)")
            catalog = workspace.url("source/Synthetic Catalog.lrcat")
            stagingRoot = workspace.url("staging", directory: true)
            bytes = try S23aLightroomStagingTests.writeCatalog(catalog)
        }

        func sibling(_ suffix: String) -> URL {
            URL(fileURLWithPath: catalog.path(percentEncoded: false) + suffix)
        }

        /// Names under the staging root (recursively), sorted.
        func staged() -> [String] {
            let enumerator = FileManager.default.enumerator(atPath: stagingRoot.path(percentEncoded: false))
            return (enumerator?.allObjects as? [String] ?? []).sorted()
        }

        /// Size, modification time (ns) and SHA-256 (system shasum) of every source file.
        func sourceFacts() throws -> [String: String] {
            var facts: [String: String] = [:]
            let folder = catalog.deletingLastPathComponent()
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() {
                let url = folder.appending(path: name)
                var info = stat()
                #expect(lstat(url.path(percentEncoded: false), &info) == 0)
                let hash = try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", url.path(percentEncoded: false)]).output.prefix(64)
                facts[name] = "\(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(hash)"
            }
            return facts
        }
    }

    func refusal(_ error: PhotoError?) -> LightroomSourceRefusal? {
        if case .lightroomSource(let refusal)? = error?.detail { return refusal }
        return nil
    }

    // MARK: Staging

    @Test("A plain catalog is copied byte for byte into <root>/<uuid>/lr/catalog.lrcat; the source is untouched")
    func plainCatalog() throws {
        let fixture = try Fixture("plain")
        defer { fixture.workspace.remove() }
        let before = try fixture.sourceFacts()
        let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        #expect(staged.openMode == .immutable)
        #expect(staged.catalogFileName == "Synthetic Catalog.lrcat")
        #expect(staged.catalogURL.lastPathComponent == LightroomStaging.stagedCatalogName && staged.folder.lastPathComponent == "lr")
        #expect(UUID(uuidString: staged.folder.deletingLastPathComponent().lastPathComponent) != nil)
        #expect(try Data(contentsOf: staged.catalogURL) == fixture.bytes)
        #expect(staged.sourceFiles.map(\.role) == [.catalog])
        #expect(staged.sourceFiles[0].byteLength == Int64(fixture.bytes.count))
        #expect(staged.sourceFiles[0].sha256.hex == (try ExternalProcess.run("/usr/bin/shasum", ["-a", "256", fixture.catalog.path(percentEncoded: false)]).output.prefix(64)).description)
        #expect(fixture.staged().count == 3, "one run folder, lr and the copy: \(fixture.staged())")
        var info = stat()
        #expect(lstat(staged.catalogURL.path(percentEncoded: false), &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(try fixture.sourceFacts() == before, "size, dates and bytes of the source are unchanged")
        #expect(try staging.currentSourceFiles(catalog: fixture.catalog, like: staged, isCancelled: { false }) == staged.sourceFiles)

        staging.removeStaging(staged)
        #expect(fixture.staged().isEmpty, "removeStaging leaves the staging root empty")
        #expect(try fixture.sourceFacts() == before)
    }

    @Test("A non-empty write-ahead log is staged with the catalog; an empty one is not")
    func writeAheadLog() throws {
        let fixture = try Fixture("wal")
        defer { fixture.workspace.remove() }
        try Data().write(to: fixture.sibling("-wal"))
        let empty = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        #expect(empty.openMode == .immutable && empty.sourceFiles.count == 1)
        staging.removeStaging(empty)

        let wal = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try wal.write(to: fixture.sibling("-wal"))
        let before = try fixture.sourceFacts()
        let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        #expect(staged.openMode == .withWriteAheadLog)
        #expect(staged.sourceFiles.map(\.role) == [.catalog, .writeAheadLog])
        #expect(try Data(contentsOf: URL(fileURLWithPath: staged.catalogURL.path(percentEncoded: false) + "-wal")) == wal)
        #expect(try Data(contentsOf: staged.catalogURL) == fixture.bytes)
        #expect(try fixture.sourceFacts() == before)
        // The source's own -shm is never copied (SQLite rebuilds one next to the staged copy).
        #expect(!FileManager.default.fileExists(atPath: staged.catalogURL.path(percentEncoded: false) + "-shm"))
        staging.removeStaging(staged)
        #expect(fixture.staged().isEmpty)
    }

    // MARK: Refusals

    @Test("A .lock sibling refuses: Lightroom has the catalog open; nothing is staged")
    func lockRefusal() throws {
        let fixture = try Fixture("lock")
        defer { fixture.workspace.remove() }
        try Data("lock".utf8).write(to: fixture.sibling(".lock"))
        let before = try fixture.sourceFacts()
        let error = caughtPhotoError { _ = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }
        #expect(error?.code == .resourceUnavailable && refusal(error) == .lockPresent)
        #expect(fixture.staged().isEmpty)
        #expect(try fixture.sourceFacts() == before)
        #expect(error?.safeDiagnostic.contains("Synthetic") == false, "no file name in the diagnostic")
        // An empty lock file is still a lock.
        try Data().write(to: fixture.sibling(".lock"))
        #expect(refusal(caughtPhotoError { _ = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }) == .lockPresent)
    }

    @Test("A non-empty rollback journal refuses; an empty one does not")
    func journalRefusal() throws {
        let fixture = try Fixture("journal")
        defer { fixture.workspace.remove() }
        try Data().write(to: fixture.sibling("-journal"))
        let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        staging.removeStaging(staged)
        try Data([0xD9, 0xD5, 0x05, 0xF9]).write(to: fixture.sibling("-journal"))
        let error = caughtPhotoError { _ = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }
        #expect(error?.code == .resourceUnavailable && refusal(error) == .rollbackJournalPresent)
        #expect(fixture.staged().isEmpty)
    }

    @Test("Not an SQLite file: text, too short, a symbolic link, a folder, a symlinked write-ahead log")
    func notADatabase() throws {
        let fixture = try Fixture("notdb")
        defer { fixture.workspace.remove() }
        let folder = fixture.catalog.deletingLastPathComponent()
        func stage(_ url: URL) -> PhotoError? {
            caughtPhotoError { _ = try staging.stage(catalog: url, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }
        }
        let text = folder.appending(path: "Text.lrcat")
        try Data(String(repeating: "not a catalog\n", count: 100).utf8).write(to: text)
        #expect(stage(text)?.code == .unsupportedFormat && refusal(stage(text)) == .notADatabase)
        let short = folder.appending(path: "Short.lrcat")
        try fixture.bytes.prefix(300).write(to: short)
        #expect(refusal(stage(short)) == .notADatabase, "shorter than one database page")
        let link = folder.appending(path: "Link.lrcat")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.catalog)
        #expect(refusal(stage(link)) == .notADatabase, "a symbolic link is never followed")
        let directory = folder.appending(path: "Folder.lrcat", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(stage(directory) != nil)
        #expect(stage(folder.appending(path: "Missing.lrcat"))?.code == .sourceUnavailable)
        try FileManager.default.createSymbolicLink(at: fixture.sibling("-wal"), withDestinationURL: fixture.catalog)
        #expect(refusal(stage(fixture.catalog)) == .notADatabase, "a write-ahead log that is a link is refused, not followed")
        #expect(fixture.staged().isEmpty)
    }

    @Test("Without read access to the catalog's folder the checks cannot run: folderAccessRequired")
    func folderAccess() throws {
        let fixture = try Fixture("access")
        defer { fixture.workspace.remove() }
        let folder = fixture.catalog.deletingLastPathComponent().path(percentEncoded: false)
        #expect(chmod(folder, 0o000) == 0)
        defer { chmod(folder, 0o755) }
        let error = caughtPhotoError { _ = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }
        #expect(error?.code == .permissionDenied && refusal(error) == .folderAccessRequired)
        #expect(fixture.staged().isEmpty)
    }

    // MARK: Changes during the copy

    @Test("A source that changes during the copy is retried once, then refused; nothing staged remains")
    func changedWhileCopying() throws {
        let fixture = try Fixture("changed")
        defer { fixture.workspace.remove() }
        let path = fixture.catalog.path(percentEncoded: false)
        @Sendable func append() {
            let handle = FileHandle(forWritingAtPath: path)
            handle?.seekToEndOfFile()
            handle?.write(Data([0x55]))
            try? handle?.close()
        }
        // Changes after the first copy only: the second attempt succeeds with the new bytes.
        let once = LightroomStaging(afterCopy: { attempt in if attempt == 1 { append() } })
        let staged = try once.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        #expect(staged.sourceFiles[0].byteLength == Int64(fixture.bytes.count + 1))
        #expect(try Data(contentsOf: staged.catalogURL) == Data(contentsOf: fixture.catalog))
        once.removeStaging(staged)
        // Changes after every copy: refused.
        let always = LightroomStaging(afterCopy: { _ in append() })
        let error = caughtPhotoError { _ = try always.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }
        #expect(error?.code == .resourceUnavailable && refusal(error) == .changedWhileCopying)
        #expect(fixture.staged().isEmpty)
        // A lock that appears during the copy refuses as a lock.
        let lock = fixture.sibling(".lock")
        let locking = LightroomStaging(afterCopy: { _ in try? Data().write(to: lock) })
        #expect(refusal(caughtPhotoError { _ = try locking.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }) == .lockPresent)
        try FileManager.default.removeItem(at: lock)
        // A write-ahead log that appears during the copy: the pair changed.
        let wal = fixture.sibling("-wal")
        let logging = LightroomStaging(afterCopy: { _ in try? Data([1, 2, 3]).write(to: wal) })
        #expect(refusal(caughtPhotoError { _ = try logging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }) == .changedWhileCopying)
        #expect(fixture.staged().isEmpty)
    }

    @Test("currentSourceFiles differs when the source changed after staging")
    func changedAfterStaging() throws {
        let fixture = try Fixture("after")
        defer { fixture.workspace.remove() }
        let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        defer { staging.removeStaging(staged) }
        #expect(try staging.currentSourceFiles(catalog: fixture.catalog, like: staged, isCancelled: { false }) == staged.sourceFiles)
        try Data([9, 9, 9]).write(to: fixture.sibling("-wal"))
        let withLog = try staging.currentSourceFiles(catalog: fixture.catalog, like: staged, isCancelled: { false })
        #expect(withLog != staged.sourceFiles && withLog.map(\.role) == [.catalog, .writeAheadLog])
        try FileManager.default.removeItem(at: fixture.sibling("-wal"))
        var changed = fixture.bytes
        changed[changed.count - 1] ^= 0xFF
        try changed.write(to: fixture.catalog)
        #expect(try staging.currentSourceFiles(catalog: fixture.catalog, like: staged, isCancelled: { false }) != staged.sourceFiles)
    }

    // MARK: Space and cancellation

    @Test("Free space: staged size + 2 × write-ahead log + 1 GiB must fit, else diskFull and nothing staged")
    func freeSpace() throws {
        let fixture = try Fixture("space")
        defer { fixture.workspace.remove() }
        try Data(count: 1000).write(to: fixture.sibling("-wal"))
        let needed = Int64(fixture.bytes.count) + 2000 + LightroomStaging.freeSpaceMargin
        let tight = LightroomStaging(afterCopy: nil, freeBytes: { _ in needed - 1 })
        let error = caughtPhotoError { _ = try tight.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false }) }
        #expect(error?.code == .diskFull)
        #expect(fixture.staged().isEmpty)
        let enough = LightroomStaging(afterCopy: nil, freeBytes: { _ in needed })
        let staged = try enough.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        enough.removeStaging(staged)
    }

    // Follow-up round 2 (item 4): the previews database's refusal for space is its own reason, with what it needs.
    @Test("previews.db: its size + 1 GiB must be free, else insufficientSpace(neededBytes:) and nothing staged; with room it is staged")
    func previewsFreeSpace() throws {
        let fixture = try Fixture("previews-space")
        defer { fixture.workspace.remove() }
        let source = fixture.catalog.deletingLastPathComponent().appending(path: "Synthetic Catalog Previews.lrdata/previews.db")
        let bytes = try Self.writeCatalog(source, size: 4_096, seed: 3)
        let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        defer { staging.removeStaging(staged) }
        let needed = Int64(bytes.count) + LightroomStaging.freeSpaceMargin
        let destination = staged.folder.appending(path: "previews.db")
        let tight = LightroomSideFiles(freeBytes: { _ in needed - 1 })
        let refused = try tight.stagePreviewsDatabase(catalogFolder: source.deletingLastPathComponent().deletingLastPathComponent(),
                                                      catalogFileName: "Synthetic Catalog.lrcat", into: staged.folder, isCancelled: { false })
        #expect(refused == .failure(.insufficientSpace(neededBytes: needed)))
        #expect(!FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)))
        let enough = LightroomSideFiles(freeBytes: { _ in needed })
        let copied = try enough.stagePreviewsDatabase(catalogFolder: source.deletingLastPathComponent().deletingLastPathComponent(),
                                                      catalogFileName: "Synthetic Catalog.lrcat", into: staged.folder, isCancelled: { false })
        guard case .success(let previews) = copied else {
            Issue.record("previews.db was not staged with enough room: \(copied)")
            return
        }
        #expect(previews.byteLength == Int64(bytes.count))
        enough.removeStagedPreviews(previews)
    }

    @Test("Cancellation during the copy throws cancelled and leaves nothing behind")
    func cancellation() throws {
        let fixture = try Fixture("cancel")
        defer { fixture.workspace.remove() }
        let error = caughtPhotoError { _ = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { true }) }
        #expect(error?.code == .cancelled)
        #expect(fixture.staged().isEmpty)
    }

    // MARK: Cleanup is limited to the app's own files

    @Test("removeStaging and the abandoned-staging sweep remove only the app's own file names")
    func cleanupScope() throws {
        let fixture = try Fixture("cleanup")
        defer { fixture.workspace.remove() }
        let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        // SQLite's siblings of the staged copy are the app's own; a foreign file is not.
        for suffix in ["-wal", "-shm"] {
            try Data([1]).write(to: URL(fileURLWithPath: staged.catalogURL.path(percentEncoded: false) + suffix))
        }
        let foreign = staged.folder.appending(path: "user-file.txt")
        try Data("keep".utf8).write(to: foreign)
        staging.removeStaging(staged)
        #expect(fixture.staged().map { ($0 as NSString).lastPathComponent }.sorted() == ["lr", staged.folder.deletingLastPathComponent().lastPathComponent, "user-file.txt"].sorted())
        try FileManager.default.removeItem(at: foreign)

        // An abandoned run (a crash during a preview), a non-UUID folder and a stray file.
        let abandoned = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        let other = fixture.stagingRoot.appending(path: "not-a-run/lr", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data([1]).write(to: other.appending(path: LightroomStaging.stagedCatalogName))
        staging.removeAbandonedStaging(in: fixture.stagingRoot)
        #expect(!FileManager.default.fileExists(atPath: abandoned.folder.deletingLastPathComponent().path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: other.appending(path: LightroomStaging.stagedCatalogName).path(percentEncoded: false)), "only <uuid>/lr folders are swept")
        // A staged descriptor that does not point at an `lr` folder is ignored.
        let bogus = LightroomStagedCatalog(folder: fixture.catalog.deletingLastPathComponent(), catalogURL: fixture.catalog, openMode: .immutable,
                                           catalogFileName: "x", sourceFiles: [])
        staging.removeStaging(bogus)
        #expect(FileManager.default.fileExists(atPath: fixture.catalog.path(percentEncoded: false)), "the source can never be removed through removeStaging")
    }

    // Batch B1-I (orchestrator decision 4): Discard removes the import's staged copy at once.
    @Test("Discard removes that import's staged copy at once, whatever its age; other run folders, foreign folders and the source stay")
    func discardedStagingIsRemovedAtOnce() throws {
        let fixture = try Fixture("discard-staging")
        defer { fixture.workspace.remove() }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
        let discarded = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        let other = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
        let artifactRun = fixture.stagingRoot.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: artifactRun, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: artifactRun.appending(path: "0.partial"))
        let source = try fixture.sourceFacts()
        let name = discarded.folder.deletingLastPathComponent().lastPathComponent

        staging.removeDiscardedStaging(in: fixture.stagingRoot, runFolderName: artifactRun.lastPathComponent)
        staging.removeDiscardedStaging(in: fixture.stagingRoot, runFolderName: "../" + name)
        #expect(exists(discarded.catalogURL) && exists(artifactRun.appending(path: "0.partial")), "not a Lightroom run folder, or not a UUID: nothing")
        staging.removeDiscardedStaging(in: fixture.stagingRoot, runFolderName: name)
        #expect(!exists(discarded.folder.deletingLastPathComponent()), "the young copy is gone at once")
        #expect(exists(other.catalogURL) && exists(artifactRun.appending(path: "0.partial")))
        #expect(try fixture.sourceFacts() == source, "the source is untouched")
    }

    // Pre-build review, batch B1-I: the staged copy's fixed file names are never removed through a symbolic link.
    @Test("No removal follows a symbolic link: a linked lr entry or a linked run folder leaves the folder it points at untouched")
    func removalNeverFollowsLinks() throws {
        let fixture = try Fixture("link-staging")
        defer { fixture.workspace.remove() }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
        // A folder outside the staging root that holds the staged copy's file names, directly and in an `lr` folder:
        // it stands for any folder a planted link could name.
        let foreign = fixture.workspace.url("Foreign", directory: true)
        let foreignLR = foreign.appending(path: "lr", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: foreignLR, withIntermediateDirectories: true)
        let names = [LightroomStaging.stagedCatalogName, "previews.db"]
        for name in names {
            try Data([1]).write(to: foreign.appending(path: name))
            try Data([1]).write(to: foreignLR.appending(path: name))
        }
        try FileManager.default.createDirectory(at: fixture.stagingRoot, withIntermediateDirectories: true)
        // `<uuid>/lr` is a link to that folder; and a `<uuid>` that is itself a link to it (so `<uuid>/lr` is its real `lr`).
        let linkedEntry = fixture.stagingRoot.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linkedEntry, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedEntry.appending(path: "lr"), withDestinationURL: foreign)
        let linkedRun = fixture.stagingRoot.appending(path: UUID().uuidString.lowercased(), directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: linkedRun, withDestinationURL: foreign)
        let digest = try SHA256Digest(bytes: [UInt8](repeating: 0, count: SHA256Digest.byteCount))
        let source = try fixture.sourceFacts()

        for run in [linkedEntry, linkedRun] {
            let folder = run.appending(path: "lr", directoryHint: .isDirectory)
            staging.removeStaging(LightroomStagedCatalog(
                folder: folder, catalogURL: folder.appending(path: LightroomStaging.stagedCatalogName), openMode: .immutable, catalogFileName: "x",
                sourceFiles: []
            ))
            staging.removeDiscardedStaging(in: fixture.stagingRoot, runFolderName: run.lastPathComponent)
            LightroomSideFiles().removeStagedPreviews(LightroomStagedPreviews(databaseURL: folder.appending(path: "previews.db"), byteLength: 1, sha256: digest))
        }
        staging.removeAbandonedStaging(in: fixture.stagingRoot)
        staging.removeAbandonedStaging(in: fixture.stagingRoot, keeping: [], olderThan: -1)

        for name in names {
            #expect(exists(foreign.appending(path: name)), "\(name) behind a linked lr entry is untouched")
            #expect(exists(foreignLR.appending(path: name)), "\(name) behind a linked run folder is untouched")
        }
        #expect(exists(linkedEntry) && exists(linkedRun), "the links themselves are left as they are")
        #expect(try fixture.sourceFacts() == source, "the source is untouched")
    }

    /// Batch B1-I (decided work F): the sweep under a catalog's own `staging/`, where S05's artifact
    /// commands stage too. A kill between a staging and the import's first commit (or between its
    /// finish and the copy's removal) leaves a staged copy no import names; it is removed at the next
    /// open, while the copies imports can still resume from, a copy that is being staged now, and
    /// every folder that is not this type's are left exactly as they are.
    @Test("the catalog's abandoned-staging sweep removes only old <uuid>/lr copies no import names; kept, young and foreign folders stay")
    func abandonedSweepInACatalog() throws {
        let fixture = try Fixture("catalog-sweep")
        defer { fixture.workspace.remove() }
        func stage() throws -> (name: String, staged: LightroomStagedCatalog) {
            let staged = try staging.stage(catalog: fixture.catalog, stagingRoot: fixture.stagingRoot, isCancelled: { false })
            return (staged.folder.deletingLastPathComponent().lastPathComponent, staged)
        }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
        let orphan = try stage(), resumable = try stage(), young = try stage()
        // A staged previews.db and SQLite's siblings in the orphan: the app's own names.
        for name in ["previews.db", "catalog.lrcat-shm"] { try Data([1]).write(to: orphan.staged.folder.appending(path: name)) }
        // Another command's staging folders (S05 artifacts): files directly in <uuid>/, and an empty one.
        let artifactRun = fixture.stagingRoot.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        let emptyRun = fixture.stagingRoot.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: artifactRun, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyRun, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: artifactRun.appending(path: "0.partial"))
        // Only the orphan and the resumable copy are older than the grace period.
        let old = Date(timeIntervalSinceNow: -3600)
        for staged in [orphan.staged, resumable.staged] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: staged.folder.path(percentEncoded: false))
        }
        let source = try fixture.sourceFacts()

        staging.removeAbandonedStaging(in: fixture.stagingRoot, keeping: [resumable.name], olderThan: 900)

        #expect(!exists(orphan.staged.folder.deletingLastPathComponent()), "the copy no import names is gone, with its previews.db and SQLite siblings")
        #expect(exists(resumable.staged.catalogURL), "a copy an import can still resume from is kept")
        #expect(exists(young.staged.catalogURL), "a copy changed within the grace period may be an import staging now")
        #expect(exists(artifactRun.appending(path: "0.partial")) && exists(emptyRun), "another command's staging folder is never touched, empty or not")
        #expect(try fixture.sourceFacts() == source, "the source is untouched")
        // Nothing to keep and no grace: every Lightroom copy goes; the foreign folders still stay.
        staging.removeAbandonedStaging(in: fixture.stagingRoot, keeping: [], olderThan: -1)
        #expect(!exists(resumable.staged.folder) && !exists(young.staged.folder))
        #expect(exists(artifactRun.appending(path: "0.partial")) && exists(emptyRun))
    }

    // MARK: Originals

    @Test("Folder and file existence checks: stat only, safe relative paths only, links not counted")
    func originals() throws {
        let fixture = try Fixture("originals")
        defer { fixture.workspace.remove() }
        let root = fixture.workspace.url("RootA", directory: true)
        try FileManager.default.createDirectory(at: root.appending(path: "2026/trip"), withIntermediateDirectories: true)
        for name in ["2026/SYN_0001.CR3", "2026/trip/SYN_0002.CR3"] { try Data().write(to: root.appending(path: name)) }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "2026/LINK.CR3"), withDestinationURL: fixture.catalog)
        #expect(staging.folderExists(at: root))
        #expect(!staging.folderExists(at: root.appending(path: "missing")))
        #expect(!staging.folderExists(at: root.appending(path: "2026/SYN_0001.CR3")), "a file is not a folder")
        let paths = ["2026/SYN_0001.CR3", "2026/trip/SYN_0002.CR3", "2026/SYN_0003.CR3", "2026/LINK.CR3", "2026", "../source/Synthetic Catalog.lrcat", "/etc/hosts", ""]
        #expect(staging.existingFileCount(in: root, relativePaths: paths) == 2)
    }

    @Test("Source allowlist: the staging code opens sources read-only and removes only marked lines")
    func sourceAllowlist() throws {
        let file = repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoFiles/Interchange/LightroomStaging.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        for line in text.split(separator: "\n") where line.contains("unlink(") || line.contains("rmdir(") || line.contains("removeItem") {
            #expect(line.contains("lightroom-staging-removal-allowlist"), "unmarked removal: \(line)")
        }
        // The only write-open is the staged copy's exclusive create.
        let writes = text.split(separator: "\n").filter { $0.contains("O_WRONLY") || $0.contains("O_RDWR") }
        #expect(writes.count == 1 && writes[0].contains("O_CREAT | O_EXCL"))
    }
}
