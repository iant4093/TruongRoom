import Foundation
import PhotoDomain
import Testing

/// The S10 golden recipe fixtures (Tests/Fixtures/recipes/s10-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S10GoldenRecipe: Decodable {
    struct Tone: Decodable {
        let contrast: Int
        let highlights: Int
        let shadows: Int
        let whites: Int
        let blacks: Int
    }

    struct Presence: Decodable {
        let saturation: Int
        let vibrance: Int
    }

    struct Mixer: Decodable {
        let mode: String
        let hue: [Int]
        let saturation: [Int]
        let luminance: [Int]
        let gray: [Int]
    }

    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: Tone
    let presence: Presence
    let mixer: Mixer
    /// Whether the recipe's presence / colorMixer operation has a graph node (render identity).
    let presenceNode: Bool
    let mixerNode: Bool
    let kinds: [String]

    struct File: Decodable {
        let asset: String
        let recipes: [S10GoldenRecipe]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s10-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    struct UnknownMode: Error {}

    /// The Domain values the fixture lists.
    func values() throws -> DevelopValues {
        guard let mode = MixerMode(rawValue: mixer.mode) else { throw UnknownMode() }
        let tone = try BasicToneValues(contrast: self.tone.contrast, highlights: self.tone.highlights,
            shadows: self.tone.shadows, whites: self.tone.whites, blacks: self.tone.blacks, version: BasicToneValues.legacyVersion)
        return DevelopValues(
            exposure: try ExposureValue(hundredths: exposureHundredths), basicTone: tone,
            presence: try PresenceValues(saturation: presence.saturation, vibrance: presence.vibrance, version: PresenceValues.legacyVersion),
            colorMixer: try ColorMixerValues(mode: mode, hue: mixer.hue, saturation: mixer.saturation, luminance: mixer.luminance,
                                             gray: mixer.gray)
        )
    }
}

/// S10 domain rules: the `presence` v1 and `colorMixer` v1 values and their recipe elements,
/// recipe identity versus render identity (operator sheet 0.6), the canonical order, the S10
/// patches, command kinds and history labels.
@Suite("S10 domain: presence and colorMixer values, recipe/render identity, patches, labels")
struct S10DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    var pinned: DevelopRecipe {
        DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                      exposure: .zero, graphVersion: 3)
    }

    static func bands(_ values: [HueBand: Int]) -> [Int] {
        HueBand.allCases.map { values[$0] ?? 0 }
    }

    // MARK: Presence

    @Test("Presence values: −100…100 or invalidInput; identity; one field at a time; clamping")
    func presenceValues() throws {
        #expect(PresenceValues.identity.isIdentity && PresenceValues.identity.isRecipeIdentity && PresenceValues.identity.isRenderIdentity)
        #expect(try PresenceValues() == .identity)
        let values = try PresenceValues(saturation: -3, vibrance: 11)
        #expect(values[.saturation] == -3 && values[.vibrance] == 11 && !values.isRecipeIdentity && !values.isRenderIdentity)
        for bad in [101, -101, 1000, Int.min] {
            #expect(caughtPhotoError { _ = try PresenceValues(saturation: bad) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try PresenceValues(vibrance: bad) }?.code == .invalidInput)
        }
        let clamped = try PresenceValues(saturation: -3, vibrance: 100)
        #expect(values.with(.vibrance, 250) == clamped, "clamped")
        #expect(values.with(.saturation, 0).with(.vibrance, 0) == .identity)
        #expect(PresenceField.displayOrder == [.vibrance, .saturation], "document 33: Vibrance, then Saturation")
        #expect(PresenceField.vibrance.controlID == "presence.vibrance" && PresenceField.saturation.label == "Saturation")
        #expect(PresenceValues.operationID == RecipeOperationKind.presence.operationID && PresenceValues.legacyVersion == 1)
    }

    // MARK: Color mixer

    @Test("Mixer values: exactly eight integers per field within −100…100, else invalidInput; bands in recipe order")
    func mixerValues() throws {
        #expect(HueBand.allCases.map(\.name) == ["red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"])
        #expect(HueBand.allCases.map(\.rawValue) == Array(0..<8) && HueBand.count == 8)
        #expect(try ColorMixerValues() == .identity)
        let zeros = [Int](repeating: 0, count: 8)
        #expect(caughtPhotoError { _ = try ColorMixerValues(hue: [0, 0, 0, 0, 0, 0, 0]) }?.code == .invalidInput, "seven values")
        #expect(caughtPhotoError { _ = try ColorMixerValues(gray: zeros + [0]) }?.code == .invalidInput, "nine values")
        #expect(caughtPhotoError { _ = try ColorMixerValues(saturation: [0, 0, 0, 101, 0, 0, 0, 0]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try ColorMixerValues(luminance: [-101, 0, 0, 0, 0, 0, 0, 0]) }?.code == .invalidInput)
        let mixer = ColorMixerValues.identity.with(.saturation, .orange, -20).with(.hue, .red, 140).with(.gray, .blue, -30)
        #expect(mixer[.saturation, .orange] == -20 && mixer[.hue, .red] == 100 && mixer[.gray, .blue] == -30 && mixer[.luminance] == zeros)
        #expect(mixer.with(.hue, values: [1, 2, 3]) == mixer, "a list of another length changes nothing")
        #expect(mixer.resetting(.saturation)[.saturation] == zeros && mixer.resetting(.saturation)[.hue, .red] == 100)
        #expect(MixerField.saturation.controlID(.orange) == "mixer.sat.orange" && MixerField.gray.controlID(.red) == "mixer.gray.red")
        #expect(MixerField.hue.controlID(.aqua) == "mixer.hue.aqua" && MixerField.luminance.controlID(.magenta) == "mixer.lum.magenta")
        #expect(MixerField.saturation.label(.orange) == "Orange Saturation" && MixerField.gray.label(.blue) == "Blue B&W Mix")
        #expect(MixerField.gray.mode == .grayscale && MixerField.colorFields.allSatisfy { $0.mode == .color })
        #expect(MixerMode.color.toggled == .grayscale && MixerMode.grayscale.toggled == .color && MixerMode.grayscale.label == "Black & White")
        #expect(ColorMixerValues.operationID == RecipeOperationKind.colorMixer.operationID)
    }

    @Test("Recipe identity is not render identity (0.6): stored-but-inert values keep the operation and have no node")
    func identities() throws {
        let identity = ColorMixerValues.identity
        #expect(identity.isRecipeIdentity && identity.isRenderIdentity)
        // A B&W mix stored in Color: in the recipe, not rendered.
        let storedGray = identity.with(.gray, .orange, 40)
        #expect(!storedGray.isRecipeIdentity && storedGray.isRenderIdentity)
        // Black & White is never a render identity, even with the mix at zero.
        let grayscale = identity.with(mode: .grayscale)
        #expect(!grayscale.isRecipeIdentity && !grayscale.isRenderIdentity)
        // HSL values stored in Black & White: in the recipe; the node exists because the treatment renders.
        let storedHSL = grayscale.with(.hue, .red, 10)
        #expect(!storedHSL.isRecipeIdentity && !storedHSL.isRenderIdentity)
        for field in MixerField.colorFields {
            #expect(!identity.with(field, .green, 1).isRenderIdentity, "\(field)")
        }
        // The operations array follows the recipe identity.
        #expect(pinned.with(colorMixer: storedGray).operationKinds == [.colorMixer])
        #expect(pinned.with(colorMixer: identity).operations.isEmpty && pinned.with(presence: .identity).operations.isEmpty)
        #expect(pinned.with(colorMixer: grayscale).operationKinds == [.colorMixer])
    }

    @Test("T-RECIPE-ID (domain half): a B&W mix survives Color → B&W → Color; HSL values survive a round trip through B&W")
    func mixSurvivesTreatmentRoundTrip() throws {
        var recipe = pinned
        for patch in [EditPatch.setTreatment(.grayscale), .setMixer(.gray, .orange, 40), .setTreatment(.color), .setMixer(.saturation, .blue, 15),
                      .setTreatment(.grayscale)] {
            recipe = patch.applied(to: recipe)
        }
        #expect(recipe.colorMixer.mode == .grayscale && recipe.colorMixer[.gray, .orange] == 40 && recipe.colorMixer[.saturation, .blue] == 15)
        let color = EditPatch.setTreatment(.color).applied(to: recipe)
        #expect(color.colorMixer[.gray, .orange] == 40 && color.colorMixer[.saturation, .blue] == 15 && color.colorMixer.mode == .color)
        // Through bytes: the stored values are in the encoding in both treatments.
        let text = String(decoding: try color.encoded(), as: UTF8.self)
        #expect(text.contains(#""gray":[0,40,0,0,0,0,0,0]"#) && text.contains(#""mode":"color""#) && text.contains(#""saturation":[0,0,0,0,0,15,0,0]"#))
        let gray = String(decoding: try recipe.encoded(), as: UTF8.self)
        #expect(gray.contains(#""gray":[0,40,0,0,0,0,0,0]"#) && gray.contains(#""mode":"grayscale""#) && gray.contains(#""saturation":[0,0,0,0,0,15,0,0]"#))
    }

    // MARK: Recipes

    @Test("U-REC3: the encoder writes exactly the golden S10 bytes; the fixture's values are the recipe's values")
    func goldenBytes() throws {
        let golden = try S10GoldenRecipe.load()
        #expect(golden.recipes.count >= 12)
        for fixture in golden.recipes {
            let values = try fixture.values()
            let recipe = DevelopRecipe(
                sourceAssetID: try AssetID(string: golden.asset), providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .zero, graphVersion: fixture.graphVersion
            ).with(values: values)
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
            #expect(recipe.values == values && recipe.operationKinds.map(\.rawValue) == fixture.kinds, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty && GraphRegistry.isCanonical(recipe.operationKinds), "\(fixture.name)")
            #expect(recipe.presence.isRenderIdentity == !fixture.presenceNode && recipe.colorMixer.isRenderIdentity == !fixture.mixerNode,
                    "\(fixture.name)")
        }
    }

    @Test("The S10 elements: exact bytes, every key always present, canonical position between basicTone and colorGrade")
    func elements() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text<T: Encodable>(_ value: T) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        let presenceText = try text(PresenceOperationElement(try PresenceValues(vibrance: 11, version: PresenceValues.legacyVersion)))
        #expect(presenceText == #"{"id":"presence","params":{"saturation":0,"vibrance":11},"version":1}"#)
        let mixer = ColorMixerValues.identity.with(.hue, .orange, 5).with(mode: .grayscale)
        let mixerText = try text(ColorMixerOperationElement(mixer))
        #expect(mixerText
            == #"{"id":"colorMixer","params":{"gray":[0,0,0,0,0,0,0,0],"hue":[0,5,0,0,0,0,0,0],"luminance":[0,0,0,0,0,0,0,0],"mode":"grayscale","saturation":[0,0,0,0,0,0,0,0]},"version":1}"#)
        let recipe = pinned.with(colorMixer: mixer).with(presence: try PresenceValues(saturation: -3)).with(exposure: .clamping(hundredths: 37))
            .with(basicTone: try BasicToneValues(contrast: 12))
        #expect(recipe.operationKinds == [.exposure, .basicTone, .presence, .colorMixer], "whatever order the values were set in")
        #expect(RecipeOperationKind.basicTone < .presence && RecipeOperationKind.presence < .toneCurve
            && RecipeOperationKind.toneCurve < .colorMixer && RecipeOperationKind.colorMixer < .colorGrade)
        // A graph-2 recipe carrying an S10 operation is not allowed (the edit path upgrades first).
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 2)
            .with(presence: try PresenceValues(vibrance: 1))
        #expect(older.disallowedOperationKinds == [.presence] && older.upgradedToCurrentGraph().disallowedOperationKinds.isEmpty)
        #expect(older.upgradedToCurrentGraph().presence.vibrance == 1 && older.upgradedToCurrentGraph().colorMixer == .identity)
        #expect(older.pinning(providerID: "apple.cirawfilter", decoderVersion: "9").presence.vibrance == 1, "pinning keeps every operation")
        #expect(older.with(acceptedArtifacts: []).presence.vibrance == 1 && older.with(exposure: .clamping(hundredths: 5)).presence.vibrance == 1)
    }

    @Test("The values carrier holds both operations; with(values:) writes them and nothing else")
    func carrier() throws {
        let values = DevelopValues(presence: try PresenceValues(vibrance: 11), colorMixer: ColorMixerValues.identity.with(.luminance, .blue, -50))
        #expect(!values.isIdentity && DevelopValues.identity.presence == .identity && DevelopValues.identity.colorMixer == .identity)
        let recipe = pinned.with(values: values)
        #expect(recipe.values == values && recipe.exposure == .zero && recipe.basicTone == .identity)
        #expect(recipe.providerConfig == pinned.providerConfig && recipe.graphVersion == 3)
        #expect(recipe.with(values: .identity) == pinned)
        // A stored-but-inert mixer is not the identity carrier (it changes the recipe hash).
        #expect(!DevelopValues(colorMixer: ColorMixerValues.identity.with(.gray, .red, 1)).isIdentity)
    }

    // MARK: Patches

    @Test("S10 patches: applied values, history labels, command kinds, composition on different fields")
    func patches() throws {
        let cases: [(EditPatch, String, String)] = [
            (.setPresence(.vibrance, 11), "Vibrance", "edit.presence"),
            (.setPresence(.saturation, -3), "Saturation", "edit.presence"),
            (.setMixer(.saturation, .orange, -20), "Orange Saturation", "edit.mixer"),
            (.setMixer(.hue, .red, 100), "Red Hue", "edit.mixer"),
            (.setMixer(.luminance, .blue, -50), "Blue Luminance", "edit.mixer"),
            (.setMixer(.gray, .orange, 40), "Orange B&W Mix", "edit.mixer"),
            (.resetMixer(.hue), "Reset Hue", "edit.mixer"),
            (.resetMixer(.gray), "Reset B&W Mix", "edit.mixer"),
            (.setTreatment(.grayscale), "Treatment: Black & White", "edit.treatment"),
            (.setTreatment(.color), "Treatment: Color", "edit.treatment"),
            (.applyTargeted(TargetedMixerChange(field: .saturation, dominant: .orange,
                                                values: [MixerBandValue(band: .orange, value: 20), MixerBandValue(band: .red, value: 5)])),
             "Targeted: Orange Saturation", "edit.mixer"),
        ]
        for (patch, label, kind) in cases {
            #expect(patch.historyLabel == label && patch.commandKind == kind, "\(patch)")
            #expect(patch.autoToneAlgorithm == nil && !patch.setsUnavailableField(on: baseline))
            #expect(EditCommandKind.all.contains(kind) && EditCommandKind.developEdits.contains(kind))
        }
        // Field-level patches compose against whatever the head holds.
        var recipe = baseline
        for (patch, _, _) in cases.prefix(6) { recipe = patch.applied(to: recipe) }
        let expectedPresence = try PresenceValues(saturation: -3, vibrance: 11)
        #expect(recipe.presence == expectedPresence)
        #expect(recipe.colorMixer[.saturation, .orange] == -20 && recipe.colorMixer[.hue, .red] == 100
            && recipe.colorMixer[.luminance, .blue] == -50 && recipe.colorMixer[.gray, .orange] == 40 && recipe.colorMixer.mode == .color)
        let reset = EditPatch.resetMixer(.hue).applied(to: recipe)
        #expect(reset.colorMixer[.hue] == [Int](repeating: 0, count: 8) && reset.colorMixer[.saturation, .orange] == -20, "one field only")
        let targeted = cases[10].0.applied(to: recipe)
        #expect(targeted.colorMixer[.saturation, .orange] == 20 && targeted.colorMixer[.saturation, .red] == 5
            && targeted.colorMixer[.hue, .red] == 100, "the targeted change sets its bands in its field and nothing else")
        // A targeted change lists its bands in band order, whatever order they were given in.
        if case .applyTargeted(let change) = cases[10].0 {
            #expect(change.values.map(\.band) == [.red, .orange] && change.dominant == .orange && change.label == "Targeted: Orange Saturation")
        }
        // Values out of range are clamped by the patch, never stored out of range.
        #expect(EditPatch.setPresence(.vibrance, 900).applied(to: baseline).presence.vibrance == 100)
        #expect(EditPatch.setMixer(.hue, .aqua, -900).applied(to: baseline).colorMixer[.hue, .aqua] == -100)
        #expect(MixerBandValue(band: .red, value: 300).value == 100)
        #expect(EditCommandKind.presence == "edit.presence" && EditCommandKind.mixer == "edit.mixer" && EditCommandKind.treatment == "edit.treatment")
    }

    @Test("Patch encodings inside a command intent (sorted keys): one object per patch, opaque names only")
    func patchEncodings() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text(_ patch: EditPatch) throws -> String { String(decoding: try encoder.encode(patch), as: UTF8.self) }
        let encoded1 = try text(.setPresence(.vibrance, 11))
        #expect(encoded1 == #"{"setPresence":{"field":"vibrance","value":11}}"#)
        let encoded2 = try text(.setMixer(.saturation, .orange, -20))
        #expect(encoded2 == #"{"setMixer":{"band":"orange","field":"saturation","value":-20}}"#)
        let encoded3 = try text(.setMixer(.gray, .magenta, 7))
        #expect(encoded3 == #"{"setMixer":{"band":"magenta","field":"gray","value":7}}"#)
        let encoded4 = try text(.resetMixer(.hue))
        #expect(encoded4 == #"{"resetMixer":{"field":"hue"}}"#)
        let encoded5 = try text(.setTreatment(.grayscale))
        #expect(encoded5 == #"{"setTreatment":{"mode":"grayscale"}}"#)
        let change = TargetedMixerChange(field: .saturation, dominant: .orange,
                                         values: [MixerBandValue(band: .red, value: 5), MixerBandValue(band: .orange, value: 20)])
        let targetedText = try text(.applyTargeted(change))
        #expect(targetedText
            == #"{"applyTargeted":{"dominant":"orange","field":"saturation","values":[{"band":"red","value":5},{"band":"orange","value":20}]}}"#)
        // Earlier patches keep their bytes.
        let encoded6 = try text(.setTone(.whites, -12))
        #expect(encoded6 == #"{"setTone":{"field":"whites","value":-12}}"#)
        let encoded7 = try text(.setExposure(.clamping(hundredths: 37)))
        #expect(encoded7 == #"{"setExposure":{"hundredths":37}}"#)
    }

    @Test("The recovered-step label is derived from what the gesture changed: a row, a targeted drag, the treatment; else 'Edit'")
    func gestureLabels() throws {
        let base = pinned.with(presence: try PresenceValues(vibrance: 5)).with(colorMixer: ColorMixerValues.identity.with(.saturation, .orange, -10))
        func label(_ patch: EditPatch) -> String { HistoryLabels.gestureLabel(from: base, to: patch.applied(to: base)) }
        #expect(label(.setPresence(.vibrance, 30)) == "Vibrance" && label(.setPresence(.saturation, -8)) == "Saturation")
        #expect(label(.setMixer(.saturation, .orange, 25)) == "Orange Saturation" && label(.setMixer(.hue, .blue, -4)) == "Blue Hue")
        #expect(label(.setMixer(.gray, .red, 12)) == "Red B&W Mix")
        #expect(label(.setTreatment(.grayscale)) == "Treatment: Black & White")
        let pair = TargetedMixerChange(field: .saturation, dominant: .orange,
                                       values: [MixerBandValue(band: .red, value: 5), MixerBandValue(band: .orange, value: 10)])
        #expect(label(.applyTargeted(pair)) == "Targeted: Orange Saturation", "orange moved by 20, red by 5")
        let tie = TargetedMixerChange(field: .luminance, dominant: .yellow,
                                      values: [MixerBandValue(band: .yellow, value: 7), MixerBandValue(band: .green, value: 7)])
        #expect(label(.applyTargeted(tie)) == "Targeted: Yellow Luminance", "the lower band on a tie")
        #expect(HistoryLabels.recovered(label(.setPresence(.vibrance, 30))) == "Recovered Vibrance (not saved before quit)")
        // Several unrelated things changed: no single name.
        let mixed = base.with(presence: try PresenceValues(saturation: 4, vibrance: 9))
        #expect(HistoryLabels.gestureLabel(from: base, to: mixed) == "Edit")
        let withExposure = base.with(presence: try PresenceValues(vibrance: 30)).with(exposure: .clamping(hundredths: 10))
        #expect(HistoryLabels.gestureLabel(from: base, to: withExposure) == "Edit")
        let twoFields = base.with(colorMixer: base.colorMixer.with(.hue, .red, 3).with(.luminance, .red, 3))
        #expect(HistoryLabels.gestureLabel(from: base, to: twoFields) == "Edit")
        // S09's labels are unchanged.
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(exposure: .clamping(hundredths: 77))) == "Exposure")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(basicTone: base.basicTone.with(.whites, 30))) == "Whites")
        #expect(ColorEditLabels.gestureLabel(from: base, to: base) == nil)
    }
}
