import Foundation
import PhotoDomain
import Testing

/// The S14 golden recipe fixtures (Tests/Fixtures/recipes/s14-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S14GoldenRecipe: Decodable {
    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: S09GoldenRecipe.Tone
    let whiteBalance: S08GoldenRecipe.Balance?
    let sharpen: [String: Int]?
    let noiseReduction: [String: Int]?
    let detailBand: [String: Int]?
    /// ADR-095.3: the detailBand version the fixture records (nil without the operation).
    let detailBandVersion: Int?
    let detailBandNode: Bool
    let dehaze: Int?
    let parser: String
    let codec: String

    struct File: Decodable {
        let asset: String
        let fixtures: [S14GoldenRecipe]
        let detailBandDefaults: [String: Int]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s14-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    var bandValues: DetailBandValues {
        get throws {
            guard let detailBand else { return .identity }
            return try DetailBandValues(texture: try #require(detailBand["texture"]), clarity: try #require(detailBand["clarity"]),
                                        version: try #require(detailBandVersion))
        }
    }
}

/// S14 domain rules: the `detailBand` v1 values and recipe element (U-REC against the independent
/// fixture bytes), identities, the canonical order, the patch, command kind and labels, the
/// recovered-step label rule, and Dehaze's slot (ADR-130 made it available; `ADR130DehazeDomainTests`).
@Suite("S14 domain: Clarity and Texture values, encodings, patches, labels; the Dehaze slot")
struct S14DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    @Test("Values: −100…100 or invalidInput, default 0, one field at a time with clamping; identity is both 0")
    func values() throws {
        #expect(DetailBandValues.identity == (try DetailBandValues()) && DetailBandValues.identity.isRecipeIdentity
            && DetailBandValues.identity.isRenderIdentity)
        #expect(caughtPhotoError { _ = try DetailBandValues(texture: 101) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DetailBandValues(clarity: -101) }?.code == .invalidInput)
        let typical = try DetailBandValues(texture: 11, clarity: -12)
        #expect(typical[.texture] == 11 && typical[.clarity] == -12 && !typical.isRecipeIdentity && !typical.isRenderIdentity)
        #expect(typical.with(.texture, 500).texture == 100 && typical.with(.clarity, -500).clarity == -100 && typical.with(.texture, 0).clarity == -12)
        let textureOnly = try DetailBandValues(texture: 50, version: 1)
        let typicalV1 = try DetailBandValues(texture: 11, clarity: -12, version: 1)
        #expect(typicalV1.needsClarityAnalysis && !textureOnly.needsClarityAnalysis, "version 1: Clarity reads the analysis node")
        #expect(typical.needsClarityAnalysis, "new values are version 1 (ADR-134): Clarity reads the analysis node")
        #expect(!(try DetailBandValues(texture: 11, clarity: -12, version: 2)).needsClarityAnalysis, "version 2 needs no analysis (ADR-095.3)")
        #expect(DetailBandField.displayOrder == [.texture, .clarity], "Lightroom's Presence order: Texture, Clarity")
        #expect(DetailBandField.allCases.map(\.controlID).sorted() == ["detail.clarity", "detail.texture"])
        #expect(DetailBandField.texture.historyLabel == "Texture" && DetailBandField.clarity.historyLabel == "Clarity")
        #expect(DetailBandValues.keyboardStep == 5 && DetailBandValues.fineStep == 1 && DetailBandValues.range == -100...100)
        #expect(DetailBandValues.displayText(11) == "+11" && DetailBandValues.displayText(-12) == "-12" && DetailBandValues.displayText(0) == "0")
        #expect(DetailBandValues.parse("−20") == -20 && DetailBandValues.parse("+7") == 7 && DetailBandValues.parse("1.5") == nil)
    }

    @Test("U-REC: the app's encoder writes exactly the independent fixture bytes of every S14 golden recipe it can write")
    func goldenBytes() throws {
        let file = try S14GoldenRecipe.load()
        let asset = try AssetID(string: file.asset)
        #expect(file.detailBandDefaults == ["clarity": 0, "texture": 0])
        #expect(file.fixtures.count >= 10)
        var written = 0
        for fixture in file.fixtures where fixture.dehaze == nil {
            let balance: WhiteBalanceSetting = try fixture.whiteBalance.map {
                try WhiteBalanceSetting(mode: try #require(WhiteBalanceMode(rawValue: $0.mode)), temperature: $0.temperature, tint: $0.tint)
            } ?? .asShot
            // The goldens record basicTone version 1 (ADR-144: written before process bump 2).
            let tone = try BasicToneValues(contrast: fixture.tone.contrast, highlights: fixture.tone.highlights, shadows: fixture.tone.shadows,
                                           whites: fixture.tone.whites, blacks: fixture.tone.blacks, version: BasicToneValues.legacyVersion)
            let sharpen = try fixture.sharpen.map {
                try SharpenValues(amount: $0["amount"] ?? 0, radiusTenths: $0["radiusTenths"] ?? 10, detail: $0["detail"] ?? 25, masking: $0["masking"] ?? 0)
            } ?? .defaults
            let noise = fixture.noiseReduction.map { NoiseReductionValues.defaults.with(.color, $0["color"] ?? 25) } ?? .defaults
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: .pinned(kind: "cameraRaw", providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .clamping(hundredths: fixture.exposureHundredths), basicTone: tone, graphVersion: fixture.graphVersion,
                whiteBalance: balance, noiseReduction: noise, sharpen: sharpen, detailBand: try fixture.bandValues
            )
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
            #expect(!recipe.values.detailBand.isRenderIdentity == fixture.detailBandNode, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            written += 1
        }
        #expect(written == 10, "every fixture without Dehaze is a recipe this build writes (8 at version 1, 2 at version 2)")
        // The Dehaze fixtures carry a later version (2; ADR-130 ships 1): recipes no app value can produce.
        #expect(file.fixtures.filter { $0.dehaze != nil }.allSatisfy { $0.codec == "unsupported" && $0.parser == "unsupported" })
    }

    @Test("ADR-095.3 with ADR-134: versions — new values record version 1; a recorded version 2 (internal operator) is kept by an edit; identity is one value")
    func versions() throws {
        #expect(DetailBandValues.algorithmVersion == 1 && DetailBandValues.renderableVersions == [1, 2])
        let fresh = try DetailBandValues(texture: 11, clarity: -12)
        #expect(fresh.version == 1)
        let internalV2 = try DetailBandValues(texture: 11, clarity: -12, version: 2)
        #expect(internalV2.version == 2 && internalV2 != fresh, "the version is part of the value (and of the recipe hash)")
        #expect(internalV2.with(.texture, 20).version == 2 && internalV2.with(.texture, 20).clarity == -12, "an edit keeps the recorded version")
        #expect(internalV2.with(.texture, 0).version == 2 && internalV2.with(.clarity, 0).with(.texture, 5).version == 2,
                "one field at 0 is still the operation")
        #expect(fresh.with(.clarity, 40).version == 1)
        #expect(DetailBandValues.identity.with(.texture, 10).version == 1, "an operation that starts from none records version 1 (ADR-134)")
        let zeroAtVersionTwo = try DetailBandValues(version: 2)
        #expect(internalV2.with(.texture, 0).with(.clarity, 0) == .identity && zeroAtVersionTwo == .identity, "identity carries no version of its own")
        #expect(caughtPhotoError { _ = try DetailBandValues(texture: 5, version: 3) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DetailBandValues(texture: 5, version: 0) }?.code == .invalidInput)
        let recipe = baseline.upgradedToCurrentGraph()
        #expect(String(decoding: try recipe.with(detailBand: fresh).encoded(), as: UTF8.self)
            .contains(#"{"id":"detailBand","params":{"clarity":-12,"texture":11},"version":1}"#), "new values encode as version 1")
        #expect(String(decoding: try recipe.with(detailBand: internalV2).encoded(), as: UTF8.self)
            .contains(#"{"id":"detailBand","params":{"clarity":-12,"texture":11},"version":2}"#), "version 2 re-encodes as version 2")
        // The durable edit path: a setDetailBand patch on a version-2 head keeps version 2, and the written bytes say so.
        let patched = EditPatch.setDetailBand(.clarity, -20).applied(to: recipe.with(detailBand: internalV2))
        #expect(patched.detailBand.version == 2 && patched.detailBand.texture == 11 && patched.detailBand.clarity == -20)
        #expect(String(decoding: try patched.encoded(), as: UTF8.self)
            .contains(#"{"id":"detailBand","params":{"clarity":-20,"texture":11},"version":2}"#), "editing a v2 value writes v2")
        let fromNone = EditPatch.setDetailBand(.texture, 30).applied(to: recipe)
        #expect(fromNone.detailBand.version == 1, "a first Clarity/Texture edit on a recipe without the operation records v1 (ADR-134)")
    }

    @Test("Canonical order: whiteBalance, noiseReduction, exposure, detailBand, basicTone, sharpen, whatever order the values are set in")
    func canonicalOrder() throws {
        var values = DevelopValues.identity
        values.sharpen = try SharpenValues(amount: 60)
        values.basicTone = try BasicToneValues(contrast: 12)
        values.detailBand = try DetailBandValues(texture: 11, clarity: -12)
        values.noiseReduction = try NoiseReductionValues(color: 60)
        values.exposure = .clamping(hundredths: 37)
        values.whiteBalance = .clamping(temperature: 5300, tint: 16)
        let recipe = baseline.upgradedToCurrentGraph().with(values: values)
        #expect(recipe.operationKinds == [.whiteBalance, .noiseReduction, .exposure, .detailBand, .basicTone, .sharpen])
        #expect(recipe.values == values && recipe.disallowedOperationKinds.isEmpty)
        #expect(baseline.with(detailBand: values.detailBand).disallowedOperationKinds == [.detailBand], "graph 1 may not carry it")
        #expect(baseline.with(detailBand: .identity).operationKinds.isEmpty)
    }

    @Test("Registry: detailBand available in the detailBand slot after exposure; dehaze (ADR-130) available before it")
    func registry() {
        let band = GraphRegistry.entry(for: .detailBand), dehaze = GraphRegistry.entry(for: .dehaze)
        #expect(band.isAvailable && band.slot == .detailBand && band.firstGraphVersion == 3 && band.owner == "S14")
        #expect(dehaze.isAvailable && dehaze.isRendered && dehaze.slot == .dehaze && dehaze.owner == "S14")
        #expect(RecipeOperationKind.exposure < .dehaze && RecipeOperationKind.dehaze < .detailBand && RecipeOperationKind.detailBand < .basicTone)
        #expect(DehazeStatus.isAvailable && DehazeStatus.approximateLabel == "approximate — not matching Lightroom")
        #expect(DehazeStatus.controlID == "detail.dehaze" && DehazeStatus.operationID == RecipeOperationKind.dehaze.operationID)
        #expect(EditCommandKind.all.filter { $0.lowercased().contains("dehaze") } == [EditCommandKind.dehaze])
    }

    @Test("Patches: one field each; the other comes from the predicted head; label, command kind, intent encoding")
    func patches() throws {
        let head = baseline.upgradedToCurrentGraph().with(detailBand: try DetailBandValues(texture: 20, clarity: -5))
        let texture = EditPatch.setDetailBand(.texture, 50)
        #expect(texture.applied(to: head).detailBand == (try DetailBandValues(texture: 50, clarity: -5)))
        #expect(EditPatch.setDetailBand(.clarity, -20).applied(to: head).detailBand == (try DetailBandValues(texture: 20, clarity: -20)))
        #expect(EditPatch.setDetailBand(.clarity, 999).applied(to: head).detailBand.clarity == 100)
        #expect(texture.historyLabel == "Texture" && EditPatch.setDetailBand(.clarity, 1).historyLabel == "Clarity")
        #expect(texture.commandKind == "edit.detailBand" && EditCommandKind.detailBand == "edit.detailBand")
        #expect(EditCommandKind.all.contains("edit.detailBand") && EditCommandKind.developEdits.contains("edit.detailBand"))
        #expect(!texture.setsUnavailableField(on: head))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(texture), as: UTF8.self) == #"{"setDetailBand":{"field":"texture","value":50}}"#)
        #expect(String(decoding: try encoder.encode(EditPatch.setDetailBand(.clarity, -20)), as: UTF8.self)
            == #"{"setDetailBand":{"field":"clarity","value":-20}}"#)
        // Back to 0: the operation leaves the recipe.
        #expect(EditPatch.setDetailBand(.texture, 0).applied(to: head.with(detailBand: try DetailBandValues(texture: 20))).operationKinds.isEmpty)
    }

    @Test("Recovered-step labels: only Texture or only Clarity differs → its label; both, or with anything else → Edit; never 'Exposure'")
    func recoveredLabels() throws {
        let base = baseline.upgradedToCurrentGraph().with(detailBand: try DetailBandValues(texture: 10, clarity: 10))
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(detailBand: base.detailBand.with(.texture, 40))) == "Texture")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(detailBand: base.detailBand.with(.clarity, -40))) == "Clarity")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(detailBand: try DetailBandValues(texture: 1, clarity: 1))) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(detailBand: .identity)) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: baseline, to: baseline.with(detailBand: try DetailBandValues(clarity: 30))) == "Clarity",
                "from no operation: the only changed field")
        let mixed = base.with(detailBand: base.detailBand.with(.texture, 40)).with(exposure: .clamping(hundredths: 20))
        #expect(HistoryLabels.gestureLabel(from: base, to: mixed) == "Edit")
        #expect(HistoryLabels.recovered("Texture") == "Recovered Texture (not saved before quit)")
    }

    @Test("The carrier: detailBand travels in DevelopValues; with(values:) changes only the operation values")
    func carrier() throws {
        var values = DevelopValues.identity
        values.detailBand = try DetailBandValues(texture: -30)
        #expect(!values.isIdentity && DevelopValues(detailBand: values.detailBand) == values)
        let recipe = baseline.upgradedToCurrentGraph().with(values: values)
        #expect(recipe.detailBand == values.detailBand && recipe.values == values && recipe.with(values: .identity).operations.isEmpty)
    }

    @Test("XMP-*: structural field → operation mapping (crs:Texture, crs:Clarity2012 → detailBand; crs:Dehaze → dehaze, ADR-130)")
    func xmpMapping() throws {
        #expect(DetailBandField.texture.xmpKey == "crs:Texture" && DetailBandField.clarity.xmpKey == "crs:Clarity2012")
        #expect(DehazeStatus.xmpKey == "crs:Dehaze" && DehazeStatus.isAvailable)
        // A synthetic P-like preset (values in the range of the user's catalog) maps field by field.
        let preset: [String: Int] = ["crs:Texture": 11, "crs:Clarity2012": -12, "crs:Dehaze": 4]
        var band = DetailBandValues.identity
        var dehaze = DehazeValues.identity
        for (key, value) in preset.sorted(by: { $0.key < $1.key }) {
            if let field = DetailBandField.allCases.first(where: { $0.xmpKey == key }) {
                band = band.with(field, value)
            } else if key == DehazeStatus.xmpKey {
                dehaze = dehaze.with(amount: value)
            }
        }
        #expect(band == (try DetailBandValues(texture: 11, clarity: -12)))
        #expect(dehaze == (try DehazeValues(amount: 4)), "ADR-130: Dehaze maps to its own operation")
        #expect(!DetailBandField.allCases.contains { $0.xmpKey == "crs:Clarity" }, "legacy Clarity (before PV2012) is unsupported")
    }

    @Test("No label of the Presence operations says AI")
    func noAILabels() {
        let texts = DetailBandField.allCases.flatMap { [$0.label, $0.historyLabel] }
            + [DehazeStatus.approximateLabel, DehazeStatus.approximateNote, DehazeStatus.importedNote, DehazeStatus.label]
        #expect(!texts.contains { $0.range(of: #"\bAI\b"#, options: .regularExpression) != nil })
    }
}
