import Darwin
import Foundation
import os
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// ADR-153 item 6 and the review of item 1 (F3, F7, F8, F10): the location check of a UI-test run, the
/// run's name, what a package may hold, the named backup volume and the file access behind the check.
@Suite("ADR-153 UI-test locations", .serialized)
struct ADR153LocationGuardTests {
    private struct Fixture {
        let workspace: TestWorkspace
        let base: String
        var root: String { base + "/run" }
        var other: String { base + "/other" }
        var catalogs: CatalogRootGuard { CatalogRootGuard(allowedRoot: root, runName: "run") }
        var locations: UITestLocationGuard { UITestLocationGuard(catalogs: catalogs, backupVolume: nil) }

        init(_ name: String) throws {
            workspace = try TestWorkspace(name)
            let resolved = try #require(realpath(workspace.root.path(percentEncoded: false), nil))
            defer { free(resolved) }
            base = String(cString: resolved)
            for folder in [root, other] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false) }
        }

        func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

        func refused(_ body: () throws -> Void) -> Bool { caughtPhotoError(body)?.safeDiagnostic.hasPrefix("UI-test mode: ") == true }

        func refuses(_ path: String) -> Bool { refused { try locations.check(url(path)) } }

        func makePackage(_ path: String) throws {
            for folder in ["artifacts/ab", "staging", "recovery"] {
                try FileManager.default.createDirectory(atPath: path + "/" + folder, withIntermediateDirectories: true)
            }
            for file in ["catalog.sqlite", "catalog.lock"] { try Data().write(to: URL(fileURLWithPath: path + "/" + file)) }
        }
    }

    @Test("F10: the root's last component must be the run's name; nil demands none")
    func runName() throws {
        let f = try Fixture("loc-run")
        defer { f.workspace.remove() }
        for (name, accepted) in [("run", true), ("RUN", false), ("other", false), ("", false), ("un", false)] as [(String, Bool)] {
            let checker = CatalogRootGuard(allowedRoot: f.root, runName: name)
            #expect((caughtPhotoError { try checker.check(f.url(f.root + "/X.trcat")) } == nil) == accepted, "\(name)")
        }
        // A sibling run as the root, and a folder inside the run.
        #expect(CatalogRootGuard(allowedRoot: f.other, runName: "run").rootURL == nil)
        try FileManager.default.createDirectory(atPath: f.root + "/sub", withIntermediateDirectories: false)
        #expect(CatalogRootGuard(allowedRoot: f.root + "/sub", runName: "run").rootURL == nil)
        #expect(CatalogRootGuard(allowedRoot: f.other, runName: nil).rootURL?.path(percentEncoded: false) == f.other + "/")
    }

    @Test("F7/F8: a first component beginning with a dot, and a `..` hidden by a combining mark, are refused by text")
    func oddSpellings() throws {
        let f = try Fixture("loc-odd")
        defer { f.workspace.remove() }
        #expect(CatalogRootGuard.components("/.nofollow" + f.root) == nil)
        #expect(CatalogRootGuard.components("/.vol/1/2") == nil)
        #expect(CatalogRootGuard(allowedRoot: "/.nofollow" + f.root, runName: "run").rootURL == nil)
        #expect(CatalogRootGuard.components("/a/run/../\u{301}x/Y") == nil)
        #expect(CatalogRootGuard.components("/a/\u{301}b") == ["a", "\u{301}b"], "split by bytes")
        #expect(CatalogRootGuard.components("/\u{301}a/b") == ["\u{301}a", "b"])
        let error = caughtPhotoError { try f.catalogs.check(f.url(f.root + "/../\u{301}x/Y.trcat")) }
        #expect(error?.safeDiagnostic.hasPrefix("UI-test mode: the location is not a plain absolute path") == true, "refused before any look")
    }

    /// Reader 2, finding 1: the parent of a new item and the walk over the ancestors went by Characters too.
    @Test("F8 in the parent: a name that begins with an Extend character does not hide its slash", arguments: ["\u{301}", "\u{FE0F}", "\u{200D}", "\u{20E3}"])
    func extendNames(mark: String) throws {
        let f = try Fixture("loc-extend")
        defer { f.workspace.remove() }
        let files = FileManager.default
        try files.createSymbolicLink(atPath: f.root + "/out", withDestinationPath: f.other)
        try files.createDirectory(atPath: f.other + "/d", withIntermediateDirectories: false)
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: false) }
        // Accepted outside, before the fix: a new item through a symlink that leads out.
        for name in ["new.csv", "X.trcat", "/new.csv"] {
            let path = f.root + "/out/" + mark + name
            #expect(f.refused { try f.locations.check(url(path)) }, "\(name)")
            #expect(f.refused { try f.locations.checkBackup(url(path)) }, "\(name)")
            #expect(f.refused { try f.catalogs.check(url(path)) }, "\(name)")
        }
        #expect(f.refused { try f.locations.check(url(f.root + "/out/d/" + mark + "x")) })
        let access = RootGuardedCatalogPackageAccess(base: CatalogPackageFileAccess(), rootGuard: f.catalogs)
        #expect(f.refused { _ = try access.createPackage(at: url(f.root + "/out/" + mark + "X.trcat")) })
        #expect(try files.contentsOfDirectory(atPath: f.other) == ["d"], "nothing was made through the link")
        // Refused inside, before the fix: a folder of the root with such a name.
        let folder = f.root + "/" + mark + "dir"
        try #require(mkdir(folder, 0o755) == 0)
        #expect(caughtPhotoError { try f.locations.check(url(folder + "/new.csv")) } == nil)
        #expect(caughtPhotoError { try f.locations.check(url(f.root + "/" + mark + "new.csv")) } == nil)
        try f.makePackage(folder + "/" + mark + "In.trcat")
        #expect(caughtPhotoError { try f.catalogs.check(url(folder + "/" + mark + "In.trcat")) } == nil)
        #expect(caughtPhotoError { try f.catalogs.checkContents(url(folder + "/" + mark + "In.trcat")) } == nil)
    }

    @Test("A location: inside is accepted, outside, the root itself, a link out and an unusable root are refused")
    func locations() throws {
        let f = try Fixture("loc-check")
        defer { f.workspace.remove() }
        let files = FileManager.default
        try files.createDirectory(atPath: f.root + "/in", withIntermediateDirectories: false)
        try files.createSymbolicLink(atPath: f.root + "/out", withDestinationPath: f.other)
        try files.createSymbolicLink(atPath: f.root + "/same", withDestinationPath: f.root + "/in")
        try files.createSymbolicLink(atPath: f.root + "/gone", withDestinationPath: f.other + "/none")
        for path in ["/gone", "/gone/x", "/gone/x/y", "/out/no/x", "/out/no/deeper/x"] { #expect(f.refuses(f.root + path), "\(path)") }
        try Data().write(to: URL(fileURLWithPath: f.root + "/file"))
        #expect(!f.refuses(f.root + "/file/x"), "below a file: nothing can be there, the use gives its own error")
        for path in ["/in", "/new.csv", "/in/new.xmp", "/same", "/no/x", "/in/no/deeper/x"] { #expect(!f.refuses(f.root + path), "\(path)") }
        for path in [f.root, f.base, f.other, f.other + "/x", f.root + "/out", f.root + "/out/x", f.root + "/../other",
                     f.root.uppercased() + "/in"] {
            #expect(f.refuses(path), "\(path)")
        }
        let none = UITestLocationGuard(catalogs: CatalogRootGuard(allowedRoot: nil, runName: "run"), backupVolume: nil)
        #expect(f.refused { try none.check(f.url(f.root + "/in")) })
        #expect(f.refused { try none.checkBackup(f.url(f.root + "/in")) })
        #expect(f.refused { try f.locations.checkBackup(f.url("/Volumes/Any")) }, "no volume named")
        #expect(caughtPhotoError { try f.locations.checkBackup(f.url(f.root + "/in")) } == nil)
    }

    /// Reader 2, N5.
    @Test("Below a file or a folder that may not be searched a location is judged by that file or folder; a catalog is refused")
    func belowTheUnreachable() throws {
        let f = try Fixture("loc-below")
        defer { f.workspace.remove() }
        let files = FileManager.default
        for folder in [f.root, f.other] {
            try files.createDirectory(atPath: folder + "/locked/sub", withIntermediateDirectories: true)
            try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/file"))
        }
        for name in ["locked", "locked/sub", "file"] {
            try files.createSymbolicLink(atPath: f.root + "/to-" + name.replacingOccurrences(of: "/", with: "-"), withDestinationPath: f.other + "/" + name)
        }
        for folder in [f.root, f.other] { chmod(folder + "/locked", 0) }
        defer { for folder in [f.root, f.other] { chmod(folder + "/locked", 0o755) } }
        for path in ["/locked/sub", "/locked/sub/a.jpg", "/locked/none", "/file/x", "/file/x/y"] {
            #expect(!f.refuses(f.root + path), "\(path)")
            #expect(caughtPhotoError { try f.locations.checkBackup(f.url(f.root + path)) } == nil, "\(path)")
            #expect(f.refused { try f.catalogs.check(f.url(f.root + path + ".trcat")) }, "\(path)")
        }
        for path in ["/to-locked", "/to-locked/a.jpg", "/to-locked-sub", "/to-locked-sub/a.jpg", "/to-file", "/to-file/x"] {
            #expect(f.refuses(f.root + path), "\(path)")
            #expect(f.refused { try f.locations.checkBackup(f.url(f.root + path)) }, "\(path)")
        }
        // Any other failure to find out stays a refusal.
        #expect(f.refuses(f.root + "/" + String(repeating: "a", count: 300)), "ENAMETOOLONG")
        // What the use says: its own error, not a UI-test refusal.
        let access = RootGuardedImportFileAccess(base: FileImportAccess(), locations: f.locations)
        for path in ["/locked/sub", "/file/x"] {
            let error = caughtPhotoError { _ = try access.preflight(sourceRoot: f.url(f.root + path), destinationRoot: nil, isCancelled: { false }) }
            #expect(error != nil && error?.safeDiagnostic.hasPrefix("UI-test mode: ") == false, "\(path)")
        }
    }

    /// Reader 2, N3.
    @Test("The root as a folder: nil for a symlink, a path through one, a file and nothing there")
    func rootAsAFolder() throws {
        let f = try Fixture("loc-root")
        defer { f.workspace.remove() }
        let files = FileManager.default
        for folder in ["/links", "/other/run", "/files"] { try files.createDirectory(atPath: f.base + folder, withIntermediateDirectories: false) }
        try files.createSymbolicLink(atPath: f.base + "/links/run", withDestinationPath: f.other)
        try files.createSymbolicLink(atPath: f.base + "/to-other", withDestinationPath: f.other)
        try Data().write(to: URL(fileURLWithPath: f.base + "/files/run"))
        #expect(f.catalogs.rootURL?.path(percentEncoded: false) == f.root + "/")
        for path in ["/links/run", "/to-other/run", "/files/run", "/none/run"] {
            #expect(CatalogRootGuard(allowedRoot: f.base + path, runName: "run").rootURL == nil, "\(path)")
        }
    }

    /// Reader 2, N2.
    @Test("Destinations below the root: a folder that is a symlink out is not looked at, adopted from or removed from")
    func destinationFolders() throws {
        let f = try Fixture("loc-dest")
        defer { f.workspace.remove() }
        let files = FileManager.default
        for folder in [f.root + "/dst", f.root + "/dst/in", f.other + "/out"] { try files.createDirectory(atPath: folder, withIntermediateDirectories: false) }
        try files.createSymbolicLink(atPath: f.root + "/dst/2026", withDestinationPath: f.other + "/out")
        let plain = FileImportAccess()
        let guarded = RootGuardedImportFileAccess(base: plain, locations: f.locations)
        let partial = ImportPaths.partialName(commandID: CommandID())
        for folder in [f.other + "/out", f.root + "/dst/in"] {
            try Data("photo".utf8).write(to: URL(fileURLWithPath: folder + "/a.jpg"))
            try Data("part".utf8).write(to: URL(fileURLWithPath: folder + "/" + partial))
        }
        let root = f.url(f.root + "/dst")
        let hash = try #require(try plain.readFacts(of: URL(fileURLWithPath: f.other + "/out/a.jpg"), hashContent: true, isCancelled: { false }).contentHash)
        func adopt(_ access: any ImportFileAccess, _ path: String) throws -> Bool {
            try access.adoptExisting(destinationRoot: root, relativePath: path, expectedHash: hash, isCancelled: { false }) != nil
        }
        // The control: the plain access follows the symlink.
        #expect(try plain.occupancy(root: root, relativePath: "2026/a.jpg") == .regularFile)
        #expect(try adopt(plain, "2026/a.jpg"))
        #expect(f.refused { _ = try guarded.occupancy(root: root, relativePath: "2026/a.jpg") })
        #expect(f.refused { _ = try adopt(guarded, "2026/a.jpg") })
        #expect(f.refused { _ = try guarded.removeOwnPartial(destinationRoot: root, relativePath: "2026/a.jpg", partialName: partial) })
        #expect(files.fileExists(atPath: f.other + "/out/" + partial), "not removed")
        // Inside, and in folders that do not exist yet, as without the check.
        #expect(try guarded.occupancy(root: root, relativePath: "in/a.jpg") == .regularFile)
        #expect(try guarded.occupancy(root: root, relativePath: "new/deeper/a.jpg") == .absent)
        #expect(try guarded.occupancy(root: root, relativePath: "a.jpg") == .absent)
        #expect(try adopt(guarded, "in/a.jpg"))
        #expect(try guarded.removeOwnPartial(destinationRoot: root, relativePath: "in/a.jpg", partialName: partial))
        #expect(!files.fileExists(atPath: f.root + "/dst/in/" + partial))
        #expect(try plain.removeOwnPartial(destinationRoot: root, relativePath: "2026/a.jpg", partialName: partial), "control")
    }

    /// Reader 2 of the follow-ups, F1: Synchronize Folder asks for the source folder in its parent.
    @Test("A folder directly in the root is found there; the root's siblings and parent, and a link out, are refused")
    func lookupInTheRoot() throws {
        let f = try Fixture("loc-lookup")
        defer { f.workspace.remove() }
        let files = FileManager.default
        try files.createDirectory(atPath: f.root + "/Photos", withIntermediateDirectories: false)
        try files.createSymbolicLink(atPath: f.root + "/out", withDestinationPath: f.other)
        try files.createSymbolicLink(atPath: f.root + "/up", withDestinationPath: f.base)
        try files.createSymbolicLink(atPath: f.root + "/self", withDestinationPath: f.root)
        let told = OSAllocatedUnfairLock<Int>(initialState: 0)
        let access = RootGuardedImportFileAccess(base: FileImportAccess(), locations: f.locations.reporting { _ in told.withLock { $0 += 1 } })
        #expect(try access.occupancy(root: f.url(f.root), relativePath: "Photos") == .other)
        #expect(try access.occupancy(root: f.url(f.root), relativePath: "none") == .absent)
        #expect(try access.occupancy(root: f.url(f.root + "/self"), relativePath: "Photos") == .other)
        #expect(told.withLock { $0 } == 0, "no refusal is told")
        for folder in [f.base, f.other, f.root + "/out", f.root + "/up", f.root + "/../other", f.base + "/run2"] {
            #expect(f.refused { _ = try access.occupancy(root: f.url(folder), relativePath: "Photos") }, "\(folder)")
        }
        #expect(told.withLock { $0 } == 6)
        // Nothing but a lookup: the root itself is no place to adopt from, write to or read below.
        #expect(f.refused { _ = try access.adoptExisting(destinationRoot: f.url(f.root), relativePath: "a.jpg", expectedHash: .zero153, isCancelled: { false }) })
        #expect(f.refused { _ = try access.removeOwnPartial(destinationRoot: f.url(f.root), relativePath: "a.jpg", partialName: ImportPaths.partialName(commandID: CommandID())) })
        #expect(f.refuses(f.root))
        // An unsafe path is the file access's own error.
        let unsafe = caughtPhotoError { _ = try access.occupancy(root: f.url(f.root + "/Photos"), relativePath: "../x") }
        #expect(unsafe?.code == .invalidInput)
    }

    @Test("F3: a hard-linked file or a symlink one level down is refused when the package is opened or leased")
    func packageContents() throws {
        let f = try Fixture("loc-contents")
        defer { f.workspace.remove() }
        let files = FileManager.default
        let package = f.root + "/X.trcat"
        let guarded = RootGuardedCatalogPackageAccess(base: CatalogPackageFileAccess(), rootGuard: f.catalogs)
        func opens() -> Bool { caughtPhotoError { _ = try guarded.existingPackage(at: f.url(package)) } == nil }
        func leases() -> Bool {
            do {
                try guarded.acquireWriterLease(for: CatalogPackagePaths(packageURL: f.url(package))).release()
                return true
            } catch { return false }
        }
        try f.makePackage(package)
        #expect(opens() && leases(), "control")
        for name in ["catalog.sqlite", "catalog.lock", "catalog.sqlite-wal", "catalog-manifest.json"] {
            try files.removeItem(atPath: package)
            try f.makePackage(package)
            let target = f.other + "/" + name
            try Data().write(to: URL(fileURLWithPath: target))
            try? files.removeItem(atPath: package + "/" + name)
            try #require(link(target, package + "/" + name) == 0)
            #expect(!opens() && !leases(), "hard-linked \(name)")
        }
        for name in ["artifacts/cd", "staging/x", "recovery/x"] {
            try files.removeItem(atPath: package)
            try f.makePackage(package)
            try files.createSymbolicLink(atPath: package + "/" + name, withDestinationPath: f.other)
            #expect(!opens() && !leases(), "symlink \(name)")
        }
        try files.removeItem(atPath: package)
        try f.makePackage(package)
        chmod(package + "/artifacts", 0)
        #expect(!opens() && !leases(), "a folder that cannot be listed")
        chmod(package + "/artifacts", 0o755)
        #expect(opens() && leases())
    }

    @Test("The named backup volume: mounted, named and identified; only for backups; nothing beside it")
    func backupVolume() throws {
        let f = try Fixture("loc-volume")
        defer { f.workspace.remove() }
        for (mount, uuid) in [(nil, UUID().uuidString), ("/Volumes/A", nil), ("/Volumes/A", "x"), ("/Volumes", UUID().uuidString),
                              ("/Volumes/A/b", UUID().uuidString), ("Volumes/A", UUID().uuidString), ("/tmp/A", UUID().uuidString),
                              ("/Volumes/A/", UUID().uuidString), ("/Volumes/..", UUID().uuidString)] as [(String?, String?)] {
            #expect(UITestLocationGuard.Volume(mountPoint: mount, uuid: uuid) == nil, "\(mount ?? "nil") \(uuid ?? "nil")")
        }
        let image = try ExFATVolume(workspace: f.workspace)
        defer { image.detach() }
        let mount = image.mountPoint.path(percentEncoded: false).hasSuffix("/")
            ? String(image.mountPoint.path(percentEncoded: false).dropLast()) : image.mountPoint.path(percentEncoded: false)
        let uuid = try #require(try image.mountPoint.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        func locations(_ mount: String, _ uuid: String) -> UITestLocationGuard {
            UITestLocationGuard(catalogs: f.catalogs, backupVolume: UITestLocationGuard.Volume(mountPoint: mount, uuid: uuid))
        }
        let named = locations(mount, uuid)
        for path in [mount, mount + "/New", mount + "/TruongRoom Backups"] {
            #expect(caughtPhotoError { try named.checkBackup(f.url(path)) } == nil, "\(path)")
            #expect(f.refused { try named.check(f.url(path)) }, "not for imports, exports or catalogs: \(path)")
        }
        #expect(caughtPhotoError { try locations(mount, uuid.lowercased()).checkBackup(f.url(mount)) } == nil)
        #expect(f.refused { try locations(mount, UUID().uuidString).checkBackup(f.url(mount)) }, "another UUID")
        let wrong = caughtPhotoError { try locations(mount, UUID().uuidString).checkBackup(f.url(mount)) }?.safeDiagnostic
        #expect(wrong?.contains("-TRUITestBackupVolumeUUID") == true, "\(wrong ?? "nil")")
        #expect(f.refused { try named.checkBackup(f.url(mount + "/../\u{301}a")) } && caughtPhotoError { try named.checkBackup(f.url(mount + "/\u{301}new")) } == nil)
        #expect(f.refused { try locations(mount + "X", uuid).checkBackup(f.url(mount)) }, "another name")
        #expect(f.refused { try named.checkBackup(f.url(mount + "X/a")) })
        #expect(f.refused { try named.checkBackup(f.url("/Volumes/" + mount.dropFirst("/Volumes/".count).lowercased() + "/New")) }, "another case of the name")
        #expect(f.refused { try named.checkBackup(f.url(mount + "/../x")) })
        #expect(f.refused { try named.checkBackup(f.url(f.other)) })
        #expect(caughtPhotoError { try named.checkBackup(f.url(mount + "/no/deeper/x")) } == nil, "a folder that is not there yet")
        image.detach()
        #expect(f.refused { try named.checkBackup(f.url(mount)) }, "not mounted")
    }

    @Test("A symlink on the named backup volume that leads off it is refused, also below it; one that stays is accepted")
    func backupVolumeSymlinks() throws {
        let f = try Fixture("loc-volume-link")
        defer { f.workspace.remove() }
        let name = "TRL" + String(UUID().uuidString.prefix(6))
        let image = f.base + "/link.dmg"
        let made = try DisposableVolume.hdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", name, "-type", "UDIF", image], cleanUp: URL(fileURLWithPath: image))
        try #require(made.status == 0, "\(made.output)")
        let attached = try DisposableVolume.hdiutil(["attach", "-nobrowse", "-noautoopen", image], cleanUp: nil)
        let mount = "/Volumes/" + name
        defer { _ = try? ExternalProcess.run("/usr/bin/hdiutil", ["detach", "-force", mount]) }
        try #require(attached.status == 0 && FileManager.default.fileExists(atPath: mount), "\(attached.output)")
        let uuid = try #require(try URL(fileURLWithPath: mount, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let named = UITestLocationGuard(catalogs: f.catalogs, backupVolume: UITestLocationGuard.Volume(mountPoint: mount, uuid: uuid))
        try FileManager.default.createDirectory(atPath: mount + "/real", withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: mount + "/out", withDestinationPath: f.other)
        try FileManager.default.createSymbolicLink(atPath: mount + "/same", withDestinationPath: mount + "/real")
        #expect(f.refused { try named.checkBackup(f.url(mount + "/out")) })
        #expect(f.refused { try named.checkBackup(f.url(mount + "/out/New")) })
        #expect(f.refused { try named.checkBackup(f.url(mount + "/out/\u{301}New")) })
        #expect(f.refused { try named.checkBackup(f.url(mount + "/out/no/deeper")) })
        try FileManager.default.createSymbolicLink(atPath: mount + "/gone", withDestinationPath: f.other + "/none")
        #expect(f.refused { try named.checkBackup(f.url(mount + "/gone/x")) })
        #expect(f.refused { try named.checkBackup(f.url(mount + "/gone")) }, "a dangling link is not a new item")
        #expect(caughtPhotoError { try named.checkBackup(f.url(mount + "/same/New")) } == nil)
        try Data().write(to: URL(fileURLWithPath: mount + "/file"))
        #expect(caughtPhotoError { try named.checkBackup(f.url(mount + "/file/x")) } == nil, "below a file: the use gives its own error")
        try FileManager.default.createSymbolicLink(atPath: mount + "/to-file", withDestinationPath: f.root + "/../other/file")
        try Data().write(to: URL(fileURLWithPath: f.other + "/file"))
        #expect(f.refused { try named.checkBackup(f.url(mount + "/to-file/x")) })
    }

    @Test("Import files: source and destination outside are refused, nothing is written; inside passes through")
    func importFiles() throws {
        let f = try Fixture("loc-import")
        defer { f.workspace.remove() }
        let access = RootGuardedImportFileAccess(base: FileImportAccess(), locations: f.locations)
        for folder in [f.root, f.other] {
            for name in ["src", "dst"] { try FileManager.default.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: false) }
            try Data("photo".utf8).write(to: URL(fileURLWithPath: folder + "/src/a.jpg"))
        }
        let (inside, outside) = (f.url(f.root), f.url(f.other))
        func at(_ base: URL, _ name: String) -> URL { base.appending(path: name) }
        let hash = SHA256Digest.zero153
        func transfer(_ from: URL, _ to: URL) throws {
            _ = try access.transfer(source: at(from, "src/a.jpg"), expectedHash: nil, destinationRoot: at(to, "dst"), relativePath: "a.jpg",
                                    partialName: ImportPaths.partialName(commandID: CommandID()), allowClone: false, isCancelled: { false })
        }
        #expect(f.refused { _ = try access.preflight(sourceRoot: at(outside, "src"), destinationRoot: nil, isCancelled: { false }) })
        #expect(f.refused { _ = try access.preflight(sourceRoot: at(inside, "src"), destinationRoot: at(outside, "dst"), isCancelled: { false }) })
        #expect(f.refused { try access.enumerate(sourceRoot: at(outside, "src"), chunkSize: 8, isCancelled: { false }, deliver: { _ in }) })
        #expect(f.refused { try transfer(outside, inside) })
        #expect(f.refused { try transfer(inside, outside) })
        #expect(f.refused { _ = try access.occupancy(root: at(outside, "dst"), relativePath: "a.jpg") })
        #expect(f.refused { _ = try access.adoptExisting(destinationRoot: at(outside, "src"), relativePath: "a.jpg", expectedHash: hash, isCancelled: { false }) })
        #expect(f.refused { _ = try access.removeOwnPartial(destinationRoot: at(outside, "dst"), relativePath: "a.jpg", partialName: ".x.partial") })
        for base in [inside, outside] { #expect(try FileManager.default.contentsOfDirectory(atPath: at(base, "dst").path(percentEncoded: false)).isEmpty) }
        _ = try access.preflight(sourceRoot: at(inside, "src"), destinationRoot: at(inside, "dst"), isCancelled: { false })
        var found = 0
        try access.enumerate(sourceRoot: at(inside, "src"), chunkSize: 8, isCancelled: { false }, deliver: { found += $0.count })
        #expect(found == 1)
        #expect(caughtPhotoError { try transfer(inside, inside) } == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: at(inside, "dst").path(percentEncoded: false)) == ["a.jpg"])
    }

    @Test("Export files and subfolders: outside is refused before anything is created; inside passes through")
    func exportFiles() throws {
        let f = try Fixture("loc-export")
        defer { f.workspace.remove() }
        let access = RootGuardedOutputFileAccess(base: AtomicOutputWriter(), locations: f.locations)
        let roots = RootGuardedOutputRootAccess(base: OutputRootAccess(), locations: f.locations)
        for folder in [f.root, f.other] { try FileManager.default.createDirectory(atPath: folder + "/dst", withIntermediateDirectories: false) }
        let (inside, outside) = (f.url(f.root + "/dst"), f.url(f.other + "/dst"))
        let name = ".truongroom-export-\(UUID().uuidString.lowercased()).tmp"
        #expect(f.refused { _ = try access.destinationFacts(outside) })
        #expect(f.refused { _ = try access.existingNames(in: outside, limit: 10) })
        #expect(f.refused { _ = try access.createTemporary(in: outside, name: name) })
        #expect(f.refused { _ = try access.promoteLeftover(temporaryName: name, to: "a.jpg", in: outside) })
        #expect(f.refused { try access.syncFolder(outside) })
        #expect(f.refused { _ = try access.removeOwnTemporaries(in: outside, tokens: [UUID()]) })
        #expect(f.refused { _ = try access.fileFacts(name: "a.jpg", in: outside) })
        #expect(f.refused { _ = try roots.prepareSubfolder("a/b", in: outside) })
        #expect(f.refused { _ = try roots.existingSubfolder("a", in: outside) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.other + "/dst").isEmpty)
        _ = try access.destinationFacts(inside)
        #expect(try access.existingNames(in: inside, limit: 10).isEmpty)
        #expect(try access.fileFacts(name: "a.jpg", in: inside) == nil)
        try access.syncFolder(inside)
        _ = try roots.prepareSubfolder("a/b", in: inside)
        #expect(FileManager.default.fileExists(atPath: f.root + "/dst/a/b"))
        #expect(try roots.existingSubfolder("a", in: inside) != nil)
    }

    @Test("Folder operations: rename and new folder outside are refused; inside passes through")
    func folderFiles() throws {
        let f = try Fixture("loc-folders")
        defer { f.workspace.remove() }
        let access = RootGuardedFolderFileAccess(base: FolderOperations(), locations: f.locations)
        for folder in [f.root, f.other] { try FileManager.default.createDirectory(atPath: folder + "/r/a", withIntermediateDirectories: true) }
        #expect(f.refused { try access.rename(root: f.url(f.other + "/r"), from: "a", to: "b", afterRename: {}) })
        #expect(f.refused { try access.createFolder(root: f.url(f.other + "/r"), relativePath: "c", afterCreate: {}) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.other + "/r") == ["a"])
        try access.rename(root: f.url(f.root + "/r"), from: "a", to: "b", afterRename: {})
        try access.createFolder(root: f.url(f.root + "/r"), relativePath: "c", afterCreate: {})
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root + "/r").sorted() == ["b", "c"])
    }

    @Test("Backup files: every destination, chain, staging and set outside is refused; nothing is created; inside passes through")
    func backupFiles() throws {
        let f = try Fixture("loc-backup")
        defer { f.workspace.remove() }
        let access = RootGuardedBackupDestinationAccess(base: BackupSetFiles(), locations: f.locations)
        for folder in [f.root, f.other] { try FileManager.default.createDirectory(atPath: folder + "/dst", withIntermediateDirectories: false) }
        let outside = f.url(f.other + "/dst")
        let chain = BackupChainLocation(destination: outside, chain: f.url(f.other + "/dst/chain"))
        let id = BackupID()
        let entry = BackupSetEntry(name: BackupSetName(createdAt: Date(), backupID: id), url: f.url(f.other + "/dst/set"))
        let paths = try CatalogPackagePaths(packageURL: f.url(f.root + "/X.trcat"))
        #expect(f.refused { _ = try access.assess(destination: outside, catalogPackage: nil) })
        #expect(f.refused { _ = try access.probeVolume(at: outside) })
        #expect(f.refused { _ = try access.chain(in: outside, catalogID: CatalogID(), catalogName: "X", create: true) })
        #expect(f.refused { _ = try access.listSets(in: chain) })
        #expect(f.refused { _ = try access.discoverSets(under: outside) })
        #expect(f.refused { _ = try access.prepareStaging(in: chain, backupID: id) })
        #expect(f.refused { _ = try access.sealDatabase(in: outside) })
        #expect(f.refused { _ = try access.checkDatabaseSeal(in: outside) })
        #expect(f.refused {
            _ = try access.copyArtifacts([], into: outside, livePackage: paths, previousSet: nil, volume: .apfs, isCancelled: { false },
                                         progress: { _, _ in }, afterFirst: {})
        })
        #expect(f.refused { _ = try access.writeManifest(Data(), into: outside) })
        #expect(f.refused { _ = try access.readManifest(in: outside) })
        #expect(f.refused { _ = try access.checkSetFiles(in: outside, rows: [], codecs: [:], lockedFileModes: true, isCancelled: { false }) })
        #expect(f.refused { _ = try access.publish(staging: f.url(f.root + "/dst"), in: chain, as: entry.name, volume: .apfs) })
        #expect(f.refused { _ = try access.publish(staging: outside, in: BackupChainLocation(destination: f.url(f.root), chain: f.url(f.root + "/dst")), as: entry.name, volume: .apfs) })
        #expect(f.refused { _ = try access.publishedSet(in: chain, backupID: id) })
        #expect(f.refused { _ = try access.cleanStaging(in: chain, backupID: id) })
        #expect(f.refused { _ = try access.cleanStaleStaging(in: chain, except: nil) })
        #expect(f.refused { _ = try access.retire(entry, in: BackupChainLocation(destination: f.url(f.root), chain: f.url(f.root + "/dst")), volume: .apfs, afterRename: {}) })
        #expect(f.refused { _ = try access.retire(BackupSetEntry(name: entry.name, url: f.url(f.root + "/dst")), in: chain, volume: .apfs, afterRename: {}) })
        #expect(f.refused { _ = try access.finishTrash(in: chain) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.other + "/dst").isEmpty)
        let inside = f.url(f.root + "/dst")
        _ = try access.assess(destination: inside, catalogPackage: nil)
        let made = try #require(try access.chain(in: inside, catalogID: CatalogID(), catalogName: "X", create: true))
        #expect(try access.listSets(in: made).isEmpty)
        #expect(try access.discoverSets(under: inside).isEmpty)
        _ = try access.prepareStaging(in: made, backupID: id)
    }

    /// The review's P1. The folder outside stands in for a root a Lightroom catalog records (never the user's own).
    @Test("A Lightroom catalog's recorded folders: outside they do not exist for the app, no entitlement counts, the catalog must be inside")
    func lightroomRecordedFolders() throws {
        let f = try Fixture("loc-lightroom")
        defer { f.workspace.remove() }
        for folder in [f.root, f.other] {
            try FileManager.default.createDirectory(atPath: folder + "/photos", withIntermediateDirectories: false)
            try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/photos/a.CR3"))
            try (Data("SQLite format 3".utf8) + [0] + Data(repeating: 0, count: 4080)).write(to: URL(fileURLWithPath: folder + "/C.lrcat"))
        }
        let plain = LightroomStaging(entitledFolders: [f.other])
        let guarded = RootGuardedLightroomStaging(base: plain, locations: f.locations)
        #expect(plain.folderExists(at: f.url(f.other + "/photos")) && !guarded.folderExists(at: f.url(f.other + "/photos")))
        #expect(plain.folderExists(at: f.url(f.root + "/../other/photos")) && !guarded.folderExists(at: f.url(f.root + "/../other/photos")), "a relative path that climbs out")
        #expect(guarded.folderExists(at: f.url(f.root + "/photos")))
        #expect(plain.existingFileCount(in: f.url(f.other + "/photos"), relativePaths: ["a.CR3"]) == 1)
        #expect(guarded.existingFileCount(in: f.url(f.other + "/photos"), relativePaths: ["a.CR3"]) == 0)
        #expect(guarded.existingFileCount(in: f.url(f.root + "/photos"), relativePaths: ["a.CR3"]) == 1)
        #expect(!plain.recordedPathAccess().entitledFolders.isEmpty && guarded.recordedPathAccess().entitledFolders.isEmpty)
        #expect(guarded.recordedPathAccess().homeDirectory == plain.recordedPathAccess().homeDirectory)
        #expect(guarded.recordedPathAccess().grantedFolders == plain.recordedPathAccess().grantedFolders)
        #expect(f.refused { _ = try guarded.stage(catalog: URL(fileURLWithPath: f.other + "/C.lrcat"), stagingRoot: f.url(f.root + "/st"), isCancelled: { false }) })
        let staged = try guarded.stage(catalog: URL(fileURLWithPath: f.root + "/C.lrcat"), stagingRoot: f.url(f.root + "/st"), isCancelled: { false })
        #expect(f.refused { _ = try guarded.currentSourceFiles(catalog: URL(fileURLWithPath: f.other + "/C.lrcat"), like: staged, isCancelled: { false }) })
        _ = try guarded.currentSourceFiles(catalog: URL(fileURLWithPath: f.root + "/C.lrcat"), like: staged, isCancelled: { false })
        guarded.removeStaging(staged)
        // Reader 2, findings 5 and 6: refused and told before any look; a file behind a symlink inside does not count.
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let telling = RootGuardedLightroomStaging(base: plain, locations: f.locations.reporting { text in told.withLock { $0.append(text) } })
        #expect(telling.refusesFolder(at: f.url(f.other + "/photos")) && !telling.refusesFolder(at: f.url(f.root + "/photos")))
        #expect(!plain.refusesFolder(at: f.url(f.other + "/photos")))
        #expect(told.withLock { $0.count } == 1)
        try FileManager.default.createSymbolicLink(atPath: f.root + "/photos/sub", withDestinationPath: f.other + "/photos")
        #expect(plain.existingFileCount(in: f.url(f.root + "/photos"), relativePaths: ["a.CR3", "sub/a.CR3"]) == 2)
        #expect(guarded.existingFileCount(in: f.url(f.root + "/photos"), relativePaths: ["a.CR3", "sub/a.CR3"]) == 1)
    }

    @Test("Reads below a checked folder: a file behind a symlink that leads out is not hashed, its headers and sidecar are not read")
    func readsThroughSymlinks() throws {
        struct Headers: SourceMetadataReader {
            let asked: OSAllocatedUnfairLock<[String]>
            func readMetadata(at url: URL) -> SourceMetadataResult {
                asked.withLock { $0.append(url.lastPathComponent) }
                return .unsupported(.notAPhoto)
            }
        }
        let f = try Fixture("loc-reads")
        defer { f.workspace.remove() }
        for folder in [f.root + "/in", f.other + "/out"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            for name in ["a.CR3", "a.xmp"] { try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/" + name)) }
        }
        try FileManager.default.createSymbolicLink(atPath: f.root + "/in/sub", withDestinationPath: f.other + "/out")
        try FileManager.default.createSymbolicLink(atPath: f.root + "/in/same", withDestinationPath: f.root + "/in")
        let files = RootGuardedImportFileAccess(base: FileImportAccess(), locations: f.locations)
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let headers = RootGuardedSourceMetadataReader(base: Headers(asked: asked), locations: f.locations)
        let sidecars = RootGuardedSidecarFileReading(base: FileImportAccess(), locations: f.locations)
        func file(_ path: String) -> URL { URL(fileURLWithPath: f.root + "/in/" + path, isDirectory: false) }
        #expect(caughtPhotoError { _ = try FileImportAccess().readFacts(of: file("sub/a.CR3"), hashContent: true, isCancelled: { false }) } == nil, "control")
        #expect(f.refused { _ = try files.readFacts(of: file("sub/a.CR3"), hashContent: true, isCancelled: { false }) })
        #expect(headers.readMetadata(at: file("sub/a.CR3")) == .unsupported(.unreadable) && asked.withLock { $0.isEmpty })
        #expect((try? FileImportAccess().readSidecar(at: file("sub/a.xmp"), maximumBytes: 10)) != nil, "control")
        #expect(throws: SidecarFileReadError.self) { _ = try sidecars.readSidecar(at: file("sub/a.xmp"), maximumBytes: 10) }
        for path in ["a.CR3", "same/a.CR3"] {
            #expect(try files.readFacts(of: file(path), hashContent: true, isCancelled: { false }).contentHash != nil)
            #expect(headers.readMetadata(at: file(path)) == .unsupported(.notAPhoto))
        }
        #expect(asked.withLock { $0.count } == 2)
        // The export's headers (the watermark preview reads them without a check before it).
        struct OutputHeaders: OutputMetadataReader {
            func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata { OutputMetadata(software: "read") }
            func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata { OutputMetadata(software: "read in full") }
        }
        let output = RootGuardedOutputMetadataReader(base: OutputHeaders(), locations: f.locations)
        for (path, short, full) in [("a.CR3", "read", "read in full"), ("sub/a.CR3", "s", "s")] {
            #expect(output.read(sourceAt: file(path), policy: .copyrightAndCapture, software: "s").software == short)
            #expect(output.read(sourceAt: file(path), settings: .defaults(for: .copyrightAndCapture), software: "s").software == full)
        }
        _ = try sidecars.readSidecar(at: file("a.xmp"), maximumBytes: 10)
    }

    @Test("The files next to a Lightroom catalog: a previews folder or a file behind a symlink that leads out is not there")
    func lightroomSideFiles() throws {
        let f = try Fixture("loc-media")
        defer { f.workspace.remove() }
        let names = try #require(LightroomMediaPaths.previewsFolderName(catalogFileName: "C.lrcat"))
        let smart = try #require(LightroomMediaPaths.smartPreviewsFolderName(catalogFileName: "C.lrcat"))
        for name in [names, smart] {
            try FileManager.default.createDirectory(atPath: f.other + "/" + name + "/1", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: f.root + "/" + name + "/1", withIntermediateDirectories: true)
            for folder in [f.other, f.root] { try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/" + name + "/1/p.bin")) }
            try FileManager.default.createSymbolicLink(atPath: f.root + "/" + name + "/out", withDestinationPath: f.other + "/" + name)
            try FileManager.default.createDirectory(atPath: f.root + "/linked", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: f.root + "/linked/" + name, withDestinationPath: f.other + "/" + name)
        }
        let plain = LightroomSideFiles()
        let guarded = RootGuardedLightroomMediaFiles(base: plain, locations: f.locations)
        let (inside, linked) = (f.url(f.root), f.url(f.root + "/linked"))
        #expect(try plain.readPreviewLevel(catalogFolder: inside, catalogFileName: "C.lrcat", relativePath: "out/1/p.bin").count == 1, "control")
        #expect(f.refused { _ = try guarded.readPreviewLevel(catalogFolder: inside, catalogFileName: "C.lrcat", relativePath: "out/1/p.bin") })
        #expect(f.refused { _ = try guarded.readPreviewLevel(catalogFolder: linked, catalogFileName: "C.lrcat", relativePath: "1/p.bin") })
        #expect(try guarded.readPreviewLevel(catalogFolder: inside, catalogFileName: "C.lrcat", relativePath: "1/p.bin").count == 1)
        #expect(f.refused { _ = try guarded.readSmartPreview(catalogFolder: inside, catalogFileName: "C.lrcat", relativePath: "out/1/p.bin") })
        #expect(try guarded.readSmartPreview(catalogFolder: inside, catalogFileName: "C.lrcat", relativePath: "1/p.bin")?.count == 1)
        // A linked folder itself is refused by the plain files too; a catalog folder that is a link is not.
        try FileManager.default.createSymbolicLink(atPath: f.root + "/elsewhere", withDestinationPath: f.other)
        let elsewhere = f.url(f.root + "/elsewhere")
        #expect(plain.hasSmartPreviewsFolder(catalogFolder: elsewhere, catalogFileName: "C.lrcat"), "control")
        #expect(!guarded.hasSmartPreviewsFolder(catalogFolder: elsewhere, catalogFileName: "C.lrcat"))
        #expect(guarded.hasSmartPreviewsFolder(catalogFolder: inside, catalogFileName: "C.lrcat"))
        // The database behind the linked folder is a readable one for the plain files, and absent for the guarded ones.
        try (Data("SQLite format 3".utf8) + [0] + Data(repeating: 0, count: 4080)).write(to: URL(fileURLWithPath: f.other + "/" + names + "/previews.db"))
        func staged(_ files: any LightroomMediaFiles, _ folder: String) throws -> Bool {
            try FileManager.default.createDirectory(atPath: f.root + "/" + folder, withIntermediateDirectories: false)
            let result = try files.stagePreviewsDatabase(catalogFolder: linked, catalogFileName: "C.lrcat", into: f.url(f.root + "/" + folder), isCancelled: { false })
            if case .success = result { return true } else { return false }
        }
        // A catalog with no previews next to it: absent, and no refusal is told.
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let telling = RootGuardedLightroomMediaFiles(base: plain, locations: f.locations.reporting { text in told.withLock { $0.append(text) } })
        try FileManager.default.createDirectory(atPath: f.root + "/bare", withIntermediateDirectories: false)
        let bare = f.url(f.root + "/bare")
        if case .failure(let reason) = try telling.stagePreviewsDatabase(catalogFolder: bare, catalogFileName: "C.lrcat", into: bare, isCancelled: { false }) {
            #expect(reason == .absent)
        } else { Issue.record("staged") }
        #expect(!telling.hasSmartPreviewsFolder(catalogFolder: bare, catalogFileName: "C.lrcat"))
        #expect(try telling.readSmartPreview(catalogFolder: bare, catalogFileName: "C.lrcat", relativePath: "1/2/p.dng") == nil)
        #expect(told.withLock { $0 }.isEmpty)
        #expect(try staged(plain, "s1"))
        #expect(try !staged(guarded, "s2"))
    }

    @Test("Every refusal is told, with the argument's name; a question and an accepted place are not")
    func refusalsAreTold() throws {
        let f = try Fixture("loc-told")
        defer { f.workspace.remove() }
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let locations = f.locations.reporting { text in told.withLock { $0.append(text) } }
        #expect(!locations.isInside(f.url(f.other)) && locations.isInside(f.url(f.root + "/x")))
        try locations.check(f.url(f.root + "/x"))
        try locations.checkBackup(f.url(f.root + "/x"))
        #expect(told.withLock { $0 }.isEmpty)
        #expect(f.refused { try locations.check(f.url(f.other)) })
        #expect(f.refused { try locations.checkBackup(f.url(f.other)) })
        #expect(f.refused { try locations.backupGuard(f.url(f.other)) })
        let bookmark = try SecurityScopedSourceAccess().makeBookmark(for: f.url(f.other), readOnly: true)
        #expect(f.refused { _ = try SecurityScopedSourceAccess(locationGuard: locations.backupGuard).resolve(bookmark) })
        // Catalogs too: the guard itself and the package access made of it.
        let package = f.url(f.other + "/X.trcat")
        #expect(f.refused { try locations.catalogs.check(package) })
        #expect(f.refused { try locations.catalogs.locationGuard(package) })
        #expect(f.refused { try locations.catalogs.checkContents(package) })
        let access = RootGuardedCatalogPackageAccess(base: CatalogPackageFileAccess(), rootGuard: locations.catalogs)
        #expect(f.refused { _ = try access.createPackage(at: package) })
        try locations.catalogs.check(f.url(f.root + "/New.trcat"))
        let texts = told.withLock { $0 }
        #expect(texts.count == 8 && texts.allSatisfy { $0.contains("-TRUITestCatalogRoot") && !$0.contains("nothing was") }, "\(texts)")
        // A backup place or a bookmark names the volume's arguments too, the others do not.
        #expect(texts.map { $0.contains("-TRUITestBackupVolume and -TRUITestBackupVolumeUUID") } == [false, true, true, true, false, false, false, false])
    }

    @Test("Bookmarks: one that leads outside is refused; without a guard it resolves")
    func bookmarks() throws {
        let f = try Fixture("loc-bookmark")
        defer { f.workspace.remove() }
        let plain = SecurityScopedSourceAccess()
        let guarded = SecurityScopedSourceAccess(locationGuard: f.locations.backupGuard)
        try FileManager.default.createDirectory(atPath: f.root + "/a", withIntermediateDirectories: false)
        let outside = try plain.makeBookmark(for: f.url(f.other), readOnly: true)
        let inside = try plain.makeBookmark(for: f.url(f.root + "/a"), readOnly: true)
        #expect(f.refused { _ = try guarded.resolve(outside) })
        #expect(f.refused { _ = try guarded.makeBookmark(for: f.url(f.other), readOnly: true) })
        #expect(caughtPhotoError { _ = try guarded.makeBookmark(for: f.url(f.root + "/a"), readOnly: true) } == nil)
        #expect(caughtPhotoError { _ = try plain.resolve(outside) } == nil)
        #expect(caughtPhotoError { _ = try guarded.resolve(inside) } == nil)
        // A moved folder makes the bookmark stale: refused before its scope is begun and a new one is made.
        let moved = try plain.makeBookmark(for: f.url(f.root + "/a"), readOnly: true)
        try FileManager.default.moveItem(atPath: f.root + "/a", toPath: f.other + "/a")
        #expect(f.refused { _ = try guarded.resolve(moved) })
    }
}

private extension SHA256Digest {
    static var zero153: SHA256Digest { try! SHA256Digest(bytes: [UInt8](repeating: 0, count: 32)) }
}
