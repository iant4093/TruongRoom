import Foundation
import GRDB
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoCatalog

/// C7 (read-only open beside a live writer) and C8 (failure mapping under real conditions).
@Suite("Read-only sessions and failure mapping", .serialized)
struct ReadOnlyAndFailureTests {
    let factory = GRDBCatalogStoreFactory()

    private func pythonCommittedSequence(_ paths: CatalogPackagePaths) throws -> String {
        try independentQuery(paths.databaseURL, "SELECT committed_sequence FROM catalog_info").rows.first?.first ?? "none"
    }

    @Test("C7: a live writer's commit is visible to python mode=ro and to a Swift read-only session; read-only writes are refused")
    func readOnlyBesideWriter() async throws {
        let workspace = try TestWorkspace("readonly")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let writer = try await createCatalog(in: paths, lease: lease)
        #expect(try pythonCommittedSequence(paths) == "0")

        _ = try await writer.write("allocate") { db in try CatalogSequencing.allocateCommandSequence(db) }
        #expect(try pythonCommittedSequence(paths) == "1", "independent reader sees the committed row")

        let reader = try #require(
            try await factory.openCatalog(in: paths, request: .readOnly(.openInAnotherProcess), lease: nil) as? GRDBCatalogStore
        )
        #expect(reader.summary.mode == .readOnly(.openInAnotherProcess))
        #expect(reader.summary.committedSequence.rawValue == 1)
        let readerAudit = try await reader.durabilityAudit()
        #expect(readerAudit.connections.allSatisfy { $0.role == .reader && $0.meetsBaseline })

        let before = try databaseHashes(paths)
        let refused = await caughtPhotoErrorAsync {
            _ = try await reader.write("allocate through read-only") { db in try CatalogSequencing.allocateCommandSequence(db) }
        }
        #expect(refused?.code == .permissionDenied)
        #expect(refused?.detail == .readOnlyCatalog)
        #expect(try databaseHashes(paths) == before, "database and WAL bytes unchanged")

        // The writer keeps working while the reader is open.
        _ = try await writer.write("allocate") { db in try CatalogSequencing.allocateCommandSequence(db) }
        let seen = try await reader.read("read") { db in try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info") }
        #expect(seen == 2)
        try await reader.close()
        try await writer.close()
    }

    @Test("C8: SQLITE_BUSY from another process's write lock maps to resourceUnavailable after the 2 s timeout")
    func busyMapsToResourceUnavailable() async throws {
        let workspace = try TestWorkspace("busy")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let holder = try ChildProcess([flockTool, "sqlite-hold-write", paths.databaseURL.path(percentEncoded: false), "10"])
        defer { holder.killHard() }
        #expect(holder.readLine() == "WRITING")
        let started = Date()
        let error = await caughtPhotoErrorAsync {
            _ = try await store.write("allocate while busy") { db in try CatalogSequencing.allocateCommandSequence(db) }
        }
        let waited = Date().timeIntervalSince(started)
        #expect(error?.code == .resourceUnavailable)
        #expect(error?.retryability == .transient)
        #expect(waited >= 1.9, "waited \(waited) s, expected the 2 s busy timeout")
        #expect(waited < 3.9)
        // While the other process still holds the write lock, a clean close (which must
        // checkpoint the WAL) is refused and the session stays open.
        let closeWhileBusy = await caughtPhotoErrorAsync { try await store.close() }
        #expect(closeWhileBusy?.code == .resourceUnavailable)
        holder.killHard()
        try await store.close()
    }

    @Test("C8: cancellation before commit maps to cancelled and commits nothing")
    func cancellation() async throws {
        let workspace = try TestWorkspace("cancel")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        // The task reaches the store only after it has been cancelled, so the store's own
        // write path must observe the cancellation before committing.
        let task = Task { () -> CommandSequence in
            while !Task.isCancelled { await Task.yield() }
            return try await store.write("allocate") { db in try CatalogSequencing.allocateCommandSequence(db) }
        }
        task.cancel()
        let result = await task.result
        let thrown: PhotoError? = switch result {
        case .success: nil
        case .failure(let error): error as? PhotoError
        }
        #expect(thrown?.code == .cancelled, "the store maps CancellationError itself: \(String(describing: thrown))")
        let committed = try await store.read("read") { db in try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info") }
        #expect(committed == 0)
        try await store.close()
    }

    @Test("C8: a closed store refuses further use")
    func closedStore() async throws {
        let workspace = try TestWorkspace("closed")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        try await store.close()
        try await store.close() // idempotent
        let error = await caughtPhotoErrorAsync { _ = try await store.durabilityAudit() }
        #expect(error?.code == .invalidInput)
    }
}

/// A bounded disposable 20 MB APFS disk image for the C8 ENOSPC tests, in a fresh directory of its own.
///
/// Batch B1-J (b1j-defects lane): "Near-full volumes" failed once with `hdiutil create` "Directory not empty"
/// (followup-rerun/nearfull-rerun.log) and once with `ftruncate` -1 (unit-4). The image path was already unique per run
/// (TestWorkspace adds a UUID), so no left-over image of an aborted run was reused; what every run shared was the volume
/// name ("TRS02Near"/"TRS02Full") and the location inside the repository's TestWork folder. Each image now lives in a new
/// directory made by `mkdtemp(3)` under the user's temporary directory, with a volume name of its own; `hdiutil create`
/// is retried a bounded number of times (each retry logged, in a new directory) on the transient "Operation not permitted"
/// (as `DiskImageTests` in PhotoFilesTests, B1-H unit-3) and on "Directory not empty", whose cause was not established.
/// `remove()` detaches only the mount point this value attached and deletes only the paths it created, and never
/// deletes through a mount that is still attached.
private final class DisposableAPFSImage {
    static let transientRetries = 3
    static let transientErrors = ["Operation not permitted", "Directory not empty"]

    private(set) var directory: URL
    private(set) var image: URL
    private(set) var mount: URL
    private var attached = false
    private var created: [URL] = []

    init(label: String) throws {
        let volume = "TRS02\(label)-\(UUID().uuidString.prefix(6))"
        (directory, image, mount) = try Self.makeDirectory(label)
        created.append(directory)
        var create = try Self.create(image, volume: volume)
        var retry = 0
        while create.status != 0, Self.transientErrors.contains(where: create.output.contains), retry < Self.transientRetries {
            retry += 1
            print("CatalogDiskFullTests: hdiutil create failed (exit \(create.status)): \(create.output.split(separator: "\n").last ?? ""); "
                  + "retry \(retry) of \(Self.transientRetries) in a new directory")
            Thread.sleep(forTimeInterval: Double(retry))
            (directory, image, mount) = try Self.makeDirectory(label)
            created.append(directory)
            create = try Self.create(image, volume: volume)
        }
        if retry > 0 { print("CatalogDiskFullTests: hdiutil create after \(retry) retr\(retry == 1 ? "y" : "ies"): exit \(create.status)") }
        guard create.status == 0 else { remove(); throw ImageError.hdiutil("create", create.output) }
        let attach = try runProcess("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", "-mountpoint", mount.path(percentEncoded: false),
                                                          image.path(percentEncoded: false)])
        guard attach.status == 0 else { remove(); throw ImageError.hdiutil("attach", attach.output) }
        attached = true
    }

    enum ImageError: Error, CustomStringConvertible {
        case hdiutil(String, String)
        case temporaryDirectory(Int32)
        var description: String {
            switch self {
            case .hdiutil(let step, let output): "hdiutil \(step): \(output)"
            case .temporaryDirectory(let code): "mkdtemp failed: errno \(code)"
            }
        }
    }

    /// A new, empty directory (mkdtemp) with an empty mount point in it.
    private static func makeDirectory(_ label: String) throws -> (URL, URL, URL) {
        let template = FileManager.default.temporaryDirectory.appending(path: "truongroom-c8-\(label.lowercased())-XXXXXX").path(percentEncoded: false)
        var bytes = Array(template.utf8CString)
        guard mkdtemp(&bytes) != nil else { throw ImageError.temporaryDirectory(errno) }
        let path = bytes.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let mount = directory.appending(path: "mnt", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        return (directory, directory.appending(path: "volume.dmg"), mount)
    }

    private static func create(_ image: URL, volume: String) throws -> (status: Int32, output: String) {
        try runProcess("/usr/bin/hdiutil", ["create", "-size", "20m", "-fs", "APFS", "-volname", volume, "-type", "UDIF", image.path(percentEncoded: false)])
    }

    /// Whether `url` is the root of a mounted file system (its device differs from its parent's).
    private static func isMountPoint(_ url: URL) -> Bool {
        var own = stat(), parent = stat()
        guard stat(url.path(percentEncoded: false), &own) == 0,
              stat(url.deletingLastPathComponent().path(percentEncoded: false), &parent) == 0 else { return false }
        return own.st_dev != parent.st_dev
    }

    /// Detaches the volume this value attached and deletes the directories it created (image and mount point only).
    func remove() {
        if attached {
            if (try? runProcess("/usr/bin/hdiutil", ["detach", mount.path(percentEncoded: false)]))?.status != 0 {
                _ = try? runProcess("/usr/bin/hdiutil", ["detach", "-force", mount.path(percentEncoded: false)])
            }
            attached = false
        }
        for directory in created {
            let mountPoint = directory.appending(path: "mnt", directoryHint: .isDirectory)
            if Self.isMountPoint(mountPoint) {
                print("CatalogDiskFullTests: \(mountPoint.path(percentEncoded: false)) is still mounted; left in place")
                continue
            }
            try? FileManager.default.removeItem(at: directory.appending(path: "volume.dmg"))
            rmdir(mountPoint.path(percentEncoded: false))
            if rmdir(directory.path(percentEncoded: false)) != 0, errno != ENOENT {
                print("CatalogDiskFullTests: \(directory.path(percentEncoded: false)) not removed (errno \(errno)): it holds files this test did not make")
            }
        }
        created = []
    }

    deinit { remove() }
}

/// C8: real ENOSPC on a bounded disposable disk image while creating the database.
@Suite("Real ENOSPC during catalog creation", .serialized)
struct CatalogDiskFullTests {
    @Test("Creating a catalog on a full disposable APFS volume is diskFull and no catalog_info claims success")
    func createOnFullVolume() async throws {
        let volume = try DisposableAPFSImage(label: "Full")
        defer { volume.remove() }
        let mount = volume.mount

        let package = mount.appending(path: "Full.trcat", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let paths = try CatalogPackagePaths(packageURL: package)
        let lease = try TestLease(paths: paths)
        defer { lease.release() }

        // Fill the volume (dd stops with ENOSPC; its failure status is expected).
        let fill = try runProcess("/bin/dd", ["if=/dev/zero", "of=\(mount.path(percentEncoded: false))/filler.bin", "bs=64k"])
        #expect(fill.output.contains("No space left on device"), "filler: \(fill.output)")
        let topUp = try runProcess("/bin/dd", ["if=/dev/zero", "of=\(mount.path(percentEncoded: false))/filler2.bin", "bs=512"])
        #expect(topUp.status != 0)

        let error = await caughtPhotoErrorAsync {
            _ = try await GRDBCatalogStoreFactory().createCatalog(in: paths, catalogID: CatalogID(), lease: lease)
        }
        #expect(error?.code == .diskFull, "got \(String(describing: error))")

        // Independent check: no catalog_info row exists anywhere a reader could find it.
        let database = paths.databaseURL.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: database) {
            let tables = try independentQuery(paths.databaseURL, "SELECT name FROM sqlite_master WHERE name = 'catalog_info'")
            if tables.error == nil && !tables.rows.isEmpty {
                let rows = try independentQuery(paths.databaseURL, "SELECT count(*) FROM catalog_info")
                #expect(rows.error != nil || rows.rows == [["0"]], "catalog_info must not claim success: \(rows)")
            }
        }
    }

    /// Fills a mounted disposable volume until writes fail with ENOSPC, then frees exactly
    /// `bytesToFree`: about that much space is usable afterwards.
    /// (statfs cannot express "16 KiB free" on APFS, which keeps a reserve of about 1 MiB.)
    ///
    /// Batch B1-J (b1j-defects lane): the space is set aside first as a reserve file of exactly `bytesToFree` bytes (a
    /// multiple of the 4 KiB block) and freed by deleting it once the filler hit ENOSPC. Shrinking the filler instead
    /// (`ftruncate`) needs metadata space on a full APFS volume and failed with -1 in unit-4; deleting a file is what APFS
    /// keeps room for.
    private func fill(_ mount: URL, thenFree bytesToFree: Int) throws -> (reportedFree: Int64, fillerBytes: Int64) {
        let reserve = mount.appending(path: "reserve.bin").path(percentEncoded: false)
        let reserveFD = open(reserve, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        #expect(reserveFD >= 0, "open reserve: errno \(errno)")
        let reserveBytes = [UInt8](repeating: 0x3c, count: bytesToFree)
        #expect(write(reserveFD, reserveBytes, reserveBytes.count) == reserveBytes.count, "write reserve: errno \(errno)")
        fsync(reserveFD)
        close(reserveFD)
        let filler = mount.appending(path: "filler.bin").path(percentEncoded: false)
        let fd = open(filler, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        #expect(fd >= 0)
        defer { close(fd) }
        var total: Int64 = 0
        for size in [1 << 20, 1 << 16, 4096] {
            let chunk = [UInt8](repeating: 0x5a, count: size)
            while true {
                let written = write(fd, chunk, chunk.count)
                if written <= 0 { break }
                total += Int64(written)
                if written < chunk.count { break }
            }
        }
        fsync(fd)
        #expect(unlink(reserve) == 0, "delete the reserve on the full volume: errno \(errno)")
        fsync(fd)
        var info = statfs()
        _ = statfs(mount.path(percentEncoded: false), &info)
        return (Int64(info.f_bavail) * Int64(info.f_bsize), total)
    }

    @Test("Near-full volumes (16/64/256 KiB freed after ENOSPC): creation either completes fully or fails as diskFull — never another code, never a half catalog", arguments: [16, 64, 256])
    func createOnNearlyFullVolume(kibibytesFree: Int) async throws {
        let volume = try DisposableAPFSImage(label: "Near\(kibibytesFree)")
        defer { volume.remove() }
        let mount = volume.mount
        let package = mount.appending(path: "Near.trcat", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package.appending(path: "staging"), withIntermediateDirectories: true)
        let paths = try CatalogPackagePaths(packageURL: package)
        let lease = try TestLease(paths: paths)
        defer { lease.release() }
        let filled = try fill(mount, thenFree: kibibytesFree * 1024)
        let free = filled.reportedFree
        print("NEARFULL variant \(kibibytesFree) KiB: filler \(filled.fillerBytes) bytes; statfs reports \(free) bytes free (APFS reserve included)")

        do {
            let store = try await GRDBCatalogStoreFactory().createCatalog(in: paths, catalogID: CatalogID(), lease: lease)
            try await store.close()
            let rows = try independentQuery(paths.databaseURL, "SELECT count(*) FROM catalog_info")
            #expect(rows.rows == [["1"]], "a completed creation has exactly one catalog_info row")
            print("NEARFULL variant \(kibibytesFree) KiB: creation completed")
        } catch let error as PhotoError {
            #expect(error.code == .diskFull, "variant \(kibibytesFree) KiB (free \(free)): \(error)")
            print("NEARFULL variant \(kibibytesFree) KiB: \(error.code.rawValue) — \(error.safeDiagnostic)")
            let tables = try independentQuery(paths.databaseURL, "SELECT count(*) FROM sqlite_master WHERE name = 'catalog_info'")
            if tables.error == nil, tables.rows != [["0"]] {
                let rows = try independentQuery(paths.databaseURL, "SELECT count(*) FROM catalog_info")
                #expect(rows.error != nil || rows.rows == [["0"]], "no catalog_info claims success: \(rows)")
            }
        }
    }
}
