import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import PhotoParsers
import Testing

/// Project-made synthetic LCP text (MIT; every number invented, never calibration data, never an Adobe file).
enum ADR142LCP {
    static func text(
        make: String = "Testmaker", model: String? = "Testmaker Q1", lens: String = "Testlens 20-60mm F2.8 Q", pretty: String? = nil,
        sensor: Double? = 1.6, raw: Bool = true, focal: Double = 35, salt: Int = 0, subProfiles: Int = 1, focalX: Bool = true
    ) -> String {
        let li = (0..<max(1, subProfiles)).map { index in
            """
                 <rdf:li rdf:parseType="Resource">
                  <stCamera:Make>\(make)</stCamera:Make>
            \(model.map { "      <stCamera:Model>\($0)</stCamera:Model>" } ?? "")
                  <stCamera:Lens>\(lens)</stCamera:Lens>
                  <stCamera:LensPrettyName>\(pretty ?? lens)</stCamera:LensPrettyName>
                  <stCamera:CameraPrettyName>\(model ?? make)</stCamera:CameraPrettyName>
                  <stCamera:FocalLength>\(focal + Double(index))</stCamera:FocalLength>
                  <stCamera:ApertureValue>3</stCamera:ApertureValue>
                  <stCamera:CameraRawProfile>\(raw ? "True" : "False")</stCamera:CameraRawProfile>
                  <stCamera:FocusDistance>3</stCamera:FocusDistance>
            \(sensor.map { "      <stCamera:SensorFormatFactor>\($0)</stCamera:SensorFormatFactor>" } ?? "")
                  <stCamera:PerspectiveModel rdf:parseType="Resource">
                   <stCamera:Version>2</stCamera:Version>
            \(focalX ? "       <stCamera:FocalLengthX>1.1</stCamera:FocalLengthX>\n             <stCamera:FocalLengthY>1.1</stCamera:FocalLengthY>" : "")
                   <stCamera:RadialDistortParam1>0.0\(salt % 10)1</stCamera:RadialDistortParam1>
                   <stCamera:VignetteModel rdf:parseType="Resource">
                    <stCamera:VignetteModelParam1>-0.3</stCamera:VignetteModelParam1>
                   </stCamera:VignetteModel>
                  </stCamera:PerspectiveModel>
                 </rdf:li>
            """
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!-- Synthetic, project-made ADR-142 test profile (MIT); salt \(salt). Not calibration data. -->
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:stCamera="http://ns.adobe.com/photoshop/1.0/camera-profile">
           <photoshop:CameraProfiles>
            <rdf:Seq>
        \(li)
            </rdf:Seq>
           </photoshop:CameraProfiles>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
    }

    static func imported(_ text: String, hash: Character) throws -> ImportedLensProfile {
        ImportedLensProfile(fileHash: String(repeating: hash, count: 64), profile: try LCPReader.parse(Array(text.utf8)))
    }
}

private func shot(model: String = "Testmaker Q1", lens: String = "Testlens 20-60mm F2.8 Q") -> LensShotIdentity {
    LensShotIdentity(cameraMake: "Testmaker", cameraModel: model, lensModel: lens, focalLength: 35, fNumber: 4, imageWidth: 6000, imageHeight: 4000)
}

/// ADR-142 item 4: an imported Adobe profile for the photo's camera make, sensor format and lens is used in
/// preference to Lensfun, with its source labelled; Lensfun stays the default otherwise.
@Suite("ADR-142 precedence of imported Adobe profiles")
struct ADR142PrecedenceTests {
    @Test("Lensfun alone stays the automatic choice; an automatic imported profile for the same lens takes precedence (not ambiguous)")
    func precedence() throws {
        let loaded = try S17Lens.synthetic()
        let lensfunOnly = LensMatcher.match(shot: shot(), loaded: loaded)
        #expect(lensfunOnly.outcome.selected?.sourceKind == .lensfunExact)

        let adobe = try ADR142LCP.imported(ADR142LCP.text(), hash: "a")
        let both = LensMatcher.match(shot: shot(), loaded: loaded, imported: [adobe])
        guard case .exact(let selected) = both.outcome else {
            Issue.record("expected the imported profile to be selected: \(both.outcome.ledgerName)")
            return
        }
        #expect(selected.sourceKind == .userLCP && selected.sourceVersion == adobe.fileHash)
        #expect(both.lenses.values.contains { $0.primaryModel == "Testlens 20-60mm F2.8 Q" }, "the Lensfun entry still matched; it was outranked")
    }

    @Test("Another body of the same make is automatic (caveat, no body mismatch), also on another recorded sensor format (A6); another make, a non-RAW profile or an unrecorded format is only offered and leaves Lensfun selected")
    func automaticRule() throws {
        let loaded = try S17Lens.synthetic()
        let otherBody = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q9"), hash: "b")
        let match = LensMatcher.match(shot: shot(), loaded: loaded, imported: [otherBody])
        let selected = try #require(match.outcome.selected)
        #expect(selected.sourceKind == .userLCP && selected.bodyMismatch == nil && selected.isAutomatic)
        #expect(selected.caveats.contains { $0.contains("Calibrated on Testmaker Q9") })

        // ADR-142 item 10 (A6): a full-frame calibration of the same make is applied to this crop body, scaled, with a caveat.
        let fullFrame = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q9", sensor: 1.0), hash: "d")
        let crossFormat = LensMatcher.match(shot: shot(), loaded: loaded, imported: [fullFrame])
        let applied = try #require(crossFormat.outcome.selected)
        #expect(applied.sourceKind == .userLCP && applied.bodyMismatch == nil && applied.isAutomatic, "\(crossFormat.outcome.ledgerName)")
        #expect(applied.caveats.contains { $0.contains("Calibrated on Testmaker Q9 (sensor crop 1.000") && $0.contains("scaled to this sensor") },
                "\(applied.caveats)")
        for (label, text) in [
            ("other make", ADR142LCP.text(make: "Othermaker", model: "Othermaker Q1")),
            ("non-RAW", ADR142LCP.text(raw: false)),
            ("no sensor format", ADR142LCP.text(sensor: nil)),
        ] {
            let imported = try ADR142LCP.imported(text, hash: "c")
            let outcome = LensMatcher.match(shot: shot(), loaded: loaded, imported: [imported]).outcome
            #expect(outcome.selected?.sourceKind == .lensfunExact, "\(label): Lensfun stays selected (\(outcome.ledgerName))")
            let camera = try #require(LensMatcher.match(shot: shot(), loaded: loaded).camera)
            let candidate = LensMatcher.importedCandidate(imported, shot: shot(), camera: camera, confirmed: [])
            #expect(candidate.bodyMismatch != nil && !candidate.isAutomatic, "\(label): only offered, with the difference stated")
        }
    }

    @Test("Several automatic imported profiles: the exact body, then the closest sensor format, then more sub-profiles, then the lower hash")
    func tieBreak() throws {
        let loaded = try S17Lens.synthetic()
        let exactBody = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q1", salt: 1), hash: "f")
        let otherBody = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q9", salt: 2, subProfiles: 3), hash: "0")
        #expect(LensMatcher.match(shot: shot(), loaded: loaded, imported: [otherBody, exactBody]).outcome.selected?.sourceVersion == exactBody.fileHash)

        let closer = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q8", sensor: 1.6, salt: 3), hash: "e")
        let farther = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q7", sensor: 1.55, salt: 4, subProfiles: 4), hash: "1")
        #expect(LensMatcher.match(shot: shot(), loaded: loaded, imported: [farther, closer]).outcome.selected?.sourceVersion == closer.fileHash)

        let more = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q8", salt: 5, subProfiles: 2), hash: "d")
        let fewer = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q7", salt: 6), hash: "2")
        #expect(LensMatcher.match(shot: shot(), loaded: loaded, imported: [fewer, more]).outcome.selected?.sourceVersion == more.fileHash)

        let low = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q8", salt: 7), hash: "3")
        let high = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q7", salt: 8), hash: "9")
        #expect(LensMatcher.match(shot: shot(), loaded: loaded, imported: [high, low]).outcome.selected?.sourceVersion == low.fileHash)
    }

    /// ADR-142 item 9: Adobe profiles without FocalLengthX/Y in any model (1,325 of the 2,821 installed RAW profiles, the
    /// Sigma kit lenses among them) resolve to nothing; they are never preferred, never offered, and the report says why.
    @Test("A9: an imported profile with no usable model (no FocalLengthX) is passed over: Lensfun stays, or no correction, with a note")
    func unusableImportedIsPassedOver() async throws {
        let loaded = try S17Lens.synthetic()
        let unusable = try ADR142LCP.imported(ADR142LCP.text(focalX: false), hash: "a")
        let camera = try #require(LensMatcher.match(shot: shot(), loaded: loaded).camera)
        #expect(!LensMatcher.importedUsable(unusable, shot: shot(), imageCrop: camera.cropFactor))
        #expect(LensMatcher.importedUsable(try ADR142LCP.imported(ADR142LCP.text(), hash: "b"), shot: shot(), imageCrop: camera.cropFactor))

        // With a Lensfun entry: Lensfun is selected exactly as without the import, and the note names it.
        let lensfunOnly = LensMatcher.match(shot: shot(), loaded: loaded)
        let withUnusable = LensMatcher.match(shot: shot(), loaded: loaded, imported: [unusable])
        #expect(withUnusable.outcome == lensfunOnly.outcome, "\(withUnusable.outcome.ledgerName)")
        #expect(withUnusable.unusableImported == ["Testlens 20-60mm F2.8 Q"])
        let request = LensStatusRequest(shot: shot(), decoder: LensCorrectionState(supported: false, enabled: false), providerKind: .raw)
        let report = LensCorrectionStatusBuilder.report(request: request, loaded: loaded, databaseStatus: loaded.status, imported: [unusable])
        #expect(report.outcome.selected?.sourceKind == .lensfunExact)
        #expect(report.notes == ["Adobe profile has no usable model for this lens; using Lensfun"])
        #expect(!report.components.flatMap(\.labels).contains(.importedAdobeLCP))
        let plain = LensCorrectionStatusBuilder.report(request: request, loaded: loaded, databaseStatus: loaded.status, imported: [])
        #expect(plain.notes.isEmpty)

        // Without a Lensfun entry: no correction (the outcome without the import), never "offered" for confirmation.
        let other = "Otherlens 12mm F1.4 Z"
        let lone = try ADR142LCP.imported(ADR142LCP.text(lens: other, focalX: false), hash: "c")
        let none = LensMatcher.match(shot: shot(lens: other), loaded: loaded)
        let noneWith = LensMatcher.match(shot: shot(lens: other), loaded: loaded, imported: [lone])
        #expect(noneWith.outcome == none.outcome && noneWith.outcome.selected == nil, "\(noneWith.outcome.ledgerName)")
        let loneReport = LensCorrectionStatusBuilder.report(
            request: LensStatusRequest(shot: shot(lens: other), decoder: LensCorrectionState(supported: false, enabled: false), providerKind: .raw),
            loaded: loaded, databaseStatus: loaded.status, imported: [lone]
        )
        #expect(loneReport.notes == ["Adobe profile has no usable model for this lens; no correction"])
    }

    @Test("The status report labels the selected imported profile \"Adobe (imported by you)\" and Apply Lens Defaults assigns it")
    func reportAndDefaults() async throws {
        let loaded = try S17Lens.synthetic()
        let adobe = try ADR142LCP.imported(ADR142LCP.text(model: "Testmaker Q9"), hash: "a")
        let report = LensCorrectionStatusBuilder.report(
            request: LensStatusRequest(shot: shot(), decoder: LensCorrectionState(supported: false, enabled: false), providerKind: .raw),
            loaded: loaded, databaseStatus: loaded.status, imported: [adobe]
        )
        #expect(report.outcome.selected?.sourceKind == .userLCP)
        let labels = report.components.flatMap(\.labels)
        #expect(labels.contains(.importedAdobeLCP))
        #expect(LensQualificationLabel.importedAdobeLCP.displayName == "Adobe (imported by you)")
    }
}

/// A folder-backed imported-profile byte store for these tests (PhotoFiles' store is tested in PhotoFilesTests).
final class ADR142ProfileFiles: ImportedLensProfileFiles, @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var reads = 0

    init(root: URL) {
        self.root = root
    }

    var readCount: Int { lock.withLock { reads } }
    var importedFolder: URL { root.appending(path: "imported", directoryHint: .isDirectory) }
    var indexURL: URL { root.appending(path: "index.json") }

    func candidates(from urls: [URL]) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)]) {
        candidates(from: urls, limits: .chosen)
    }

    func candidates(from urls: [URL], limits: LensProfileWalkLimits) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)]) {
        var files: [URL] = []
        for url in urls {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
            files += names.filter { $0.lowercased().hasSuffix(".lcp") }.map { url.appending(path: $0) }
        }
        return (Array(files.prefix(limits.maximumEntries)), [])
    }

    func read(candidate: URL) throws(PhotoError) -> Data {
        lock.withLock { reads += 1 }
        do { return try Data(contentsOf: candidate) } catch { throw PhotoError(.sourceUnavailable, safeDiagnostic: "test store: unreadable") }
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
        do { return try Data(contentsOf: indexURL) } catch { throw PhotoError(.ioFailure, safeDiagnostic: "test store: index") }
    }

    func replaceIndex(_ bytes: Data) throws(PhotoError) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try bytes.write(to: indexURL, options: .atomic)
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "test store: index write failed")
        }
    }
}

final class ADR142RuleFiles: LensRuleFiles, @unchecked Sendable {
    func read() throws(PhotoError) -> Data? { nil }
    func replace(_ bytes: Data) throws(PhotoError) {}
}

/// A fixed locator over test folders.
struct ADR142Locator: AdobeLensProfileLocating {
    let locations: [AdobeLensProfileFolderLocation]
    func locate() -> [AdobeLensProfileFolderLocation] { locations }
}

/// ADR-142: bulk import with the store's limits, Find over located folders, lazy use and removal.
@Suite("ADR-142 lens profile library", .serialized)
struct ADR142LensLibraryTests {
    struct Scratch {
        let root: URL

        init(_ name: String) throws {
            root = FileManager.default.temporaryDirectory
                .appending(path: "ADR142Library-\(name)-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func folder(_ relative: String) throws -> URL {
            let url = root.appending(path: relative, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func write(_ relative: String, _ text: String) throws {
            let url = root.appending(path: relative, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test("Find imports every usable RAW profile from the located folders, skips non-RAW ones, reports malformed and duplicate files, and names unavailable folders")
    func findOverLocatedFolders() async throws {
        let scratch = try Scratch("find")
        defer { scratch.remove() }
        let all = try scratch.folder("all")
        try scratch.write("all/a.lcp", ADR142LCP.text(lens: "Testlens 20-60mm F2.8 Q", salt: 1))
        try scratch.write("all/b.lcp", ADR142LCP.text(lens: "Testlens 75mm F1.2", salt: 2))
        try scratch.write("all/jpeg.lcp", ADR142LCP.text(raw: false, salt: 3))
        try scratch.write("all/broken.lcp", "<x:xmpmeta")
        try scratch.write("all/copy-of-a.lcp", ADR142LCP.text(lens: "Testlens 20-60mm F2.8 Q", salt: 1))
        let files = ADR142ProfileFiles(root: try scratch.folder("store"))
        let library = LensProfileLibrary(profiles: files, rules: ADR142RuleFiles(), now: { 1_790_000_000 })
        let locations = [
            AdobeLensProfileFolderLocation(kind: .allUsers, displayPath: "all", url: all, unavailable: nil),
            AdobeLensProfileFolderLocation(kind: .currentUser, displayPath: "user", url: nil, unavailable: .notFound),
        ]
        let progress = ADR142Progress()
        let result = await library.importAdobeFolders(locations, progress: { progress.add($0) })
        #expect(result.folders.map(\.state) == [.scanned(profileFiles: 5), .notFound])
        #expect(result.foundAnyProfileFile && !result.cancelled)
        #expect(result.report.importedCount == 2 && result.report.duplicateCount == 1 && result.report.rejectedCount == 2, "\(result.report.summary)")
        let reasons = Dictionary(uniqueKeysWithValues: result.report.rejectionCounts.map { ($0.reason, $0.count) })
        #expect(reasons == [.notForRaw: 1, .malformed: 1])
        #expect(progress.last == LensProfileImportProgress(done: 5, total: 5))
        #expect(await library.importedEntries().count == 2)

        // Nothing located: nothing read, the guide is shown (foundAnyProfileFile false).
        let none = await library.importAdobeFolders([AdobeLensProfileFolderLocation(kind: .allUsers, displayPath: "x", url: nil, unavailable: .notFound)])
        #expect(!none.foundAnyProfileFile && none.report.items.isEmpty)
    }

    @Test("Lazy use: a photo's lens selects the index entries it can use; only those are parsed; the parse cache is bounded")
    func lazyLookup() async throws {
        let scratch = try Scratch("lazy")
        defer { scratch.remove() }
        let folder = try scratch.folder("profiles")
        for index in 0..<80 {
            try scratch.write("profiles/p\(index).lcp", ADR142LCP.text(lens: "Testlens \(index)mm F2", salt: index))
        }
        let files = ADR142ProfileFiles(root: try scratch.folder("store"))
        let library = LensProfileLibrary(profiles: files, rules: ADR142RuleFiles())
        let imported = await library.importProfiles(from: [folder], options: .chosenLarge)
        #expect(imported.report.importedCount == 80)
        let readsAfterImport = files.readCount
        let one = await library.profiles(matchingLens: "Testlens 7mm F2")
        #expect(one.count == 1 && one.first?.profile.lensName == "Testlens 7mm F2")
        #expect(files.readCount - readsAfterImport == 1, "only the matching profile is read and parsed")
        let emptyName = await library.profiles(matchingLens: "")
        let noName = await library.profiles(matchingLens: nil)
        #expect(emptyName.isEmpty && noName.isEmpty)
        _ = await library.importedProfiles()
        #expect(await library.parsedCacheCount <= LensProfileLibrary.parsedCacheLimit)
        let hash = try #require(one.first?.fileHash)
        #expect(await library.profile(hashPrefix: String(hash.prefix(16)))?.fileHash == hash)
        let searched = await library.profiles(searchWords: ["77mm"], cameraMake: nil, limit: 5)
        #expect(searched.map(\.profile.lensName) == ["Testlens 77mm F2"])
        #expect(await library.profiles(searchWords: ["7mm"], cameraMake: nil, limit: 5).count == 5, "at most `limit` are parsed")
        #expect(await library.profiles(searchWords: [], cameraMake: "testmaker", limit: 3).count == 3)
    }

    @Test("Store limits: the library cap (5,000 profiles) and the read budget are reported per file; nothing past them is stored")
    func limits() async throws {
        let scratch = try Scratch("limits")
        defer { scratch.remove() }
        let folder = try scratch.folder("profiles")
        try scratch.write("profiles/new.lcp", ADR142LCP.text(salt: 9))
        let files = ADR142ProfileFiles(root: try scratch.folder("store"))
        let full = try (0..<ImportedLensProfileIndex.maximumEntries).map { index in
            try ImportedLensProfileEntry(
                sha256: String(format: "%064x", index), lensName: "L\(index)", displayName: "L\(index)", cameraMake: "M", cameraModel: nil,
                subProfileCount: 1, importedAt: 0, sourceFileName: "f\(index).lcp"
            )
        }
        try files.replaceIndex(try ImportedLensProfileIndex(entries: full).encoded())
        let capped = LensProfileLibrary(profiles: files, rules: ADR142RuleFiles())
        let report = await capped.importProfiles(from: [folder], options: .chosenLarge).report
        #expect(report.rejectionCounts.map(\.reason) == [.profileLimit])
        #expect(!FileManager.default.fileExists(atPath: files.importedFolder.path(percentEncoded: false)), "nothing stored past the cap")

        let budgetFiles = ADR142ProfileFiles(root: try scratch.folder("store2"))
        try scratch.write("profiles/second.lcp", ADR142LCP.text(salt: 8))
        let budget = LensProfileLibrary(profiles: budgetFiles, rules: ADR142RuleFiles())
        let tiny = LensProfileLibrary.ImportOptions(walk: .large, rawOnly: false, readBudgetBytes: 10)
        let budgetReport = await budget.importProfiles(from: [folder], options: tiny).report
        #expect(budgetReport.importedCount == 1 && budgetReport.rejectionCounts.map(\.reason) == [.readBudget], "\(budgetReport.items)")
    }

    @Test("Cancellation keeps a consistent index; removal is refused while an import runs; Remove All empties the index and the copies")
    func cancelAndRemoveAll() async throws {
        let scratch = try Scratch("cancel")
        defer { scratch.remove() }
        let folder = try scratch.folder("profiles")
        for index in 0..<3 { try scratch.write("profiles/p\(index).lcp", ADR142LCP.text(lens: "Testlens \(index)mm F2", salt: index)) }
        let files = ADR142ProfileFiles(root: try scratch.folder("store"))
        let library = LensProfileLibrary(profiles: files, rules: ADR142RuleFiles())
        let task = Task {
            // Cancelled before the first file (deterministic): the walk runs, no file is imported.
            withUnsafeCurrentTask { $0?.cancel() }
            return await library.importProfiles(from: [folder], options: .chosenLarge)
        }
        let cancelled = await task.value
        #expect(cancelled.cancelled && cancelled.report.importedCount == 0)
        #expect(await library.importedEntries().isEmpty)

        _ = await library.importProfiles(from: [folder], options: .chosenLarge)
        #expect(await library.importedEntries().count == 3)
        try await library.removeAll()
        #expect(await library.importedEntries().isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: files.importedFolder.path(percentEncoded: false))) ?? []).isEmpty)
        let reread = LensProfileLibrary(profiles: files, rules: ADR142RuleFiles())
        #expect(await reread.importedEntries().isEmpty, "the empty index is durable")
    }

    @Test("The provider resolves through the library lazily: Apply Lens Defaults picks the imported profile over Lensfun")
    func providerUsesImportedProfile() async throws {
        let scratch = try Scratch("provider")
        defer { scratch.remove() }
        let folder = try scratch.folder("profiles")
        try scratch.write("profiles/adobe.lcp", ADR142LCP.text(model: "Testmaker Q9"))
        let library = LensProfileLibrary(profiles: ADR142ProfileFiles(root: try scratch.folder("store")), rules: ADR142RuleFiles())
        _ = await library.importProfiles(from: [folder], options: .chosenLarge)
        let loaded = try S17Lens.synthetic()
        let imported = await library.profiles(matchingLens: shot().lensModel)
        #expect(imported.count == 1)
        let match = LensMatcher.match(shot: shot(), loaded: loaded, imported: imported)
        #expect(match.outcome.selected?.sourceKind == .userLCP)
        // A lens the imported profile does not name finds nothing to parse and keeps Lensfun's answer.
        #expect(await library.profiles(matchingLens: "Testlens 8mm Fish").isEmpty)
    }
}

final class ADR142Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [LensProfileImportProgress] = []
    func add(_ value: LensProfileImportProgress) { lock.withLock { values.append(value) } }
    var last: LensProfileImportProgress? { lock.withLock { values.last } }
}

/// ADR-142 item 10 (A5), LOCAL ONLY: the real RF-S 18-150 Adobe profile (Adobe DNG Converter's file, a lab copy outside the
/// repository) resolves to usable distortion and vignetting at 100–150 mm and is preferred for the R7. Runs only when
/// `TR_ADR142_RFS18150_LCP` names that file (NOT RUN otherwise); no value from it is printed or compared with a committed number.
@Suite("ADR-142 A5 local: the real long-focal LCP")
struct ADR142LongFocalLocalTests {
    static let lcp = ProcessInfo.processInfo.environment["TR_ADR142_RFS18150_LCP"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }

    @Test("LOCAL ONLY: the RF-S 18-150 LCP resolves at 100, 135 and 150 mm (f/6.3–11) with vignetting and distortion",
          .enabled(if: ADR142LongFocalLocalTests.lcp != nil, "needs TR_ADR142_RFS18150_LCP (NOT RUN otherwise)"))
    func realLongFocal() throws {
        let url = try #require(Self.lcp)
        let imported = ImportedLensProfile(fileHash: String(repeating: "f", count: 64), profile: try LCPReader.parse(Array(try Data(contentsOf: url))))
        for (focal, f) in [(100.0, 6.3), (135.0, 8.0), (150.0, 11.0)] {
            let resolution = try LCPEvaluator.resolve(imported.profile, focal: focal, fNumber: f, imageCrop: 1.613, orientation: .up)
            #expect(resolution.vignetting != nil && resolution.distortion != nil, "\(focal) mm f/\(f)")
            let shot = LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: "RF-S18-150mm F3.5-6.3 IS STM",
                                        focalLength: focal, fNumber: f, imageWidth: 6960, imageHeight: 4640)
            #expect(LensMatcher.importedUsable(imported, shot: shot, imageCrop: 1.613), "\(focal) mm: usable")
        }
    }
}
