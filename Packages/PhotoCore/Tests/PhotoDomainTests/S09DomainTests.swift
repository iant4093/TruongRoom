import Foundation
import PhotoDomain
import Testing

/// The S09 golden recipe fixtures (Tests/Fixtures/recipes/s09-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S09GoldenRecipe: Decodable {
    struct Tone: Decodable {
        let contrast: Int
        let highlights: Int
        let shadows: Int
        let whites: Int
        let blacks: Int
    }

    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: Tone
    let pinned: Bool
    let codec: String

    struct File: Decodable {
        let asset: String
        let fixtures: [S09GoldenRecipe]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s09-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }
}

/// S09 domain rules: the `basicTone` v1 values and their recipe element, graph versions, the
/// tone and Auto Tone patches, command kinds, history labels and the presentation identity of
/// the shadow diagnostic and the `J` clipping indicators.
@Suite("S09 domain: Basic tone values, graph v2 recipes, patches, identities")
struct S09DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    // MARK: Values

    @Test("Tone values: −100…100 or invalidInput; identity; one field at a time; clamping")
    func toneValues() throws {
        #expect(BasicToneValues.identity.isIdentity)
        #expect(try BasicToneValues() == .identity)
        let tone = try BasicToneValues(contrast: 12, whites: 9, blacks: -5)
        #expect(tone[.contrast] == 12 && tone[.whites] == 9 && tone[.blacks] == -5 && tone[.highlights] == 0 && tone[.shadows] == 0)
        #expect(!tone.isIdentity)
        for bad in [101, -101, 1000, Int.min] {
            for field in ToneField.allCases {
                let error = caughtPhotoError {
                    _ = try BasicToneValues(
                        contrast: field == .contrast ? bad : 0, highlights: field == .highlights ? bad : 0,
                        shadows: field == .shadows ? bad : 0, whites: field == .whites ? bad : 0, blacks: field == .blacks ? bad : 0
                    )
                }
                #expect(error?.code == .invalidInput, "\(field) \(bad)")
            }
        }
        #expect(try BasicToneValues(contrast: 100, whites: -100, blacks: 100).with(.contrast, 250).contrast == 100, "with() clamps")
        #expect(BasicToneValues.identity.with(.blacks, -250).blacks == -100)
        let changed = tone.with(.whites, -40)
        #expect(changed.whites == -40 && changed.contrast == 12 && changed.blacks == -5, "the other fields are kept")
        #expect(tone.with(.contrast, 0).with(.whites, 0).with(.blacks, 0).isIdentity)
    }

    @Test("Every Basic tone field is available since S09b: Highlights and Shadows are ordinary values (ADR-063 item 3)")
    func everyFieldAvailable() throws {
        #expect(ToneField.allCases.filter(\.isAvailable) == ToneField.allCases)
        #expect(ToneField.displayOrder == [.contrast, .highlights, .shadows, .whites, .blacks])
        for field in ToneField.allCases {
            #expect(field.unavailableReason == nil, "\(field)")
            #expect(BasicToneValues.identity.with(field, -100)[field] == -100 && BasicToneValues.identity.with(field, 100)[field] == 100)
            #expect(!BasicToneValues.identity.with(field, 1).isIdentity)
        }
        let all = try BasicToneValues(contrast: 12, highlights: -30, shadows: 18, whites: 9, blacks: -5)
        #expect(all[.highlights] == -30 && all[.shadows] == 18 && all.description.isEmpty == false)
        #expect(ToneField.contrast.controlID == "tone.contrast" && ToneField.blacks.label == "Blacks")
    }

    @Test("Display text and typed text: +24, 0, -8; a Unicode minus; nothing else")
    func toneText() {
        #expect(BasicToneValues.displayText(24) == "+24" && BasicToneValues.displayText(0) == "0" && BasicToneValues.displayText(-8) == "-8")
        for (text, expected) in [("24", 24), ("+24", 24), ("-8", -8), ("\u{2212}8", -8), (" 100 ", 100), ("0", 0), ("250", 250), ("007", 7)] {
            #expect(BasicToneValues.parse(text) == expected, "\(text)")
        }
        for text in ["", "+", "1.5", "12a", "1e2", "--3", "1000", "٣"] {
            #expect(BasicToneValues.parse(text) == nil, "\(text)")
        }
    }

    // MARK: Recipes (U-REC, domain half)

    @Test("U-REC: the app's encoder reproduces every golden recipe byte for byte")
    func goldenBytes() throws {
        let file = try S09GoldenRecipe.load()
        #expect(file.asset == asset.description && file.fixtures.count >= 12)
        for fixture in file.fixtures {
            let tone = try BasicToneValues(contrast: fixture.tone.contrast, highlights: fixture.tone.highlights,
                shadows: fixture.tone.shadows, whites: fixture.tone.whites, blacks: fixture.tone.blacks, version: BasicToneValues.legacyVersion)
            let provider: RecipeProviderConfig = fixture.pinned ? .pinned(providerID: "apple.cirawfilter", decoderVersion: "9") : RecipeProviderConfig()
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: provider, exposure: try ExposureValue(hundredths: fixture.exposureHundredths),
                basicTone: tone, graphVersion: fixture.graphVersion
            )
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
        }
    }

    @Test("Identity tone has no operation: a v1 baseline's bytes are unchanged; operations are in graph order")
    func operationsAndIdentity() throws {
        let head = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))
        #expect(try baseline.encoded() == head, "the S03 baseline bytes")
        #expect(try baseline.with(basicTone: .identity).encoded() == head)
        #expect(baseline.graphVersion == 1 && baseline.operations.isEmpty)
        let tone = try BasicToneValues(contrast: 12, whites: 9, blacks: -5, version: BasicToneValues.legacyVersion)
        let both = baseline.with(exposure: .clamping(hundredths: 37)).with(basicTone: tone).upgradedToCurrentGraph()
        #expect(both.operations == [.exposure(ExposureOperationElement(.clamping(hundredths: 37))), .basicTone(BasicToneOperationElement(tone))])
        let text = String(decoding: try both.encoded(), as: UTF8.self)
        #expect(text.contains(#""operations":[{"id":"exposure","params":{"ev":0.37},"version":1},{"id":"basicTone","params":{"blacks":-5,"contrast":12,"highlights":0,"shadows":0,"whites":9},"version":1}]"#), "\(text)")
        #expect(text.contains(#""graphVersion":3"#))
        #expect(both.with(exposure: .zero).operations == [.basicTone(BasicToneOperationElement(tone))])
        #expect(both.with(basicTone: .identity).with(exposure: .zero).operations.isEmpty)
    }

    @Test("Graph versions: 1, 2 and 3 are readable, 3 is written (G3); the upgrade changes only the version")
    func graphVersions() throws {
        #expect(DevelopRecipe.currentGraphVersion == 3 && DevelopRecipe.readableGraphVersions == [1, 2, 3])
        #expect(BaselineRecipe.graphVersion == 1, "baseline bytes stay v1")
        let edited = baseline.with(exposure: .clamping(hundredths: 37))
        let upgraded = edited.upgradedToCurrentGraph()
        #expect(edited.graphVersion == 1 && upgraded.graphVersion == 3)
        #expect(upgraded.exposure == edited.exposure && upgraded.basicTone == edited.basicTone && upgraded.providerConfig == edited.providerConfig)
        #expect(upgraded.upgradedToCurrentGraph() == upgraded)
        #expect(upgraded != edited, "the graph version is part of the recipe's identity (and bytes)")
        let pinned = upgraded.pinning(providerID: "apple.cirawfilter", decoderVersion: "9")
        #expect(try pinned.graphVersion == 3 && pinned.with(basicTone: BasicToneValues(contrast: 5)).graphVersion == 3)
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 0xAB, count: 32))
        let withArtifact = pinned.with(basicTone: try BasicToneValues(whites: 9))
            .with(acceptedArtifacts: [AcceptedArtifactReference(hash: hash, role: "mask", formatID: "test.f32", formatVersion: 1)])
        #expect(withArtifact.basicTone.whites == 9 && withArtifact.graphVersion == 3 && withArtifact.exposure == pinned.exposure)
    }

    // MARK: Patches (PATCH, domain half)

    @Test("Patches: labels, command kinds, application and intent encoding")
    func patches() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func json(_ patch: EditPatch) throws -> String { String(decoding: try encoder.encode(patch), as: UTF8.self) }

        let contrast = EditPatch.setTone(.contrast, 12)
        #expect(contrast.historyLabel == "Contrast" && contrast.commandKind == "edit.tone" && contrast.autoToneAlgorithm == nil)
        #expect(try json(contrast) == #"{"setTone":{"field":"contrast","value":12}}"#)
        #expect(EditPatch.setTone(.whites, -3).historyLabel == "Whites" && EditPatch.setTone(.blacks, 1).historyLabel == "Blacks")
        #expect(EditPatch.setTone(.highlights, 1).historyLabel == "Highlights" && EditPatch.setTone(.shadows, 1).historyLabel == "Shadows")

        let exposure = EditPatch.setExposure(.clamping(hundredths: 37))
        #expect(exposure.commandKind == "edit.exposure" && exposure.autoToneAlgorithm == nil)
        #expect(try json(exposure) == #"{"setExposure":{"hundredths":37}}"#, "unchanged from S05")

        let auto = EditPatch.applyAutoTone(.clamping(hundredths: 270), try BasicToneValues(whites: 100, blacks: -37))
        #expect(auto.historyLabel == "Auto Tone" && auto.commandKind == "edit.autoTone" && auto.autoToneAlgorithm == 1)
        #expect(try json(auto) == #"{"applyAutoTone":{"blacks":-37,"contrast":0,"exposureHundredths":270,"highlights":0,"shadows":0,"whites":100}}"#)

        // A field patch keeps the other fields and the exposure (queued gestures compose).
        let base = baseline.with(exposure: .clamping(hundredths: 50)).with(basicTone: try BasicToneValues(whites: 9))
        let after = EditPatch.setTone(.blacks, -5).applied(to: base)
        #expect(after.exposure.hundredths == 50 && after.basicTone.whites == 9 && after.basicTone.blacks == -5)
        let afterAuto = auto.applied(to: after)
        #expect(afterAuto.exposure.hundredths == 270 && afterAuto.basicTone.whites == 100 && afterAuto.basicTone.blacks == -37)
        #expect(EditPatch.setTone(.contrast, 400).applied(to: base).basicTone.contrast == 100, "clamped")
    }

    @Test("Highlights and Shadows patches apply like every other tone field (S09b)")
    func highlightsShadowsPatches() throws {
        #expect(EditPatch.setTone(.highlights, -30).applied(to: baseline).basicTone.highlights == -30)
        #expect(EditPatch.setTone(.shadows, 18).applied(to: baseline).basicTone.shadows == 18)
        #expect(EditPatch.setTone(.highlights, 0).applied(to: baseline) == baseline, "0 is the identity")
        #expect(EditPatch.setTone(.shadows, 400).applied(to: baseline).basicTone.shadows == 100, "clamped")
        let auto = EditPatch.applyAutoTone(.clamping(hundredths: 270), try BasicToneValues(highlights: -60, shadows: 50, whites: 10))
        let applied = auto.applied(to: baseline)
        #expect(applied.basicTone.highlights == -60 && applied.basicTone.shadows == 50 && applied.exposure.hundredths == 270)
        #expect(EditPatch.setTone(.highlights, 1).commandKind == EditCommandKind.tone && EditPatch.setTone(.shadows, 1).commandKind == EditCommandKind.tone)
    }

    @Test("Command kinds and the recovered-step label derived from what the gesture changed")
    func kindsAndLabels() throws {
        #expect(EditCommandKind.all.isSuperset(of: ["edit.tone", "edit.autoTone"]))
        #expect(EditCommandKind.developEdits == ["edit.exposure", "edit.tone", "edit.autoTone", "edit.whiteBalance", "edit.detail", "edit.noise",
                                                 "edit.detailBand", "edit.presence", "edit.mixer", "edit.treatment", "edit.curve",
                                                 "edit.grade", "edit.vignette", "edit.grain", "edit.geometry", "develop.applyPreset", "edit.lens", "edit.cameraLook",
                                                 "edit.dehaze"],
                "S08 adds edit.whiteBalance; S13 edit.detail and edit.noise; S14 edit.detailBand; S10 edit.presence, edit.mixer, edit.treatment; S11 edit.curve; S12 edit.grade; S15 edit.vignette, edit.grain; S16 edit.geometry; INT-2 develop.applyPreset (a Develop edit, orchestrator decision item 9); S17b edit.lens; S18a edit.cameraLook; ADR-130 edit.dehaze")
        let base = baseline.with(exposure: .clamping(hundredths: 20)).with(basicTone: try BasicToneValues(contrast: 5))
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(exposure: .clamping(hundredths: 77))) == "Exposure")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(basicTone: base.basicTone.with(.whites, 30))) == "Whites")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(basicTone: base.basicTone.with(.contrast, -5))) == "Contrast")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(basicTone: base.basicTone.with(.blacks, -100))) == "Blacks")
        #expect(HistoryLabels.gestureLabel(from: base, to: base) == "Exposure", "S05's name when nothing differs")
        let several = base.with(exposure: .zero).with(basicTone: base.basicTone.with(.whites, 30))
        #expect(HistoryLabels.gestureLabel(from: base, to: several) == "Edit")
        #expect(HistoryLabels.recovered("Whites") == "Recovered Whites (not saved before quit)")
    }

    // MARK: Presentation identity

    @Test("The shadow diagnostic and the J indicators are presentation identity, never recipe state")
    func identities() throws {
        let gesture = UUID()
        let shadow = DiagnosticKind.shadowClipping(controlID: "tone.blacks", gestureID: gesture)
        #expect(shadow.description == "shadowClip" && shadow.isActive && shadow.isShadow)
        #expect(!DiagnosticKind.highlightClipping(controlID: "tone.whites", gestureID: gesture).isShadow)
        #expect(!DiagnosticKind.none.isShadow && !DiagnosticKind.none.isActive)
        #expect(ClippingDiagnostic.shadow.kind(controlID: "tone.blacks", gestureID: gesture) == shadow)
        #expect(ClippingDiagnostic.highlight.label == "SDR highlight clipping" && ClippingDiagnostic.shadow.label == "SDR shadow clipping")

        let variant = VariantID()
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let plain = FrameIdentity(variantID: variant, generation: 3, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB", quality: .fit)
        let overlaid = FrameIdentity(variantID: variant, generation: 3, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB",
                                     quality: .fit, clipIndicators: true)
        let off = PresentationState(variantID: variant, generation: 3, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB")
        let on = PresentationState(variantID: variant, generation: 3, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB",
                                   clipIndicators: true)
        #expect(!plain.clipIndicators && !off.clipIndicators, "off by default (S04 call sites unchanged)")
        #expect(plain.matches(off) && overlaid.matches(on) && !plain.matches(on) && !overlaid.matches(off))
        #expect(plain != overlaid)
    }

    @Test("Histogram clip channel names")
    func histogramNames() {
        #expect(HistogramData.channelNames([0, 0, 0]) == "none")
        #expect(HistogramData.channelNames([3, 0, 1]) == "RB" && HistogramData.channelNames([1, 1, 1]) == "RGB")
        #expect(HistogramData.binCount == 256 && HistogramData.domainLabel == "SDR output (sRGB)")
        #expect(AutoToneResult.algorithmVersion == 1)
    }
}
