import Darwin
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// ADR-153 item 1: the allowed-root check of a UI-test run, and the package access behind it.
@Suite("ADR-153 allowed catalog root", .serialized)
struct ADR153CatalogRootGuardTests {
    /// `<workspace>/run` is the allowed root; `<workspace>/other` is next to it. Both by resolved path.
    private struct Fixture {
        let workspace: TestWorkspace
        let base: String
        var root: String { base + "/run" }
        var other: String { base + "/other" }
        var rootGuard: CatalogRootGuard { CatalogRootGuard(allowedRoot: root, runName: nil) }

        init(_ name: String) throws {
            workspace = try TestWorkspace(name)
            let resolved = try #require(realpath(workspace.root.path(percentEncoded: false), nil))
            defer { free(resolved) }
            base = String(cString: resolved)
            for folder in [root, other] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            }
        }

        func makePackage(_ path: String) throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: path + "/catalog.sqlite"))
            try Data().write(to: URL(fileURLWithPath: path + "/catalog.lock"))
        }

        func refuses(_ path: String, root: String?? = .none) -> Bool {
            let checker = root.map { CatalogRootGuard(allowedRoot: $0, runName: nil) } ?? rootGuard
            return caughtPhotoError { try checker.check(URL(fileURLWithPath: path, isDirectory: true)) }?.code == .unsupportedOperation
        }
    }

    @Test("Inside the root: an existing package, a new one, and one in a subfolder are accepted")
    func insideAccepted() throws {
        let f = try Fixture("root-inside")
        defer { f.workspace.remove() }
        try f.makePackage(f.root + "/Existing One.trcat")
        try f.makePackage(f.root + "/sub/Deep.trcat")
        #expect(!f.refuses(f.root + "/Existing One.trcat"))
        #expect(!f.refuses(f.root + "/New.trcat"))
        #expect(!f.refuses(f.root + "/sub/Deep.trcat"))
        #expect(!f.refuses(f.root + "/sub/New.trcat"))
        // A missing folder is no refusal: the file access gives its own error, and nothing can be made.
        #expect(!f.refuses(f.root + "/missing/deeper/New.trcat"))
        let access = RootGuardedCatalogPackageAccess(base: CatalogPackageFileAccess(), rootGuard: f.rootGuard)
        #expect(caughtPhotoError { _ = try access.createPackage(at: URL(fileURLWithPath: f.root + "/missing/New.trcat", isDirectory: true)) }?.code == .sourceUnavailable)
    }

    @Test("Outside the root: a sibling, a prefix sibling, the root itself, and its parent are refused")
    func outsideRefused() throws {
        let f = try Fixture("root-outside")
        defer { f.workspace.remove() }
        try f.makePackage(f.other + "/X.trcat")
        try f.makePackage(f.root + "2/X.trcat")
        for path in [f.other + "/X.trcat", f.other + "/New.trcat", f.root + "2/X.trcat", f.root, f.base, "/"] as [String] {
            #expect(f.refuses(path), "\(path)")
        }
        #expect(caughtPhotoError { try f.rootGuard.check(URL(string: "https://example.org/run/X.trcat")!) } != nil)
    }

    @Test("No root, an unusable root or one that overlaps the Pictures folder refuses everything")
    func unusableRoots() throws {
        let f = try Fixture("root-unusable")
        defer { f.workspace.remove() }
        try f.makePackage(f.root + "/X.trcat")
        try FileManager.default.createSymbolicLink(atPath: f.base + "/link", withDestinationPath: f.root)
        try Data().write(to: URL(fileURLWithPath: f.base + "/file"))
        for root in [nil, "", "/", "run", "~/run", f.root + "/..", f.base + "/absent", f.base + "/link", f.base + "/file"] as [String?] {
            #expect(f.refuses(f.root + "/X.trcat", root: .some(root)), "root \(root ?? "nil")")
        }
        #expect(f.refuses(f.base + "/link/X.trcat", root: .some(f.base + "/link")), "a symlinked root is not its own resolved path")
        try FileManager.default.createSymbolicLink(atPath: f.base + "/up", withDestinationPath: f.base)
        #expect(f.refuses(f.base + "/up/run/X.trcat", root: .some(f.base + "/up/run")), "nor is a root below a symlink")
        // The Pictures rule, with a stand-in home (never the user's own folder).
        let home = URL(fileURLWithPath: f.base + "/home", isDirectory: true)
        try f.makePackage(f.base + "/home/Pictures/TruongRoom/X.trcat")
        try f.makePackage(f.base + "/home/work/X.trcat")
        func refused(root: String, _ path: String) -> Bool {
            caughtPhotoError {
                try CatalogRootGuard(allowedRoot: root, runName: nil, realHomeDirectory: home).check(URL(fileURLWithPath: path, isDirectory: true))
            } != nil
        }
        let picture = f.base + "/home/Pictures/TruongRoom/X.trcat"
        for root in ["/home/Pictures/TruongRoom", "/home/Pictures", "/home/pictures", "/home", ""] {
            #expect(refused(root: f.base + root, picture), "\(root)")
        }
        #expect(refused(root: f.base + "/home/work/..", f.base + "/home/work/X.trcat"))
        #expect(!refused(root: f.base + "/home/work", f.base + "/home/work/X.trcat"), "control: an ordinary folder of the same home")
    }

    @Test("`..` is refused, not collapsed")
    func dotDot() throws {
        let f = try Fixture("root-dotdot")
        defer { f.workspace.remove() }
        try f.makePackage(f.other + "/X.trcat")
        try f.makePackage(f.root + "/X.trcat")
        #expect(CatalogRootGuard.components(f.root + "/../run/X.trcat") == nil)
        for tail in ["/../other/X.trcat", "/../run/X.trcat", "/./../other/X.trcat"] {
            // Built from text: URL(fileURLWithPath:) keeps `..`.
            #expect(f.refuses(f.root + tail), "\(tail)")
        }
        #expect(CatalogRootGuard.components("/a//b/./c/") == ["a", "b", "c"])
        #expect(CatalogRootGuard.components("relative/x") == nil)
        #expect(CatalogRootGuard.components("/a\u{0}b") == nil)
    }

    @Test("Symlinks: a linked package, a linked folder on the way, a dangling link and a linked entry inside are refused")
    func symlinks() throws {
        let f = try Fixture("root-symlink")
        defer { f.workspace.remove() }
        let files = FileManager.default
        try f.makePackage(f.other + "/X.trcat")
        try files.createSymbolicLink(atPath: f.root + "/Linked.trcat", withDestinationPath: f.other + "/X.trcat")
        try files.createSymbolicLink(atPath: f.root + "/dir", withDestinationPath: f.other)
        try files.createSymbolicLink(atPath: f.root + "/Dangling.trcat", withDestinationPath: f.other + "/None.trcat")
        try f.makePackage(f.root + "/Own.trcat")
        try files.createSymbolicLink(atPath: f.root + "/ToOwn.trcat", withDestinationPath: f.root + "/Own.trcat")
        #expect(!f.refuses(f.root + "/Own.trcat"))
        for tail in ["/ToOwn.trcat", "/Linked.trcat", "/dir/X.trcat", "/dir/New.trcat", "/Dangling.trcat"] {
            #expect(f.refuses(f.root + tail), "\(tail)")
        }
        // A link outside that points inside is outside by its text.
        try f.makePackage(f.root + "/Y.trcat")
        try files.createSymbolicLink(atPath: f.other + "/in", withDestinationPath: f.root)
        #expect(f.refuses(f.other + "/in/Y.trcat"))
        // A folder link inside that stays inside is accepted.
        try files.createDirectory(atPath: f.root + "/real", withIntermediateDirectories: false)
        try files.createSymbolicLink(atPath: f.root + "/inner", withDestinationPath: f.root + "/real")
        #expect(!f.refuses(f.root + "/inner/New.trcat"))
        for name in ["catalog.sqlite-wal", "staging", "artifacts", "recovery", "catalog-manifest.json"] {
            try f.makePackage(f.root + "/E.trcat")
            #expect(!f.refuses(f.root + "/E.trcat"))
            try files.createSymbolicLink(atPath: f.root + "/E.trcat/" + name, withDestinationPath: f.other)
            #expect(f.refuses(f.root + "/E.trcat"), "\(name)")
            try files.removeItem(atPath: f.root + "/E.trcat")
        }
        for name in ["catalog.sqlite", "catalog.lock"] {
            try f.makePackage(f.root + "/E.trcat")
            try files.removeItem(atPath: f.root + "/E.trcat/" + name)
            try files.createSymbolicLink(atPath: f.root + "/E.trcat/" + name, withDestinationPath: f.other + "/X.trcat/" + name)
            #expect(f.refuses(f.root + "/E.trcat"), "\(name)")
            try files.removeItem(atPath: f.root + "/E.trcat")
        }
    }

    @Test("Case variants: a variant of the root's own text is refused, inside or outside")
    func caseVariants() throws {
        let f = try Fixture("root-case")
        defer { f.workspace.remove() }
        try f.makePackage(f.root + "/X.trcat")
        try f.makePackage(f.other + "/X.trcat")
        #expect(f.refuses(f.base + "/RUN/X.trcat"))
        #expect(f.refuses(f.base.uppercased() + "/run/X.trcat"))
        #expect(f.refuses(f.base + "/OTHER/X.trcat"))
        #expect(!f.refuses(f.root + "/x.TRCAT"), "below the root, the volume decides: this is the same package on a case-insensitive volume")
        // A case variant of the Pictures folder is still the Pictures folder (stand-in home).
        let home = URL(fileURLWithPath: f.base + "/home", isDirectory: true)
        try f.makePackage(f.base + "/home/Pictures/X.trcat")
        let checker = CatalogRootGuard(allowedRoot: f.base + "/home/PICTURES", runName: nil, realHomeDirectory: home)
        #expect(caughtPhotoError { try checker.check(URL(fileURLWithPath: f.base + "/home/PICTURES/X.trcat")) } != nil)
    }

    @Test("The firmlinked /System/Volumes/Data spelling is the same place: accepted inside, refused outside")
    func firmlink() throws {
        let f = try Fixture("root-firmlink")
        defer { f.workspace.remove() }
        try f.makePackage(f.root + "/X.trcat")
        try f.makePackage(f.other + "/X.trcat")
        let prefix = "/System/Volumes/Data"
        try #require(f.base.hasPrefix("/Users/") || f.base.hasPrefix("/private/"))
        try #require(FileManager.default.fileExists(atPath: prefix + f.root + "/X.trcat"), "the firmlinked spelling exists")
        #expect(!f.refuses(prefix + f.root + "/X.trcat"))
        #expect(!f.refuses(prefix + f.root + "/New.trcat"))
        #expect(f.refuses(prefix + f.other + "/X.trcat"))
        // The Pictures rule sees through the firmlink spelling too (stand-in home).
        let home = URL(fileURLWithPath: f.base + "/home", isDirectory: true)
        try f.makePackage(f.base + "/home/Pictures/X.trcat")
        let checker = CatalogRootGuard(allowedRoot: prefix + f.base + "/home/Pictures", runName: nil, realHomeDirectory: home)
        #expect(caughtPhotoError { try checker.check(URL(fileURLWithPath: f.base + "/home/Pictures/X.trcat")) } != nil)
        #expect(f.refuses(prefix + "/Volumes/X/run/X.trcat", root: .some("/Volumes/X/run")), "text alone never accepts")
    }

    @Test("A disposable volume mounted inside the root is inside; the same volume is outside another root")
    func mountedVolume() throws {
        let f = try Fixture("root-mount")
        defer { f.workspace.remove() }
        let volume = try DisposableVolume(workspace: f.workspace, fileSystem: "APFS")
        defer { volume.detach() }
        let mounted = f.base + "/" + volume.mountPoint.lastPathComponent
        try f.makePackage(mounted + "/X.trcat")
        #expect(!f.refuses(mounted + "/X.trcat", root: .some(f.base)))
        #expect(!f.refuses(mounted + "/New.trcat", root: .some(f.base)))
        #expect(f.refuses(mounted + "/X.trcat"), "outside <base>/run")
    }

    @Test("/tmp and /private/tmp are the same place")
    func systemAliases() throws {
        let name = "adr153-\(UUID().uuidString.prefix(8))"
        let root = "/private/tmp/" + name
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let checker = CatalogRootGuard(allowedRoot: root, runName: nil)
        #expect(throws: Never.self) { try checker.check(URL(fileURLWithPath: "/tmp/\(name)/New.trcat")) }
        #expect(throws: Never.self) { try checker.check(URL(fileURLWithPath: "/private/tmp/\(name)/New.trcat")) }
        #expect(caughtPhotoError { try checker.check(URL(fileURLWithPath: "/tmp/New.trcat")) } != nil)
        // The text reads as the same place, but that folder does not exist: the path as given is what is resolved.
        try #require(!FileManager.default.fileExists(atPath: "/System/Volumes/Data/tmp"))
        #expect(caughtPhotoError { try checker.check(URL(fileURLWithPath: "/System/Volumes/Data/tmp/\(name)/New.trcat")) } != nil)
    }

    @Test("A refused location outside the root is never looked at: the text decides before any file-system call")
    func outsideNeverTouched() throws {
        let f = try Fixture("root-untouched")
        defer { f.workspace.remove() }
        // The outside folder cannot be searched; with a file-system call the refusal would be another one.
        chmod(f.other, 0)
        defer { chmod(f.other, 0o755) }
        let error = caughtPhotoError { try f.rootGuard.check(URL(fileURLWithPath: f.other + "/X.trcat")) }
        #expect(error?.safeDiagnostic.hasPrefix("UI-test mode: the location is outside the allowed root; refused") == true)
        #expect(error?.safeDiagnostic.contains("-TRUITestCatalogRoot") == true, "the refusal names the argument")
    }

    @Test("A folder that cannot be checked is a refusal")
    func unreadableParentRefused() throws {
        let f = try Fixture("root-unreadable")
        defer { f.workspace.remove() }
        try f.makePackage(f.root + "/locked/X.trcat")
        chmod(f.root + "/locked", 0)
        defer { chmod(f.root + "/locked", 0o755) }
        #expect(f.refuses(f.root + "/locked/X.trcat"))
        #expect(f.refuses(f.root + "/locked/New.trcat"))
    }

    @Test("Guarded package access: create, shape, lease, manifest and sweep are refused outside; nothing is made or taken")
    func guardedAccessRefuses() throws {
        let f = try Fixture("root-access")
        defer { f.workspace.remove() }
        let files = CatalogPackageFileAccess()
        let guarded = RootGuardedCatalogPackageAccess(base: files, rootGuard: f.rootGuard)
        let outside = URL(fileURLWithPath: f.other + "/X.trcat", isDirectory: true)
        let made = try files.createPackage(at: outside)
        try Data().write(to: made.paths.databaseURL)
        let staged = made.paths.stagingURL.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let before = try FileManager.default.subpathsOfDirectory(atPath: f.other).sorted()
        func refused(_ body: () throws -> Void) -> Bool { caughtPhotoError(body)?.safeDiagnostic.hasPrefix("UI-test mode: ") == true }
        for intent in [CatalogLocationIntent.createWritable, .openWritable, .openReadOnly] {
            #expect(refused { _ = try guarded.assessLocation(of: outside, intent: intent) })
        }
        #expect(refused { _ = try guarded.createPackage(at: URL(fileURLWithPath: f.other + "/New.trcat", isDirectory: true)) })
        #expect(refused { _ = try guarded.existingPackage(at: outside) })
        #expect(refused { _ = try guarded.readManifest(of: made.paths) })
        #expect(refused { try guarded.writeManifest(CatalogManifest(catalogID: CatalogID()), to: made.paths, lease: made.lease) })
        #expect(refused { _ = try guarded.sweepStaging(of: made.paths, lease: made.lease, olderThan: 0, now: Date(timeIntervalSinceNow: 999)) })
        #expect(made.lease.isHeld)
        made.lease.release()
        #expect(refused { _ = try guarded.acquireWriterLease(for: made.paths) })
        let lease = try files.acquireWriterLease(for: made.paths)
        #expect(lease.isHeld, "the refused acquire left the lock free")
        #expect(refused { try guarded.discardFailedCreation(CreatedCatalogPackage(paths: made.paths, lease: lease)) })
        #expect(!lease.isHeld)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: f.other).sorted() == before)
    }

    @Test("Guarded package access inside the root gives what the file access gives")
    func guardedAccessPassesThrough() throws {
        let f = try Fixture("root-pass")
        defer { f.workspace.remove() }
        let guarded = RootGuardedCatalogPackageAccess(base: CatalogPackageFileAccess(), rootGuard: f.rootGuard)
        let inside = URL(fileURLWithPath: f.root + "/In.trcat", isDirectory: true)
        let made = try guarded.createPackage(at: inside)
        #expect(try guarded.assessLocation(of: inside, intent: .createWritable)
            == CatalogPackageFileAccess().assessLocation(of: inside, intent: .createWritable))
        let manifest = CatalogManifest(catalogID: CatalogID())
        try guarded.writeManifest(manifest, to: made.paths, lease: made.lease)
        #expect(try guarded.readManifest(of: made.paths) == manifest)
        try Data().write(to: made.paths.databaseURL)
        #expect(try guarded.existingPackage(at: inside) == made.paths)
        _ = try guarded.sweepStaging(of: made.paths, lease: made.lease, olderThan: 0, now: Date())
        #expect(caughtPhotoError { _ = try guarded.acquireWriterLease(for: made.paths) }?.detail == .catalogInUse)
        made.lease.release()
        let again = try guarded.acquireWriterLease(for: made.paths)
        try FileManager.default.removeItem(at: made.paths.databaseURL)
        try guarded.discardFailedCreation(CreatedCatalogPackage(paths: made.paths, lease: again))
        #expect(!FileManager.default.fileExists(atPath: f.root + "/In.trcat"))
        #expect(caughtPhotoError { _ = try guarded.existingPackage(at: inside) }?.code == .sourceUnavailable, "the file access's own error")
    }
}
