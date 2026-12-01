import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

// MARK: Fakes (document 25: fakes never satisfy real-app tests; the real staging and reader are
// covered by PhotoFilesTests, PhotoCatalogTests, the DurabilityHost run and the UI scenarios).

final class FakeLightroomStaging: LightroomSourceStaging {
    struct State {
        var stageError: PhotoError?
        var removed = 0
        var swept = 0
        var existingFolders: Set<String> = []
        var existingFiles: Set<String> = []
        var filesAfter: [LightroomSourceFile]?
    }

    let log: CallLog
    let state = OSAllocatedUnfairLock(initialState: State())
    static let digest = try! SHA256Digest(hex: String(repeating: "ab", count: 32))
    static let files = [LightroomSourceFile(role: .catalog, byteLength: 1000, sha256: digest)]

    init(log: CallLog) { self.log = log }

    func stage(catalog: URL, stagingRoot: URL, isCancelled: @escaping @Sendable () -> Bool) throws -> LightroomStagedCatalog {
        log.append("stage")
        if let error = state.withLock({ $0.stageError }) { throw error }
        let folder = stagingRoot.appending(path: "run/lr", directoryHint: .isDirectory)
        return LightroomStagedCatalog(
            folder: folder, catalogURL: folder.appending(path: "catalog.lrcat"), openMode: .immutable, catalogFileName: catalog.lastPathComponent,
            sourceFiles: Self.files
        )
    }

    func currentSourceFiles(catalog: URL, like staged: LightroomStagedCatalog, isCancelled: @escaping @Sendable () -> Bool) throws -> [LightroomSourceFile] {
        log.append("rehash")
        return state.withLock { $0.filesAfter } ?? Self.files
    }

    func removeStaging(_ staged: LightroomStagedCatalog) {
        log.append("removeStaging")
        state.withLock { $0.removed += 1 }
    }

    func removeAbandonedStaging(in stagingRoot: URL) {
        state.withLock { $0.swept += 1 }
    }

    /// A folder URL's path keeps its trailing slash; the fake's sets hold plain paths.
    static func plainPath(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func folderExists(at url: URL) -> Bool {
        let path = Self.plainPath(url)
        return state.withLock { $0.existingFolders.contains(path) }
    }

    /// The fake's volumes: the system volume and the fixtures' /Volumes/Old (ADR-129 item 6(e)).
    func mountedVolumes() -> MountedVolumeSnapshot {
        MountedVolumeSnapshot(volumes: [
            MountedVolume(mountPoint: "/", fileSystemType: "apfs", isLocal: true),
            MountedVolume(mountPoint: "/Volumes/Old", fileSystemType: "apfs", isLocal: true),
        ])
    }

    /// The fake grants its fixtures' folders (ADR-129 item 6(g)).
    func recordedPathAccess() -> RecordedPathAccess {
        RecordedPathAccess(homeDirectory: nil, entitledFolders: [], grantedFolders: ["/Volumes/Old", "/fake"])
    }

    func existingFileCount(in folder: URL, relativePaths: [String]) -> Int {
        let files = state.withLock { $0.existingFiles }
        let base = Self.plainPath(folder)
        return relativePaths.filter { files.contains(base + "/" + $0) }.count
    }
}

final class FakeLightroomSource: LightroomCatalogSource {
    struct State {
        var photos: [LightroomPhotoScanRecord] = []
        var roots: [LightroomRootRecord] = []
        var files: [Int64: [LightroomFileRecord]] = [:]
        var organization: [LightroomPreviewEntry] = []
        var integrity = true
        var pageSizes: [Int] = []
        var interrupted = 0
        var closed = 0
        var onPage: (@Sendable (Int) -> Void)?
    }

    let version = LightroomCatalogVersion(databaseVersion: "1504001", cameraRawVersion: "18.0.0")
    let skippedFamilies: [LightroomSchemaFamily] = [.stacks]
    let log: CallLog
    let state = OSAllocatedUnfairLock(initialState: State())

    init(log: CallLog) { self.log = log }

    func passesIntegrityCheck() throws -> Bool {
        log.append("integrity")
        return state.withLock { $0.integrity }
    }

    func organizationCounts() throws -> [LightroomPreviewEntry] {
        log.append("counts")
        return state.withLock { $0.organization }
    }

    func roots() throws -> [LightroomRootRecord] {
        log.append("roots")
        return state.withLock { $0.roots }
    }

    func photoPage(after idLocal: Int64, limit: Int) throws -> [LightroomPhotoScanRecord] {
        let (page, hook) = state.withLock { state -> ([LightroomPhotoScanRecord], (@Sendable (Int) -> Void)?) in
            let page = Array(state.photos.filter { $0.id > idLocal }.prefix(limit))
            state.pageSizes.append(page.count)
            return (page, state.onPage)
        }
        hook?(state.withLock { $0.pageSizes.count })
        if state.withLock({ $0.interrupted }) > 0 { throw PhotoError(.cancelled, safeDiagnostic: "interrupted") }
        return page
    }

    func filePage(inRoot rootID: Int64, after idLocal: Int64, limit: Int) throws -> [LightroomFileRecord] {
        state.withLock { Array(($0.files[rootID] ?? []).filter { $0.id > idLocal }.prefix(limit)) }
    }

    func historySteps(forImage idLocal: Int64) throws -> [LightroomHistoryStepRecord] { [] }

    func interrupt() { state.withLock { $0.interrupted += 1 } }

    func close() {
        log.append("close")
        state.withLock { $0.closed += 1 }
    }
}

final class FakeLightroomFactory: LightroomCatalogSourceFactory {
    let source: FakeLightroomSource
    let openError = OSAllocatedUnfairLock<PhotoError?>(initialState: nil)

    init(source: FakeLightroomSource) { self.source = source }

    func open(_ staged: LightroomStagedCatalog) throws -> any LightroomCatalogSource {
        source.log.append("open")
        if let error = openError.withLock({ $0 }) { throw error }
        return source
    }
}

struct FakeClassifier: LightroomDevelopClassifying {
    let classifierIdentity = "fake classifier v1"
    let seen = OSAllocatedUnfairLock<[String?]>(initialState: [])

    func classify(_ document: LightroomDevelopDocument) -> LightroomDevelopClassification {
        seen.withLock { $0.append(document.processVersion) }
        let hasMasks = document.fields.contains { $0.path.contains("CorrectionMasks") }
        return LightroomDevelopClassification(
            outcome: hasMasks ? .partial : .fullySupportedWithSubstitutions, unverifiedMappings: 1, unknownFields: document.truncated ? 1 : 0
        )
    }
}

func lightroomFacts(
    process: String? = "15.4", profile: String? = "Camera Faithful", look: String? = nil, lens: Bool = false, preset: Bool = false,
    masks: [LightroomMaskFact] = []
) -> LightroomDevelopFacts {
    let fields = masks.isEmpty ? [LightroomDevelopField(path: "s.Exposure2012", value: .number("0.35"))]
        : [LightroomDevelopField(path: "s.MaskGroupBasedCorrections[i].CorrectionMasks[j].What", value: .string("Mask/Image"))]
    return LightroomDevelopFacts(
        processVersion: process, cameraProfile: profile, lookName: look, lensProfileByName: lens, hasAppliedPresetRecord: preset, masks: masks,
        document: LightroomDevelopDocument(processVersion: process, fields: fields, truncated: false)
    )
}

/// S23a: the preview scanner's orchestration, the develop tally and the CSV report (A4: the
/// scanner has no catalog store at all; A14: the source is re-hashed after the read).
@Suite("S23a Lightroom import preview")
struct S23aLightroomPreviewTests {
    let log = CallLog()
    let staging: FakeLightroomStaging
    let source: FakeLightroomSource
    let factory: FakeLightroomFactory
    let catalog = URL(fileURLWithPath: "/fake/lightroom/Old Catalog.lrcat")
    let stagingRoot = URL(fileURLWithPath: "/fake/staging", isDirectory: true)

    init() {
        staging = FakeLightroomStaging(log: log)
        source = FakeLightroomSource(log: log)
        factory = FakeLightroomFactory(source: source)
    }

    func scanner(classifier: (any LightroomDevelopClassifying)? = nil) -> LightroomPreviewScanner {
        LightroomPreviewScanner(services: .init(staging: staging, sources: factory, classifier: classifier, stagingRoot: stagingRoot))
    }

    func refusal(_ error: PhotoError?) -> LightroomSourceRefusal? {
        if case .lightroomSource(let refusal)? = error?.detail { return refusal }
        return nil
    }

    static let radial = LightroomMaskFact(shape: .radialGradient, subType: nil, subCategory: nil, inverted: false)
    static let subject = LightroomMaskFact(shape: .aiSelection, subType: 1, subCategory: nil, inverted: false)
    static let background = LightroomMaskFact(shape: .aiSelection, subType: 1, subCategory: nil, inverted: true)
    static let hair = LightroomMaskFact(shape: .aiSelection, subType: 3, subCategory: 5, inverted: false)

    func seed(photos count: Int = 70) {
        source.state.withLock { state in
            state.photos = (1...count).map { index in
                let develop: LightroomDevelopScan
                switch index % 5 {
                case 0: develop = .absent
                case 1: develop = .blocked(kind: "malformed")
                case 2: develop = .parsed(lightroomFacts(masks: [Self.radial, Self.radial, Self.subject, Self.hair]))
                case 3: develop = .parsed(lightroomFacts(process: "5.7", profile: nil))
                default: develop = .parsed(lightroomFacts(process: "11.0", profile: "Adobe Standard", look: "Adobe Color", lens: true, preset: true))
                }
                return LightroomPhotoScanRecord(id: Int64(index * 10), isVirtualCopy: index % 7 == 0, develop: develop)
            }
            state.organization = [
                LightroomPreviewEntry(.photosTotal, count: count), LightroomPreviewEntry(.foldersRoots, count: 2),
                LightroomPreviewEntry(.editsHistorySteps, count: 9), LightroomPreviewEntry(.unsupportedFaces, count: 1),
            ]
            state.roots = [
                LightroomRootRecord(id: 1, name: "RootA", absolutePath: "/Volumes/Old/RootA/", relativePathFromCatalog: nil, folderCount: 2, photoCount: 40),
                LightroomRootRecord(id: 2, name: "RootB", absolutePath: "/Volumes/Old/RootB/", relativePathFromCatalog: "originals/RootB/", folderCount: 1, photoCount: 30),
            ]
            state.files = [
                1: (1...40).map { LightroomFileRecord(id: Int64($0), relativePath: "2026/SYN_\($0).CR3") },
                2: (1...30).map { LightroomFileRecord(id: Int64(100 + $0), relativePath: $0 == 30 ? "../escape.CR3" : "SYN_\($0).CR3") },
            ]
        }
    }

    // MARK: Orchestration

    @Test("Preview: stage → open → integrity → counts → roots → pages of ≤32 → folders → re-hash; nothing is closed or removed until the session closes")
    func happyPath() async throws {
        seed()
        staging.state.withLock { state in
            state.existingFolders = ["/fake/lightroom/originals/RootB"]
            state.existingFiles = Set((1...25).map { "/fake/lightroom/originals/RootB/SYN_\($0).CR3" })
        }
        let progress = OSAllocatedUnfairLock<[LightroomPreviewProgress]>(initialState: [])
        let session = try await scanner().preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { event in
            progress.withLock { $0.append(event) }
        }
        #expect(log.all == ["stage", "open", "integrity", "counts", "roots", "rehash"])
        #expect(source.state.withLock { $0.pageSizes } == [32, 32, 6, 0], "70 photos in pages of at most 32")
        let report = session.report
        #expect(report.catalogFileName == "Old Catalog.lrcat" && report.version.databaseVersion == "1504001")
        #expect(report.openMode == .immutable && report.sourceUnchanged && report.skippedFamilies == [.stacks])
        #expect(report.classification == nil, "no classifier joined: not evaluated, never zeros")
        #expect(report.count(.photosTotal) == 70)
        #expect(report.count(.editsWithoutSettings) == 14 && report.count(.editsBlocked) == 14 && report.count(.editsWithSettings) == 42)
        #expect(report.count(.editsLegacyProcess) == 14 && report.count(.editsOtherProcess) == 14 && report.count(.editsUnknownProcess) == 0)
        #expect(report.count(.editsCameraProfile, name: "Camera Faithful") == 14 && report.count(.editsCameraProfile, name: "Adobe Standard") == 14)
        #expect(report.count(.editsLook, name: "Adobe Color") == 14 && report.count(.editsLensProfile) == 14 && report.count(.editsPresetRecord) == 14)
        #expect(report.count(.masksPhotos) == 14 && report.count(.masksPhotosAI) == 14 && report.count(.masksRadial) == 28 && report.count(.masksAI) == 28)
        #expect(report.count(.masksAIKind, name: "Subject") == 14 && report.count(.masksAIKind, name: "Hair") == 14)
        #expect(report.count(.editsHistorySteps) == 9 && report.count(.unsupportedFaces) == 1)
        // Family order: photos, folders, …, edits (develop before the history total), masks, not imported.
        let families = report.entries.map(\.item.family)
        #expect(families == families.sorted { LightroomPreviewFamily.allCases.firstIndex(of: $0)! < LightroomPreviewFamily.allCases.firstIndex(of: $1)! })
        #expect(report.entries.last?.item == .unsupportedFaces)
        #expect(report.entries.firstIndex { $0.item == .editsWithSettings }! < report.entries.firstIndex { $0.item == .editsHistorySteps }!)

        // Roots: RootA is not on this Mac; RootB is next to the catalog with 25 of its 29 safe files.
        #expect(report.roots.map(\.status) == [.notFound, .foundNextToCatalog])
        #expect(report.roots[0].decision == .importOffline && report.roots[0].matchedFiles == nil)
        #expect(report.roots[1].decision == .useFolder && report.roots[1].matchedFiles == 25 && report.roots[1].checkedFiles == 29)
        #expect(report.roots[1].resolvedFolderName == "RootB")

        let events = progress.withLock { $0 }
        #expect(events.first == .copying && events.contains(.checking) && events.contains(.counting) && events.last == .checkingFolders)
        #expect(events.contains(.readingPhotos(done: 70, total: 70)))
        #expect(staging.state.withLock { $0.removed } == 0 && source.state.withLock { $0.closed } == 0)

        await session.close()
        await session.close()
        #expect(source.state.withLock { $0.closed } == 1 && staging.state.withLock { $0.removed } == 1, "close is idempotent")
        #expect(Array(log.all.suffix(2)) == ["close", "removeStaging"])
    }

    @Test("A root found at its recorded path wins; Locate… checks a chosen folder by relative path")
    func rootsAndLocate() async throws {
        seed()
        staging.state.withLock { state in
            state.existingFolders = ["/Volumes/Old/RootA", "/fake/lightroom/originals/RootB"]
            state.existingFiles = Set((1...40).map { "/Volumes/Old/RootA/2026/SYN_\($0).CR3" } + (1...3).map { "/chosen/Photos/2026/SYN_\($0).CR3" })
        }
        let session = try await scanner().preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { _ in }
        #expect(session.report.roots[0].status == .foundAtRecordedPath && session.report.roots[0].matchedFiles == 40)
        let located = try await session.locate(
            root: session.report.roots[0], in: URL(fileURLWithPath: "/chosen/Photos", isDirectory: true), cancellation: LightroomPreviewCancellation()
        )
        #expect(located.status == .located && located.matchedFiles == 3 && located.checkedFiles == 40 && located.decision == .useFolder)
        #expect(located.resolvedFolderName == "Photos" && located.root == session.report.roots[0].root)
        let cancelled = LightroomPreviewCancellation()
        cancelled.cancel()
        let error = await caughtPhotoErrorAsync {
            _ = try await session.locate(root: session.report.roots[0], in: URL(fileURLWithPath: "/chosen", isDirectory: true), cancellation: cancelled)
        }
        #expect(error?.code == .cancelled)
        await session.close()
    }

    @Test("A refusal from staging propagates and nothing is opened", arguments: [
        LightroomSourceRefusal.lockPresent, .rollbackJournalPresent, .notADatabase, .changedWhileCopying, .folderAccessRequired,
    ])
    func stagingRefusal(_ kind: LightroomSourceRefusal) async {
        staging.state.withLock { $0.stageError = PhotoError(.resourceUnavailable, detail: .lightroomSource(kind), safeDiagnostic: "refused") }
        let error = await caughtPhotoErrorAsync { _ = try await scanner().preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { _ in } }
        #expect(refusal(error) == kind)
        #expect(log.all == ["stage"])
        #expect(!LightroomImportText.message(for: error!).isEmpty)
    }

    @Test("A refusal at open (version, not a catalog) and a failed integrity check remove the staged copy")
    func openRefusals() async {
        seed()
        factory.openError.withLock { $0 = PhotoError(.unsupportedFormat, detail: .lightroomSource(.unsupportedVersion(found: "1300000")), safeDiagnostic: "v") }
        var error = await caughtPhotoErrorAsync { _ = try await scanner().preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { _ in } }
        #expect(refusal(error) == .unsupportedVersion(found: "1300000"))
        #expect(log.all == ["stage", "open", "removeStaging"])

        factory.openError.withLock { $0 = nil }
        source.state.withLock { $0.integrity = false }
        error = await caughtPhotoErrorAsync { _ = try await scanner().preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { _ in } }
        #expect(error?.code == .integrityFailure && refusal(error) == .damaged)
        #expect(Array(log.all.suffix(5)) == ["stage", "open", "integrity", "close", "removeStaging"])
        #expect(staging.state.withLock { $0.removed } == 2 && source.state.withLock { $0.closed } == 1)
    }

    @Test("Cancellation: before the start nothing is staged; during the page scan the source is interrupted and the copy removed")
    func cancellation() async {
        seed()
        let before = LightroomPreviewCancellation()
        before.cancel()
        var error = await caughtPhotoErrorAsync { _ = try await scanner().preview(catalog: catalog, cancellation: before) { _ in } }
        #expect(error?.code == .cancelled && log.all.isEmpty)

        let during = LightroomPreviewCancellation()
        source.state.withLock { $0.onPage = { page in if page == 2 { during.cancel() } } }
        error = await caughtPhotoErrorAsync { _ = try await scanner().preview(catalog: catalog, cancellation: during) { _ in } }
        #expect(error?.code == .cancelled)
        #expect(source.state.withLock { $0.interrupted } == 1, "a running statement is interrupted")
        #expect(source.state.withLock { $0.pageSizes.count } == 2)
        #expect(Array(log.all.suffix(2)) == ["close", "removeStaging"])
        #expect(during.isCancelled)
    }

    @Test("A source that changed during the read is reported, not hidden")
    func sourceChanged() async throws {
        seed(photos: 3)
        staging.state.withLock { $0.filesAfter = [LightroomSourceFile(role: .catalog, byteLength: 1001, sha256: FakeLightroomStaging.digest)] }
        let session = try await scanner().preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { _ in }
        #expect(!session.report.sourceUnchanged)
        #expect(LightroomPreviewCSV.render(session.report).contains("info,sourceUnchanged,,,no,"))
        await session.close()
    }

    @Test("The abandoned-staging sweep runs on request")
    func sweep() async {
        await scanner().removeAbandonedStaging()
        #expect(staging.state.withLock { $0.swept } == 1)
    }

    // MARK: Tally

    @Test("Process versions: before 6.7 is legacy, 15.4 is current, anything else applies with a warning, unreadable is unknown")
    func processClasses() {
        let cases: [(String?, LightroomDevelopTally.ProcessClass)] = [
            ("15.4", .current), ("5.7", .legacy), ("5.0", .legacy), ("6.6", .legacy), ("6.7", .other), ("10.0", .other), ("11.0", .other), ("16.0", .other),
            ("15.40", .other), (nil, .unknown), ("", .unknown), ("abc", .unknown), ("nan", .unknown), ("inf", .unknown),
        ]
        for (text, expected) in cases {
            #expect(LightroomDevelopTally.processClass(text) == expected, "\(text ?? "nil")")
        }
    }

    @Test("Classifier seam: legacy photos are unsupported without asking; outcomes and flags are summed; none joined means nil")
    func classifier() {
        let classifier = FakeClassifier()
        var tally = LightroomDevelopTally()
        let records: [LightroomDevelopScan] = [
            .parsed(lightroomFacts()), .parsed(lightroomFacts(masks: [Self.subject, Self.background])), .parsed(lightroomFacts(process: "5.7")),
            .absent, .blocked(kind: "limitExceeded"),
        ]
        for (index, develop) in records.enumerated() {
            tally.add(LightroomPhotoScanRecord(id: Int64(index), isVirtualCopy: false, develop: develop), classifier: classifier)
        }
        #expect(classifier.seen.withLock { $0 } == ["15.4", "15.4"], "the legacy photo is not sent to the classifier")
        let summary = tally.classification(identity: classifier.classifierIdentity)
        #expect(summary?.outcomes == [.fullySupportedWithSubstitutions: 1, .partial: 1, .unsupported: 1])
        #expect(summary?.photosWithUnverifiedMappings == 2 && summary?.photosWithUnknownFields == 0)
        #expect(summary?.classifierIdentity == "fake classifier v1")
        #expect(tally.classification(identity: nil) == nil)
        #expect(tally.photosScanned == 5)
        let entries = tally.entries()
        #expect(entries.first { $0.item == .masksAIKind && $0.name == "Background (inverted subject)" }?.count == 1)
        #expect(entries.first { $0.item == .masksAIKind && $0.name == "Subject" }?.count == 1)
        #expect(entries.filter { $0.name == nil }.map(\.item) == [
            .editsWithSettings, .editsWithoutSettings, .editsBlocked, .editsLegacyProcess, .editsOtherProcess, .editsUnknownProcess,
            .editsLensProfile, .editsPresetRecord, .masksPhotos, .masksPhotosAI, .masksRadial, .masksLinear, .masksBrush, .masksRange, .masksAI,
            .masksUnknown,
        ], "every unnamed item appears, zero included")
    }

    @Test("Names from the catalog are capped: the 32 most frequent, the rest summed")
    func nameCap() {
        var tally = LightroomDevelopTally()
        for index in 0..<40 {
            for _ in 0...(index % 3) {
                tally.add(LightroomPhotoScanRecord(id: 1, isVirtualCopy: false, develop: .parsed(lightroomFacts(profile: "Profile \(index)"))), classifier: nil)
            }
        }
        let profiles = tally.entries().filter { $0.item == .editsCameraProfile }
        #expect(profiles.count == LightroomDevelopTally.maximumNames + 1)
        #expect(profiles.last?.name == "Other profiles")
        #expect(profiles.reduce(0) { $0 + $1.count } == tally.photosScanned)
        #expect(profiles.dropLast().map(\.count) == profiles.dropLast().map(\.count).sorted(by: >))
    }

    // MARK: CSV

    @Test("CSV: fixed header, CRLF, RFC 4180 quoting, stable keys, no folder path, formula text neutralized")
    func csv() async throws {
        seed()
        source.state.withLock { state in
            state.organization.append(LightroomPreviewEntry(.photosCustomLabel, name: "=HYPERLINK(\"http://x\")", count: 2))
            state.organization.append(LightroomPreviewEntry(.photosCustomLabel, name: "To Print, \"soon\"\r\nplease", count: 1))
            state.roots[0] = LightroomRootRecord(id: 1, name: "+Root,A", absolutePath: "/Volumes/Old/Secret Path/RootA/", relativePathFromCatalog: nil,
                                                 folderCount: 2, photoCount: 40)
        }
        let session = try await scanner(classifier: FakeClassifier()).preview(catalog: catalog, cancellation: LightroomPreviewCancellation()) { _ in }
        let text = LightroomPreviewCSV.render(session.report)
        await session.close()
        #expect(text.hasPrefix("kind,key,name,count,text,detail\r\n") && text.hasSuffix("\r\n"))
        #expect(!text.contains("/Volumes/") && !text.contains("Secret Path") && !text.contains("/fake/"), "no folder path (C23-7)")
        let lines = text.components(separatedBy: "\r\n")
        #expect(lines.contains("info,catalog,,,Old Catalog.lrcat,"))
        #expect(lines.contains("info,catalogFormat,,,1504001,"))
        #expect(lines.contains("info,openMode,,,immutable,"))
        #expect(lines.contains("info,sourceUnchanged,,,yes,"))
        #expect(lines.contains("info,sourceSHA256,catalog,1000,\(String(repeating: "ab", count: 32)),"))
        #expect(lines.contains("info,classifier,,,fake classifier v1,"))
        #expect(lines.contains("count,photos.total,,70,\"Photos, including virtual copies\","))
        #expect(lines.contains { $0.hasPrefix("count,edits.cameraProfile,Camera Faithful,14,") })
        #expect(lines.contains { $0.hasPrefix("count,photos.customLabel,\"'=HYPERLINK(\"\"http://x\"\")\",2,") }, "a leading = is neutralized and quotes are doubled")
        #expect(lines.contains { $0.hasPrefix("count,photos.customLabel,\"To Print, \"\"soon\"\"  please\",1,") }, "control characters become spaces")
        #expect(lines.contains { $0.hasPrefix("root,1,\"'+Root,A\",40,Not found on this Mac,") && $0.hasSuffix("folders=2;status=notFound;decision=importOffline") })
        #expect(lines.contains { $0.hasPrefix("skipped,stacks,,,") })
        #expect(lines.contains("outcome,partial,,14,Partial,") && lines.contains("outcome,unsupported,,14,Unsupported,"))
        #expect(lines.contains { $0.hasPrefix("outcome,unverifiedMappings,,28,") })
        #expect(LightroomPreviewCSV.suggestedFileName(for: session.report) == "Old Catalog import preview.csv")
        // Every row has six fields (quoted commas do not split).
        for line in lines where !line.isEmpty {
            var fields = 1
            var quoted = false
            for character in line.unicodeScalars {
                if character == "\"" { quoted.toggle() } else if character == ",", !quoted { fields += 1 }
            }
            #expect(fields == 6, "\(line)")
        }
    }
}
