import Darwin
import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoFiles

/// ADR-142 item 2: Find Adobe Lens Profiles on This Mac reads only Adobe's two Camera Raw lens-profile folders,
/// never through a link, never inside an application bundle (the Lightroom Classic bundle), and walks them
/// with the large bound. Every folder here is a disposable one under the temporary directory; nothing reads
/// the real Adobe folders (only their expected paths are compared).
@Suite("ADR-142 Adobe lens-profile folders", .serialized)
struct ADR142AdobeLensProfileFoldersTests {
    struct Scratch {
        let root: URL

        init(_ name: String) throws {
            root = FileManager.default.temporaryDirectory
                .appending(path: "ADR142Folders-\(name)-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        var path: String { root.path(percentEncoded: false).hasSuffix("/") ? String(root.path(percentEncoded: false).dropLast()) : root.path(percentEncoded: false) }

        func folder(_ relative: String) throws -> String {
            let url = root.appending(path: relative, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return path + "/" + relative
        }

        func write(_ relative: String, _ bytes: Data) throws {
            let url = root.appending(path: relative, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    /// ADR-142 item 8: `-TRAdobeLensProfilesRealAllUsers YES` selects the real all-users folder alone, and only in a UI-test
    /// run. Paths only: nothing here opens the real Adobe folders.
    @Test("The real-all-users flag is ignored outside the UI-test guard; under it only the all-users folder is considered")
    func realAllUsersFlag() {
        let standard = AdobeLensProfileFolders.standard().consideredPaths
        let container = "/Users/someone/Library/Containers/app.example/Data"
        // Outside the guard every launch argument is ignored: the standard two folders, whatever is passed.
        for (allUsers, currentUser, flag) in [(nil, nil, true), ("/tmp/a", nil, true), (nil, "/tmp/b", false), ("/tmp/a", "/tmp/b", true)] as [(String?, String?, Bool)] {
            let folders = AdobeLensProfileFolders.forLaunch(uiTestRun: false, fixtureAllUsers: allUsers, fixtureCurrentUser: currentUser,
                                                            realAllUsersOnly: flag, container: container)
            #expect(folders.consideredPaths == standard, "outside the guard: \(folders.consideredPaths)")
        }
        // Under the guard: the flag gives the real all-users folder alone (never this account's per-user folder).
        let real = AdobeLensProfileFolders.forLaunch(uiTestRun: true, fixtureAllUsers: nil, fixtureCurrentUser: nil, realAllUsersOnly: true,
                                                     container: container)
        #expect(real.consideredPaths == [AdobeLensProfileFolders.allUsersPath])
        #expect(real.requiredAncestor == nil)
        // Without the flag: the standard folders, as before; fixture paths win over the flag and stay container-bound.
        #expect(AdobeLensProfileFolders.forLaunch(uiTestRun: true, fixtureAllUsers: nil, fixtureCurrentUser: nil, realAllUsersOnly: false,
                                                  container: container).consideredPaths == standard)
        let fixture = AdobeLensProfileFolders.forLaunch(uiTestRun: true, fixtureAllUsers: container + "/fixture", fixtureCurrentUser: nil,
                                                        realAllUsersOnly: true, container: container)
        #expect(fixture.consideredPaths == [container + "/fixture"] && fixture.requiredAncestor == container)
    }

    @Test("The standard locator considers exactly the two Adobe Camera Raw folders: all users, and this account's real home")
    func standardPaths() {
        let folders = AdobeLensProfileFolders.standard(home: "/Users/example")
        #expect(folders.consideredPaths == [
            "/Library/Application Support/Adobe/CameraRaw/LensProfiles",
            "/Users/example/Library/Application Support/Adobe/CameraRaw/LensProfiles",
        ])
        #expect(!folders.consideredPaths.contains { $0.contains(".app") || $0.hasPrefix("/Applications") }, "never an application bundle")
        let located = AdobeLensProfileFolders.standard(home: "/Users/example/").candidates
        #expect(located.map(\.displayPath) == [
            "/Library/Application Support/Adobe/CameraRaw/LensProfiles", "~/Library/Application Support/Adobe/CameraRaw/LensProfiles",
        ], "the user's name is never shown")
        #expect(located.map(\.kind) == [.allUsers, .currentUser])
        // The real home folder is the account's (getpwuid), never a sandbox container.
        #expect(!AdobeLensProfileFolders.realHomeFolder().contains("/Library/Containers/"))
    }

    @Test("A folder is read only when it is a real folder at its own path: missing, a link, behind a linked ancestor, inside an .app, or a file are refused")
    func validation() throws {
        let scratch = try Scratch("validate")
        defer { scratch.remove() }
        let good = try scratch.folder("Adobe/CameraRaw/LensProfiles")
        #expect(AdobeLensProfileFolders.validate(good, requiredAncestor: nil) == nil)
        #expect(AdobeLensProfileFolders.validate(scratch.path + "/missing/LensProfiles", requiredAncestor: nil) == .notFound)
        // The folder itself is a link (for example to the Lightroom bundle's profiles): refused, never followed.
        let target = try scratch.folder("Adobe Lightroom Classic.app/Contents/Resources/LensProfiles")
        try FileManager.default.createSymbolicLink(atPath: scratch.path + "/linked", withDestinationPath: target)
        guard case .refused(let why)? = AdobeLensProfileFolders.validate(scratch.path + "/linked", requiredAncestor: nil) else {
            Issue.record("a linked folder must be refused")
            return
        }
        #expect(why.contains("symbolic link"))
        // An ancestor is a link: the expected path resolves elsewhere.
        try FileManager.default.createSymbolicLink(atPath: scratch.path + "/ancestor", withDestinationPath: try scratch.folder("elsewhere"))
        _ = try scratch.folder("elsewhere/LensProfiles")
        guard case .refused(let ancestorWhy)? = AdobeLensProfileFolders.validate(scratch.path + "/ancestor/LensProfiles", requiredAncestor: nil) else {
            Issue.record("a folder behind a linked ancestor must be refused")
            return
        }
        #expect(ancestorWhy.contains("symbolic link"))
        // Inside an application bundle (any component ending in .app): refused even when reached directly.
        guard case .refused(let bundleWhy)? = AdobeLensProfileFolders.validate(target, requiredAncestor: nil) else {
            Issue.record("a folder inside an .app must be refused")
            return
        }
        #expect(bundleWhy.contains("application bundle"))
        try scratch.write("plain-file", Data("x".utf8))
        #expect(AdobeLensProfileFolders.validate(scratch.path + "/plain-file", requiredAncestor: nil) == .refused("it is not a folder"))
        #expect(AdobeLensProfileFolders.validate("relative/LensProfiles", requiredAncestor: nil) == .refused("not an absolute path"))
    }

    @Test("The UI-test override is honoured only inside the required ancestor (the app's container); outside it is refused")
    func uiTestOverride() throws {
        let scratch = try Scratch("override")
        defer { scratch.remove() }
        let container = try scratch.folder("container")
        let inside = try scratch.folder("container/fixture/all")
        let outside = try scratch.folder("outside/user")
        let locations = AdobeLensProfileFolders.uiTestOverride(allUsers: inside, currentUser: outside, container: container).locate()
        #expect(locations.count == 2)
        #expect(locations[0].kind == .allUsers && locations[0].url != nil && locations[0].unavailable == nil)
        #expect(locations[1].kind == .currentUser && locations[1].url == nil && locations[1].unavailable == .refused("outside the app's own folder"))
        #expect(!locations.contains { $0.displayPath.contains(scratch.path) }, "display paths never name a real folder")
        // A standard locator's location for a missing folder carries no URL.
        let missing = AdobeLensProfileFolders(candidates: [.init(kind: .allUsers, path: scratch.path + "/none", displayPath: "x")], requiredAncestor: nil)
        #expect(missing.locate().first?.url == nil && missing.locate().first?.unavailable == .notFound)
    }

    @Test("The large walk bound reads Adobe-sized folders (more than 1,000 files) that the chosen bound stops at; links are never followed")
    func largeWalk() throws {
        let scratch = try Scratch("large")
        defer { scratch.remove() }
        let root = try scratch.folder("LensProfiles/1.0")
        for maker in 0..<3 {
            let folder = try scratch.folder("LensProfiles/1.0/Maker\(maker)")
            for index in 0..<400 {
                #expect(FileManager.default.createFile(atPath: folder + String(format: "/%04d.lcp", index), contents: Data("x".utf8)))
            }
        }
        try FileManager.default.createSymbolicLink(atPath: root + "/linked.lcp", withDestinationPath: root + "/Maker0/0000.lcp")
        try FileManager.default.createSymbolicLink(atPath: root + "/LinkedMaker", withDestinationPath: root + "/Maker1")
        let store = ImportedLensProfileStore(root: scratch.root.appending(path: "store", directoryHint: .isDirectory))
        let large = store.candidates(from: [URL(filePath: root, directoryHint: .isDirectory)], limits: .large)
        #expect(large.files.count == 1_200)
        #expect(large.rejected.map { "\($0.fileName):\($0.reason.rawValue)" }.sorted() == ["LinkedMaker:symlink", "linked.lcp:symlink"])
        let chosen = store.candidates(from: [URL(filePath: root, directoryHint: .isDirectory)])
        #expect(chosen.rejected.contains { $0.reason == .tooManyFiles } && chosen.files.count < 1_000, "S17b's chosen bound is unchanged")
        let tiny = store.candidates(from: [URL(filePath: root, directoryHint: .isDirectory)], limits: LensProfileWalkLimits(maximumEntries: 10, maximumDepth: 6))
        #expect(tiny.files.count < 10 && tiny.rejected.last?.reason == .tooManyFiles)
        let shallow = store.candidates(from: [URL(filePath: root, directoryHint: .isDirectory)], limits: LensProfileWalkLimits(maximumEntries: 20_000, maximumDepth: 1))
        #expect(shallow.files.isEmpty && shallow.rejected.filter { $0.reason == .tooDeep }.count == 3, "maker folders deeper than the bound are named once, never read")
    }
}
