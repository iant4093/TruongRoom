import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S13 on the durable command path and in Develop's controls: one revision per sharpening or
/// noise-reduction gesture, field patches composing on the predicted head, the reserved noise
/// fields refused before any command, checkpoints and the recovered step's label, the Detail
/// controls (identifiers, labels, patches, provider stage, Option views), the per-photo noise
/// reduction availability, the honest texts, and the presentation rule for a 100 % frame with
/// the estimated mask statistic.
@Suite("S13 application: sharpening and noise reduction patches, Detail controls, availability, texts, presentation", .serialized)
struct S13DetailEditTests {
    typealias S05 = S05EditServiceTests

    @MainActor
    static func setUp() async -> (store: FakeEditStore, service: DurableEditController, variant: VariantID, baseline: RevisionID, log: S09EventLog) {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let service = S05.service(store)
        let log = S09EventLog()
        service.onEvent = { log.record($0) }
        _ = await S05.waitUntil { service.isReady }
        service.prepare(S05.record(variant, head: baseline))
        return (store, service, variant, baseline, log)
    }

    static func text(_ data: Data?) -> String { String(decoding: data ?? Data(), as: UTF8.self) }

    // MARK: Recipes the edit path writes

    @MainActor
    @Test("edited(): a sharpen or noise patch pins the decoder and writes graph 3; back to the defaults is a recipe with no S13 operation")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8")
        #expect(DurableEditController.edited(base, patch: .setSharpen(.amount, 0), pin: pin) == base, "the default: no change, no revision")
        #expect(DurableEditController.edited(base, patch: .setNoiseReduction(.color, 25), pin: pin) == base)
        let sharpened = DurableEditController.edited(base, patch: .setSharpen(.amount, 60), pin: pin)
        #expect(sharpened.graphVersion == 3 && sharpened.providerConfig.isPinned && sharpened.sharpen.amount == 60)
        #expect(Self.text(try sharpened.encoded()).contains(#"{"id":"sharpen","params":{"amount":60,"detail":25,"masking":0,"radiusTenths":10},"version":1}"#))
        let denoised = DurableEditController.edited(sharpened, patch: .setNoiseReduction(.color, 60), pin: pin)
        #expect(denoised.operationKinds == [.noiseReduction, .sharpen])
        let back = DurableEditController.edited(denoised, values: base.values, pin: pin)
        #expect(back.operations.isEmpty && back.graphVersion == 3 && back.providerConfig.isPinned)
        // The values carrier writes the same recipe as the field patches (Develop hashes its frames with it).
        let values = DevelopValues(noiseReduction: try NoiseReductionValues(color: 60), sharpen: try SharpenValues(amount: 60))
        #expect(DurableEditController.edited(base, values: values, pin: pin) == denoised)
    }

    @Test("Edit intents: the field is the recipe's own key; no provenance fields")
    func intents() throws {
        func intent(_ patch: EditPatch) throws -> String {
            String(decoding: try EditIntents.encode(EditIntents.Edit(
                base: try RevisionID(string: "11111111-1111-4111-8111-111111111111"),
                event: try HistoryEventID(string: "22222222-2222-4222-8222-222222222222"), expectedGeneration: 3,
                gesture: try GestureID(string: "33333333-3333-4333-8333-333333333333"), gestureKind: .pointer,
                newRevision: try RevisionID(string: "44444444-4444-4444-8444-444444444444"), patch: patch, pin: nil,
                recipeHash: FakeDigester.digest(Data("r".utf8)), variant: try VariantID(string: "55555555-5555-4555-8555-555555555555"),
                autoToneAlgorithm: patch.autoToneAlgorithm, autoWhiteBalanceAlgorithm: patch.autoWhiteBalanceAlgorithm
            )), as: UTF8.self)
        }
        let radius = try intent(.setSharpen(.radius, 12))
        #expect(radius.contains(#""patch":{"setSharpen":{"field":"radiusTenths","value":12}}"#) && !radius.contains("Algorithm"))
        let color = try intent(.setNoiseReduction(.color, 60))
        #expect(color.contains(#""patch":{"setNoiseReduction":{"field":"color","value":60}}"#))
    }

    // MARK: PATCH

    @MainActor
    @Test("PATCH: queued setSharpen(amount), setSharpen(radius) and setNoiseReduction(color) compose on the predicted head: three revisions")
    func queuedPatchesCompose() async throws {
        let (store, service, variant, _, log) = await Self.setUp()
        store.closeGate()
        _ = try #require(service.submit(.setSharpen(.amount, 60), to: variant, gesture: S05.gesture()))
        _ = try #require(service.submit(.setSharpen(.radius, 12), to: variant, gesture: S05.gesture(.keyboard)))
        let third = try #require(service.submit(.setNoiseReduction(.color, 60), to: variant, gesture: S05.gesture()))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Color Noise Reduction"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == third.newRevisionID && store.head(variant)?.1 == 3)
        let head = Self.text(store.recipe(third.newRevisionID!))
        #expect(head.contains(#"{"id":"sharpen","params":{"amount":60,"detail":25,"masking":0,"radiusTenths":12},"version":1}"#), "\(head)")
        #expect(head.contains(#"{"id":"noiseReduction","params":{"color":60,"colorDetail":50,"colorSmoothness":50,"luminance":0,"luminanceContrast":0,"luminanceDetail":50},"version":1}"#))
        #expect(service.predictedRecipe(for: variant)?.sharpen == (try SharpenValues(amount: 60, radiusTenths: 12)))
        #expect(log.submitted.map(\.kind) == ["edit.detail", "edit.detail", "edit.noise"])
        #expect(log.submitted.map(\.label) == ["Sharpening Amount", "Sharpening Radius", "Color Noise Reduction"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Color Noise Reduction")
        #expect(service.saveState.isSaved)
    }

    @MainActor
    @Test("A patch that would give Luminance Detail, Color Detail or Color Smoothness a value is refused before any command exists")
    func reservedFieldsRefused() async throws {
        let (store, service, variant, baseline, log) = await Self.setUp()
        for field in [NoiseReductionField.luminanceDetail, .colorDetail, .colorSmoothness] {
            #expect(service.submit(.setNoiseReduction(field, 10), to: variant, gesture: S05.gesture()) == nil, "\(field)")
        }
        #expect(log.refusals.count == 3 && log.submitted.isEmpty && service.pendingCount == 0)
        #expect(store.head(variant)?.0 == baseline)
        // Their defaults are allowed (no change); the available fields still work.
        #expect(!EditPatch.setNoiseReduction(.colorDetail, 50).setsUnavailableField(on: try #require(service.predictedRecipe(for: variant))))
        #expect(service.submit(.setNoiseReduction(.luminanceContrast, 20), to: variant, gesture: S05.gesture()) != nil)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
    }

    // MARK: Checkpoints and recovery

    @MainActor
    @Test("A sharpening gesture is checkpointed with its transient recipe; launch recovery names it 'Recovered Sharpening Amount (not saved before quit)'")
    func checkpointAndRecovery() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        let gesture = S05.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setSharpen(.amount, 30), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setSharpen(.amount, 70), pin: gesture.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        #expect(Self.text(checkpoint.recipe).contains(#""amount":70"#))

        // A second launch finds the checkpoint and names the step from the recipe alone.
        let recovered = FakeEditStore()
        let other = VariantID()
        let otherBaseline = recovered.addVariant(other, asset: S05.asset, recipe: S05.baselineBytes())
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let recipe = DurableEditController.edited(base, patch: .setSharpen(.amount, 70), pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8"))
        let bytes = try RecipeEncoder.encode(recipe)
        _ = try await recovered.writeCheckpoint(GestureCheckpoint(
            gestureID: GestureID(), variantID: other, baseRevisionID: otherBaseline, baseGeneration: .initial, checkpointSequence: 1,
            recipe: bytes, recipeHash: FakeDigester.digest(bytes), recordedAtMilliseconds: 0
        ))
        let relaunched = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
        relaunched.catalogWillChange()
        relaunched.catalogChanged(store: recovered, writable: true)
        #expect(await S05.waitUntil { relaunched.isReady })
        let state = try await recovered.historyState(for: other)
        #expect(state.undo?.label == "Recovered Sharpening Amount (not saved before quit)" && state.undo?.target == otherBaseline, "⌘Z removes it")
    }

    // MARK: Develop controls

    @Test("Detail controls: identifiers, labels, clamped patches, values, availability, provider stage and the Option view of each row")
    func detailControls() throws {
        #expect(DevelopControl.sharpenRows == [.sharpen(.amount), .sharpen(.radius), .sharpen(.detail), .sharpen(.masking)])
        #expect(DevelopControl.noiseReductionRows.map(\.controlID)
            == ["noise.luminance", "noise.luminanceDetail", "noise.luminanceContrast", "noise.color", "noise.colorDetail", "noise.colorSmoothness"])
        #expect(DevelopControl.detailPanel.count == 10)
        #expect(DevelopControl.sharpenRows.map(\.label) == ["Sharpening Amount", "Sharpening Radius", "Sharpening Detail", "Sharpening Masking"])
        #expect(DevelopControl.noiseReductionRows.filter(\.isAvailable) == [.noiseReduction(.luminance), .noiseReduction(.luminanceContrast),
                                                                            .noiseReduction(.color)])
        #expect(DevelopControl.sharpenRows.allSatisfy { $0.isAvailable && !$0.isProviderStage })
        #expect(DevelopControl.noiseReductionRows.allSatisfy { $0.isProviderStage }, "a noise change re-decodes; a drag uses the drag preview")
        #expect(DevelopControl.sharpen(.amount).patch(500) == .setSharpen(.amount, 150) && DevelopControl.sharpen(.radius).patch(2) == .setSharpen(.radius, 5))
        #expect(DevelopControl.noiseReduction(.color).patch(-4) == .setNoiseReduction(.color, 0))
        #expect(DevelopControl.sharpen(.amount).sharpenDiagnostic == .amount && DevelopControl.sharpen(.radius).sharpenDiagnostic == .response
            && DevelopControl.sharpen(.detail).sharpenDiagnostic == .response && DevelopControl.sharpen(.masking).sharpenDiagnostic == .mask)
        #expect(DevelopControl.detailPanel.allSatisfy { $0.clippingDiagnostic == nil }, "never a clipping map")
        #expect(DevelopControl.noiseReductionRows.allSatisfy { $0.sharpenDiagnostic == nil && !$0.hasDiagnostic }, "document 28 lists none")
        #expect(DevelopControl.sharpenRows.allSatisfy(\.hasDiagnostic) && DevelopControl.exposure.hasDiagnostic && !DevelopControl.tone(.contrast).hasDiagnostic)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
            .with(sharpen: try SharpenValues(amount: 60, radiusTenths: 12)).with(noiseReduction: try NoiseReductionValues(color: 60))
        #expect(DevelopControl.sharpen(.radius).value(in: recipe) == 12 && DevelopControl.noiseReduction(.color).value(in: recipe) == 60
            && DevelopControl.noiseReduction(.luminanceDetail).value(in: recipe) == 50)
    }

    @Test("SliderGestureTracker on a Detail row: one intent per gesture; Escape returns the start value; no intent without a change")
    func detailGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .sharpen(.masking), value: 0)
        for value in [5, 18, 30] { tracker.update(value) }
        let intent = tracker.end()
        #expect(intent?.patch == .setSharpen(.masking, 30) && intent?.before == 0 && intent?.after == 30)
        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .noiseReduction(.color), value: 25)
        tracker.update(60)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .noiseReduction(.color) && cancelled?.before == 25)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .sharpen(.radius), value: 10)
        tracker.update(14)
        tracker.update(10)
        #expect(tracker.end() == nil)
    }

    // MARK: Availability and texts

    static func inspection(decoder: String, controls: Bool = true) -> RawInspection {
        RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: [decoder], defaultDecoderVersion: decoder, nativeWidth: 6960, nativeHeight: 4640,
            providerOrientation: 1, cameraModelListed: true,
            controls: controls ? [
                ProviderControl(name: "colorNoiseReductionAmount", supported: true, value: 0.5),
                ProviderControl(name: "luminanceNoiseReductionAmount", supported: true, value: 0.2),
                ProviderControl(name: "contrastAmount", supported: true, value: 0),
                ProviderControl(name: "sharpnessAmount", supported: true, value: 1),
            ] : [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
        )
    }

    @Test("Noise reduction rows per photo: no photo, not inspected, decoder 8, another decoder, a file without the controls, the reserved rows")
    func rowStates() {
        #expect(NoiseReductionRowState.resolve(.color, hasPhoto: false, inspection: nil).reason == "Open a photo to adjust noise reduction")
        #expect(NoiseReductionRowState.resolve(.color, hasPhoto: true, inspection: nil) == .disabledForPhoto(reason: DetailStatusText.inspecting))
        let eight = Self.inspection(decoder: "8")
        for field in [NoiseReductionField.luminance, .luminanceContrast, .color] {
            #expect(NoiseReductionRowState.resolve(field, hasPhoto: true, inspection: eight) == .enabled, "\(field)")
        }
        for decoder in ["7", "8.dng"] {
            let state = NoiseReductionRowState.resolve(.luminance, hasPhoto: true, inspection: Self.inspection(decoder: decoder))
            #expect(state == .disabledForPhoto(reason: NoiseReductionSupport.luminanceDecoderReason(decoder)), "\(decoder)")
            #expect(NoiseReductionRowState.resolve(.color, hasPhoto: true, inspection: Self.inspection(decoder: decoder)) == .enabled)
        }
        let rendered = Self.inspection(decoder: "8", controls: false)
        #expect(NoiseReductionRowState.resolve(.color, hasPhoto: true, inspection: rendered) == .disabledForPhoto(reason: NoiseReductionSupport.notRawReason))
        for field in [NoiseReductionField.luminanceDetail, .colorDetail, .colorSmoothness] {
            for inspection in [nil, eight] {
                #expect(NoiseReductionRowState.resolve(field, hasPhoto: true, inspection: inspection) == .unavailable(reason: field.unavailableReason ?? ""))
            }
        }
    }

    @Test("The coverage line of a refused decode names the operation the decoder cannot apply, found by the decode's own decision (S08 review)")
    func refusedOperationNamed() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
        func source(_ raw: RawInspection) -> SourceInspection {
            SourceInspection(inspection: raw, config: nil, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false)
        }
        // Luminance noise reduction with decoder 7: noise reduction is refused, nothing else.
        let luminance = Self.record(base.with(noiseReduction: try NoiseReductionValues(luminance: 40)).upgradedToCurrentGraph())
        let seven = source(Self.inspection(decoder: "7"))
        #expect(DevelopStatusText.refusedOperations(inspection: seven, record: luminance) == [.noiseReduction])
        let line = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: seven, record: luminance)
        #expect(line.contains("(noise reduction that this file's decoder does not offer)") && !line.contains("white balance"), "\(line)")
        // The same recipe with decoder 8 refuses nothing; a file without the controls refuses it.
        #expect(DevelopStatusText.refusedOperations(inspection: source(Self.inspection(decoder: "8")), record: luminance).isEmpty)
        #expect(DevelopStatusText.refusedOperations(inspection: source(Self.inspection(decoder: "8", controls: false)), record: luminance) == [.noiseReduction])
        // A white balance on a file whose decoder reports no kelvin white balance (these controls have none): both are named when both are refused.
        let both = Self.record(base.with(values: DevelopValues(whiteBalance: .clamping(temperature: 5300, tint: 16),
                                                                noiseReduction: try NoiseReductionValues(luminance: 40))).upgradedToCurrentGraph())
        #expect(DevelopStatusText.refusedOperations(inspection: seven, record: both) == [.whiteBalance, .noiseReduction])
        let bothLine = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: seven, record: both)
        #expect(bothLine.contains("white balance: ") && bothLine.contains("noise reduction that"))
        // The operation the error carried wins over the derivation; unknown facts keep the general text.
        let carried = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: seven, record: both, refusedOperation: "whiteBalance")
        #expect(carried.contains("white balance: ") && !carried.contains("noise reduction"))
        #expect(DevelopStatusText.refusedOperations(inspection: nil, record: luminance).isEmpty
            && DevelopStatusText.refusedOperations(inspection: seven, record: nil).isEmpty)
        #expect(DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: nil, record: nil)
            .contains("white balance or noise reduction that this file's decoder does not offer"))
    }

    /// A record whose head is exactly `recipe` (noise reduction included).
    static func record(_ recipe: DevelopRecipe) -> DevelopSourceRecord {
        let bytes = (try? RecipeEncoder.encode(recipe)) ?? Data()
        return DevelopSourceRecord(
            variantID: VariantID(), assetID: recipe.sourceAssetID, sourceHash: FakeDigester.digest(Data("s13-pin".utf8)), rootID: SourceRootID(),
            relativePath: "a/IMG_1.CR3", orientation: 1, declaredWidth: 6960, declaredHeight: 4640, verifiedSize: 1000,
            verifiedModificationNanoseconds: 42, availability: .available, headRevisionID: RevisionID(), headRecipe: bytes,
            headRecipeHash: FakeDigester.digest(bytes), make: "Canon", model: "Canon EOS R7", recipe: recipe
        )
    }

    @Test("Luminance rows, coverage and export follow the recipe's pinned decoder, not the OS default (pinned 8 under a newer default; pinned 7)")
    func pinnedDecoderRule() throws {
        let asset = AssetID()
        func recipe(pin: String, luminance: Int) throws -> DevelopRecipe {
            DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
                .with(noiseReduction: try NoiseReductionValues(luminance: luminance)).upgradedToCurrentGraph()
                .pinning(providerID: "apple.cirawfilter", decoderVersion: pin)
        }
        func source(default decoder: String, offered: [String]) -> SourceInspection {
            var raw = Self.inspection(decoder: decoder)
            raw = RawInspection(
                providerID: raw.providerID, supportedDecoderVersions: offered, defaultDecoderVersion: decoder, nativeWidth: raw.nativeWidth,
                nativeHeight: raw.nativeHeight, providerOrientation: 1, cameraModelListed: true, controls: raw.controls,
                lensCorrection: raw.lensCorrection, decodability: .decodable
            )
            let config = DecodeConfig(sourceHash: FakeDigester.digest(Data("s13-pin".utf8)), inspection: raw, decoderSelection: "pinned",
                                      osRawIdentity: "27A1", orientation: 1)
            return SourceInspection(inspection: raw, config: config, configHash: FakeDigester.digest(Data(decoder.utf8)),
                                    declaredSizeMismatch: false, orientationMismatch: false)
        }

        // Pinned to 8 while the OS default is 9: the Luminance row is available (decoder 8 renders it).
        let newer = source(default: "9", offered: ["9", "8"])
        let eightRecipe = try recipe(pin: "8", luminance: 40)
        let eight = newer.inspection.renderingDecoder(for: eightRecipe.providerConfig)
        #expect(NoiseReductionRowState.resolve(.luminance, hasPhoto: true, inspection: newer.inspection, renderingDecoder: eight) == .enabled)
        #expect(NoiseReductionRowState.resolve(.luminance, hasPhoto: true, inspection: newer.inspection)
            == .disabledForPhoto(reason: NoiseReductionSupport.luminanceDecoderReason("9")), "unpinned: the OS default 9 renders it")
        let coverage = DevelopStatusText.coverageDetails(inspection: newer, record: Self.record(eightRecipe))
        #expect(coverage.contains { $0.contains("Luminance overrides luminanceNoiseReductionAmount (decoder 8)") }, "\(coverage)")
        // Its render with decoder 8 (the decode configuration of decoder 8) is not refused by the export check.
        let rendered8 = source(default: "8", offered: ["9", "8"])
        #expect(ExportRowClassifier.status(record: Self.record(eightRecipe), frozen: nil, capturedRecipeHash: nil, unsaved: false,
                                           inspection: rendered8) == .ready)
        // Limit stated, not hidden (D4-2, WF-05): this build still renders only the decoder the provider
        // resolves by default, so the pinned 8 under a default 9 is "RAW decoder 8 unavailable", never 9.
        #expect(ExportRowClassifier.status(record: Self.record(eightRecipe), frozen: nil, capturedRecipeHash: nil, unsaved: false,
                                           inspection: newer) == .decoderUnavailable("8"))

        // The reverse: pinned to 7 (the default is 7 here): unavailable, and a recipe carrying Luminance is refused.
        let older = source(default: "7", offered: ["7"])
        let sevenRecipe = try recipe(pin: "7", luminance: 40)
        let seven = older.inspection.renderingDecoder(for: sevenRecipe.providerConfig)
        #expect(NoiseReductionRowState.resolve(.luminance, hasPhoto: true, inspection: older.inspection, renderingDecoder: seven)
            == .disabledForPhoto(reason: NoiseReductionSupport.luminanceDecoderReason("7")))
        #expect(NoiseReductionRowState.resolve(.color, hasPhoto: true, inspection: older.inspection, renderingDecoder: seven) == .enabled)
        if case .unsupportedEdit = ExportRowClassifier.status(record: Self.record(sevenRecipe), frozen: nil, capturedRecipeHash: nil, unsaved: false,
                                                              inspection: older) {} else {
            Issue.record("a recipe pinned to 7 with Luminance noise reduction must be refused by the export check")
        }
        #expect(DetailStatusText.noiseReductionCoverage(older.inspection, renderingDecoder: seven)
            .contains("Luminance is unavailable for this photo (decoder 7; decoder 8 only)"))
    }

    @Test("Texts: the views' labels with the Amount-0 and fit notes; the coverage lines; nothing says AI or Denoise")
    func texts() {
        #expect(DetailStatusText.diagnosticLabel(.mask, zoom: .actualPixels, amount: 40) == SharpenDiagnosticView.mask.label)
        #expect(DetailStatusText.diagnosticLabel(.mask, zoom: .fit, amount: 0)
            == "\(SharpenDiagnosticView.mask.label) · Amount 0 — no sharpening applied · Reduced-resolution preview — zoom to 100%")
        #expect(DetailStatusText.diagnosticLabel(.response, zoom: .fit, amount: 60).hasSuffix("Reduced-resolution preview — zoom to 100%"))
        #expect(DetailStatusText.fitHint == "Zoom to 100% to judge sharpening and noise reduction")
        #expect(DetailStatusText.sharpenToolTip(.amount).contains("on top of Apple's built-in RAW sharpening"))
        #expect(DetailStatusText.sharpenToolTip(.masking).contains("white is sharpened, black is protected"))
        #expect(DetailStatusText.sharpenToolTip(.radius).contains("0.5 px"))
        let eight = DetailStatusText.noiseReductionCoverage(Self.inspection(decoder: "8"))
        #expect(eight.contains("Luminance overrides luminanceNoiseReductionAmount (decoder 8)"))
        #expect(DetailStatusText.noiseReductionCoverage(Self.inspection(decoder: "7")).contains("Luminance is unavailable for this photo (decoder 7"))
        #expect(DetailStatusText.noiseReductionCoverage(Self.inspection(decoder: "8", controls: false)).contains(NoiseReductionSupport.notRawReason))
        let details = DevelopStatusText.coverageDetails(inspection: S04DevelopTests.inspection(), record: nil)
        #expect(details.contains(DetailStatusText.sharpeningCoverage))
        let all = [DetailStatusText.panelTitle, DetailStatusText.sharpeningTitle, DetailStatusText.noiseReductionTitle, DetailStatusText.fitHint,
                   DetailStatusText.sharpeningNote, DetailStatusText.noiseReductionNote, DetailStatusText.inspecting, DetailStatusText.sharpeningCoverage,
                   DetailStatusText.maskRefining, DetailStatusText.maskEstimated, eight]
            + SharpenField.allCases.map { DetailStatusText.sharpenToolTip($0) } + NoiseReductionField.allCases.map { DetailStatusText.noiseReductionToolTip($0) }
        for text in all {
            let words = text.split(whereSeparator: { !$0.isLetter }).map(String.init)
            #expect(!words.contains("AI") && !text.lowercased().contains("denoise"), "\(text)")
        }
        #expect(DetailStatusText.noiseReductionTitle == "Noise Reduction" && DetailStatusText.panelTitle == "Detail")
    }

    // MARK: Presentation

    @Test("A 100 % frame with the estimated mask statistic never replaces the exact frame; the exact frame replaces it; views are their own identity")
    func maskEstimatePresentation() {
        let variant = VariantID()
        let hash = FakeDigester.digest(Data("recipe".utf8))
        func frame(_ approximation: FrameApproximation, diagnostic: DiagnosticKind = .none) -> FrameIdentity {
            FrameIdentity(variantID: variant, generation: 7, recipeHash: hash, diagnostic: diagnostic, displaySpaceID: "sRGB", quality: .full,
                          approximation: approximation)
        }
        let state = PresentationState(variantID: variant, generation: 7, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB")
        #expect(PresentationRule.decide(frame(.maskStatistic), current: state, onScreen: nil) == .present)
        #expect(PresentationRule.decide(frame(.maskStatistic), current: state, onScreen: frame(.none)) == .reject(.lowerQuality))
        #expect(PresentationRule.decide(frame(.none), current: state, onScreen: frame(.maskStatistic)) == .present)
        let view = SharpenDiagnosticView.mask.kind(controlID: "sharpen.masking", gestureID: UUID())
        #expect(PresentationRule.decide(frame(.none, diagnostic: view), current: state, onScreen: nil) == .reject(.wrongDiagnostic))
        let viewing = PresentationState(variantID: variant, generation: 7, recipeHash: hash, diagnostic: view, displaySpaceID: "sRGB")
        #expect(PresentationRule.decide(frame(.none, diagnostic: view), current: viewing, onScreen: nil) == .present)
        let other = SharpenDiagnosticView.response.kind(controlID: "sharpen.radius", gestureID: UUID())
        #expect(PresentationRule.decide(frame(.none, diagnostic: other), current: viewing, onScreen: nil) == .reject(.wrongDiagnostic))
    }
}
