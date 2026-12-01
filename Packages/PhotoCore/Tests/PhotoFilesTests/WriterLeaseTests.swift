import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// C6 (brief section 6): the catalog writer lock against a REAL second process.
@Suite("Writer lock (flock on catalog.lock)", .serialized)
struct WriterLeaseTests {
    private func makePackage(_ workspace: TestWorkspace) throws -> CatalogPackagePaths {
        let access = CatalogPackageFileAccess()
        let created = try access.createPackage(at: workspace.url("Lock Test.trcat", directory: true))
        created.lease.release()
        return created.paths
    }

    private func inode(_ url: URL) throws -> UInt64 {
        var info = stat()
        #expect(stat(url.path(percentEncoded: false), &info) == 0)
        return UInt64(info.st_ino)
    }

    @Test("(a) A python process holding LOCK_EX makes our writable lock fail: catalogInUse, transient")
    func secondProcessHoldsLock() throws {
        let workspace = try TestWorkspace("lease-a")
        defer { workspace.remove() }
        let paths = try makePackage(workspace)
        let holder = try ExternalProcess.python([flockTool, "hold", paths.lockURL.path(percentEncoded: false)])
        defer { holder.killHard() }
        let line = try #require(holder.readLine())
        #expect(line.hasPrefix("LOCKED"))

        let error = caughtPhotoError { _ = try FlockWriterLease.acquire(for: paths) }
        #expect(error?.code == .resourceUnavailable)
        #expect(error?.detail == .catalogInUse)
        #expect(error?.retryability == .transient)
    }

    @Test("(b) While we hold the lock, a python LOCK_NB probe reports it held; (e) after release it is free")
    func weHoldTheLock() throws {
        let workspace = try TestWorkspace("lease-b")
        defer { workspace.remove() }
        let paths = try makePackage(workspace)
        let lease = try FlockWriterLease.acquire(for: paths)
        #expect(lease.isHeld)
        let probeHeld = try ExternalProcess.run("/usr/bin/python3", [flockTool, "probe", paths.lockURL.path(percentEncoded: false)])
        #expect(probeHeld.output.trimmingCharacters(in: .whitespacesAndNewlines) == "held")

        lease.release()
        #expect(!lease.isHeld)
        lease.release() // idempotent
        let probeFree = try ExternalProcess.run("/usr/bin/python3", [flockTool, "probe", paths.lockURL.path(percentEncoded: false)])
        #expect(probeFree.output.trimmingCharacters(in: .whitespacesAndNewlines) == "free")
        #expect(FileManager.default.fileExists(atPath: paths.lockURL.path(percentEncoded: false)), "the lock file is never deleted")
    }

    @Test("(c) SIGKILL of the holder releases the lock; the lock file inode is unchanged")
    func sigkillReleases() throws {
        let workspace = try TestWorkspace("lease-c")
        defer { workspace.remove() }
        let paths = try makePackage(workspace)
        let inodeBefore = try inode(paths.lockURL)
        let holder = try ExternalProcess.python([flockTool, "hold", paths.lockURL.path(percentEncoded: false)])
        let line = try #require(holder.readLine())
        let parts = line.split(separator: " ")
        #expect(parts.count == 3 && parts[0] == "LOCKED")
        #expect(parts.count == 3 && UInt64(parts[2]) == inodeBefore, "holder locked the same inode")
        #expect(caughtPhotoError { _ = try FlockWriterLease.acquire(for: paths) }?.detail == .catalogInUse)

        holder.killHard() // SIGKILL to the recorded PID of this test's own child only
        #expect(holder.process.terminationReason == .uncaughtSignal)

        let lease = try FlockWriterLease.acquire(for: paths)
        #expect(lease.isHeld)
        #expect(try inode(paths.lockURL) == inodeBefore)
        lease.release()
    }

    @Test("(d) A second open in the same process is rejected (flock is per open file description)")
    func sameProcessSecondOpen() throws {
        let workspace = try TestWorkspace("lease-d")
        defer { workspace.remove() }
        let paths = try makePackage(workspace)
        let first = try FlockWriterLease.acquire(for: paths)
        defer { first.release() }
        #expect(caughtPhotoError { _ = try FlockWriterLease.acquire(for: paths) }?.detail == .catalogInUse)
    }

    @Test("Opening an existing package never creates catalog.lock; a missing one is an incomplete package")
    func noLockCreationOnOpen() throws {
        let workspace = try TestWorkspace("lease-nocreate")
        defer { workspace.remove() }
        let package = workspace.url("NoLock.trcat", directory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let paths = try CatalogPackagePaths(packageURL: package)
        let error = caughtPhotoError { _ = try CatalogPackageFileAccess().acquireWriterLease(for: paths) }
        #expect(error?.code == .unsupportedFormat)
        #expect(error?.detail == .incompleteCatalog)
        #expect(!FileManager.default.fileExists(atPath: paths.lockURL.path(percentEncoded: false)))
    }

    @Test("A lock path that is not a regular file is refused")
    func lockMustBeRegularFile() throws {
        let workspace = try TestWorkspace("lease-f")
        defer { workspace.remove() }
        let package = workspace.url("Odd.trcat", directory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: package.appending(path: "catalog.lock"), withIntermediateDirectories: false)
        let paths = try CatalogPackagePaths(packageURL: package)
        let error = caughtPhotoError { _ = try FlockWriterLease.acquire(for: paths) }
        #expect(error != nil)
    }
}
