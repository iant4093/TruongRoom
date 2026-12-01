import Foundation
import os
import Testing
import PhotoContracts
@_spi(Testing) import PhotoDomain
@testable import PhotoApplication

/// ADR-144 follow-up F1 (orchestrator ruling 2026-11-24, D4-2): a develop baseline imported from a Lightroom sidecar is
/// an edit revision, so the import pins the photo's decoder exactly as a first in-app edit does — the same resolver
/// (``SourceDecoderPinResolver``, the import's ``ImportDecoderPinning``), the same value (the provider configuration the
/// photo's own inspection resolves, as Develop's `currentPin`) and the same provenance (the pin in the command's intent,
/// the OS RAW identity in its result). A rendered file has no decoder to pin. The coordinator runs a real import over the
/// in-memory catalog with an S22b sidecar store, a fake adapter (Exposure only) and the real resolver over a fake renderer.
///
/// The D4-2 rule for an offline original afterwards: a develop batch skips an item with `decoderUnresolved` only when its
/// head **needs** a pin (`needsDecoderPin`). A sidecar baseline pinned at import no longer needs one, so Update to Current
/// Process applies its steps that need no facts from the original (grain, presence, basicTone, tone curve, vignette, CA
/// versions) with the import pin kept, while the photo is offline; a step that needs the original's facts (ADR-101's
/// embedded-lens policy) is still skipped, as `processInputsUnavailable`. A pre-F1 (unpinned) baseline is still skipped.
@Suite("ADR-144 F1: the sidecar-imported baseline pins its decoder (D4-2)", .serialized)
struct F1SidecarBaselinePinTests {
    // MARK: Fakes

    /// The job's files by pair key, from the in-memory import store (the S22b store's one read the step makes).
    final class MemorySidecarReads: SidecarReadStore, @unchecked Sendable {
        let memory: MemoryImportStore
        init(memory: MemoryImportStore) { self.memory = memory }

        func sidecarPairMembers(job: JobID, pairKeys: [String]) async throws -> [SidecarPairMember] {
            memory.items(job).filter { item in ImportPairing.pairKey(relativePath: item.relativePath).map { pairKeys.contains($0) } == true }.map {
                SidecarPairMember(ordinal: $0.ordinal, relativePath: $0.relativePath, fileClass: $0.fileClass, discoveredSize: $0.size,
                                  discoveredModificationNanoseconds: $0.mtime)
            }
        }
        func sidecarReportRows(job: JobID, after ordinal: Int64?, limit: Int) async throws -> [(ordinal: Int64, row: SidecarReportRow)] { [] }
        func sidecarSummary(job: JobID) async throws -> SidecarImportSummary? { nil }
        func variantsWithSidecarLensSettings(among variants: [VariantID]) async throws -> Set<VariantID> { [] }
        func retainedSidecar(variant: VariantID) async throws -> RetainedSidecarBytes? { nil }
    }

    /// Reads a sidecar from the in-memory file system (read-only).
    struct MemorySidecarFiles: SidecarFileReading {
        let files: MemoryFileSystem
        func readSidecar(at url: URL, maximumBytes: Int) throws -> SidecarFileBytes {
            guard let data = files.data(url.path) else { throw SidecarFileReadError(.unreadable) }
            return SidecarFileBytes(bytes: Array(data), sha256: FakeDigester.digest(data), byteLength: Int64(data.count), modificationNanoseconds: nil,
                                    inode: 1)
        }
    }

    /// A sidecar whose bytes are `EV <hundredths>` applies Exposure only (synthetic; the real adapter is S22b's).
    struct ExposureSidecarAdapter: SidecarInterchangeAdapting {
        let identity = "f1-fake/1"

        func adapt(_ file: SidecarFileBytes, sidecarFileName: String, photo: SidecarPhotoContext) -> SidecarAdaptation {
            let text = String(decoding: file.bytes, as: UTF8.self)
            guard text.hasPrefix("EV "), let hundredths = Int(text.dropFirst(3)), let exposure = try? ExposureValue(hundredths: hundredths) else {
                return notRead(sidecarFileName: sidecarFileName, problem: .unreadable, reason: nil)
            }
            var report = SidecarReadReport(sidecarFileName: sidecarFileName, outcome: .fully, tableVersion: identity)
            report.sidecarSHA256 = file.sha256
            report.sidecarSize = file.byteLength
            report.applied = ["Exposure2012"]
            return SidecarAdaptation(report: report, counts: SidecarCounts(applied: 1), delta: PresetRecipeDelta(exposure: exposure), metadata: .none,
                                     retained: nil)
        }

        func notRead(sidecarFileName: String, problem: SidecarFileProblem?, reason: SidecarNotAppliedReason?) -> SidecarAdaptation {
            var report = SidecarReadReport(sidecarFileName: sidecarFileName, outcome: problem == nil ? .notApplied : .unreadable, tableVersion: identity)
            report.reason = reason?.rawValue
            report.error = problem?.token
            return SidecarAdaptation(report: report, counts: SidecarCounts(), delta: PresetRecipeDelta(settings: [:]), metadata: .none, retained: nil)
        }
    }

    /// The fake metadata of a Canon R7 CR3; a name containing "rendered" reads as a rendered file (S19d-1's provider).
    struct Metadata: SourceMetadataReader {
        func readMetadata(at url: URL) -> SourceMetadataResult {
            .photo(SourceImageMetadata(
                width: 6960, height: 4640, orientation: 1, orientationInvalid: false, captureTime: 1_782_052_623_000, captureOffset: nil,
                make: "Canon", model: "Canon EOS R7", lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil, iso: nil,
                typeIdentifier: "com.canon.cr3-raw-image", mediaKind: url.lastPathComponent.contains("rendered") ? .rendered : .raw
            ))
        }
    }

    struct Harness {
        let files = MemoryFileSystem()
        let sessions: CatalogSessionController
        let factory = ImportStoreFactory(withOptions: true)
        let coordinator: ImportCoordinator
        let renderer = FakeExportRenderer()
        let pins: SourceDecoderPinResolver
        static let osBuild = "26A-F1-TEST"

        init(decodable: Bool = true) {
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: factory)
            let resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            renderer.state.withLock { $0.inspection = (decodable, "8") }
            // The app's resolver (CompositionRoot: the same instance pins develop batches, the preset step and the import).
            pins = SourceDecoderPinResolver(sessions: sessions, resolver: resolver, renderer: renderer, fileAccess: files)
            coordinator = ImportCoordinator(
                sessions: sessions, resolver: resolver,
                services: ImportCoordinator.Services(
                    fileAccess: files, metadataReader: Metadata(), digester: FakeDigester(), sourceAccess: FakeSourceAccess(),
                    templateCodec: FakeTemplateCodec(), recipeCodec: B1FRenderedCodec(), pins: pins, osRawIdentity: { Self.osBuild }
                )
            )
        }

        func open() async throws -> MemoryImportStore {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/F1.trcat", isDirectory: true))
            let store = try #require(factory.stores.withLock { $0.last })
            store.sidecars.withLock { $0 = MemorySidecarReads(memory: store.memory) }
            await coordinator.configureSidecars(adapter: ExposureSidecarAdapter(), files: MemorySidecarFiles(files: files))
            return store.memory
        }

        func put(_ path: String, _ data: Data) { files.put(path, data) }

        func run() async throws -> JobID {
            let job = try await coordinator.start(ImportRequest(mode: .add, source: URL(fileURLWithPath: "/card", isDirectory: true), destination: nil))
            let deadline = Date().addingTimeInterval(20)
            while await coordinator.activeJobID != nil {
                guard Date() < deadline else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "import did not finish") }
                try await Task.sleep(for: .milliseconds(5))
            }
            return job
        }
    }

    static func registration(_ store: MemoryImportStore, _ name: String) throws -> ImportRegistration {
        try #require(store.state.withLock { $0.registrations }.first { ($0.locationRelativePath as NSString).lastPathComponent == name })
    }

    static func providerConfigJSON(_ recipe: Data) throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: recipe) as? [String: Any])
        return try #require(object["providerConfig"] as? [String: Any])
    }

    // MARK: Import

    @Test("Pinned at import: a RAW's sidecar baseline records the decoder its own inspection resolves, in the recipe, the intent and (OS identity) the result")
    func pinnedAtImport() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/IMG_0001.CR3", Data("raw 1".utf8) + Data(repeating: 1, count: 32))
        h.put("/card/IMG_0001.xmp", Data("EV 40".utf8))
        _ = try await h.run()

        let r = try Self.registration(store, "IMG_0001.CR3")
        let baseline = try FakeRecipeCodec().decode(r.recipe, ownerAssetID: r.assetID, context: .read)
        #expect(baseline.exposure.hundredths == 40, "the sidecar's settings are applied")
        #expect(baseline.providerConfig.isPinned && baseline.providerConfig.providerID == "apple.cirawfilter"
                && baseline.providerConfig.decoderVersion == "8", "pinned to the decoder the photo's inspection resolved")
        #expect(r.intent.baselinePin == ImportBaselinePin(providerID: "apple.cirawfilter", decoderVersion: "8"))
        #expect(r.intent.baselinePinUnresolved == nil)
        let decodedIntent = try CanonicalJSON.decode(ImportRegistrationIntent.self, from: r.intentBytes)
        #expect(decodedIntent == r.intent, "the stored intent bytes carry the pin")
        #expect(r.baselineProvenance?.osRawIdentity == Harness.osBuild, "the provenance an edit records with its pin")
        #expect(r.sidecarRead?.baselineLabel == SidecarReadRecord.sidecarBaselineLabel)
        #expect(await h.pins.inspections == 1, "one inspection of the file (the resolver's cache serves later asks)")
    }

    @MainActor
    @Test("The pin equals what a first in-app edit would record: Develop's pin formula on the same inspection, and the same provider configuration")
    func pinEqualsFirstEdit() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/IMG_0002.CR3", Data("raw 2".utf8) + Data(repeating: 2, count: 32))
        h.put("/card/IMG_0002.xmp", Data("EV -25".utf8))
        _ = try await h.run()
        let r = try Self.registration(store, "IMG_0002.CR3")
        let stored = try FakeRecipeCodec().decode(r.recipe, ownerAssetID: r.assetID, context: .read)

        // Develop's first edit pins `inspection.config` (DevelopController.currentPin) of the photo's default inspection.
        let handle = RawSourceHandle(url: URL(fileURLWithPath: "/card/IMG_0002.CR3"), sourceHash: r.sourceHash, orientation: .up,
                                     declaredWidth: 6960, declaredHeight: 4640, cameraModel: "Canon EOS R7")
        let config = try #require(try await h.renderer.inspectForExport(handle).config)
        let developPin = DecoderPin(providerID: config.providerID, decoderVersion: config.decoderVersion)
        #expect(DecoderPin(stored.providerConfig) == developPin, "the same value as Develop's pin")
        // The same edit made in Develop on the neutral baseline writes the same provider configuration.
        let neutral = DevelopRecipe(
            baseline: BaselineRecipe(sourceAssetID: r.assetID, providerConfig: .baseline(
                for: .raw, builtInLensCorrection: ImportCoordinator.builtInLensCorrection(for: r.metadata)
            )),
            exposure: .zero
        )
        let firstEdit = DurableEditController.edited(neutral, patch: .setExposure(try ExposureValue(hundredths: -25)), pin: developPin)
        #expect(stored.providerConfig == firstEdit.providerConfig, "kind, provider, decoder and built-in lens correction")
        #expect(stored.exposure == firstEdit.exposure)
        // A later first edit of the imported photo keeps the import's pin (no second pin, no change).
        let next = DurableEditController.edited(stored, patch: .setExposure(try ExposureValue(hundredths: 10)), pin: developPin)
        #expect(next.providerConfig == stored.providerConfig)
    }

    @Test("Not pinned: a rendered file, a sidecar that sets nothing but defaults, and a photo without a sidecar; the rendered file is not inspected")
    func unpinnedCases() async throws {
        let h = Harness()
        let store = try await h.open()
        h.put("/card/IMG_rendered_3.CR3", Data("raw 3".utf8) + Data(repeating: 3, count: 32))
        h.put("/card/IMG_rendered_3.xmp", Data("EV 40".utf8))
        h.put("/card/IMG_0004.CR3", Data("raw 4".utf8) + Data(repeating: 4, count: 32))
        h.put("/card/IMG_0004.xmp", Data("EV 0".utf8))
        h.put("/card/IMG_0005.CR3", Data("raw 5".utf8) + Data(repeating: 5, count: 32))
        _ = try await h.run()

        let rendered = try Self.registration(store, "IMG_rendered_3.CR3")
        #expect(try Self.providerConfigJSON(rendered.recipe)["provider"] as? String == RenderedProviderIdentity.providerID,
                "a rendered file keeps its rendered provider (S19d-1): it has no decoder to pin")
        #expect(try B1FRenderedCodec().decode(rendered.recipe, ownerAssetID: rendered.assetID, context: .read).exposure.hundredths == 40,
                "its sidecar's settings are applied")
        #expect(rendered.intent.baselinePin == nil && rendered.intent.baselinePinUnresolved == nil && rendered.baselineProvenance == nil)

        let defaults = try Self.registration(store, "IMG_0004.CR3")
        #expect(try Self.providerConfigJSON(defaults.recipe)["decoderSelection"] as? String == "providerDefault",
                "a sidecar that states only defaults is no edit (as an edit that changes nothing writes nothing)")
        #expect(defaults.intent.baselinePin == nil && defaults.intent.baselinePinUnresolved == nil)

        let plain = try Self.registration(store, "IMG_0005.CR3")
        #expect(try Self.providerConfigJSON(plain.recipe)["decoderSelection"] as? String == "providerDefault", "a neutral import baseline stays unpinned")
        #expect(plain.intent.baselinePin == nil && plain.intent.baselinePinUnresolved == nil && plain.sidecarRead == nil)
        #expect(await h.pins.inspections <= 1, "the rendered file is never inspected (only the defaults sidecar may be)")
    }

    @Test("Unresolved at import: an original the provider cannot decode keeps the sidecar's settings, unpinned, and the intent says so")
    func unresolvedAtImport() async throws {
        let h = Harness(decodable: false)
        let store = try await h.open()
        h.put("/card/IMG_0006.CR3", Data("raw 6".utf8) + Data(repeating: 6, count: 32))
        h.put("/card/IMG_0006.xmp", Data("EV 55".utf8))
        _ = try await h.run()
        let r = try Self.registration(store, "IMG_0006.CR3")
        let baseline = try FakeRecipeCodec().decode(r.recipe, ownerAssetID: r.assetID, context: .read)
        #expect(baseline.exposure.hundredths == 55 && !baseline.providerConfig.isPinned)
        #expect(r.intent.baselinePin == nil && r.intent.baselinePinUnresolved == true && r.baselineProvenance == nil)
        let bytes = String(decoding: r.intentBytes, as: UTF8.self)
        #expect(bytes.contains("\"baselinePinUnresolved\":true") && !bytes.contains("baselinePin\":"))
    }

    @Test("Intent and result bytes: absent fields keep every earlier registration's bytes; present ones round-trip")
    func intentBytes() throws {
        let job = JobID(), hash = FakeDigester.digest(Data("a".utf8)), key = FakeDigester.digest(Data("b".utf8))
        let old = ImportRegistrationIntent(jobID: job, ordinal: 3, mode: .add, sourceHash: hash, locationKey: key, sidecarHash: hash)
        let text = String(decoding: try CanonicalJSON.encode(old), as: UTF8.self)
        #expect(!text.contains("baselinePin"), "no new key without a pin")
        let pinned = ImportRegistrationIntent(jobID: job, ordinal: 3, mode: .add, sourceHash: hash, locationKey: key, sidecarHash: hash,
                                              baselinePin: ImportBaselinePin(providerID: "apple.cirawfilter", decoderVersion: "8"))
        #expect(try CanonicalJSON.decode(ImportRegistrationIntent.self, from: try CanonicalJSON.encode(pinned)) == pinned)
        let falseFlag = ImportRegistrationIntent(jobID: job, ordinal: 3, mode: .add, sourceHash: hash, locationKey: key, baselinePinUnresolved: false)
        #expect(falseFlag.baselinePinUnresolved == nil, "only true is recorded")
        let result = ImportRegistrationResult(assetID: AssetID(), variantID: VariantID(), revisionID: RevisionID())
        #expect(!String(decoding: try CanonicalJSON.encode(result), as: UTF8.self).contains("osRawIdentity"))
    }

    // MARK: D4-2 afterwards (offline original)

    @MainActor
    @Test("Update to Current Process, original offline: the sidecar baseline pinned at import is updated with its pin kept; a pre-F1 unpinned one is skipped decoderUnresolved")
    func processUpdateOffline() async throws {
        let store = FakeEditStore()
        let photos = S20aSyncServiceTests.photos(store, 2)
        let legacy = try ADR140ProcessUpdateCancelTests.legacyRecipe()
        #expect(CurrentProcess.pendingSteps(legacy) == [.grainVersion], "one pending step that needs no facts from the original")
        let pinnedAtImport = legacy.pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        let heads = [store.forceHead(photos[0], recipe: try pinnedAtImport.encoded(), label: "Imported settings from sidecar"),
                     store.forceHead(photos[1], recipe: try legacy.encoded(), label: "Imported settings from sidecar")]
        // Both originals offline: no decoder can be resolved now.
        let service = await S20aSyncServiceTests.ready(store, pins: FakePinResolver(version: "10", unresolved: Set(photos)))
        let job = ProcessUpdateBatchJob(edits: service, codec: FakeRecipeCodec(), digester: FakeDigester(), inputs: ADR140ProcessUpdateCancelTests.NoInputs())
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })

        let items = store.items(of: batch)
        #expect(items.map(\.status) == [.applied, .skipped])
        #expect(store.allRecordedItems.first { $0.variantID == photos[1] }?.reason == SettingsSkipReason.decoderUnresolved.rawValue,
                "a pre-F1 unpinned baseline still needs a pin it cannot get")
        let (updatedHead, _) = try #require(store.head(photos[0]))
        let updated = try FakeRecipeCodec().decode(try #require(store.recipe(updatedHead)), ownerAssetID: S20aSyncServiceTests.asset, context: .read)
        #expect(updated.grain.version == GrainValues.algorithmVersion && updated.grain.amount == 30)
        #expect(DecoderPin(updated.providerConfig) == DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8"),
                "the import pin is kept: never the resolver's other version, never dropped")
        #expect(store.head(photos[1])?.0 == heads[1], "the unpinned photo is untouched")
    }

    @Test("Every develop batch (one finish): a pinned head keeps its pin whatever the resolver says or without one; an unpinned head is skipped decoderUnresolved")
    func batchFinishOffline() async throws {
        let asset = AssetID(), variant = VariantID()
        let raw = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: try ExposureValue(hundredths: 40))
        let pinned = raw.pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        func head(_ recipe: DevelopRecipe) throws -> DevelopHead {
            let bytes = try recipe.encoded()
            return DevelopHead(variantID: variant, assetID: asset, head: RevisionID(), generation: .initial, recipe: bytes,
                               recipeHash: FakeDigester.digest(bytes), baselineRevision: nil, baselineRecipe: nil)
        }
        let offline: (any DecoderPinResolving)? = FakePinResolver(unresolved: [variant])
        let otherDefault: (any DecoderPinResolving)? = FakePinResolver(version: "10")
        let none: (any DecoderPinResolving)? = nil
        for pins in [offline, otherDefault, none] {
            let plan = await SettingsChunkPlanner.finish(itemIndex: 0, recipe: pinned.with(exposure: .clamping(hundredths: 70)), head: try head(pinned),
                                                         notes: [], codec: FakeRecipeCodec(), digester: FakeDigester(), pins: pins)
            guard case .apply(let bytes, _) = plan.outcome else {
                Issue.record("a pinned head is written whatever the resolver says, got \(plan.outcome)")
                continue
            }
            #expect(DecoderPin(try FakeRecipeCodec().decode(bytes, ownerAssetID: asset, context: .read).providerConfig)
                    == DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8"), "its own pin, never the resolver's")
        }
        let skipped = await SettingsChunkPlanner.finish(itemIndex: 1, recipe: raw.with(exposure: .clamping(hundredths: 70)), head: try head(raw),
                                                        notes: [], codec: FakeRecipeCodec(), digester: FakeDigester(), pins: offline)
        #expect(skipped.outcome == .skip(reason: SettingsSkipReason.decoderUnresolved.rawValue))
    }
}
