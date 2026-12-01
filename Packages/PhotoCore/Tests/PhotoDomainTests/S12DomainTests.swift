import Foundation
import Testing
// Testable: the XMP tests build expected `ColorGradeXMP.Rejection` and `.Setting` values with
// their memberwise initializers, which are internal (callers only receive these values).
@testable import PhotoDomain

/// The S12 golden recipe fixtures (Tests/Fixtures/recipes/s12-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S12GoldenRecipe: Decodable {
    struct RangeValues: Decodable {
        let hue: Int
        let sat: Int
        let lum: Int
    }

    struct Grade: Decodable {
        let shadows: RangeValues
        let midtones: RangeValues
        let highlights: RangeValues
        let global: RangeValues
        let balance: Int
        let blending: Int

        /// The Domain values the fixture lists.
        func values() throws -> ColorGradeValues {
            func range(_ values: RangeValues) throws -> GradeRangeValues {
                try GradeRangeValues(hue: values.hue, saturation: values.sat, luminance: values.lum)
            }
            return try ColorGradeValues(shadows: try range(shadows), midtones: try range(midtones), highlights: try range(highlights),
                                        global: try range(global), balance: balance, blending: blending)
        }
    }

    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: S10GoldenRecipe.Tone
    let presence: S10GoldenRecipe.Presence
    let mixer: S10GoldenRecipe.Mixer
    let grade: Grade
    /// Whether the recipe's colorGrade operation has a graph node (render identity).
    let gradeNode: Bool
    let kinds: [String]

    struct File: Decodable {
        let asset: String
        let recipes: [S12GoldenRecipe]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s12-golden.json")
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
                                             gray: mixer.gray),
            colorGrade: try grade.values()
        )
    }
}

/// S12 domain rules: the `colorGrade` v1 values and their recipe element, recipe identity versus
/// render identity (operator sheet 0.6) with Blending 50 as the default, the hue wrap, the
/// canonical order, the `setGrade` patch, its command kind and history labels, and the
/// structural SplitToning*/ColorGrade* field mapping.
@Suite("S12 domain: colorGrade values, recipe/render identity, patches, labels, the XMP field mapping")
struct S12DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    var pinned: DevelopRecipe {
        DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                      exposure: .zero, graphVersion: 3)
    }

    /// The operator sheet's fixture: shadows (220, 20, 0), highlights (40, 25, 0), balance +20, blending 50.
    static func sheetFixture() throws -> ColorGradeValues {
        try ColorGradeValues(shadows: try GradeRangeValues(hue: 220, saturation: 20), highlights: try GradeRangeValues(hue: 40, saturation: 25),
                             balance: 20)
    }

    // MARK: Values and fields

    @Test("Fields: fourteen in panel order, with their tokens, control ids, labels, ranges and defaults (Blending 50)")
    func fields() {
        #expect(GradeRange.allCases.map(\.rawValue) == ["shadows", "midtones", "highlights", "global"])
        #expect(GradeComponent.allCases.map(\.rawValue) == ["hue", "sat", "lum"])
        #expect(GradeField.allFields.count == 14 && Set(GradeField.allFields).count == 14)
        #expect(GradeField.allFields.map(\.token) == [
            "shadows.hue", "shadows.sat", "shadows.lum", "midtones.hue", "midtones.sat", "midtones.lum",
            "highlights.hue", "highlights.sat", "highlights.lum", "global.hue", "global.sat", "global.lum", "balance", "blending",
        ])
        for field in GradeField.allFields {
            #expect(GradeField(token: field.token) == field && field.controlID == "grade.\(field.token)", "\(field)")
            #expect((field.minimum...field.maximum).contains(field.defaultValue), "\(field)")
        }
        #expect(GradeField(token: "shadows.tint") == nil && GradeField(token: "") == nil && GradeField(token: "Balance") == nil)
        #expect(GradeField.range(.shadows, .hue).label == "Shadows Hue" && GradeField.range(.global, .luminance).label == "Global Luminance")
        #expect(GradeField.range(.midtones, .saturation).label == "Midtones Saturation")
        #expect(GradeField.balance.label == "Color Grading Balance" && GradeField.blending.label == "Color Grading Blending")
        #expect(GradeField.range(.highlights, .saturation).rowLabel == "Saturation" && GradeField.balance.rowLabel == "Balance")
        let hue = GradeField.range(.shadows, .hue), sat = GradeField.range(.shadows, .saturation), lum = GradeField.range(.shadows, .luminance)
        #expect(hue.minimum == 0 && hue.maximum == 359 && sat.minimum == 0 && sat.maximum == 100 && lum.minimum == -100 && lum.maximum == 100)
        #expect(GradeField.balance.minimum == -100 && GradeField.balance.maximum == 100)
        #expect(GradeField.blending.minimum == 0 && GradeField.blending.maximum == 100)
        #expect(GradeField.blending.defaultValue == 50 && ColorGradeValues.defaultBlending == 50, "U-4, ADR-053 item 2")
        #expect(GradeField.allFields.filter { $0 != .blending }.allSatisfy { $0.defaultValue == 0 })
        #expect(GradeField.allFields.filter(\.wraps).count == 4 && hue.wraps && !sat.wraps && !GradeField.balance.wraps)
    }

    @Test("A hue wraps around the circle; every other field is clamped")
    func normalization() {
        let hue = GradeField.range(.highlights, .hue)
        let cases: [(Int, Int)] = [(0, 0), (359, 359), (360, 0), (364, 4), (-1, 359), (-5, 355), (720, 0), (-361, 359), (725, 5)]
        for (value, expected) in cases {
            #expect(hue.normalized(value) == expected, "\(value)")
        }
        #expect(GradeField.range(.shadows, .saturation).normalized(140) == 100 && GradeField.range(.shadows, .saturation).normalized(-3) == 0)
        #expect(GradeField.range(.global, .luminance).normalized(-140) == -100 && GradeField.balance.normalized(900) == 100)
        #expect(GradeField.blending.normalized(-1) == 0 && GradeField.blending.normalized(101) == 100)
        // Through the values: never stored out of range.
        let values = ColorGradeValues.identity.with(hue, 364).with(.range(.shadows, .saturation), 140).with(.blending, -9)
        #expect(values.highlights.hue == 4 && values.shadows.saturation == 100 && values.blending == 0)
        #expect(ColorGradeValues.identity.with(hue, -1).highlights.hue == 359)
    }

    @Test("Grade values: ranges validated or invalidInput (never wrapped at decode); one field at a time")
    func values() throws {
        let defaults = try ColorGradeValues()
        let zeroRange = try GradeRangeValues()
        #expect(defaults == .identity && ColorGradeValues.identity.blending == 50 && ColorGradeValues.identity.balance == 0)
        #expect(zeroRange == .zero)
        for (hue, saturation, luminance) in [(360, 0, 0), (-1, 0, 0), (0, 101, 0), (0, -1, 0), (0, 0, 101), (0, 0, -101), (Int.max, 0, 0)] {
            #expect(caughtPhotoError { _ = try GradeRangeValues(hue: hue, saturation: saturation, luminance: luminance) }?.code == .invalidInput,
                    "\(hue) \(saturation) \(luminance)")
        }
        for (balance, blending) in [(101, 50), (-101, 50), (0, 101), (0, -1)] {
            #expect(caughtPhotoError { _ = try ColorGradeValues(balance: balance, blending: blending) }?.code == .invalidInput)
        }
        let fixture = try Self.sheetFixture()
        #expect(fixture[.range(.shadows, .hue)] == 220 && fixture[.range(.shadows, .saturation)] == 20 && fixture[.range(.highlights, .hue)] == 40)
        #expect(fixture[.range(.highlights, .saturation)] == 25 && fixture[.balance] == 20 && fixture[.blending] == 50)
        #expect(fixture[.midtones] == .zero && fixture[.global] == .zero)
        // Setting one field changes that field alone.
        for field in GradeField.allFields {
            let target = field.wraps ? 123 : (field == .blending ? 77 : 33)
            let changed = ColorGradeValues.identity.with(field, target)
            for other in GradeField.allFields {
                #expect(changed[other] == (other == field ? target : other.defaultValue), "\(field) → \(other)")
            }
        }
        #expect(ColorGradeValues.operationID == RecipeOperationKind.colorGrade.operationID && ColorGradeValues.algorithmVersion == 1)
        #expect(ColorGradeValues.keyboardStep == 5 && ColorGradeValues.fineStep == 1)
    }

    @Test("Recipe identity is not render identity (0.6): hues, Balance and Blending are stored without a node")
    func identities() throws {
        let identity = ColorGradeValues.identity
        #expect(identity.isRecipeIdentity && identity.isRenderIdentity)
        // Stored, not rendered.
        for field in GradeField.allFields.filter(\.wraps) + [.balance, .blending] {
            let stored = identity.with(field, field == .blending ? 100 : 35)
            #expect(!stored.isRecipeIdentity && stored.isRenderIdentity, "\(field)")
            #expect(pinned.with(colorGrade: stored).operationKinds == [.colorGrade], "\(field)")
        }
        // Rendered: any saturation or any luminance.
        for range in GradeRange.allCases {
            #expect(!identity.with(.range(range, .saturation), 1).isRenderIdentity, "\(range) saturation")
            #expect(!identity.with(.range(range, .luminance), -1).isRenderIdentity, "\(range) luminance")
        }
        // Blending 0 is not the default; Blending back at 50 with nothing else is the identity again.
        #expect(!identity.with(.blending, 0).isRecipeIdentity && identity.with(.blending, 0).with(.blending, 50).isRecipeIdentity)
        #expect(pinned.with(colorGrade: identity).operations.isEmpty && baseline.colorGrade == .identity)
        let fixture = try Self.sheetFixture()
        #expect(!fixture.isRenderIdentity && !fixture.isRecipeIdentity)
    }

    @Test("T-RECIPE-ID (domain half): a hue set at saturation 0 is in the bytes and survives; an imported Blending 100 is kept")
    func storedValuesSurvive() throws {
        var recipe = pinned
        for patch in [EditPatch.setGrade(.range(.shadows, .hue), 215), .setGrade(.blending, 100)] {
            recipe = patch.applied(to: recipe)
        }
        #expect(recipe.colorGrade.shadows.hue == 215 && recipe.colorGrade.blending == 100 && recipe.colorGrade.isRenderIdentity)
        let text = String(decoding: try recipe.encoded(), as: UTF8.self)
        #expect(text.contains(#""shadows":{"hue":215,"lum":0,"sat":0}"#) && text.contains(#""blending":100"#))
        // A saturation added later uses the stored hue; removing it keeps the hue.
        let tinted = EditPatch.setGrade(.range(.shadows, .saturation), 5).applied(to: recipe)
        #expect(tinted.colorGrade.shadows.hue == 215 && !tinted.colorGrade.isRenderIdentity)
        let back = EditPatch.setGrade(.range(.shadows, .saturation), 0).applied(to: tinted)
        #expect(back == recipe && back.colorGrade.shadows.hue == 215)
    }

    // MARK: Recipes

    @Test("U-REC3: the encoder writes exactly the golden S12 bytes; the fixture's values are the recipe's values")
    func goldenBytes() throws {
        let golden = try S12GoldenRecipe.load()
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
            #expect(recipe.colorGrade.isRenderIdentity == !fixture.gradeNode && !recipe.colorGrade.isRecipeIdentity, "\(fixture.name)")
        }
    }

    @Test("The colorGrade element: exact bytes, every key always present, canonical position between colorMixer and sharpen")
    func element() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text<T: Encodable>(_ value: T) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        // The sheet's encoding example (0.10).
        let example = try ColorGradeValues(shadows: try GradeRangeValues(hue: 215, saturation: 5),
                                           highlights: try GradeRangeValues(hue: 47, saturation: 5), balance: 15, blending: 100)
        let exampleText = try text(ColorGradeOperationElement(example))
        #expect(exampleText
            == #"{"id":"colorGrade","params":{"balance":15,"blending":100,"global":{"hue":0,"lum":0,"sat":0},"highlights":{"hue":47,"lum":0,"sat":5},"midtones":{"hue":0,"lum":0,"sat":0},"shadows":{"hue":215,"lum":0,"sat":5}},"version":1}"#)
        let blendingText = try text(ColorGradeOperationElement(ColorGradeValues.identity.with(.blending, 100)))
        #expect(blendingText.contains(#""balance":0,"blending":100,"global":{"hue":0,"lum":0,"sat":0}"#), "every key is written")
        let recipe = pinned.with(colorGrade: example).with(colorMixer: ColorMixerValues.identity.with(mode: .grayscale))
            .with(presence: try PresenceValues(saturation: -3)).with(exposure: .clamping(hundredths: 37))
            .with(basicTone: try BasicToneValues(contrast: 12))
        #expect(recipe.operationKinds == [.exposure, .basicTone, .presence, .colorMixer, .colorGrade], "whatever order the values were set in")
        #expect(RecipeOperationKind.colorMixer < .colorGrade && RecipeOperationKind.colorGrade < .sharpen)
        #expect(GraphRegistry.entry(for: .colorGrade).slot == .colorGrade && GraphRegistry.isAvailable(.colorGrade))
        #expect(GraphRegistry.entry(for: .colorGrade).firstGraphVersion == 3 && GraphRegistry.entry(for: .colorGrade).owner == "S12")
        // A graph-2 recipe carrying the operation is not allowed (the edit path upgrades first).
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 2)
            .with(colorGrade: example)
        #expect(older.disallowedOperationKinds == [.colorGrade] && older.upgradedToCurrentGraph().disallowedOperationKinds.isEmpty)
        #expect(older.upgradedToCurrentGraph().colorGrade == example)
        #expect(older.pinning(providerID: "apple.cirawfilter", decoderVersion: "9").colorGrade == example, "pinning keeps every operation")
        #expect(older.with(acceptedArtifacts: []).colorGrade == example && older.with(exposure: .clamping(hundredths: 5)).colorGrade == example)
        #expect(older.with(basicTone: .identity).colorGrade == example && older.with(presence: .identity).colorGrade == example
            && older.with(colorMixer: .identity).colorGrade == example, "every with(…) carries the grading through")
    }

    @Test("The values carrier holds the grading; with(values:) writes it and nothing else")
    func carrier() throws {
        let grade = try Self.sheetFixture()
        let values = DevelopValues(colorGrade: grade)
        #expect(!values.isIdentity && DevelopValues.identity.colorGrade == .identity)
        let recipe = pinned.with(values: values)
        #expect(recipe.values == values && recipe.exposure == .zero && recipe.basicTone == .identity && recipe.presence == .identity
            && recipe.colorMixer == .identity)
        #expect(recipe.providerConfig == pinned.providerConfig && recipe.graphVersion == 3)
        #expect(recipe.with(values: .identity) == pinned)
        // A stored-but-inert grading is not the identity carrier (it changes the recipe hash).
        #expect(!DevelopValues(colorGrade: ColorGradeValues.identity.with(.blending, 100)).isIdentity)
    }

    // MARK: Patches

    @Test("setGrade: applied values, history labels, the command kind, composition on different fields, normalization")
    func patches() throws {
        let cases: [(GradeField, Int, String)] = [
            (.range(.shadows, .hue), 220, "Shadows Hue"),
            (.range(.shadows, .saturation), 20, "Shadows Saturation"),
            (.range(.highlights, .hue), 40, "Highlights Hue"),
            (.range(.highlights, .saturation), 25, "Highlights Saturation"),
            (.balance, 20, "Color Grading Balance"),
            (.range(.midtones, .luminance), 4, "Midtones Luminance"),
            (.range(.global, .luminance), -10, "Global Luminance"),
            (.blending, 30, "Color Grading Blending"),
        ]
        var recipe = baseline
        for (field, value, label) in cases {
            let patch = EditPatch.setGrade(field, value)
            #expect(patch.historyLabel == label && patch.commandKind == "edit.grade", "\(field)")
            #expect(patch.autoToneAlgorithm == nil && !patch.setsUnavailableField(on: baseline))
            recipe = patch.applied(to: recipe)
        }
        #expect(EditCommandKind.grade == "edit.grade" && EditCommandKind.all.contains("edit.grade")
            && EditCommandKind.developEdits.contains("edit.grade"))
        // Field-level patches compose against whatever the head holds.
        let expected = try ColorGradeValues(
            shadows: try GradeRangeValues(hue: 220, saturation: 20), midtones: try GradeRangeValues(luminance: 4),
            highlights: try GradeRangeValues(hue: 40, saturation: 25), global: try GradeRangeValues(luminance: -10), balance: 20, blending: 30
        )
        #expect(recipe.colorGrade == expected && recipe.exposure == .zero && recipe.presence == .identity && recipe.colorMixer == .identity)
        // Values out of range are normalized by the patch, never stored out of range.
        #expect(EditPatch.setGrade(.range(.shadows, .hue), 364).applied(to: baseline).colorGrade.shadows.hue == 4)
        #expect(EditPatch.setGrade(.range(.shadows, .saturation), 900).applied(to: baseline).colorGrade.shadows.saturation == 100)
        #expect(EditPatch.setGrade(.balance, -900).applied(to: baseline).colorGrade.balance == -100)
        // Back to every default: the operation leaves the recipe.
        let stored = EditPatch.setGrade(.blending, 100).applied(to: pinned)
        #expect(stored.operationKinds == [.colorGrade] && EditPatch.setGrade(.blending, 50).applied(to: stored).operations.isEmpty)
    }

    @Test("Patch encoding inside a command intent (sorted keys): the field's token and the value")
    func patchEncodings() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text(_ patch: EditPatch) throws -> String { String(decoding: try encoder.encode(patch), as: UTF8.self) }
        let encoded1 = try text(.setGrade(.range(.shadows, .hue), 220))
        #expect(encoded1 == #"{"setGrade":{"field":"shadows.hue","value":220}}"#)
        let encoded2 = try text(.setGrade(.range(.global, .luminance), -10))
        #expect(encoded2 == #"{"setGrade":{"field":"global.lum","value":-10}}"#)
        let encoded3 = try text(.setGrade(.range(.highlights, .saturation), 25))
        #expect(encoded3 == #"{"setGrade":{"field":"highlights.sat","value":25}}"#)
        let encoded4 = try text(.setGrade(.balance, 20))
        #expect(encoded4 == #"{"setGrade":{"field":"balance","value":20}}"#)
        let encoded5 = try text(.setGrade(.blending, 100))
        #expect(encoded5 == #"{"setGrade":{"field":"blending","value":100}}"#)
        // Earlier patches keep their bytes.
        let encoded6 = try text(.setPresence(.vibrance, 11))
        #expect(encoded6 == #"{"setPresence":{"field":"vibrance","value":11}}"#)
        let encoded7 = try text(.setExposure(.clamping(hundredths: 37)))
        #expect(encoded7 == #"{"setExposure":{"hundredths":37}}"#)
    }

    @Test("The recovered-step label is derived from what the gesture changed: one grading field; else 'Edit'")
    func gestureLabels() throws {
        let base = pinned.with(colorGrade: try Self.sheetFixture()).with(presence: try PresenceValues(vibrance: 5))
        func label(_ patch: EditPatch) -> String { HistoryLabels.gestureLabel(from: base, to: patch.applied(to: base)) }
        #expect(label(.setGrade(.range(.shadows, .hue), 200)) == "Shadows Hue")
        #expect(label(.setGrade(.range(.global, .saturation), 3)) == "Global Saturation")
        #expect(label(.setGrade(.balance, -5)) == "Color Grading Balance" && label(.setGrade(.blending, 80)) == "Color Grading Blending")
        #expect(HistoryLabels.recovered(label(.setGrade(.range(.midtones, .luminance), 9))) == "Recovered Midtones Luminance (not saved before quit)")
        // A recovered gesture on a recipe that was pinned by the commit keeps its name.
        let unpinned = baseline.with(colorGrade: try Self.sheetFixture())
        let recovered = EditPatch.setGrade(.balance, 30).applied(to: unpinned).upgradedToCurrentGraph()
            .pinning(providerID: "apple.cirawfilter", decoderVersion: "9")
        #expect(HistoryLabels.gestureLabel(from: unpinned, to: recovered) == "Color Grading Balance")
        // Two grading fields, or a grading field with anything else: no single name.
        let two = base.with(colorGrade: base.colorGrade.with(.balance, 1).with(.blending, 1))
        #expect(HistoryLabels.gestureLabel(from: base, to: two) == "Edit")
        let withPresence = base.with(colorGrade: base.colorGrade.with(.balance, 1)).with(presence: try PresenceValues(vibrance: 30))
        #expect(HistoryLabels.gestureLabel(from: base, to: withPresence) == "Edit")
        let withExposure = base.with(colorGrade: base.colorGrade.with(.balance, 1)).with(exposure: .clamping(hundredths: 10))
        #expect(HistoryLabels.gestureLabel(from: base, to: withExposure) == "Edit")
        // The earlier labels are unchanged.
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(exposure: .clamping(hundredths: 77))) == "Exposure")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(presence: try PresenceValues(vibrance: 30))) == "Vibrance")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(colorMixer: base.colorMixer.with(.saturation, .orange, 25))) == "Orange Saturation")
        #expect(ColorGradeLabels.gestureLabel(from: base.colorGrade, to: base.colorGrade) == nil)
    }

    // MARK: XMP field mapping (structural; unverified against Lightroom)

    @Test("XMP-*: fourteen names, one per field (FT-117 … FT-130); SplitToning* is the storage of the shadow and highlight wheels")
    func xmpTable() {
        #expect(ColorGradeXMP.rows.count == 14 && ColorGradeXMP.names.count == 14)
        #expect(Set(ColorGradeXMP.rows.map(\.field)) == Set(GradeField.allFields), "a bijection between names and fields")
        #expect(ColorGradeXMP.rows.map(\.fieldTableID) == (117...130).map { "FT-\($0)" })
        let expected: [String: GradeField] = [
            "SplitToningShadowHue": .range(.shadows, .hue), "SplitToningShadowSaturation": .range(.shadows, .saturation),
            "SplitToningHighlightHue": .range(.highlights, .hue), "SplitToningHighlightSaturation": .range(.highlights, .saturation),
            "SplitToningBalance": .balance,
            "ColorGradeMidtoneHue": .range(.midtones, .hue), "ColorGradeMidtoneSat": .range(.midtones, .saturation),
            "ColorGradeMidtoneLum": .range(.midtones, .luminance),
            "ColorGradeShadowLum": .range(.shadows, .luminance), "ColorGradeHighlightLum": .range(.highlights, .luminance),
            "ColorGradeGlobalHue": .range(.global, .hue), "ColorGradeGlobalSat": .range(.global, .saturation),
            "ColorGradeGlobalLum": .range(.global, .luminance), "ColorGradeBlending": .blending,
        ]
        for (name, field) in expected {
            #expect(ColorGradeXMP.field(named: name) == field && ColorGradeXMP.name(of: field) == name, "\(name)")
        }
        // No ColorGradeShadowHue/Sat name exists at this process version (Q05 C-03): not owned, not guessed.
        for absent in ["ColorGradeShadowHue", "ColorGradeShadowSat", "ColorGradeHighlightHue", "ColorGradeHighlightSat", "Vibrance", ""] {
            #expect(ColorGradeXMP.field(named: absent) == nil, "\(absent)")
        }
    }

    @Test("XMP-*: a split-toning preset maps to shadows, highlights and balance and leaves Blending untouched (OQ-05)")
    func xmpApply() throws {
        // Synthetic values in the field set of a typical preset (never a user's preset).
        let preset = ["SplitToningShadowHue": 222, "SplitToningShadowSaturation": 4, "SplitToningHighlightHue": 44,
                      "SplitToningHighlightSaturation": 11, "SplitToningBalance": 25, "Vibrance": 18]
        // On a photo that was never graded: Blending stays at its default.
        let fresh = ColorGradeXMP.applying(preset, to: .identity)
        let expectedFresh = try ColorGradeValues(shadows: try GradeRangeValues(hue: 222, saturation: 4),
                                                 highlights: try GradeRangeValues(hue: 44, saturation: 11), balance: 25)
        #expect(fresh.values == expectedFresh && fresh.values.blending == 50 && fresh.rejected.isEmpty)
        #expect(fresh.applied == ["SplitToningShadowHue", "SplitToningShadowSaturation", "SplitToningHighlightHue",
                                  "SplitToningHighlightSaturation", "SplitToningBalance"], "table order; other operations' names are ignored")
        // On an imported photo with its own Blending and a midtone tint: both are kept.
        let imported = ColorGradeValues.identity.with(.blending, 100).with(.range(.midtones, .saturation), 7).with(.range(.midtones, .hue), 30)
        let onImported = ColorGradeXMP.applying(preset, to: imported)
        #expect(onImported.values.blending == 100 && onImported.values.midtones == imported.midtones)
        #expect(onImported.values.shadows.hue == 222 && onImported.values.balance == 25)
        // A catalog photo's full field set, including its Blending 100.
        let full = ColorGradeXMP.applying(["ColorGradeBlending": 100, "ColorGradeGlobalLum": -10, "ColorGradeMidtoneHue": 30,
                                           "ColorGradeMidtoneSat": 6, "ColorGradeMidtoneLum": 4, "ColorGradeShadowLum": -8,
                                           "ColorGradeHighlightLum": 12, "ColorGradeGlobalHue": 300, "ColorGradeGlobalSat": 3], to: .identity)
        let expectedGlobal = try GradeRangeValues(hue: 300, saturation: 3, luminance: -10)
        let expectedMidtones = try GradeRangeValues(hue: 30, saturation: 6, luminance: 4)
        #expect(full.values.blending == 100 && full.values.global == expectedGlobal)
        #expect(full.values.midtones == expectedMidtones && full.values.shadows.luminance == -8
            && full.values.highlights.luminance == 12 && full.applied.count == 9)
        // An empty preset changes nothing.
        #expect(ColorGradeXMP.applying([:], to: imported).values == imported && ColorGradeXMP.applying([:], to: imported).applied.isEmpty)
    }

    @Test("XMP-*: hue 360 is the same angle as 0; a value outside its range is rejected and reported, never clamped")
    func xmpRanges() {
        let turned = ColorGradeXMP.applying(["SplitToningShadowHue": 360, "ColorGradeGlobalHue": 359], to: .identity)
        #expect(turned.values.shadows.hue == 0 && turned.values.global.hue == 359 && turned.rejected.isEmpty && turned.applied.count == 2)
        let base = ColorGradeValues.identity.with(.balance, 7)
        let bad = ColorGradeXMP.applying(["SplitToningShadowHue": 361, "SplitToningShadowSaturation": 101, "SplitToningBalance": -101,
                                          "ColorGradeBlending": -1, "ColorGradeGlobalLum": 150, "SplitToningHighlightSaturation": 9], to: base)
        #expect(bad.values == base.with(.range(.highlights, .saturation), 9), "only the valid setting is applied; Balance keeps 7")
        #expect(bad.applied == ["SplitToningHighlightSaturation"])
        #expect(bad.rejected.map(\.name) == ["SplitToningShadowHue", "SplitToningShadowSaturation", "SplitToningBalance", "ColorGradeGlobalLum",
                                             "ColorGradeBlending"], "table order")
        #expect(bad.rejected.first == ColorGradeXMP.Rejection(name: "SplitToningShadowHue", value: 361, reason: "outside 0...359"))
        #expect(bad.rejected.last?.reason == "outside 0...100")
    }

    @Test("XMP-*: export writes all fourteen names in table order, and applying them to any photo gives the same values back")
    func xmpRoundTrip() throws {
        let values = try ColorGradeValues(
            shadows: try GradeRangeValues(hue: 220, saturation: 20, luminance: -8), midtones: try GradeRangeValues(hue: 30, saturation: 6, luminance: 4),
            highlights: try GradeRangeValues(hue: 40, saturation: 25, luminance: 12), global: try GradeRangeValues(hue: 300, saturation: 3, luminance: -10),
            balance: -30, blending: 30
        )
        let settings = ColorGradeXMP.settings(of: values)
        #expect(settings.map(\.name) == ColorGradeXMP.rows.map(\.name) && settings.count == 14)
        #expect(settings.first == ColorGradeXMP.Setting(name: "SplitToningShadowHue", value: 220))
        #expect(settings.contains(ColorGradeXMP.Setting(name: "SplitToningBalance", value: -30))
            && settings.contains(ColorGradeXMP.Setting(name: "ColorGradeBlending", value: 30)))
        let dictionary = Dictionary(uniqueKeysWithValues: settings.map { ($0.name, $0.value) })
        let other = ColorGradeValues.identity.with(.blending, 100).with(.range(.global, .saturation), 55)
        #expect(ColorGradeXMP.applying(dictionary, to: other).values == values, "every name is written, so nothing of the target photo remains")
        #expect(ColorGradeXMP.applying(dictionary, to: .identity).applied.count == 14)
        // The identity writes Blending 50 and zeros.
        #expect(ColorGradeXMP.settings(of: .identity).map(\.value) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 50])
    }

    @Test("XMP integers: an optional sign and one to three digits; anything else is nil")
    func xmpIntegers() {
        let cases: [(String, Int?)] = [("215", 215), ("+15", 15), ("-20", -20), ("0", 0), ("+0", 0), ("007", 7), ("", nil), ("+", nil),
                                       ("1.5", nil), ("1e2", nil), ("1234", nil), (" 5", nil), ("5 ", nil), ("--5", nil), ("五", nil)]
        for (text, expected) in cases {
            #expect(ColorGradeXMP.integer(text) == expected, "\"\(text)\"")
        }
    }
}
