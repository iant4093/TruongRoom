import Foundation
import Testing
import PhotoApplication

/// Follow-up round 2 (app item 2): Save Report never writes inside the Lightroom catalog's folder, a `.lrdata` package
/// or a Smart Previews package. The pure rule on resolved paths, then the URL form (symbolic links, the folder found by
/// the catalog's file name) on a temporary tree that holds no Lightroom data (empty files with Lightroom-like names).
struct S23bLightroomReportDestinationTests {
    typealias Rule = LightroomReportDestination

    @Test("inside the catalog's folder at any depth is refused; beside it or in a sibling with a shared prefix is not")
    func catalogFolderAtAnyDepth() {
        let folder = ["/Volumes/Photos/Lightroom"]
        for path in ["/Volumes/Photos/Lightroom/report.csv", "/Volumes/Photos/Lightroom/a/b/c/report.csv"] {
            #expect(Rule.isRefused(resolvedDestination: path, catalogFolderPaths: folder, caseSensitive: false), "\(path)")
        }
        for path in ["/Volumes/Photos/report.csv", "/Volumes/Photos/Lightroom Exports/report.csv", "/Volumes/Photos/Lightroo/report.csv"] {
            #expect(!Rule.isRefused(resolvedDestination: path, catalogFolderPaths: folder, caseSensitive: false), "\(path)")
        }
        // No known folder and no package: allowed.
        #expect(!Rule.isRefused(resolvedDestination: "/Users/someone/Desktop/report.csv", catalogFolderPaths: [], caseSensitive: false))
    }

    @Test("any .lrdata component is refused (previews, Smart Previews, helper), with or without a known catalog folder")
    func packages() {
        for path in [
            "/Volumes/Photos/Lightroom/Catalog Previews.lrdata/report.csv",
            "/Elsewhere/Catalog Smart Previews.lrdata/report.csv",
            "/Elsewhere/Catalog Smart Previews.lrdata/a/b/report.csv",
            "/Elsewhere/Catalog Helper.lrdata/report.csv",
            "/Elsewhere/report.lrdata",
        ] {
            #expect(Rule.isRefused(resolvedDestination: path, catalogFolderPaths: [], caseSensitive: false), "\(path)")
        }
        #expect(!Rule.isRefused(resolvedDestination: "/Elsewhere/lrdata notes/report.csv", catalogFolderPaths: [], caseSensitive: false))
        #expect(!Rule.isRefused(resolvedDestination: "/Elsewhere/report.lrdata.csv", catalogFolderPaths: [], caseSensitive: false))
    }

    @Test("case follows the volume: insensitive matches another case, sensitive does not; NFC and NFD are one name")
    func caseAndNormalization() {
        let folder = ["/Volumes/Photos/Lightroom"]
        #expect(Rule.isRefused(resolvedDestination: "/volumes/PHOTOS/lightroom/report.csv", catalogFolderPaths: folder, caseSensitive: false))
        #expect(!Rule.isRefused(resolvedDestination: "/volumes/PHOTOS/lightroom/report.csv", catalogFolderPaths: folder, caseSensitive: true))
        #expect(Rule.isRefused(resolvedDestination: "/E/Catalog Smart Previews.LRDATA/r.csv", catalogFolderPaths: [], caseSensitive: false))
        #expect(!Rule.isRefused(resolvedDestination: "/E/Catalog Smart Previews.LRDATA/r.csv", catalogFolderPaths: [], caseSensitive: true))
        let composed = "/Volumes/Caf\u{E9}/report.csv", decomposed = "/Volumes/Cafe\u{301}"
        #expect(Rule.isRefused(resolvedDestination: composed, catalogFolderPaths: [decomposed], caseSensitive: true))
    }

    @Test("URL form: a symbolic link into the catalog's folder is resolved; the folder is also found by the catalog's file name")
    func urlForm() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "s23b-report-dest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let catalogFolder = root.appending(path: "LR Folder", directoryHint: .isDirectory)
        let inner = catalogFolder.appending(path: "Backups/2026", directoryHint: .isDirectory)
        let elsewhere = root.appending(path: "Reports", directoryHint: .isDirectory)
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        #expect(fm.createFile(atPath: catalogFolder.appending(path: "Test.lrcat").path(percentEncoded: false), contents: Data()))
        let link = root.appending(path: "Shortcut", directoryHint: .isDirectory)
        try fm.createSymbolicLink(at: link, withDestinationURL: inner)

        // Known folder, reached through the link.
        #expect(Rule.isRefused(link.appending(path: "r.csv"), catalogFolder: catalogFolder, catalogFileName: nil, caseSensitive: false))
        // Unknown folder: found because it holds the catalog's file (directly and from a deeper folder via the link).
        #expect(Rule.isRefused(catalogFolder.appending(path: "r.csv"), catalogFolder: nil, catalogFileName: "Test.lrcat", caseSensitive: false))
        #expect(Rule.isRefused(link.appending(path: "r.csv"), catalogFolder: nil, catalogFileName: "Test.lrcat", caseSensitive: false))
        // Elsewhere is allowed, with either form.
        #expect(!Rule.isRefused(elsewhere.appending(path: "r.csv"), catalogFolder: catalogFolder, catalogFileName: "Test.lrcat", caseSensitive: false))
        // Another catalog's name does not make a folder a catalog's folder.
        #expect(!Rule.isRefused(catalogFolder.appending(path: "r.csv"), catalogFolder: nil, catalogFileName: "Other.lrcat", caseSensitive: false))
        // A link to a Smart Previews package is refused by its resolved name.
        let package = root.appending(path: "Test Smart Previews.lrdata", directoryHint: .isDirectory)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        let packageLink = root.appending(path: "Plain", directoryHint: .isDirectory)
        try fm.createSymbolicLink(at: packageLink, withDestinationURL: package)
        #expect(Rule.isRefused(packageLink.appending(path: "r.csv"), catalogFolder: nil, catalogFileName: nil, caseSensitive: false))
        // The file-existence probe is only asked about the catalog's name in folders above the destination.
        var asked: [String] = []
        _ = Rule.isRefused(elsewhere.appending(path: "r.csv"), catalogFolder: nil, catalogFileName: "Test.lrcat", caseSensitive: false) {
            asked.append($0)
            return false
        }
        #expect(!asked.isEmpty && asked.allSatisfy { $0.hasSuffix("/Test.lrcat") })
    }

    @Test("the refusal text is the decided one")
    func refusalText() {
        #expect(Rule.refusal == "Reports are not saved inside the Lightroom catalog's folder. Choose another place.")
    }
}
