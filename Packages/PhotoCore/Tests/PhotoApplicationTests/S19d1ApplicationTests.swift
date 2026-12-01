import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// A metadata reader that answers like ImageIO would for the name's extension: rendered
/// photos for JPEG/HEIC/HIF/TIFF/PNG, a per-format reason for WebP/GIF, camera RAW otherwise.
struct RenderedAwareMetadataReader: SourceMetadataReader {
    func readMetadata(at url: URL) -> SourceMetadataResult {
        let name = url.lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        if name.contains("bad") { return .unsupported(.unreadable) }
        let rendered: [String: String] = ["jpg": "public.jpeg", "jpeg": "public.jpeg", "heic": "public.heic", "hif": "public.heif",
                                          "tif": "public.tiff", "tiff": "public.tiff", "png": "public.png"]
        if ext == "webp" { return .unsupported(.formatWebP) }
        if ext == "gif" { return .unsupported(.formatGIF) }
        let type = rendered[ext]
        return .photo(SourceImageMetadata(
            width: 6000, height: 4000, orientation: 1, orientationInvalid: false, captureTime: type == nil ? 1_782_052_623_000 : nil,
            captureOffset: nil, make: nil, model: nil, lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil,
            iso: nil, typeIdentifier: type ?? "com.canon.cr3-raw-image", mediaKind: type == nil ? .raw : .rendered
        ))
    }
}

/// S19d-1 application rules (ADR-047; ADR-037 item 4): standalone rendered files import as
/// photos while the JPEG/HEIF of a RAW pair stays a reported companion; Develop's labels for
/// supported and unsupported rendered files; the coordinator's placeholder and state flow;
/// export preflight and provider identity.
@Suite("S19d-1 application: rendered import, companion rule, Develop and export states", .serialized)
struct S19d1ApplicationTests {
    struct Harness {
        let files = MemoryFileSystem()
        let sessions: CatalogSessionController
        let factory = ImportStoreFactory()
        let coordinator: ImportCoordinator

        init() {
            let log = CallLog()
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: log), storeFactory: factory)
            let resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            coordinator = ImportCoordinator(
                sessions: sessions, resolver: resolver,
                services: ImportCoordinator.Services(
                    fileAccess: files, metadataReader: RenderedAwareMetadataReader(), digester: FakeDigester(), sourceAccess: FakeSourceAccess()
                )
            )
        }

        func open() async throws -> MemoryImportStore {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/S19d1.trcat", isDirectory: true))
            return try #require(factory.stores.withLock { $0.last }).memory
        }

        func put(_ path: String, _ text: String) { files.put(path, Data(text.utf8)) }

        func run(_ request: ImportRequest) async throws -> JobID {
            let job = try await coordinator.start(request)
            let deadline = Date().addingTimeInterval(20)
            while await coordinator.activeJobID != nil {
                guard Date() < deadline else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "import did not finish") }
                try await Task.sleep(for: .milliseconds(5))
            }
            return job
        }
    }

    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    // MARK: Import

    @Test("Add: standalone JPEG, HEIC, TIFF and PNG import as photos; a RAW's JPEG/HEIF companion never becomes a second asset; other formats keep their reason")
    func standaloneAndCompanions() async throws {
        let h = Harness()
        let store = try await h.open()
        // A RAW+JPEG pair, a RAW+HEIF pair (ADR-048), a pair whose spellings differ in case, and standalone files.
        h.put("/card/DCIM/IMG_0001.CR3", "raw-1")
        h.put("/card/DCIM/IMG_0001.JPG", "jpeg-of-raw-1")
        h.put("/card/DCIM/IMG_0002.CR3", "raw-2")
        h.put("/card/DCIM/IMG_0002.HIF", "heif-of-raw-2")
        h.put("/card/DCIM/IMG_0003.cr3", "raw-3")
        h.put("/card/DCIM/img_0003.jpeg", "jpeg-of-raw-3")
        h.put("/card/DCIM/phone.heic", "standalone-heic")
        h.put("/card/DCIM/scan.tif", "standalone-tiff")
        h.put("/card/DCIM/shot.png", "standalone-png")
        h.put("/card/DCIM/IMG_0100.jpg", "standalone-jpeg")
        h.put("/card/other/IMG_0001.jpg", "same stem as a RAW, another folder: standalone")
        h.put("/card/DCIM/anim.gif", "gif")
        h.put("/card/DCIM/web.webp", "webp")
        let job = try await h.run(ImportRequest(mode: .add, source: url("/card"), destination: nil))
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.state == .completed && summary.counts.reconciles && summary.counts.pending == 0)
        #expect(summary.counts[.imported] == 8, "3 RAW + HEIC + TIFF + PNG + 2 standalone JPEG: \(summary.counts.byState)")
        #expect(summary.counts[.unsupported] == 5, "3 companions + GIF + WebP")
        #expect(store.assetCount == 8)
        let imported = Set(store.assets.map(\.relativePath))
        #expect(imported == ["DCIM/IMG_0001.CR3", "DCIM/IMG_0002.CR3", "DCIM/IMG_0003.cr3", "DCIM/phone.heic", "DCIM/scan.tif", "DCIM/shot.png",
                             "DCIM/IMG_0100.jpg", "other/IMG_0001.jpg"])
        let rows = try await h.coordinator.reportRows(job: job)
        let details = Dictionary(uniqueKeysWithValues: rows.map { ($0.relativePath, $0.outcomeDetail ?? "") })
        #expect(details["DCIM/IMG_0001.JPG"] == "rawCompanion:JPEG:IMG_0001.CR3" && details["DCIM/IMG_0002.HIF"] == "rawCompanion:HEIF:IMG_0002.CR3")
        #expect(details["DCIM/img_0003.jpeg"]?.hasPrefix("rawCompanion:JPEG:") == true, "a companion whose name differs only in case")
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: details["DCIM/IMG_0001.JPG"])
            == "JPEG companion of IMG_0001.CR3: not imported separately yet")
        // A JPEG without a same-stem RAW in its folder imports standalone.
        #expect(details["DCIM/IMG_0100.jpg"] == nil && details["other/IMG_0001.jpg"] == nil)
        #expect(details["DCIM/anim.gif"] == "formatGIF" && details["DCIM/web.webp"] == "formatWebP")
        #expect(h.files.state.withLock { $0.sourceWrites } == 0)

        // The same folder again: every photo, rendered or RAW, is already in the catalog; companions are reported again.
        let again = try await h.run(ImportRequest(mode: .add, source: url("/card"), destination: nil))
        let second = try #require(try await store.importJobSummary(job: again))
        #expect(second.counts[.alreadyImported] == 8 && second.counts[.imported] == 0 && second.counts[.unsupported] == 5)
        #expect(store.assetCount == 8)
    }

    @Test("Copy: a standalone JPEG is copied, verified and referenced like a RAW; its companion sibling is not copied")
    func copyImport() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/A/IMG_0001.CR3", "raw-1")
        h.put("/card/A/IMG_0001.JPG", "jpeg-of-raw-1")
        h.put("/card/A/standalone.jpg", "standalone-jpeg")
        let job = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/library")))
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.counts[.imported] == 2 && summary.counts[.unsupported] == 1 && summary.counts.reconciles)
        let copied = h.files.state.withLock { state in state.files.keys.filter { $0.hasPrefix("/library/") }.sorted() }
        #expect(copied.count == 2 && copied.contains { $0.hasSuffix("/standalone.jpg") } && copied.contains { $0.hasSuffix("/IMG_0001.CR3") })
        #expect(!copied.contains { $0.uppercased().hasSuffix("IMG_0001.JPG") }, "the companion is not copied (copy-alongside is the rest of S19d)")
        #expect(h.files.data("/library/undated/standalone.jpg") == Data("standalone-jpeg".utf8), "no capture date: the undated folder")
    }

    @Test("Companion candidates: the same folder and stem with every RAW extension in both cases; no extension → none")
    func companionCandidates() {
        let candidates = RenderedCompanionRule.rawSiblingCandidates(ofRendered: "DCIM/100CANON/IMG_0042.JPG")
        #expect(candidates.count == 2 * ImportFileClass.rawExtensions.count)
        #expect(candidates.contains("DCIM/100CANON/IMG_0042.CR3") && candidates.contains("DCIM/100CANON/IMG_0042.cr3"))
        #expect(candidates.contains("DCIM/100CANON/IMG_0042.dng") && candidates.allSatisfy { $0.hasPrefix("DCIM/100CANON/IMG_0042.") })
        #expect(candidates.allSatisfy(ImportPaths.isSafeRelativePath))
        #expect(RenderedCompanionRule.rawSiblingCandidates(ofRendered: "top.jpg").contains("top.NEF"))
        #expect(RenderedCompanionRule.rawSiblingCandidates(ofRendered: "a.b/photo.final.heic").contains("a.b/photo.final.ARW"))
        #expect(RenderedCompanionRule.rawSiblingCandidates(ofRendered: "folder/noextension").isEmpty)
        #expect(candidates == RenderedCompanionRule.rawSiblingCandidates(ofRendered: "DCIM/100CANON/IMG_0042.JPG"), "stable order")
        // The rendered file's own extension case is tried first, so the reported RAW name is most likely the real one.
        #expect(candidates.first == "DCIM/100CANON/IMG_0042.3FR")
        #expect(RenderedCompanionRule.rawSiblingCandidates(ofRendered: "a/img_1.jpg").first == "a/img_1.3fr")
        #expect(RenderedCompanionRule.outcomeDetail(rendered: "a/IMG_1.JPG", rawSibling: "a/IMG_1.CR3") == "rawCompanion:JPEG:IMG_1.CR3")
        #expect(RenderedCompanionRule.outcomeDetail(rendered: "a/IMG_1.HIF", rawSibling: "a/IMG_1.CR3") == "rawCompanion:HEIF:IMG_1.CR3")
        #expect(RenderedCompanionRule.outcomeDetail(rendered: "IMG_1.tif", rawSibling: "IMG_1.dng") == "rawCompanion:image:IMG_1.dng")
    }

    @Test("Import report texts: a companion, the per-format reasons and the generic rendered reason are plain sentences")
    func outcomeTexts() {
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "rawCompanion:JPEG:IMG_0042.CR3")
            == "JPEG companion of IMG_0042.CR3: not imported separately yet")
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "rawCompanion:HEIF:IMG_0042.CR3")
            == "HEIF companion of IMG_0042.CR3: not imported separately yet")
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "rawCompanion:image:scan 1:2.dng")
            == "Companion of scan 1:2.dng: not imported separately yet", "a colon in the file name stays in the name")
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "rawCompanion") == "Companion of a RAW file: not imported separately yet")
        for (detail, word) in [("formatAVIF", "AVIF"), ("formatJPEGXL", "JPEG XL"), ("formatWebP", "WebP"), ("formatGIF", "GIF"),
                               ("formatBMP", "BMP"), ("formatPSD", "PSD")] {
            #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: detail) == "\(word) isn't supported as a source format")
        }
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "renderedFormat")?.hasPrefix("This image format isn't supported") == true)
    }

    // MARK: Develop texts

    static let hashA = FakeDigester.digest(Data("s19d1-a".utf8))
    static let hashB = FakeDigester.digest(Data("s19d1-b".utf8))

    static func header(model: String? = "RGB", alpha: Bool = false, profile: String? = "sRGB IEC61966-2.1", bits: Int = 8,
                       type: String = "public.jpeg", width: Int = 6000, height: Int = 4000) -> RenderedHeader {
        RenderedHeader(typeIdentifier: type, imageCount: 1, statusComplete: true, pixelWidth: width, pixelHeight: height, orientation: 1,
                       bitsPerComponent: bits, colorModel: model, hasAlpha: alpha, isIndexed: false, isFloat: false, profileName: profile,
                       hasGainMap: false)
    }

    /// An inspection as the rendered provider reports it for `header`.
    static func inspection(_ header: RenderedHeader) -> SourceInspection {
        let limits = RenderedLimits(memoryCeilingBytes: (3 << 30) - (512 << 20))
        let decodability = RenderedInspectionRule.decodability(header, limits: limits)
        let decodable = decodability.isDecodable
        let raw = RawInspection(
            providerID: RenderedProviderIdentity.providerID, supportedDecoderVersions: decodable ? ["1"] : [], defaultDecoderVersion: "1",
            nativeWidth: header.pixelWidth, nativeHeight: header.pixelHeight, providerOrientation: header.orientation, cameraModelListed: nil,
            controls: decodable ? RenderedInspectionRule.configurationControls(header) : [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: decodability,
            rendered: RenderedSourceFacts(header: header, notes: decodable ? RenderedInspectionRule.notes(header) : [])
        )
        let config = decodable ? DecodeConfig(sourceHash: hashA, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "26A434", orientation: 1) : nil
        return SourceInspection(inspection: raw, config: config, configHash: decodable ? hashB : nil, declaredSizeMismatch: false, orientationMismatch: false)
    }

    static func record(rendered: Bool = true, relativePath: String = "a/photo.jpg") -> DevelopSourceRecord {
        let asset = AssetID()
        let baseline = BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: rendered ? .rendered : .raw))
        let bytes = try! RecipeEncoder.encode(baseline)
        return DevelopSourceRecord(
            variantID: VariantID(), assetID: asset, sourceHash: hashA, rootID: SourceRootID(), relativePath: relativePath, orientation: 1,
            declaredWidth: 6000, declaredHeight: 4000, verifiedSize: 1000, verifiedModificationNanoseconds: 42, availability: .available,
            headRevisionID: RevisionID(), headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
            recipe: DevelopRecipe(baseline: baseline, exposure: .zero)
        )
    }

    @Test("Develop labels: a supported rendered file names its format, profile and the unavailable RAW-only controls; never 'Apple RAW decoder'")
    func supportedTexts() {
        let record = Self.record()
        #expect(DevelopStatusText.coverage(state: .loading, inspection: nil, record: record).hasPrefix("Inspecting the file… · "))
        #expect(DevelopStatusText.coverage(state: .loading, inspection: nil, record: Self.record(rendered: false)).hasPrefix("Inspecting RAW… · "))
        let tagged = DevelopStatusText.coverage(state: .decodable, inspection: Self.inspection(Self.header()), record: record)
        #expect(tagged.hasPrefix("Rendered file (JPEG, 8-bit, sRGB IEC61966-2.1) through ImageIO"))
        #expect(tagged.contains("White balance in kelvin, RAW decoder and RAW noise reduction: unavailable for rendered files"))
        #expect(!tagged.contains("Apple RAW decoder") && tagged.hasSuffix(DevelopStatusText.coverageCaveat))
        let untagged = DevelopStatusText.coverage(state: .decodable, inspection: Self.inspection(Self.header(profile: nil, bits: 16, type: "public.png")),
                                                  record: record)
        #expect(untagged.contains("PNG, 16-bit, untagged, assumed sRGB"))
        let details = DevelopStatusText.coverageDetails(inspection: Self.inspection(Self.header(profile: nil, type: "public.tiff")), record: record)
        #expect(details.first == "Provider: imageio-rendered version 1 (ImageIO rendered-format provider, ADR-047)")
        #expect(details.contains { $0.hasPrefix("Color: no profile in the file; assumed sRGB") })
        #expect(details.contains(RenderedStatusText.rawOnlyControlsUnavailable) && details.contains("Size: 6000×4000 (as the file declares)"))
        #expect(details.contains { $0.contains("ImageIO's bounded thumbnail") })
        #expect(!details.contains { $0.contains("resolved at render time") })
        let p3 = DevelopStatusText.coverageDetails(inspection: Self.inspection(Self.header(profile: "Display P3")), record: record)
        #expect(p3.contains { $0.contains("embedded profile “Display P3”") })
        // A placeholder of a rendered file is a file preview, not a camera preview.
        #expect(DevelopStatusText.previewLabel(quality: .embedded, state: .loading, zoom: .fit, diagnostic: false, updatingFull: false,
                                               renderedSource: true) == "File preview — not the develop rendering")
        #expect(DevelopStatusText.previewLabel(quality: .embedded, state: .loading, zoom: .fit, diagnostic: false, updatingFull: false)
            == DevelopStatusText.cameraPreview)
        #expect(DevelopStatusText.previewLabel(quality: .fit, state: .decodable, zoom: .fit, diagnostic: false, updatingFull: false,
                                               renderedSource: true) == "")
    }

    @Test("Develop labels: every unsupported rendered reason has its own text, and never the 'Unsupported RAW' wording")
    func unsupportedTexts() throws {
        let reasons: [RawUnsupportedReason] = [
            .renderedFormatAVIF, .renderedFormatJPEGXL, .renderedFormatWebP, .renderedFormatGIF, .renderedFormatBMP, .renderedFormatPSD,
            .renderedFormatOther, .renderedCMYK, .renderedLab, .renderedColorModel, .renderedIndexedColor, .renderedTransparency,
            .renderedFloatSamples, .renderedBitDepth, .renderedTooManyPixels, .renderedOverMemoryEstimate, .renderedInvalidSize,
            .renderedUndecodable,
        ]
        var texts = Set<String>()
        for reason in reasons {
            let text = try #require(RenderedStatusText.reason(reason), "\(reason)")
            texts.insert(text)
            let coverage = DevelopStatusText.coverage(state: .unsupported(reason), inspection: nil, record: Self.record())
            #expect(coverage == "Unsupported file: \(text) — not rendered · \(DevelopStatusText.coverageCaveat)")
            #expect(!coverage.contains("RAW"), "\(coverage)")
            #expect(DevelopStatusText.previewLabel(quality: nil, state: .unsupported(reason), zoom: .fit, diagnostic: false, updatingFull: false)
                == "Unsupported: \(text)")
            #expect(DevelopStatusText.previewLabel(quality: .embedded, state: .unsupported(reason), zoom: .fit, diagnostic: true, updatingFull: false)
                == "File preview — unsupported: \(text)")
        }
        #expect(texts.count == reasons.count, "one distinct text per reason")
        #expect(RenderedStatusText.reason(.renderedCMYK) == "CMYK color isn't supported")
        #expect(RenderedStatusText.reason(.renderedTransparency) == "the file has a transparency channel (alpha), which isn't supported yet")
        #expect(RenderedStatusText.exposureUnavailable("CMYK color isn't supported") == "Exposure is unavailable: CMYK color isn't supported")
        // RAW (Tier C) reasons keep their own texts.
        for reason in [RawUnsupportedReason.providerRejectedFile, .noDecoderVersion, .invalidNativeSize, .emptyOutput] {
            #expect(RenderedStatusText.reason(reason) == nil)
            #expect(DevelopStatusText.coverage(state: .unsupported(reason), inspection: nil, record: nil).hasPrefix("Unsupported RAW: "))
            #expect(DevelopStatusText.previewLabel(quality: .embedded, state: .unsupported(reason), zoom: .fit, diagnostic: false, updatingFull: false)
                == DevelopStatusText.unsupportedPreview)
        }
        let cmyk = Self.inspection(Self.header(model: "CMYK"))
        let details = DevelopStatusText.coverageDetails(inspection: cmyk, record: Self.record())
        #expect(details.contains("Not rendered: CMYK color isn't supported") && details.contains(RenderedStatusText.rawOnlyControlsUnavailable))
    }

    // MARK: Coordinator

    @MainActor
    @Test("Provider kind: a rendered recipe needs the rendered provider and a RAW recipe a RAW provider; a mismatch blocks rendering")
    func providerKindBlock() {
        let rendered = Self.record().recipe!
        let raw = Self.record(rendered: false).recipe!
        let renderedInspection = Self.inspection(Self.header())
        let rawInspection = S04DevelopTests.inspection()
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(rendered, renderedInspection) == nil)
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(raw, rawInspection) == nil)
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(rendered, rawInspection) == .failed(.integrityFailure))
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(raw, renderedInspection) == .failed(.integrityFailure))
        // An edited rendered recipe is never "pinned", so the decoder-unavailable rule never applies to it.
        let edited = DurableEditController.edited(rendered, patch: .setExposure(.clamping(hundredths: 100)),
                                                  pin: DecoderPin(providerID: "imageio-rendered", decoderVersion: "1"))
        #expect(edited.providerConfig == .rendered() && edited.exposure.hundredths == 100)
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(edited, renderedInspection) == nil)
    }

    /// A renderer that answers with a fixed rendered inspection and records calls.
    final class RenderedFakeService: DevelopRenderService {
        let inspection: SourceInspection
        let calls = Protected((inspect: 0, materialize: 0, embedded: 0))
        /// The order of the calls that matter ("embedded" before or after "inspect").
        let order = Protected([String]())

        init(_ inspection: SourceInspection) {
            self.inspection = inspection
        }

        func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
            calls.withLock { $0.inspect += 1 }
            order.withLock { $0.append("inspect") }
            return inspection
        }

        func cachedInspection(for source: RawSourceHandle) -> SourceInspection? { nil }
        func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
            calls.withLock { $0.materialize += 1 }
            order.withLock { $0.append("materialize") }
            return BufferDescriptor(width: 2560, height: 1707, bytesPerRow: 2560 * 8, sourceConfigHash: S19d1ApplicationTests.hashB,
                                    resolutionScale: 2.34375, storageOwner: "fake", domain: .renderedFileLinear)
        }

        func hasFitSurface(for source: RawSourceHandle) -> Bool { false }
        func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus {
            FullResolutionStatus(region: visible, bandsDone: 1, bandsTotal: 1, visibleReady: true, visibleSeconds: 0)
        }

        func fullResolutionStatus() -> FullResolutionStatus? { nil }
        func releaseFullResolution() {}
        func render(_ request: RenderRequest) async throws -> PresentationFrame {
            throw PhotoError(.cancelled, safeDiagnostic: "fake renderer produces no frames")
        }

        func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? {
            calls.withLock { $0.embedded += 1 }
            order.withLock { $0.append("embedded") }
            return nil
        }

        func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
        func storeRenderedPreviews(source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues,
                                   catalogID: CatalogID?) {}
        func pinSurfaces(for sourceHashes: Set<SHA256Digest>) {}
        func handleMemoryPressure(_ level: MemoryPressureLevel) {}
        func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? { nil }
        func statistics() -> RenderStatistics { RenderStatistics() }
        func resetSession() {}
    }

    func coordinator(_ service: RenderedFakeService, _ events: EventLog) -> DevelopRenderCoordinator {
        DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
    }

    /// ADR-093.1 made a rendered file's fit its full decode (long for a 45 MP JPEG or a 100 MP TIFF), so
    /// its bounded file preview is the immediate placeholder, as a RAW's camera preview is (ADR-115
    /// review E/F finding 6: without it the previous photo stayed on screen for the whole decode).
    @Test("A supported rendered file: its file preview is asked for before the inspection (the fit is the full decode, ADR-093.1), then the fit surface")
    func supportedOpen() async throws {
        let service = RenderedFakeService(Self.inspection(Self.header()))
        let events = EventLog()
        let record = Self.record()
        let coordinator = coordinator(service, events)
        await coordinator.open(record, context: S04DevelopTests.context(generation: 1))
        try await events.waitFor { $0.states.contains { $0.0 == record.variantID && $0.1 == .decodable } && $0.fitReady == 1 }
        #expect(service.calls.withLock { $0.embedded } == 1 && service.calls.withLock { $0.inspect } == 1)
        #expect(service.order.withLock { $0 } == ["embedded", "inspect", "materialize"], "the file preview comes first, once")
        #expect(service.calls.withLock { $0.materialize } == 1)
        #expect(!events.snapshot().states.contains { if case .unsupported = $0.1 { return true }; return false })
        withExtendedLifetime(coordinator) {}
    }

    @Test("A CMYK JPEG: Develop's Unsupported state with the CMYK reason, its file preview asked for once before the inspection, and no decode")
    func unsupportedOpen() async throws {
        let service = RenderedFakeService(Self.inspection(Self.header(model: "CMYK")))
        let events = EventLog()
        let record = Self.record(relativePath: "a/cmyk.jpg")
        let coordinator = coordinator(service, events)
        await coordinator.open(record, context: S04DevelopTests.context(generation: 1))
        try await events.waitFor { $0.states.contains { $0.0 == record.variantID && $0.1 == .unsupported(.renderedCMYK) } }
        #expect(service.calls.withLock { $0.materialize } == 0, "an unsupported file is never decoded")
        #expect(service.order.withLock { $0 } == ["embedded", "inspect"], "the labeled file preview is requested once, before the inspection")
        withExtendedLifetime(coordinator) {}
    }

    @Test("Canvas frame rule: another photo's frame always leaves; this photo's leaves only for a changed or missing original (ADR-115 E/F 6)")
    func canvasFrameRule() {
        let a = VariantID()
        let b = VariantID()
        // A different photo was given (no state yet), or reports any state: the previous photo's frame leaves.
        #expect(CanvasFrameRule.mustClear(onScreen: a, active: b, state: nil))
        let states: [DevelopSourceState] = [
            .loading, .decodable, .unsupported(.renderedCMYK), .unsupported(.renderedTooManyPixels), .failed(.integrityFailure),
            .failed(.cancelled), .changed, .offline, .missing, .unknownRecipe, .decoderUnavailable(version: "8"),
        ]
        for state in states {
            #expect(CanvasFrameRule.mustClear(onScreen: a, active: b, state: state), "\(state)")
            #expect(CanvasFrameRule.mustClear(onScreen: a, active: nil, state: state), "\(state)")
        }
        // The same photo: its own frame (labeled preview, last valid frame) stays, except for an original
        // that changed or went away.
        #expect(!CanvasFrameRule.mustClear(onScreen: a, active: a, state: nil))
        for state in states {
            let expected: Bool
            switch state {
            case .changed, .offline, .missing: expected = true
            default: expected = false
            }
            #expect(CanvasFrameRule.mustClear(onScreen: a, active: a, state: state) == expected, "\(state)")
        }
        // An empty canvas has nothing to clear.
        #expect(!CanvasFrameRule.mustClear(onScreen: nil, active: a, state: .changed))
        #expect(!CanvasFrameRule.mustClear(onScreen: nil, active: nil, state: nil))
    }

    /// Orchestrator 2026-11-02 (Lightroom's behaviour): no empty canvas between photos. The canvas host's steps
    /// (DevelopController.resetActive, the coordinator's placeholders, the fit render) driven through the rules: A and B
    /// are RAWs whose grid thumbnails are in memory; ←/→ back and forth, quickly (before any placeholder) and slowly
    /// (placeholders and renders arriving). Before this change the canvas went empty at every switch.
    @Test("Switching between two RAWs with cached thumbnails never shows an empty canvas or the other photo")
    func switchingWithThumbnailsNeverBlank() {
        enum Shown: Equatable {
            case blank
            case thumbnail(VariantID, CanvasFrameRule.Thumbnail)
            case frame(VariantID, RenderQuality)
            var variant: VariantID? {
                switch self {
                case .blank: nil
                case .thumbnail(let id, _), .frame(let id, _): id
                }
            }
        }
        let a = VariantID()
        let b = VariantID()
        let thumbnails: [VariantID: CanvasFrameRule.Thumbnail] = [a: .rendered, b: .cameraOrFile]
        var shown = Shown.blank
        var active: VariantID?
        var reads: [(active: VariantID?, shown: Shown)] = []
        func frameVariant() -> VariantID? { if case .frame(let id, _) = shown { return id }; return nil }
        func thumbnailVariant() -> VariantID? { if case .thumbnail(let id, _) = shown { return id }; return nil }
        // resetActive: clearStaleFrame(state: nil), then showOwnThumbnail().
        func give(_ id: VariantID) {
            active = id
            if CanvasFrameRule.mustClear(onScreen: thumbnailVariant(), active: id, state: nil) { shown = .blank }
            if CanvasFrameRule.mustClear(onScreen: frameVariant(), active: id, state: nil) { shown = .blank }
            switch CanvasFrameRule.onPhotoChange(onScreen: frameVariant(), active: id, thumbnail: thumbnails[id]) {
            case .keepFrame: break
            case .showThumbnail: shown = .thumbnail(id, thumbnails[id]!)
            case .blank: shown = .blank
            }
            reads.append((active, shown))
        }
        // A placeholder or render of `id` (the coordinator only delivers the active photo's).
        func deliver(_ id: VariantID, _ quality: RenderQuality) {
            guard id == active else { return }
            if case .thumbnail(let shownID, let kind) = shown, shownID == id, quality.isPlaceholder,
               !CanvasFrameRule.placeholderReplacesThumbnail(quality, thumbnail: kind) {
                reads.append((active, shown))
                return
            }
            shown = .frame(id, quality)
            reads.append((active, shown))
        }
        give(a)
        deliver(a, .embedded)
        #expect(shown == .thumbnail(a, .rendered), "A's rendered thumbnail stays over its camera preview")
        deliver(a, .fit)
        for _ in 0..<3 {
            give(b)
            give(a)
            give(b)
            deliver(b, .embedded)
            #expect(shown == .frame(b, .embedded), "B's camera preview replaces its camera thumbnail")
            deliver(b, .fit)
            give(a)
            deliver(a, .cached)
            deliver(a, .fit)
        }
        #expect(reads.count > 20)
        for read in reads {
            #expect(read.shown != .blank, "never an empty canvas when the photo has a thumbnail")
            #expect(read.shown.variant == read.active, "never the other photo: \(read.shown) while \(String(describing: read.active)) is active")
        }
        // The only empty canvas: a photo with no thumbnail in memory.
        #expect(CanvasFrameRule.onPhotoChange(onScreen: a, active: VariantID(), thumbnail: nil) == .blank)
        #expect(CanvasFrameRule.onPhotoChange(onScreen: a, active: a, thumbnail: .rendered) == .keepFrame)
        #expect(CanvasFrameRule.onPhotoChange(onScreen: nil, active: nil, thumbnail: .rendered) == .blank)
        #expect(CanvasFrameRule.placeholderReplacesThumbnail(.cached, thumbnail: .rendered))
        #expect(CanvasFrameRule.placeholderReplacesThumbnail(.embedded, thumbnail: .cameraOrFile))
        #expect(!CanvasFrameRule.placeholderReplacesThumbnail(.embedded, thumbnail: .rendered))
        #expect(DevelopStatusText.loadingFromThumbnail == "Loading…")
    }

    @Test("A rendered recipe on a file the RAW provider inspected is blocked as an integrity failure, never decoded")
    func mismatchOpen() async throws {
        let service = RenderedFakeService(S04DevelopTests.inspection())
        let events = EventLog()
        let record = Self.record()
        let coordinator = coordinator(service, events)
        await coordinator.open(record, context: S04DevelopTests.context(generation: 1))
        try await events.waitFor { $0.states.contains { $0.0 == record.variantID && $0.1 == .failed(.integrityFailure) } }
        #expect(service.calls.withLock { $0.materialize } == 0)
        withExtendedLifetime(coordinator) {}
    }

    // MARK: Export

    @Test("Export: an unsupported rendered file is 'Unsupported file: <reason>'; a supported one is ready; the dependency provider follows the recipe")
    func exportStatus() {
        let record = Self.record()
        let cmyk = ExportRowClassifier.status(record: record, frozen: nil, capturedRecipeHash: nil, unsaved: false,
                                              inspection: Self.inspection(Self.header(model: "CMYK")))
        #expect(cmyk == .unsupportedFile("CMYK color isn't supported"))
        #expect(cmyk.title == "Unsupported file: CMYK color isn't supported" && cmyk.word == "unsupportedFile")
        #expect(cmyk.isBlocking && cmyk.errorCode == .unsupportedFormat)
        let ready = ExportRowClassifier.status(record: record, frozen: nil, capturedRecipeHash: record.headRecipeHash, unsaved: false,
                                               inspection: Self.inspection(Self.header()))
        #expect(ready == .ready)
        let tierC = ExportRowClassifier.status(record: Self.record(rendered: false), frozen: nil, capturedRecipeHash: nil, unsaved: false,
                                               inspection: S04DevelopTests.inspection(decodable: false))
        #expect(tierC == .unsupportedRAW, "RAW Tier C keeps its status")
        #expect(ExportQueueRequest.providerID(for: record.recipe) == "imageio-rendered")
        #expect(ExportQueueRequest.providerID(for: Self.record(rendered: false).recipe) == "apple.cirawfilter")
        #expect(ExportQueueRequest.providerID(for: nil) == ExportQueueRequest.cameraRawProviderID)
        let target = ExportQueueRequest.Target(variantID: record.variantID, revisionID: record.headRevisionID, recipeHash: record.headRecipeHash,
                                               sourceHash: Self.hashA, artifactHashes: [], stem: "photo", skipped: false)
        #expect(target.providerID == "apple.cirawfilter", "the default keeps earlier callers' fingerprints")
        let digester = FakeDigester()
        let a = try! ExportHashing.dependencyHash(recipeHash: record.headRecipeHash, sourceHash: Self.hashA, artifactHashes: [],
                                                  providerID: "imageio-rendered", graphVersion: 1, digester: digester)
        let b = try! ExportHashing.dependencyHash(recipeHash: record.headRecipeHash, sourceHash: Self.hashA, artifactHashes: [],
                                                  providerID: "apple.cirawfilter", graphVersion: 1, digester: digester)
        #expect(a != b, "the job fingerprint includes the provider ID")
        // A provider-kind mismatch is not a write-verification failure, and Retry cannot fix it.
        let mismatch = ExportCoordinator.remedy(PhotoError(.integrityFailure, safeDiagnostic: ExportCoordinator.providerKindMismatchDiagnostic))
        #expect(mismatch.contains("disagree") && !mismatch.contains("Retry"), "\(mismatch)")
        #expect(ExportCoordinator.remedy(PhotoError(.integrityFailure, safeDiagnostic: "hash differs")).hasPrefix("The written file did not verify"))
    }
}
