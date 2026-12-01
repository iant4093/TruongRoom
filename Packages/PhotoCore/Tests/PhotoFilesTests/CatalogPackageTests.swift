import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// F2 (layout/durability) and C8 file-level failure mapping (brief section 6).
@Suite("Catalog package layout, manifest and failure mapping", .serialized)
struct CatalogPackageTests {
    let access = CatalogPackageFileAccess()

    private func entries(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)).sorted()
    }

    @Test("createPackage makes exactly the document 26 layout plus catalog.lock, and holds the lock")
    func exactLayout() throws {
        let workspace = try TestWorkspace("layout")
        defer { workspace.remove() }
        let created = try access.createPackage(at: workspace.url("S02 Alpha.trcat", directory: true))
        defer { created.lease.release() }
        #expect(created.lease.isHeld)
        #expect(created.paths.displayName == "S02 Alpha")
        #expect(try entries(created.paths.packageURL) == ["artifacts", "catalog.lock", "recovery", "staging"])
        for name in ["artifacts", "recovery", "staging"] {
            #expect(try entries(created.paths.packageURL.appending(path: name)).isEmpty)
        }
        let lockSize = try FileManager.default.attributesOfItem(atPath: created.paths.lockURL.path(percentEncoded: false))[.size] as? NSNumber
        #expect(lockSize?.intValue == 0, "zero-length lock file")
    }

    @Test("An existing target (package, folder or file) is refused and left unchanged", arguments: ["package", "folder", "file"])
    func existingTargetRefused(kind: String) throws {
        let workspace = try TestWorkspace("exists-\(kind)")
        defer { workspace.remove() }
        let target = workspace.url("Existing.trcat", directory: kind != "file")
        switch kind {
        case "file":
            try Data("keep me".utf8).write(to: target)
        default:
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data("keep me".utf8).write(to: target.appending(path: "user-file.txt"))
        }
        let error = caughtPhotoError { _ = try access.createPackage(at: target) }
        #expect(error?.code == .invalidInput)
        #expect(error?.detail == .targetExists)
        if kind == "file" {
            #expect(try String(contentsOf: target, encoding: .utf8) == "keep me")
        } else {
            #expect(try entries(target) == ["user-file.txt"])
        }
    }

    @Test("A missing parent folder is sourceUnavailable; a non-.trcat name is invalidInput")
    func badTargets() throws {
        let workspace = try TestWorkspace("bad-target")
        defer { workspace.remove() }
        #expect(caughtPhotoError { _ = try access.createPackage(at: workspace.url("missing/New.trcat", directory: true)) }?.code == .sourceUnavailable)
        #expect(caughtPhotoError { _ = try access.createPackage(at: workspace.url("New.sqlite")) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try access.createPackage(at: workspace.url(".trcat", directory: true)) }?.code == .invalidInput)
    }

    @Test("discardFailedCreation removes only this attempt's entries")
    func discardRemovesOnlyOwnEntries() throws {
        let workspace = try TestWorkspace("discard")
        defer { workspace.remove() }
        let created = try access.createPackage(at: workspace.url("Partial.trcat", directory: true))
        try Data("db".utf8).write(to: created.paths.databaseURL)
        try access.discardFailedCreation(created)
        #expect(!FileManager.default.fileExists(atPath: created.paths.packageURL.path(percentEncoded: false)))
        #expect(!created.lease.isHeld)

        // An entry this attempt did not create survives, and the result says so.
        let second = try access.createPackage(at: workspace.url("Foreign.trcat", directory: true))
        let foreign = second.paths.packageURL.appending(path: "someone-elses.txt")
        try Data("keep".utf8).write(to: foreign)
        let error = caughtPhotoError { try access.discardFailedCreation(second) }
        #expect(error?.code == .unsupportedFormat)
        #expect(error?.detail == .incompleteCatalog)
        #expect(try String(contentsOf: foreign, encoding: .utf8) == "keep")
    }

    @Test("Manifest round-trips atomically and matches the pinned JSON shape")
    func manifestRoundTrip() throws {
        let workspace = try TestWorkspace("manifest")
        defer { workspace.remove() }
        let created = try access.createPackage(at: workspace.url("M.trcat", directory: true))
        defer { created.lease.release() }
        #expect(try access.readManifest(of: created.paths) == nil)
        let id = try CatalogID(string: "00112233-4455-6677-8899-aabbccddeeff")
        try access.writeManifest(CatalogManifest(catalogID: id), to: created.paths, lease: created.lease)
        #expect(try access.readManifest(of: created.paths)?.catalogID == id)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: created.paths.manifestURL)) as? [String: Any]
        #expect(json?["catalogID"] as? String == "00112233-4455-6677-8899-aabbccddeeff")
        #expect(json?["format"] as? String == "app.truongroom.catalog")
        #expect(json?["layoutVersion"] as? Int == 1)
        #expect(try entries(created.paths.stagingURL).isEmpty, "no temporary file left behind")
    }

    @Test("Manifest writes require the held lease")
    func manifestNeedsLease() throws {
        let workspace = try TestWorkspace("manifest-lease")
        defer { workspace.remove() }
        let created = try access.createPackage(at: workspace.url("M.trcat", directory: true))
        created.lease.release()
        let error = caughtPhotoError {
            try access.writeManifest(CatalogManifest(catalogID: CatalogID()), to: created.paths, lease: created.lease)
        }
        #expect(error?.code == .permissionDenied)
        #expect(!FileManager.default.fileExists(atPath: created.paths.manifestURL.path(percentEncoded: false)))
    }

    @Test("Oversized, malformed or foreign manifests are rejected before use")
    func badManifests() throws {
        let workspace = try TestWorkspace("manifest-bad")
        defer { workspace.remove() }
        let created = try access.createPackage(at: workspace.url("M.trcat", directory: true))
        defer { created.lease.release() }
        let url = created.paths.manifestURL
        try Data(repeating: 0x20, count: CatalogManifest.maximumByteCount + 1).write(to: url)
        #expect(caughtPhotoError { _ = try access.readManifest(of: created.paths) }?.code == .integrityFailure)
        try Data("{not json".utf8).write(to: url)
        #expect(caughtPhotoError { _ = try access.readManifest(of: created.paths) }?.code == .integrityFailure)
        try Data(#"{"catalogID":"00112233-4455-6677-8899-aabbccddeeff","format":"other","layoutVersion":1}"#.utf8).write(to: url)
        #expect(caughtPhotoError { _ = try access.readManifest(of: created.paths) }?.detail == .notACatalog)
        try Data(#"{"catalogID":"00112233-4455-6677-8899-aabbccddeeff","format":"app.truongroom.catalog","layoutVersion":2}"#.utf8).write(to: url)
        #expect(caughtPhotoError { _ = try access.readManifest(of: created.paths) }?.detail == .newerCatalog(readOnlyAvailable: false))
    }

    @Test("existingPackage maps ENOENT, not-a-package and missing database")
    func existingPackageErrors() throws {
        let workspace = try TestWorkspace("existing")
        defer { workspace.remove() }
        #expect(caughtPhotoError { _ = try access.existingPackage(at: workspace.url("Nope.trcat", directory: true)) }?.code == .sourceUnavailable)
        let file = workspace.url("File.trcat")
        try Data().write(to: file)
        #expect(caughtPhotoError { _ = try access.existingPackage(at: file) }?.detail == .notACatalog)
        let empty = workspace.url("Empty.trcat", directory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        #expect(caughtPhotoError { _ = try access.existingPackage(at: empty) }?.detail == .incompleteCatalog)
    }

    @Test("chmod 000 on a package in TestWork maps to permissionDenied")
    func permissionDenied() throws {
        let workspace = try TestWorkspace("chmod")
        defer { workspace.remove() }
        let created = try access.createPackage(at: workspace.url("Locked.trcat", directory: true))
        created.lease.release()
        try Data("x".utf8).write(to: created.paths.databaseURL)
        let path = created.paths.packageURL.path(percentEncoded: false)
        #expect(chmod(path, 0o000) == 0)
        defer { chmod(path, 0o755) }
        let error = caughtPhotoError { _ = try access.existingPackage(at: created.paths.packageURL) }
        #expect(error?.code == .permissionDenied)
        let lockError = caughtPhotoError { _ = try access.acquireWriterLease(for: created.paths) }
        #expect(lockError?.code == .permissionDenied)
    }
}
