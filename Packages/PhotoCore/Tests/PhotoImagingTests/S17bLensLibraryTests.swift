import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import PhotoParsers
import Testing

/// A disposable folder under FileManager's temporary directory (never the repository).
private struct LensScratch {
    let root: URL

    init(_ name: String) throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "S17bLensLibrary-\(name)-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ relative: String, directory: Bool = false) -> URL {
        root.appending(path: relative, directoryHint: directory ? .isDirectory : .notDirectory)
    }

    func remove() {
        if let enumerator = FileManager.default.enumerator(atPath: root.path(percentEncoded: false)) {
            while let relative = enumerator.nextObject() as? String {
                chmod(root.appending(path: relative).path(percentEncoded: false), 0o755)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }
}

/// A small temporary-folder implementation of the imported-profile byte store (the real one is
/// PhotoFiles' `ImportedLensProfileStore`, which this target does not import): a chosen folder's
/// `.lcp` files (one level), stored copies `imported/<sha256>.lcp`, `index.json`, and an
/// injectable index-write failure.
private final class TemporaryProfileFiles: ImportedLensProfileFiles, @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var failIndexWritesValue = false
    private var indexWritesValue = 0

    init(root: URL) {
        self.root = root
    }

    var failIndexWrites: Bool {
        get { lock.withLock { failIndexWritesValue } }
        set { lock.withLock { failIndexWritesValue = newValue } }
    }

    var indexWrites: Int { lock.withLock { indexWritesValue } }

    var importedFolder: URL { root.appending(path: "imported", directoryHint: .isDirectory) }
    var indexURL: URL { root.appending(path: "index.json") }

    func candidates(from urls: [URL]) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)]) {
        var files: [URL] = []
        var rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue {
                let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
                files += names.filter { $0.lowercased().hasSuffix(".lcp") }.map { url.appending(path: $0) }
            } else if url.lastPathComponent.lowercased().hasSuffix(".lcp") {
                files.append(url)
            } else {
                rejected.append((url.lastPathComponent, .notLCP))
            }
        }
        return (files, rejected)
    }

    func read(candidate: URL) throws(PhotoError) -> Data {
        do {
            return try Data(contentsOf: candidate)
        } catch {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "test store: unreadable")
        }
    }

    func store(profile bytes: Data, sha256: String) throws(PhotoError) {
        do {
            try FileManager.default.createDirectory(at: importedFolder, withIntermediateDirectories: true)
            try bytes.write(to: importedFolder.appending(path: sha256 + ".lcp"), options: .atomic)
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "test store: write failed")
        }
    }

    func readProfile(sha256: String) throws(PhotoError) -> Data? {
        let url = importedFolder.appending(path: sha256 + ".lcp")
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        return try read(candidate: url)
    }

    func removeProfile(sha256: String) throws(PhotoError) {
        try? FileManager.default.removeItem(at: importedFolder.appending(path: sha256 + ".lcp"))
    }

    func readIndex() throws(PhotoError) -> Data? {
        guard FileManager.default.fileExists(atPath: indexURL.path(percentEncoded: false)) else { return nil }
        return try read(candidate: indexURL)
    }

    func replaceIndex(_ bytes: Data) throws(PhotoError) {
        if failIndexWrites { throw PhotoError(.diskFull, safeDiagnostic: "test store: injected index write failure") }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try bytes.write(to: indexURL, options: .atomic)
            lock.withLock { indexWritesValue += 1 }
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "test store: index write failed")
        }
    }
}

/// The rule book's bytes in memory.
private final class MemoryRuleFiles: LensRuleFiles, @unchecked Sendable {
    private let lock = NSLock()
    private var bytesValue: Data?
    private var replacesValue = 0

    init(_ bytes: Data? = nil) {
        bytesValue = bytes
    }

    var bytes: Data? { lock.withLock { bytesValue } }
    var replaces: Int { lock.withLock { replacesValue } }

    func read() throws(PhotoError) -> Data? { bytes }

    func replace(_ bytes: Data) throws(PhotoError) {
        lock.withLock {
            bytesValue = bytes
            replacesValue += 1
        }
    }
}

/// S17b (S17 brief sections 8 and 9; RU-4 shape at the library level): user LCP import into the
/// app-wide store — all or nothing per file, duplicates by SHA-256, copies named by hash, an index
/// that holds file names and never a path, removal, re-parsing from the stored copies, and the
/// rule book's save/load and damage handling. Uses the committed synthetic LCPs only; the user's
/// own LCPs are read only by the gated LOCAL ONLY test at the end.
@Suite("S17b lens profile library", .serialized)
struct S17bLensLibraryTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/lens/lcp", directoryHint: .isDirectory)

    static func sha256(_ data: Data) -> String {
        // Batch B1-H: the parsers' own SHA-256 (dependency rule 3: this test target does not import CryptoKit).
        ParserSHA256.digest(Array(data)).map { String(format: "%02x", $0) }.joined()
    }

    /// A chosen folder with two good synthetic profiles and one corrupt one.
    fileprivate static func chosenFolder(_ scratch: LensScratch) throws -> URL {
        let folder = scratch.url("chosen", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["synthetic-other-mount-75mm.lcp", "synthetic-native-zoom.lcp", "corrupt-truncated.lcp"] {
            try FileManager.default.copyItem(at: fixtures.appending(path: name), to: folder.appending(path: name))
        }
        return folder
    }

    @Test("A folder of three (two good, one corrupt): 2 imported, 1 rejected as malformed; copies named by SHA-256; the index names files, never a path")
    func importFolder() async throws {
        let scratch = try LensScratch("import")
        defer { scratch.remove() }
        let folder = try Self.chosenFolder(scratch)
        let files = TemporaryProfileFiles(root: scratch.url("LensProfiles", directory: true))
        let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles(), now: { 1_790_000_000 })
        let report = await library.importProfiles(from: [folder])
        #expect(report.importedCount == 2 && report.duplicateCount == 0 && report.rejectedCount == 1, "\(report.summary)")
        #expect(report.summary == "Imported 2 lens profiles, 0 duplicates, 1 rejected.")
        let rejected = report.items.filter { if case .rejected = $0.outcome { true } else { false } }
        #expect(rejected.map(\.fileName) == ["corrupt-truncated.lcp"])
        if case .rejected(let reason, _)? = rejected.first?.outcome { #expect(reason == .malformed) }

        let good = ["synthetic-native-zoom.lcp", "synthetic-other-mount-75mm.lcp"]
        let hashes = try good.map { Self.sha256(try Data(contentsOf: Self.fixtures.appending(path: $0))) }
        let stored = try FileManager.default.contentsOfDirectory(atPath: files.importedFolder.path(percentEncoded: false)).sorted()
        #expect(stored == hashes.map { $0 + ".lcp" }.sorted(), "stored copies are named by their independently computed SHA-256")
        for (name, hash) in zip(good, hashes) {
            #expect(try Data(contentsOf: files.importedFolder.appending(path: hash + ".lcp")) == (try Data(contentsOf: Self.fixtures.appending(path: name))))
        }
        #expect(hashes.contains("57becb10bb21b8c9118b7eb1be9b535697139bb016512f6984688310d47aff39"), "the fixture's hash as lcp-expected.json records it (synthetic-other-mount-75mm.lcp; batch B1-H: the earlier literal named no committed file)")

        let entries = await library.importedEntries()
        #expect(entries.map(\.sourceFileName).sorted() == good)
        #expect(entries.allSatisfy { !$0.sourceFileName.contains("/") && $0.importedAt == 1_790_000_000 })
        let viltrox = try #require(entries.first { $0.sourceFileName == "synthetic-other-mount-75mm.lcp" })
        #expect(viltrox.lensName == "Viltrox 75mm F1.2 XF" && viltrox.displayName == "Viltrox 75mm F1.2 XF (synthetic)")
        #expect(viltrox.cameraMake == "Fujifilm" && viltrox.cameraModel == "X-T3" && viltrox.subProfileCount == 14)
        let indexText = String(decoding: try Data(contentsOf: files.indexURL), as: UTF8.self)
        #expect(!indexText.contains("/"), "no path separator anywhere in index.json")
        #expect(!indexText.contains(scratch.root.lastPathComponent) && !indexText.contains("chosen"))
        #expect(files.indexWrites == 1, "the index is replaced once per import")
        let reparsed = await library.importedProfiles().count
        let damagedCount = await library.damagedCount
        #expect(reparsed == 2 && damagedCount == 0)
    }

    @Test("Re-importing the same folder: every good file is a duplicate, the corrupt one is still rejected, the index is not rewritten")
    func reimport() async throws {
        let scratch = try LensScratch("reimport")
        defer { scratch.remove() }
        let folder = try Self.chosenFolder(scratch)
        let files = TemporaryProfileFiles(root: scratch.url("LensProfiles", directory: true))
        _ = await LensProfileLibrary(profiles: files, rules: MemoryRuleFiles()).importProfiles(from: [folder])
        let index = try Data(contentsOf: files.indexURL)
        // A fresh library (a relaunch) reads the index from disk.
        let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
        let again = await library.importProfiles(from: [folder])
        #expect(again.importedCount == 0 && again.duplicateCount == 2 && again.rejectedCount == 1, "\(again.summary)")
        #expect(try Data(contentsOf: files.indexURL) == index && files.indexWrites == 1)
        // The same bytes under another name are still a duplicate.
        let renamed = scratch.url("renamed.LCP")
        try FileManager.default.copyItem(at: Self.fixtures.appending(path: "synthetic-native-zoom.lcp"), to: renamed)
        let third = await library.importProfiles(from: [renamed])
        #expect(third.duplicateCount == 1 && third.importedCount == 0)
    }

    @Test("Rejections: no usable model (fisheye only), a damaged file, a non-.lcp choice; each file all or nothing")
    func rejections() async throws {
        let scratch = try LensScratch("reject")
        defer { scratch.remove() }
        let fisheye = scratch.url("fisheye.lcp")
        try FileManager.default.copyItem(
            at: Self.fixtures.deletingLastPathComponent().deletingLastPathComponent().appending(path: "fuzz-seeds/lcp/03-fisheye-attributes.lcp"), to: fisheye
        )
        let noProfiles = scratch.url("no-profiles.lcp")
        try FileManager.default.copyItem(at: Self.fixtures.appending(path: "corrupt-no-profiles.lcp"), to: noProfiles)
        let text = scratch.url("readme.txt")
        try Data("x".utf8).write(to: text)
        let files = TemporaryProfileFiles(root: scratch.url("LensProfiles", directory: true))
        let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
        let report = await library.importProfiles(from: [fisheye, noProfiles, text])
        let reasons = report.items.map { item -> String in
            if case .rejected(let reason, _) = item.outcome { return "\(item.fileName):\(reason.rawValue)" }
            return "\(item.fileName):not rejected"
        }
        #expect(reasons == ["fisheye.lcp:noUsableModel", "no-profiles.lcp:malformed", "readme.txt:notLCP"])
        #expect(!FileManager.default.fileExists(atPath: files.importedFolder.path(percentEncoded: false)), "nothing was stored")
        #expect(!FileManager.default.fileExists(atPath: files.indexURL.path(percentEncoded: false)), "no index was written")
        #expect(await library.importedEntries().isEmpty)
    }

    @Test("An index write failure reports every newly imported file as storeFailed and leaves the old index")
    func indexWriteFailure() async throws {
        let scratch = try LensScratch("index-failure")
        defer { scratch.remove() }
        let files = TemporaryProfileFiles(root: scratch.url("LensProfiles", directory: true))
        let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
        let first = await library.importProfiles(from: [Self.fixtures.appending(path: "synthetic-attributes.lcp")])
        #expect(first.importedCount == 1)
        let before = try Data(contentsOf: files.indexURL)
        files.failIndexWrites = true
        let report = await library.importProfiles(from: [
            Self.fixtures.appending(path: "synthetic-other-mount-75mm.lcp"), Self.fixtures.appending(path: "synthetic-native-zoom.lcp"),
        ])
        #expect(report.importedCount == 0 && report.rejectedCount == 2)
        #expect(report.items.allSatisfy { if case .rejected(.storeFailed, _) = $0.outcome { true } else { false } })
        #expect(try Data(contentsOf: files.indexURL) == before)
        let keptEntries = await library.importedEntries().count
        let keptProfiles = await library.importedProfiles().count
        #expect(keptEntries == 1 && keptProfiles == 1)
        files.failIndexWrites = false
        let retry = await library.importProfiles(from: [Self.fixtures.appending(path: "synthetic-native-zoom.lcp")])
        let afterRetry = await library.importedEntries().count
        #expect(retry.importedCount == 1 && afterRetry == 2)
    }

    @Test("Remove keeps the others; a fresh library re-parses the stored copies, skips a damaged one and counts it")
    func removeAndReparse() async throws {
        let scratch = try LensScratch("remove")
        defer { scratch.remove() }
        let folder = try Self.chosenFolder(scratch)
        let files = TemporaryProfileFiles(root: scratch.url("LensProfiles", directory: true))
        let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
        _ = await library.importProfiles(from: [folder, Self.fixtures.appending(path: "synthetic-attributes.lcp")])
        let entries = await library.importedEntries()
        try #require(entries.count == 3)
        try await library.remove(sha256: entries[0].sha256)
        try await library.remove(sha256: entries[0].sha256)
        #expect(await library.importedEntries().map(\.sha256) == entries.dropFirst().map(\.sha256))
        #expect(await library.profile(sha256: entries[0].sha256) == nil)
        #expect(!FileManager.default.fileExists(atPath: files.importedFolder.appending(path: entries[0].sha256 + ".lcp").path(percentEncoded: false)))

        // Damage one stored copy; a fresh library (a relaunch) skips it and counts it.
        try Data("<not a profile".utf8).write(to: files.importedFolder.appending(path: entries[1].sha256 + ".lcp"))
        let relaunched = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
        let profiles = await relaunched.importedProfiles()
        #expect(profiles.map(\.fileHash) == [entries[2].sha256])
        #expect(await relaunched.damagedCount == 1)
        let one = try #require(await relaunched.profile(sha256: entries[2].sha256))
        #expect(one.profile.subProfiles.count == entries[2].subProfileCount)
        #expect(await relaunched.indexError == nil)
    }

    @Test("A damaged or newer index is surfaced, never overwritten: imports and removal are refused")
    func damagedIndex() async throws {
        let scratch = try LensScratch("damaged-index")
        defer { scratch.remove() }
        let files = TemporaryProfileFiles(root: scratch.url("LensProfiles", directory: true))
        try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        for damaged in [#"{"formatVersion":2,"profiles":[]}"#, "{\"formatVersion\":1,\"profiles\":[", "\u{FEFF}{}"] {
            try Data(damaged.utf8).write(to: files.indexURL)
            let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
            let report = await library.importProfiles(from: [Self.fixtures.appending(path: "synthetic-native-zoom.lcp")])
            #expect(report.items.allSatisfy { if case .rejected(.storeFailed, _) = $0.outcome { true } else { false } })
            let indexError = await library.indexError
            let listed = await library.importedEntries()
            #expect(indexError != nil && listed.isEmpty)
            await #expect(throws: PhotoError.self) { try await library.remove(sha256: String(repeating: "0", count: 64)) }
            #expect(try Data(contentsOf: files.indexURL) == Data(damaged.utf8), "the damaged index is untouched")
        }
        #expect(files.indexWrites == 0)
    }

    @Test("Rules: a missing file is the empty book; save then load round-trips (bytes and values); first matching rule wins after reload")
    func rulesRoundTrip() async throws {
        let ruleFiles = MemoryRuleFiles()
        let library = LensProfileLibrary(profiles: TemporaryProfileFiles(root: FileManager.default.temporaryDirectory.appending(path: "unused-\(UUID())")), rules: ruleFiles)
        let initial = await library.rules()
        let initialError = await library.rulesError
        #expect(initial == .empty && initialError == nil)
        let hash = "1026c31ecec0ea81eaa39e5c61416a77949ade561d98cb6af86dbff2b90855e0"
        let viltrox = try LensRule(
            id: "rule-viltrox-75", name: "Viltrox 75mm F1.2 on R7",
            match: try LensRuleMatch(cameraMake: "Canon", cameraModel: "Canon EOS R7", lens: .noLensData),
            assignment: try LensRuleAssignment(profileKey: "userLCP|" + hash, profileSource: .userLCP, profileVersion: hash, focalMM: 75, defaultFNumber: 1.2)
        )
        let exact = try LensRule(
            id: "rule-2", name: "Objectif d\u{e9}mo",
            match: try LensRuleMatch(cameraMake: "Canon", cameraModel: "Canon EOS R7", lens: .exactModel("RF50mm F1.8 STM")),
            assignment: try LensRuleAssignment(profileKey: "k", profileSource: .lensfun, profileVersion: "v", focalMM: 50, defaultFNumber: nil, defaultDistanceM: 2),
            enable: false, scales: try LensComponentScales(distortion: 0, tca: 200, vignetting: 57), version: 9
        )
        let book = try LensRules(rules: [viltrox, exact])
        try await library.saveRules(book)
        #expect(ruleFiles.bytes == (try book.encoded()) && ruleFiles.replaces == 1)
        let relaunched = LensProfileLibrary(profiles: TemporaryProfileFiles(root: FileManager.default.temporaryDirectory.appending(path: "unused-\(UUID())")), rules: ruleFiles)
        let loaded = await relaunched.rules()
        #expect(loaded == book)
        let shot = LensShotIdentity(cameraMake: "canon", cameraModel: "CANON EOS R7", lensModel: nil, focalLength: nil, fNumber: nil, imageWidth: 6960, imageHeight: 4640)
        #expect(loaded.rule(for: shot)?.assignment.defaultFNumber == 1.2)
        #expect(try LensProfileLibrary.rules(from: try book.encoded()) == book)
    }

    @Test("Rules: a damaged or newer file is a typed error, the book reads empty, and saving is refused with the file untouched")
    func damagedRules() async throws {
        for (bytes, code) in [
            (Data("{\"formatVersion\":1,\"rules\":[".utf8), PhotoErrorCode.integrityFailure),
            (Data(#"{"formatVersion":2,"rules":[]}"#.utf8), PhotoErrorCode.unsupportedOperation),
            (Data(#"{"formatVersion":1,"rules":[],"extra":0}"#.utf8), PhotoErrorCode.integrityFailure),
        ] {
            let ruleFiles = MemoryRuleFiles(bytes)
            let library = LensProfileLibrary(profiles: TemporaryProfileFiles(root: FileManager.default.temporaryDirectory.appending(path: "unused-\(UUID())")), rules: ruleFiles)
            #expect(await library.rules() == .empty)
            #expect(await library.rulesError?.code == code)
            await #expect(throws: PhotoError.self) { try await library.saveRules(.empty) }
            #expect(ruleFiles.bytes == bytes && ruleFiles.replaces == 0, "never overwritten silently")
        }
    }

    // MARK: LOCAL ONLY

    /// The user's own private LCP files (`research-fixtures/lens-profiles/2026-10-01/local/`,
    /// Git-ignored): read only here, only when `Scripts/test-unit.sh --s17b-user-lcp` sets
    /// `TR_S17B_USER_LCP_DIR`. They are imported into a temporary store that is deleted at the
    /// end; no value from them is printed, recorded or compared with a committed number.
    static let userLCPFolder = ProcessInfo.processInfo.environment["TR_S17B_USER_LCP_DIR"]
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

    @Test("LOCAL ONLY: every user LCP parses and imports into a temporary store; its first geometry model's ImageYCenter is near 0.5 (C17-4)",
          .enabled(if: S17bLensLibraryTests.userLCPFolder != nil, "needs Scripts/test-unit.sh --s17b-user-lcp (NOT RUN otherwise)"))
    func userLCPImport() async throws {
        let folder = try #require(Self.userLCPFolder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).filter { $0.lowercased().hasSuffix(".lcp") }
        try #require(!names.isEmpty, "no .lcp file in the folder")
        let scratch = try LensScratch("user-lcp")
        let storeRoot = scratch.url("LensProfiles", directory: true)
        defer {
            scratch.remove()
            #expect(!FileManager.default.fileExists(atPath: scratch.root.path(percentEncoded: false)), "the temporary store is deleted")
        }
        let files = TemporaryProfileFiles(root: storeRoot)
        let library = LensProfileLibrary(profiles: files, rules: MemoryRuleFiles())
        let report = await library.importProfiles(from: [folder])
        let accepted = report.importedCount + report.duplicateCount
        #expect(report.rejectedCount == 0 && accepted == names.count, "every user LCP imports (counts only: \(report.summary))")
        let profiles = await LensProfileLibrary(profiles: files, rules: MemoryRuleFiles()).importedProfiles()
        #expect(profiles.count == report.importedCount, "every stored copy re-parses")
        var offCentre = 0
        var withoutGeometry = 0
        for imported in profiles {
            guard let centre = imported.profile.subProfiles.first?.geometry?.imageYCenter else {
                withoutGeometry += 1
                continue
            }
            if abs(centre - 0.5) > 0.02 { offCentre += 1 }
        }
        // Booleans and counts only: no profile value reaches the log.
        let allCentred = offCentre == 0
        #expect(allCentred, "\(offCentre) profile(s) have a first ImageYCenter farther than 0.02 from 0.5")
        #expect(withoutGeometry == 0, "\(withoutGeometry) profile(s) have no geometry model in their first sub-profile")
        print("S17b LOCAL user LCP import: files=\(names.count) imported=\(report.importedCount) duplicates=\(report.duplicateCount) rejected=\(report.rejectedCount) centreNear0.5=\(allCentred)")
    }
}
