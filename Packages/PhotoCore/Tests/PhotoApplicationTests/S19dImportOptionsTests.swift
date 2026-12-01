import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// S19d import options in the coordinator with in-memory fakes (S19 brief sections 5.1, 5.3–5.6;
/// acceptance D1, D2, D4, D5, D7; WF-18/19/20): pairing, the rename and layouts, other files
/// copied alongside, the second copy, the steps applied at import and Synchronize Folder. The real
/// SQLite store is S19dImportOptionsStoreTests; the real app is ImportOptionsRealUseTests.
@Suite("S19d import options (coordinator, fakes)", .serialized)
struct S19dImportOptionsTests {
    struct Harness {
        let files = MemoryFileSystem()
        let sessions: CatalogSessionController
        let factory = ImportStoreFactory(withOptions: true)
        let coordinator: ImportCoordinator
        let presets = FakeImportPresets()

        init(captureTimes: [String: Int64] = [:]) {
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: factory)
            let resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            coordinator = ImportCoordinator(
                sessions: sessions, resolver: resolver,
                services: ImportCoordinator.Services(
                    fileAccess: files, metadataReader: FakeMetadataReader(captureTimes: captureTimes), digester: FakeDigester(),
                    sourceAccess: FakeSourceAccess(), templateCodec: FakeTemplateCodec(), recipeCodec: FakeRecipeCodec(), pins: FakeImportPins(),
                    presets: presets, calendar: calendar, now: { Date(timeIntervalSince1970: 1_791_000_000) }
                )
            )
        }

        func open() async throws -> MemoryImportStore {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/S19d.trcat", isDirectory: true))
            return try #require(factory.stores.withLock { $0.last }).memory
        }

        func put(_ path: String, _ text: String) { files.put(path, Data(text.utf8) + Data(repeating: UInt8(text.count % 251), count: 32)) }

        func run(_ request: ImportRequest) async throws -> JobID {
            let job = try await coordinator.start(request)
            try await waitIdle()
            return job
        }

        func waitIdle(timeout: TimeInterval = 20) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while await coordinator.activeJobID != nil {
                guard Date() < deadline else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "import did not finish") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    static func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    // MARK: Pairing (D5)

    @Test("D5 Add: a JPEG/HEIF/XMP beside its one RAW attaches as a sidecar; two RAWs are ambiguous; a lone JPEG is a photo; a MOV is reported")
    func addPairing() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/DCIM/IMG_0001.CR3", "raw 1")
        h.put("/card/DCIM/IMG_0001.JPG", "jpeg 1")
        h.put("/card/DCIM/IMG_0001.xmp", "xmp 1")
        h.put("/card/DCIM/IMG_0002.CR3", "raw 2")
        h.put("/card/DCIM/IMG_0002.HIF", "heif 2")
        h.put("/card/DCIM/IMG_0003.CR3", "raw 3a")
        h.put("/card/DCIM/IMG_0003.CR2", "raw 3b")
        h.put("/card/DCIM/IMG_0003.JPG", "jpeg 3")
        h.put("/card/DCIM/lone.jpg", "lone jpeg")
        h.put("/card/other/IMG_0001.JPG", "another folder")
        h.put("/card/DCIM/clip.MOV", "movie")
        let job = try await h.run(ImportRequest(mode: .add, source: Self.url("/card"), destination: nil))
        let items = store.items(job)
        func item(_ path: String) -> MemoryImportStore.Item? { items.first { $0.relativePath == path } }
        let raw1 = try #require(item("DCIM/IMG_0001.CR3")?.assetID)
        #expect(item("DCIM/IMG_0001.JPG")?.assetID == raw1 && item("DCIM/IMG_0001.JPG")?.detail == ImportOutcomeDetail.attachedSidecar)
        #expect(item("DCIM/IMG_0001.xmp")?.assetID == raw1)
        #expect(item("DCIM/IMG_0002.HIF")?.assetID == item("DCIM/IMG_0002.CR3")?.assetID, "RAW+HEIF like RAW+JPEG (U19-3)")
        #expect(item("DCIM/IMG_0003.JPG")?.state == .imported && item("DCIM/IMG_0003.JPG")?.note == ImportOutcomeDetail.ambiguousPair)
        #expect(item("DCIM/IMG_0003.JPG")?.detail != ImportOutcomeDetail.attachedSidecar, "two RAWs: never guessed")
        #expect(item("DCIM/lone.jpg")?.state == .imported && item("other/IMG_0001.JPG")?.state == .imported, "a lone JPEG and another folder's stem are photos")
        #expect(item("DCIM/clip.MOV")?.detail == UnsupportedReason.notAPhoto.rawValue, "Add never copies: reported (WF-19)")
        #expect(store.sidecarRows.map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.rendered, .rendered, .xmp])
        #expect(store.assetCount == 7, "four RAWs, the ambiguous JPEG, the lone JPEG and the other folder's JPEG; companions add none")
        #expect(store.commandKinds.filter { $0 == "import.attachSidecar" }.count == 3)
    }

    @Test("D5: a companion whose RAW failed is retried with it; a RAW that is not a photo leaves its JPEG a photo of its own")
    func companionOfFailedOrUnsupportedRaw() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/IMG_0001.CR3", "raw 1")
        h.put("/card/IMG_0001.JPG", "jpeg 1")
        h.put("/card/bad_0002.CR3", "unreadable raw")
        h.put("/card/bad_0002.JPG", "jpeg of the unreadable raw")
        h.files.state.withLock { $0.diskFullFor = ["/card/IMG_0001.CR3"] }
        let job = try await h.run(ImportRequest(mode: .copy, source: Self.url("/card"), destination: Self.url("/dest")))
        let items = store.items(job)
        #expect(items.first { $0.relativePath == "IMG_0001.CR3" }?.state == .transferError)
        #expect(items.first { $0.relativePath == "IMG_0001.JPG" }?.state == .failed
                && items.first { $0.relativePath == "IMG_0001.JPG" }?.detail == ImportOutcomeDetail.rawNotImported)
        #expect(items.first { $0.relativePath == "bad_0002.JPG" }.map { $0.state == .unsupported || $0.note == ImportOutcomeDetail.rawUnsupported } == true)
        // Retry Failed: the RAW first, then its companion beside its copy with the RAW's name.
        h.files.state.withLock { $0.diskFullFor = [] }
        try await h.coordinator.retryFailed(job: job)
        try await h.waitIdle()
        let retried = store.items(job)
        let raw = try #require(retried.first { $0.relativePath == "IMG_0001.CR3" })
        let jpeg = try #require(retried.first { $0.relativePath == "IMG_0001.JPG" })
        #expect(raw.state == .imported && jpeg.assetID == raw.assetID)
        #expect(jpeg.destinationPath.map { ($0 as NSString).deletingPathExtension } == raw.destinationPath.map { ($0 as NSString).deletingPathExtension })
    }

    // MARK: Copy options (D1, D2, D4)

    @Test("D1/D2/D4 Copy: rename template and one-folder layout reserved before copying; companion beside its RAW; MOV copied alongside; second copies verified")
    func copyOptions() async throws {
        let h = Harness(captureTimes: ["IMG_0042.CR3": 1_782_037_423_000, "IMG_0043.CR3": 1_782_037_424_000])
        let store = try await h.open()
        h.put("/card/DCIM/IMG_0042.CR3", "raw 42")
        h.put("/card/DCIM/IMG_0042.JPG", "jpeg 42")
        h.put("/card/DCIM/IMG_0043.CR3", "raw 43")
        h.put("/card/DCIM/clip.MOV", "movie")
        h.put("/card/DCIM/note.WAV", "audio")
        let template = try FakeTemplateCodec().template("{date:YYYYMMDD}-{originalNumber}", version: 1)
        let request = ImportRequest(
            mode: .copy, source: Self.url("/card"), destination: Self.url("/dest"), copyLayout: .singleFolder, layoutFolder: "Trip",
            rename: try ImportRenameSpec(template: template, custom: nil), secondCopyFolder: Self.url("/backup"), copyOtherFiles: true
        )
        let job = try await h.run(request)
        let paths = Set(h.files.allPaths)
        #expect(paths.isSuperset(of: ["/dest/Trip/20260621-0042.CR3", "/dest/Trip/20260621-0042.JPG", "/dest/Trip/20260621-0043.CR3",
                                      "/dest/Trip/clip.MOV", "/dest/Trip/note.WAV"]))
        let folder = "/backup/Imported on 2026-10-03/Trip"
        #expect(paths.isSuperset(of: ["\(folder)/20260621-0042.CR3", "\(folder)/20260621-0042.JPG", "\(folder)/20260621-0043.CR3", "\(folder)/clip.MOV"]))
        #expect(h.files.data("/backup/Imported on 2026-10-03/Trip/20260621-0042.CR3") == h.files.data("/card/DCIM/IMG_0042.CR3"))
        let items = store.items(job)
        #expect(items.filter { $0.detail == ImportOutcomeDetail.copiedAlongside }.map(\.relativePath).sorted() == ["DCIM/clip.MOV", "DCIM/note.WAV"])
        #expect(items.filter { $0.detail == ImportOutcomeDetail.copiedAlongside }.allSatisfy { $0.state == .unsupported && $0.assetID == nil })
        let copies = store.secondCopyRows(job)
        #expect(copies.count == 5 && copies.values.allSatisfy { $0.state == .verified })
        #expect(store.assetCount == 2, "the RAWs only (WF-19: other files are never catalogued)")
        #expect(h.files.state.withLock { $0.sourceWrites } == 0)
        // The intent froze every option (version 2).
        let intent = try #require(try await h.coordinator.intent(job: job))
        #expect(intent.v == 2 && intent.rename?.template == "{date:YYYYMMDD}-{originalNumber}" && intent.layoutFolder == "Trip"
                && intent.secondCopy?.folder == "Imported on 2026-10-03" && intent.copyOtherFiles == true)
    }

    @Test("D1: a rename collision gets -2 (the engine's policy); a template that renders an empty name fails that photo, never renames it silently")
    func renameCollisions() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/a/IMG_0042.CR3", "first")
        h.put("/card/b/IMG_0042.CR3", "second")
        let template = try FakeTemplateCodec().template("{date:YYYYMMDD}-{originalNumber}", version: 1)
        let job = try await h.run(ImportRequest(
            mode: .copy, source: Self.url("/card"), destination: Self.url("/dest"), rename: try ImportRenameSpec(template: template, custom: nil)
        ))
        let names = Set(store.items(job).compactMap(\.destinationPath).map { ($0 as NSString).lastPathComponent })
        #expect(names == ["20260621-0042.CR3", "20260621-0042-2.CR3"])
        // {custom} with Custom Text of spaces: refused at the sheet; a frozen one fails per photo.
        #expect(throws: PhotoError.self) { try ImportRenameSpec(template: try FakeTemplateCodec().template("{custom}", version: 1), custom: "  ") }
    }

    @Test("ADR-129 (campaign S19d): a lone JPEG renamed after a RAW's companion never takes the name a later RAW's companion needs; an exhausted name never says 'appeared'")
    func standaloneNeverTakesACompanionName() async throws {
        let h = Harness()
        let store = try await h.open()
        // Processing order: the RAWs (phase 0), then a/…JPG, a2/…JPG, b/…JPG (phase 1, by path).
        h.put("/card/a/IMG_0042.CR3", "raw a")
        h.put("/card/a/IMG_0042.JPG", "jpeg of raw a")
        h.put("/card/a2/IMG_0042.JPG", "lone jpeg")
        h.put("/card/b/IMG_0042.CR3", "raw b")
        h.put("/card/b/IMG_0042.JPG", "jpeg of raw b")
        let template = try FakeTemplateCodec().template("{date:YYYYMMDD}-{originalNumber}", version: 1)
        let job = try await h.run(ImportRequest(
            mode: .copy, source: Self.url("/card"), destination: Self.url("/dest"), rename: try ImportRenameSpec(template: template, custom: nil)
        ))
        let items = store.items(job)
        func item(_ path: String) throws -> MemoryImportStore.Item { try #require(items.first { $0.relativePath == path }) }
        func name(_ path: String) throws -> String? { try item(path).destinationPath.map { ($0 as NSString).lastPathComponent } }
        let rawA = try item("a/IMG_0042.CR3"), rawB = try item("b/IMG_0042.CR3")
        #expect(try name("a/IMG_0042.CR3") == "20260621-0042.CR3" && name("b/IMG_0042.CR3") == "20260621-0042-2.CR3")
        // Each companion sits beside its RAW under the RAW's new stem.
        let companionB = try item("b/IMG_0042.JPG")
        #expect(companionB.state == .imported && companionB.assetID == rawB.assetID && companionB.detail == ImportOutcomeDetail.attachedSidecar,
                "the companion of b's RAW: \(companionB.state) \(companionB.detail ?? "-")")
        #expect(try name("b/IMG_0042.JPG") == "20260621-0042-2.JPG")
        #expect(try item("a/IMG_0042.JPG").assetID == rawA.assetID && name("a/IMG_0042.JPG") == "20260621-0042.JPG")
        // The lone JPEG is its own photo under a name no RAW of this job has.
        let lone = try item("a2/IMG_0042.JPG")
        #expect(lone.state == .imported && lone.assetID != nil && lone.assetID != rawA.assetID && lone.assetID != rawB.assetID)
        #expect(try name("a2/IMG_0042.JPG") == "20260621-0042-3.JPG")
        #expect(items.allSatisfy { $0.state != .transferError })

        // A companion whose one name is taken anyway (a file already at the destination) says so, not "appeared".
        h.put("/dest/Trip/20260621-0043.JPG", "someone else's file")
        let foreign = h.files.data("/dest/Trip/20260621-0043.JPG")
        h.put("/card2/IMG_0043.CR3", "raw 43")
        h.put("/card2/IMG_0043.JPG", "jpeg 43")
        let second = try await h.run(ImportRequest(
            mode: .copy, source: Self.url("/card2"), destination: Self.url("/dest"), copyLayout: .singleFolder, layoutFolder: "Trip",
            rename: try ImportRenameSpec(template: template, custom: nil)
        ))
        let jpeg = try #require(store.items(second).first { $0.relativePath == "IMG_0043.JPG" })
        #expect(jpeg.state == .transferError && jpeg.detail == "companionNameTaken", "\(jpeg.state) \(jpeg.detail ?? "-")")
        let text = try #require(ImportOutcomeText.reason(code: jpeg.code, detail: jpeg.detail))
        #expect(!text.contains("appeared") && text == "The name beside its RAW is already taken at the destination", "\(text)")
        #expect(ImportOutcomeText.reason(code: PhotoErrorCode.invalidInput.rawValue, detail: "noFreeDestinationName")?.contains("already taken") == true)
        #expect(foreign != nil && h.files.data("/dest/Trip/20260621-0043.JPG") == foreign, "never overwritten")
    }

    // MARK: Apply during import (WF-18; S22c A17)

    static func application(name: String = "Warm") throws -> PresetApplication {
        PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: FakeDigester.digest(Data("preset".utf8)),
            capabilityHash: FakeDigester.digest(Data("capability".utf8)), tableVersion: "test", mode: .full, name: name, appliedRowIDs: ["Exposure2012"],
            delta: PresetRecipeDelta(exposure: try ExposureValue(hundredths: 50))
        )
    }

    @Test("Preset at import: one develop.applyPreset step per photo on the baseline, pinned, labeled “Import: Preset …”; a RAW without a pin is noted")
    func presetStep() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/IMG_0001.CR3", "raw 1")
        h.put("/card/IMG_nopin.CR3", "raw 2")
        let application = try Self.application()
        let job = try await h.run(ImportRequest(mode: .add, source: Self.url("/card"), destination: nil, preset: try ImportPresetChoice(application: application)))
        let registrations = store.registrationRows
        let pinned = try #require(registrations.first { $0.locationRelativePath == "IMG_0001.CR3" })
        let step = try #require(pinned.presetStep)
        #expect(step.kind == EditCommandKind.applyPreset && step.label == "Import: Preset Warm" && step.action == .edit)
        #expect(step.baseRevisionID == pinned.revisionID && step.expectedGeneration == .initial && step.variantID == pinned.variantID)
        let intent = String(decoding: step.intent, as: UTF8.self)
        #expect(intent.contains("\"importJob\":\"\(job)\"") && intent.contains("\"gestureKind\":\"preset\"") && intent.contains("\"applyPreset\""))
        let unpinned = try #require(registrations.first { $0.locationRelativePath == "IMG_nopin.CR3" })
        #expect(unpinned.presetStep == nil && unpinned.optionsNote == "presetSkipped:decoderUnresolved")
        // A Partial preset can never be chosen at import.
        let partial = PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: application.sourceHash, capabilityHash: application.capabilityHash,
            tableVersion: "test", mode: .supportedOnly, name: "Partial", appliedRowIDs: [], delta: application.delta
        )
        #expect(throws: PhotoError.self) { try ImportPresetChoice(application: partial) }
    }

    @Test("A resumed job re-derives the frozen preset; when it changed, the remaining photos get no preset and say why")
    func presetChangedOnResume() async throws {
        let h = Harness()
        _ = try await h.open()
        let application = try Self.application()
        let spec = ImportPresetSpec(
            presetID: application.presetID, versionID: application.versionID, name: application.name, sourceHash: application.sourceHash,
            capabilityHash: application.capabilityHash, applicationHash: FakeDigester().sha256(of: try CanonicalJSON.encode(application))
        )
        let intent = ImportJobIntent(mode: .add, duplicatePolicy: .skipSuspectedDuplicates, layout: nil, sourceRootID: SourceRootID(), destinationRootID: nil,
                                     sourceName: "card", preset: spec)
        // Same version, same bytes: applied.
        h.presets.set(application)
        let prepared = try await h.coordinator.prepareOptions(job: JobID(), intent: intent)
        #expect(prepared.presetApplication == application && prepared.presetUnavailableReason == nil)
        // Another capability set since the start: not applied.
        h.presets.set(PresetApplication(
            presetID: application.presetID, versionID: application.versionID, sourceHash: application.sourceHash,
            capabilityHash: FakeDigester.digest(Data("newer".utf8)), tableVersion: "test", mode: .full, name: "Warm", appliedRowIDs: ["Exposure2012"],
            delta: application.delta
        ))
        let changed = try await h.coordinator.prepareOptions(job: JobID(), intent: intent)
        #expect(changed.presetApplication == nil && changed.presetUnavailableReason == "presetChanged")
        h.presets.set(nil)
        #expect(try await h.coordinator.prepareOptions(job: JobID(), intent: intent).presetUnavailableReason == "presetUnavailable")
    }

    @Test("Metadata at import: every imported photo (not companions) carries the frozen metadata step")
    func metadataStep() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/IMG_0001.CR3", "raw 1")
        h.put("/card/IMG_0001.JPG", "jpeg 1")
        let spec = try ImportMetadataSpec(template: nil, keywords: [["Places", "Japan", "Kyoto"]])
        let job = try await h.run(ImportRequest(mode: .add, source: Self.url("/card"), destination: nil, metadata: spec))
        let registrations = store.registrationRows
        #expect(registrations.count == 1 && registrations[0].metadataStep?.spec == spec && registrations[0].metadataStep?.jobID == job)
        #expect(store.sidecarRows.count == 1)
    }

    // MARK: Synchronize Folder (D7, D8)

    @Test("D7: a sync job imports only the folder's files the catalog does not name; a new JPEG beside a catalogued RAW attaches")
    func synchronize() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/photos/2026/a/IMG_0001.CR3", "raw 1")
        h.put("/photos/2026/b/IMG_0009.CR3", "raw elsewhere")
        _ = try await h.run(ImportRequest(mode: .add, source: Self.url("/photos"), destination: nil))
        #expect(store.assetCount == 2)
        let root = try #require(try await store.sourceRoots(role: .addSource).first)
        h.put("/photos/2026/a/IMG_0001.JPG", "late jpeg")
        h.put("/photos/2026/a/IMG_0002.CR3", "raw 2")
        h.put("/photos/2026/a/clip.MOV", "movie")
        h.put("/photos/2026/b/IMG_0010.CR3", "outside the folder")
        let job = try await h.coordinator.startSync(rootID: root.rootID, folder: "2026/a")
        try await h.waitIdle()
        let items = store.items(job)
        #expect(Set(items.map(\.relativePath)) == ["2026/a/IMG_0001.JPG", "2026/a/IMG_0002.CR3", "2026/a/clip.MOV"])
        #expect(items.first { $0.relativePath == "2026/a/IMG_0001.JPG" }?.detail == ImportOutcomeDetail.attachedSidecar)
        #expect(store.assetCount == 3)
        let intent = try #require(try await h.coordinator.intent(job: job))
        #expect(intent.isFolderSync && intent.syncFolder == "2026/a" && intent.mode == .add && intent.sourceRootID == root.rootID)
    }

    @Test("D7 scan: counts new photos, companions, other files and missing ones without changing anything")
    func syncScan() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/photos/a/IMG_0001.CR3", "raw 1")
        h.put("/photos/a/IMG_0003.CR3", "raw 3")
        _ = try await h.run(ImportRequest(mode: .add, source: Self.url("/photos"), destination: nil))
        let root = try #require(try await store.sourceRoots(role: .addSource).first)
        h.files.remove("/photos/a/IMG_0003.CR3")
        h.put("/photos/a/IMG_0001.JPG", "late jpeg")
        h.put("/photos/a/IMG_0002.CR3", "new raw")
        h.put("/photos/a/notes.txt", "text")
        let sync = FolderSyncCoordinator(sessions: h.sessions, resolver: SourceRootResolver(sessions: h.sessions, sourceAccess: FakeSourceAccess()),
                                         imports: h.coordinator, fileAccess: h.files)
        let commandsBefore = store.commandKinds.count
        let plan = try await sync.scan(rootID: root.rootID, folder: "a", token: CancellationToken())
        #expect(plan.summary.newPhotos == 1 && plan.summary.newCompanions == 1 && plan.summary.nonPhotos == 1)
        #expect(plan.summary.missing == 1 && plan.missingVariants.count == 1 && plan.markCount == 1)
        #expect(store.commandKinds.count == commandsBefore, "a scan changes nothing")
        let chunks = try FolderSyncCoordinator.markChunks(plan, opID: LibraryOpID())
        #expect(chunks.count == 1 && chunks[0].header.kind == LibraryOpKind.folderSyncMark && chunks[0].targets.count == 1)
        let text = String(decoding: chunks[0].intent, as: UTF8.self)
        #expect(text.contains("\"after\":\"missing\"") && text.contains("\"before\":\"available\""))
    }

    // MARK: Review B1 (ADR-115) findings on Synchronize Folder

    static func folderSync(_ h: Harness) -> FolderSyncCoordinator {
        FolderSyncCoordinator(sessions: h.sessions, resolver: SourceRootResolver(sessions: h.sessions, sourceAccess: FakeSourceAccess()),
                              imports: h.coordinator, fileAccess: h.files)
    }

    /// The catalog of these tests with a recording Library store (the sync-mark op, virtual copies).
    static func librarySetUp(_ h: Harness, raws: [String]) async throws -> (MemoryImportStore, FakeVariantStackStore, SourceRootID) {
        let store = try await h.open()
        let catalog = try #require(h.factory.stores.withLock { $0.last })
        let library = FakeVariantStackStore()
        catalog.library.withLock { $0 = library }
        for path in raws { h.put("/photos/" + path, "raw " + path) }
        _ = try await h.run(ImportRequest(mode: .add, source: Self.url("/photos"), destination: nil))
        let root = try #require(try await store.sourceRoots(role: .addSource).first)
        return (store, library, root.rootID)
    }

    /// Review B1 major 3. Before the fix a file already marked missing needed no new mark, so the scan
    /// skipped it before counting it or adding its photo to `missingVariants`: the second Synchronize
    /// showed missing = 0, Remove missing photos was disabled and returned nothing.
    @Test("Review B1 major 3: a second Synchronize finds the photos an earlier one marked missing; Remove missing returns them with no new mark")
    func syncRemovesPhotosMarkedMissingEarlier() async throws {
        let h = Harness()
        let (store, library, rootID) = try await Self.librarySetUp(h, raws: ["a/IMG_0001.CR3", "a/IMG_0002.CR3", "a/IMG_0003.CR3", "a/IMG_0004.CR3"])
        let deleted = ["a/IMG_0002.CR3", "a/IMG_0003.CR3", "a/IMG_0004.CR3"]
        for path in deleted { h.files.remove("/photos/" + path) }
        let expected = Set(deleted.compactMap { store.variant(relativePath: $0) })
        #expect(expected.count == 3)
        let sync = Self.folderSync(h)

        // Pass 1: mark only (Remove missing off, the default).
        let first = try await sync.scan(rootID: rootID, folder: "a", token: CancellationToken())
        #expect(first.summary.missing == 3 && first.summary.alreadyMissing == 0 && first.markCount == 3, "\(first.summary)")
        let marked = try await sync.apply(first, choice: FolderSyncChoice(importNew: false), showImportDialog: false)
        #expect(marked.marked == 3 && marked.markOp != nil && marked.removeVariants.isEmpty)
        #expect(library.recorded.map(\.header.kind) == [LibraryOpKind.folderSyncMark])
        // What that op committed to the three locations (this fake keeps the locations).
        for path in deleted { store.setAvailability(relativePath: path, .missing) }

        // Pass 2: the same three photos are missing; nothing new to mark.
        let second = try await sync.scan(rootID: rootID, folder: "a", token: CancellationToken())
        #expect(second.summary.missing == 3 && second.summary.alreadyMissing == 3, "\(second.summary)")
        #expect(second.markCount == 0, "no mark is written again")
        #expect(Set(second.missingVariants) == expected, "Remove missing photos is offered for the photos marked earlier")
        #expect(Set(second.summary.examples["missing"] ?? []) == Set(deleted))
        let removed = try await sync.apply(second, choice: FolderSyncChoice(importNew: false, removeMissing: true), showImportDialog: false)
        #expect(Set(removed.removeVariants) == expected && removed.removeCopies == 0)
        #expect(removed.markOp == nil && removed.marked == 0 && library.recorded.count == 1, "no second sync-mark op")
    }

    /// Review B1 major 4. Before the fix the plan carried only the masters (`syncCatalogEntries` returns
    /// each asset's master) and the dialog removed exactly those: "Copy 1" of a deleted file stayed live.
    @Test("Review B1 major 4: Remove missing takes the missing photos' live virtual copies, named in the plan and read again when applied")
    func syncRemoveMissingTakesVirtualCopies() async throws {
        let h = Harness()
        let (store, library, rootID) = try await Self.librarySetUp(h, raws: ["a/IMG_0001.CR3", "a/IMG_0002.CR3"])
        let master = try #require(store.variant(relativePath: "a/IMG_0001.CR3"))
        let kept = try #require(store.variant(relativePath: "a/IMG_0002.CR3"))
        let copy = VariantID()
        let keptCopy = VariantID()
        library.withLock { library.copiesOfMasters = [master: [copy], kept: [keptCopy]] }
        h.files.remove("/photos/a/IMG_0001.CR3")
        let sync = Self.folderSync(h)
        let plan = try await sync.scan(rootID: rootID, folder: "a", token: CancellationToken())
        #expect(plan.missingVariants == [master] && plan.missingCopies == [copy], "the dialog names the copy")
        #expect(FolderSyncLabels.removeMissing(photos: plan.missingVariants.count, copies: plan.missingCopies.count)
            == "Remove 1 missing photo and its virtual copy from catalog (files are not deleted; ⌘Z undoes it)")
        // A copy made after the scan goes too: apply reads the copies again.
        let late = VariantID()
        library.withLock { library.copiesOfMasters[master] = [copy, late] }
        let result = try await sync.apply(plan, choice: FolderSyncChoice(importNew: false, removeMissing: true), showImportDialog: false)
        #expect(result.removeVariants == [master, copy, late] && result.removeCopies == 2)
        #expect(!result.removeVariants.contains(kept) && !result.removeVariants.contains(keptCopy), "a photo still on disk keeps its copies")
        // Remove missing off: nothing to remove, copies are not read.
        let markOnly = try await sync.apply(plan, choice: FolderSyncChoice(importNew: false), showImportDialog: false)
        #expect(markOnly.removeVariants.isEmpty && markOnly.removeCopies == 0)
    }

    /// Review B1 minor 19. Before the fix every failed read (EACCES, EIO, ELOOP…) was taken as absent:
    /// those photos were marked missing and offered for removal, and a volume that went away was
    /// never noticed, so Remove missing could remove every remaining photo of a disconnected SSD.
    @Test("Review B1 minor 19: unreadable files are listed, never missing; a root that went away is refused at scan and at apply with nothing changed")
    func syncReadErrorsAndAGoneRootAreNotMissing() async throws {
        let h = Harness()
        let (store, library, rootID) = try await Self.librarySetUp(h, raws: ["a/IMG_0001.CR3", "a/IMG_0002.CR3", "a/IMG_0003.CR3"])
        h.files.state.withLock { s in
            s.readFailures["/photos/a/IMG_0002.CR3"] = PhotoError(.permissionDenied, safeDiagnostic: "open import file read-only failed: EACCES (13)")
            s.readFailures["/photos/a/IMG_0003.CR3"] = PhotoError(.ioFailure, retryability: .transient, safeDiagnostic: "open import file read-only failed: EIO (5)")
        }
        let sync = Self.folderSync(h)
        let unreadable = try await sync.scan(rootID: rootID, folder: "a", token: CancellationToken())
        #expect(unreadable.summary.missing == 0 && unreadable.summary.unreadable == 2 && unreadable.markCount == 0, "\(unreadable.summary)")
        #expect(unreadable.missingVariants.isEmpty, "an unreadable photo is never offered for removal")
        #expect(Set(unreadable.summary.examples["unreadable"] ?? []) == ["a/IMG_0002.CR3", "a/IMG_0003.CR3"])
        h.files.state.withLock { $0.readFailures = [:] }

        // A plan made while the root was there; then the volume goes away (every file of the root is gone).
        h.files.remove("/photos/a/IMG_0001.CR3")
        let gonePhoto = try #require(store.variant(relativePath: "a/IMG_0001.CR3"))
        let plan = try await sync.scan(rootID: rootID, folder: "a", token: CancellationToken())
        #expect(plan.missingVariants == [gonePhoto])
        h.files.remove("/photos/a/IMG_0002.CR3")
        h.files.remove("/photos/a/IMG_0003.CR3")
        do {
            _ = try await sync.apply(plan, choice: FolderSyncChoice(importNew: false, removeMissing: true), showImportDialog: false)
            Issue.record("a plan was applied while its root was gone")
        } catch let error as PhotoError {
            #expect(error.code == .sourceUnavailable && FolderSyncCoordinator.isRootUnavailable(error), "\(error)")
        }
        #expect(library.recorded.isEmpty, "nothing was marked")
        // A scan while the root is gone is refused too, never a plan with every photo missing.
        do {
            let gone = try await sync.scan(rootID: rootID, folder: "a", token: CancellationToken())
            Issue.record("a scan of a gone root returned a plan: \(gone.summary)")
        } catch let error as PhotoError {
            #expect(error.code == .sourceUnavailable && FolderSyncCoordinator.isRootUnavailable(error), "\(error)")
        }
    }
}
