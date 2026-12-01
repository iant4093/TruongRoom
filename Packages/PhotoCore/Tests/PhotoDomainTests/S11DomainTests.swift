import Foundation
@_spi(Testing) import PhotoDomain
import Testing

/// The S11 golden recipe fixtures (Tests/Fixtures/recipes/s11-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S11GoldenRecipe: Decodable {
    struct Curve: Decodable {
        let master: [[Int]]
        let red: [[Int]]
        let green: [[Int]]
        let blue: [[Int]]
        /// shadows, darks, lights, highlights.
        let parametric: [Int]
        let splits: [Int]
    }

    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: S10GoldenRecipe.Tone
    let presence: S10GoldenRecipe.Presence
    let mixer: S10GoldenRecipe.Mixer
    let curve: Curve
    /// Whether the recipe's toneCurve operation has a graph node (render identity).
    let curveNode: Bool
    let kinds: [String]

    struct File: Decodable {
        let asset: String
        let recipes: [S11GoldenRecipe]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s11-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    struct BadFixture: Error {}

    static func knots(_ pairs: [[Int]]) throws -> [CurveKnot] {
        try pairs.map { pair in
            guard pair.count == 2 else { throw BadFixture() }
            return CurveKnot(x: pair[0], y: pair[1])
        }
    }

    /// The tone curve the fixture lists.
    func toneCurve() throws -> ToneCurveValues {
        guard curve.parametric.count == 4 else { throw BadFixture() }
        return try ToneCurveValues(
            master: Self.knots(curve.master), red: Self.knots(curve.red), green: Self.knots(curve.green), blue: Self.knots(curve.blue),
            parametric: try ParametricCurveValues(shadows: curve.parametric[0], darks: curve.parametric[1], lights: curve.parametric[2],
                                                  highlights: curve.parametric[3], splits: curve.splits)
        )
    }

    /// The Domain values the fixture lists.
    func values() throws -> DevelopValues {
        guard let mode = MixerMode(rawValue: mixer.mode) else { throw BadFixture() }
        let tone = try BasicToneValues(contrast: self.tone.contrast, highlights: self.tone.highlights,
            shadows: self.tone.shadows, whites: self.tone.whites, blacks: self.tone.blacks, version: BasicToneValues.legacyVersion)
        return DevelopValues(
            exposure: try ExposureValue(hundredths: exposureHundredths), basicTone: tone,
            presence: try PresenceValues(saturation: presence.saturation, vibrance: presence.vibrance, version: PresenceValues.legacyVersion),
            colorMixer: try ColorMixerValues(mode: mode, hue: mixer.hue, saturation: mixer.saturation, luminance: mixer.luminance,
                                             gray: mixer.gray),
            toneCurve: try toneCurve()
        )
    }
}

/// S11 domain rules: the `toneCurve` v1 values (knot lists, parametric values and splits) and
/// their recipe element, recipe identity versus render identity (operator sheet 0.6), the
/// canonical order, the S11 patches, the command kind and the history labels.
@Suite("S11 domain: toneCurve values, recipe/render identity, patches, labels")
struct S11DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    var pinned: DevelopRecipe {
        DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                      exposure: .zero, graphVersion: 3)
    }

    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }
    static let k5 = knots([(0, 10), (40, 36), (128, 130), (200, 212), (255, 245)])
    static let k2 = knots([(0, 0), (64, 40), (192, 215), (255, 255)])
    static let redS = knots([(0, 0), (70, 58), (190, 204), (255, 255)])

    // MARK: Knot lists

    @Test("Knot lists: 2…64 knots, x from 0 to 255 strictly increasing, any y; a faulty list is refused, never repaired")
    func knotLists() throws {
        #expect(ToneCurveValues.identityKnots == Self.knots([(0, 0), (255, 255)]) && ToneCurveValues.isValid(ToneCurveValues.identityKnots))
        #expect(ToneCurveValues.isValid(Self.k5) && ToneCurveValues.isValid(Self.knots([(0, 255), (255, 0)])), "any y, also inverted")
        #expect(ToneCurveValues.isValid(Self.knots([(0, 0), (128, 255), (255, 0)])), "a non-monotone curve is a curve")
        let faults: [([CurveKnot], String)] = [
            ([], "has fewer than 2 knots"),
            (Self.knots([(0, 0)]), "has fewer than 2 knots"),
            (Self.knots([(1, 0), (255, 255)]), "does not start at x 0"),
            (Self.knots([(0, 0), (254, 255)]), "does not end at x 255"),
            (Self.knots([(0, 0), (128, 100), (128, 140), (255, 255)]), "has x values that are not strictly increasing"),
            (Self.knots([(0, 0), (160, 100), (128, 140), (255, 255)]), "has x values that are not strictly increasing"),
            ([CurveKnot(x: 0, y: 0)] + (1...64).map { CurveKnot(x: $0, y: $0) } + [CurveKnot(x: 255, y: 255)], "has more than 64 knots"),
        ]
        for (list, fault) in faults {
            #expect(ToneCurveValues.knotFault(list) == fault, "\(list.count) knots")
            #expect(caughtPhotoError { _ = try ToneCurveValues(master: list) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try ToneCurveValues(blue: list) }?.code == .invalidInput)
            #expect(ToneCurveValues.identity.with(.master, knots: list) == .identity, "an invalid list changes nothing")
            #expect(PointCurve(list) == nil)
        }
        let longest = [CurveKnot(x: 0, y: 0)] + (1...62).map { CurveKnot(x: 4 * $0, y: 4 * $0) } + [CurveKnot(x: 255, y: 255)]
        #expect(longest.count == 64 && ToneCurveValues.isValid(longest))
        // A knot's coordinates are always within 0…255.
        #expect(CurveKnot(x: -5, y: 300) == CurveKnot(x: 0, y: 255) && CurveKnot.maximum == 255)
        #expect(CurveKind.allCases.map(\.rawValue) == ["master", "red", "green", "blue"] && CurveKind.channels == [.red, .green, .blue])
        #expect(CurveKind.allCases.map(\.channelLabel) == ["RGB", "Red", "Green", "Blue"])
        #expect(ToneCurveValues.operationID == RecipeOperationKind.toneCurve.operationID && ToneCurveValues.legacyVersion == 1)
        // ADR-140 P5: new curves record version 2 (V5-PC) since the tone process ships.
        #expect(ToneCurveValues.algorithmVersion == 2)
        #expect(ToneCurveValues.maximumKnots == 64 && ToneCurveValues.minimumKnots == 2)
    }

    @Test("Parametric values: regions −100…100, three strictly increasing splits in 1…99; the editor keeps splits 5 apart")
    func parametricValues() throws {
        #expect(try ParametricCurveValues() == .identity && ParametricCurveValues.identity.splits == [25, 50, 75])
        #expect(ParametricCurveValues.identity.isRenderIdentity)
        for bad in [101, -101, 1000] {
            #expect(caughtPhotoError { _ = try ParametricCurveValues(shadows: bad) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try ParametricCurveValues(highlights: bad) }?.code == .invalidInput)
        }
        for bad in [[25, 75], [20, 40, 60, 80], [25, 50, 50], [75, 50, 25], [0, 50, 75], [25, 50, 100], []] {
            #expect(caughtPhotoError { _ = try ParametricCurveValues(splits: bad) }?.code == .invalidInput, "\(bad)")
            #expect(!ParametricCurveValues.areValidSplits(bad))
        }
        // The recipe accepts any strictly increasing splits, also closer than the editor's gap.
        let tight = try ParametricCurveValues(splits: [1, 2, 3])
        #expect(tight.splits == [1, 2, 3] && tight.isRenderIdentity)
        let values = try ParametricCurveValues(shadows: 30, darks: -20, lights: 10, highlights: 40)
        #expect(values[.shadows] == 30 && values[.darks] == -20 && values[.lights] == 10 && values[.highlights] == 40)
        #expect(values[.shadowSplit] == 25 && values[.midtoneSplit] == 50 && values[.highlightSplit] == 75 && !values.isRenderIdentity)
        #expect(values.with(.lights, 250)[.lights] == 100 && values.with(.darks, -250)[.darks] == -100, "clamped")
        // A split is kept at least 5 from its neighbors and within 1…99.
        let base = ParametricCurveValues.identity
        #expect(base.with(.midtoneSplit, 60).splits == [25, 60, 75])
        #expect(base.with(.midtoneSplit, 74).splits == [25, 70, 75] && base.with(.midtoneSplit, 10).splits == [25, 30, 75])
        #expect(base.with(.shadowSplit, -40).splits == [1, 50, 75] && base.with(.shadowSplit, 49).splits == [45, 50, 75])
        #expect(base.with(.highlightSplit, 200).splits == [25, 50, 99] && base.with(.highlightSplit, 51).splits == [25, 50, 55])
        #expect(base.editorRange(ofSplit: 0) == 1...45 && base.editorRange(ofSplit: 1) == 30...70 && base.editorRange(ofSplit: 2) == 55...99)
        // Imported splits closer than 5: only strictly between the neighbors; with no room the split stays where it is.
        let close = try ParametricCurveValues(splits: [10, 13, 16])
        #expect(close.editorRange(ofSplit: 1) == 11...15 && close.with(.midtoneSplit, 40).splits == [10, 15, 16])
        #expect(tight.editorRange(ofSplit: 1) == 2...2 && tight.with(.midtoneSplit, 40) == tight && tight.with(.shadowSplit, 40) == tight)
        #expect(tight.with(.highlightSplit, 40).splits == [1, 2, 40], "the last split has room above")
        #expect(tight.editorRange(ofSplit: 3) == nil, "there is no fourth split")
        // Fields.
        #expect(ParametricField.regions == [.highlights, .lights, .darks, .shadows], "panel order")
        #expect(ParametricField.splits == [.shadowSplit, .midtoneSplit, .highlightSplit] && ParametricField.splits.map(\.splitIndex) == [0, 1, 2])
        #expect(ParametricField.shadows.controlID == "curve.param.shadows" && ParametricField.highlights.controlID == "curve.param.highlights")
        #expect(ParametricField.midtoneSplit.controlID == "curve.split.midtone" && ParametricField.shadowSplit.controlID == "curve.split.shadow")
        #expect(ParametricField.splits.map(\.defaultValue) == [25, 50, 75] && ParametricField.regions.allSatisfy { $0.defaultValue == 0 && !$0.isSplit })
        #expect(ParametricField.darks.label == "Darks" && ParametricField.highlightSplit.label == "Highlight Split")
    }

    @Test("Recipe identity is not render identity (0.6): moved splits keep the operation and have no node")
    func identities() throws {
        let identity = ToneCurveValues.identity
        #expect(identity.isRecipeIdentity && identity.isRenderIdentity)
        #expect(try ToneCurveValues() == identity)
        let splitsOnly = identity.with(.midtoneSplit, 60)
        #expect(!splitsOnly.isRecipeIdentity && splitsOnly.isRenderIdentity)
        #expect(pinned.with(toneCurve: splitsOnly).operationKinds == [.toneCurve])
        for kind in CurveKind.allCases {
            let curve = identity.with(kind, knots: Self.k5)
            #expect(!curve.isRecipeIdentity && !curve.isRenderIdentity && !curve.isIdentity(kind), "\(kind)")
            #expect(CurveKind.allCases.filter { $0 != kind }.allSatisfy(curve.isIdentity))
            #expect(curve.with(kind, knots: ToneCurveValues.identityKnots) == identity)
        }
        for field in ParametricField.regions {
            #expect(!identity.with(field, 1).isRenderIdentity && !identity.with(field, 1).isRecipeIdentity, "\(field)")
        }
        #expect(pinned.with(toneCurve: identity).operations.isEmpty)
        // A curve that maps every input to itself through other knots is still stored and rendered: only the default list is the identity.
        let diagonal = identity.with(.master, knots: Self.knots([(0, 0), (128, 128), (255, 255)]))
        #expect(!diagonal.isRecipeIdentity && !diagonal.isRenderIdentity)
    }

    // MARK: Recipes

    @Test("U-REC3: the encoder writes exactly the golden S11 bytes; the fixture's values are the recipe's values")
    func goldenBytes() throws {
        let golden = try S11GoldenRecipe.load()
        #expect(golden.recipes.count >= 14)
        for fixture in golden.recipes {
            // The goldens record toneCurve version 1 (before ADR-140): the curve is made with the switch off (a recorded
            // version 1 encodes as itself); every other value as shipped (identity always carries the current version).
            var values = try fixture.values()
            if !values.toneCurve.isRecipeIdentity {
                values.toneCurve = try ToneProcessV3.$testOverride.withValue(false) { try fixture.values() }.toneCurve
            }
            let recipe = DevelopRecipe(
                sourceAssetID: try AssetID(string: golden.asset), providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .zero, graphVersion: fixture.graphVersion
            ).with(values: values)
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
            #expect(recipe.values == values && recipe.operationKinds.map(\.rawValue) == fixture.kinds, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty && GraphRegistry.isCanonical(recipe.operationKinds), "\(fixture.name)")
            #expect(recipe.toneCurve.isRenderIdentity == !fixture.curveNode, "\(fixture.name)")
        }
        #expect(golden.recipes.contains { $0.name == "curve-splits-only" && !$0.curveNode })
        #expect(golden.recipes.contains { $0.curve.master.count == 64 })
    }

    @Test("The S11 element: exact bytes (the sheet's example), every key always present, canonical position between presence and colorMixer")
    func element() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text<T: Encodable>(_ value: T) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        // The sheet's example is version 1 (ADR-140: a recorded version 1 encodes as itself).
        let curveText = try text(ToneCurveOperationElement(try ToneCurveValues(master: Self.k5, version: 1)))
        #expect(curveText
            == #"{"id":"toneCurve","params":{"blue":[[0,0],[255,255]],"green":[[0,0],[255,255]],"master":[[0,10],[40,36],[128,130],[200,212],[255,245]],"parametric":{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,75]},"red":[[0,0],[255,255]]},"version":1}"#)
        let parametricText = try text(ToneCurveOperationElement(ToneCurveValues.identity.with(.shadows, 30).with(.highlights, -50).with(.midtoneSplit, 60)))
        #expect(parametricText.contains(#""parametric":{"darks":0,"highlights":-50,"lights":0,"shadows":30,"splits":[25,60,75]}"#))
        #expect(ToneCurveOperationElement.pairs(Self.k2) == [[0, 0], [64, 40], [192, 215], [255, 255]])
        let recipe = pinned.with(colorMixer: ColorMixerValues.identity.with(mode: .grayscale)).with(toneCurve: ToneCurveValues.identity.with(.red, knots: Self.redS))
            .with(presence: try PresenceValues(saturation: -3)).with(exposure: .clamping(hundredths: 37)).with(basicTone: try BasicToneValues(contrast: 12))
        #expect(recipe.operationKinds == [.exposure, .basicTone, .presence, .toneCurve, .colorMixer], "whatever order the values were set in")
        #expect(GraphRegistry.isAvailable(.toneCurve) && GraphRegistry.entry(for: .toneCurve).slot == .toneCurve)
        // A graph-2 recipe carrying the tone curve is not allowed (the edit path upgrades first).
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 2)
            .with(toneCurve: ToneCurveValues.identity.with(.master, knots: Self.k5))
        #expect(older.disallowedOperationKinds == [.toneCurve] && older.upgradedToCurrentGraph().disallowedOperationKinds.isEmpty)
        #expect(older.upgradedToCurrentGraph().toneCurve.master == Self.k5)
        #expect(older.pinning(providerID: "apple.cirawfilter", decoderVersion: "9").toneCurve.master == Self.k5, "pinning keeps every operation")
        #expect(older.with(acceptedArtifacts: []).toneCurve.master == Self.k5 && older.with(exposure: .clamping(hundredths: 5)).toneCurve.master == Self.k5)
        #expect(older.with(basicTone: .identity).with(presence: .identity).with(colorMixer: .identity).toneCurve.master == Self.k5)
    }

    @Test("The values carrier holds the tone curve; with(values:) writes it and nothing else")
    func carrier() throws {
        let curve = ToneCurveValues.identity.with(.master, knots: Self.k5)
        let values = DevelopValues(toneCurve: curve)
        #expect(!values.isIdentity && DevelopValues.identity.toneCurve == .identity)
        let recipe = pinned.with(values: values)
        #expect(recipe.values == values && recipe.exposure == .zero && recipe.basicTone == .identity && recipe.presence == .identity)
        #expect(recipe.providerConfig == pinned.providerConfig && recipe.graphVersion == 3 && recipe.with(values: .identity) == pinned)
        // Moved splits alone are not the identity carrier (they change the recipe hash).
        #expect(!DevelopValues(toneCurve: ToneCurveValues.identity.with(.shadowSplit, 20)).isIdentity)
    }

    // MARK: Patches

    @Test("S11 patches: applied values, history labels, the command kind, composition on different curves and fields")
    func patches() throws {
        let cases: [(EditPatch, String)] = [
            (.setToneCurve(.master, Self.k5), "Tone Curve"),
            (.setToneCurve(.red, Self.redS), "Red Channel Curve"),
            (.setToneCurve(.green, Self.k2), "Green Channel Curve"),
            (.setToneCurve(.blue, Self.k2), "Blue Channel Curve"),
            (.setParametric(.highlights, -50), "Curve Highlights"),
            (.setParametric(.lights, 10), "Curve Lights"),
            (.setParametric(.darks, -20), "Curve Darks"),
            (.setParametric(.shadows, 30), "Curve Shadows"),
            (.setParametric(.shadowSplit, 20), "Curve Shadow Split"),
            (.setParametric(.midtoneSplit, 60), "Curve Midtone Split"),
            (.setParametric(.highlightSplit, 80), "Curve Highlight Split"),
            (.applyTargetedCurve(Self.knots([(0, 10), (40, 36), (97, 88), (128, 130), (200, 212), (255, 245)])), "Tone Curve (targeted)"),
        ]
        for (patch, label) in cases {
            #expect(patch.historyLabel == label && patch.commandKind == "edit.curve", "\(label)")
            #expect(patch.autoToneAlgorithm == nil && !patch.setsUnavailableField(on: baseline))
        }
        #expect(EditCommandKind.curve == "edit.curve" && EditCommandKind.all.contains("edit.curve") && EditCommandKind.developEdits.contains("edit.curve"))
        #expect(CurveEditLabels.targeted == "Tone Curve (targeted)")
        // Patches on different curves and fields compose against whatever the head holds.
        var recipe = baseline
        for (patch, _) in cases.prefix(11) { recipe = patch.applied(to: recipe) }
        #expect(recipe.toneCurve.master == Self.k5 && recipe.toneCurve.red == Self.redS && recipe.toneCurve.green == Self.k2 && recipe.toneCurve.blue == Self.k2)
        let expected = try ParametricCurveValues(shadows: 30, darks: -20, lights: 10, highlights: -50, splits: [20, 60, 80])
        #expect(recipe.toneCurve.parametric == expected)
        #expect(recipe.exposure == .zero && recipe.basicTone == .identity && recipe.presence == .identity && recipe.colorMixer == .identity)
        // A targeted drag replaces the master curve only.
        let targeted = cases[11].0.applied(to: recipe)
        #expect(targeted.toneCurve.master.count == 6 && targeted.toneCurve.red == Self.redS && targeted.toneCurve.parametric == expected)
        // Out-of-range values are clamped by the patch; a faulty knot list changes nothing.
        #expect(EditPatch.setParametric(.lights, 900).applied(to: baseline).toneCurve.parametric.lights == 100)
        #expect(EditPatch.setParametric(.midtoneSplit, 74).applied(to: baseline).toneCurve.parametric.splits == [25, 70, 75])
        #expect(EditPatch.setToneCurve(.master, Self.knots([(0, 0), (128, 1), (128, 2), (255, 255)])).applied(to: recipe) == recipe)
        #expect(EditPatch.applyTargetedCurve([]).applied(to: recipe) == recipe)
        // Back to the defaults: the operation leaves the recipe.
        let cleared = EditPatch.setToneCurve(.master, ToneCurveValues.identityKnots).applied(to: EditPatch.setToneCurve(.master, Self.k5).applied(to: pinned))
        #expect(cleared == pinned && cleared.operations.isEmpty)
    }

    @Test("Patch encodings inside a command intent (sorted keys): one object per patch, opaque names only")
    func patchEncodings() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text(_ patch: EditPatch) throws -> String { String(decoding: try encoder.encode(patch), as: UTF8.self) }
        let encoded1 = try text(.setToneCurve(.master, Self.knots([(0, 0), (128, 140), (255, 255)])))
        #expect(encoded1 == #"{"setToneCurve":{"kind":"master","knots":[[0,0],[128,140],[255,255]]}}"#)
        let encoded2 = try text(.setToneCurve(.red, ToneCurveValues.identityKnots))
        #expect(encoded2 == #"{"setToneCurve":{"kind":"red","knots":[[0,0],[255,255]]}}"#)
        let encoded3 = try text(.setParametric(.shadows, -20))
        #expect(encoded3 == #"{"setParametric":{"field":"shadows","value":-20}}"#)
        let encoded4 = try text(.setParametric(.midtoneSplit, 60))
        #expect(encoded4 == #"{"setParametric":{"field":"midtoneSplit","value":60}}"#)
        let encoded5 = try text(.applyTargetedCurve(Self.knots([(0, 0), (97, 88), (255, 255)])))
        #expect(encoded5 == #"{"applyTargetedCurve":{"knots":[[0,0],[97,88],[255,255]]}}"#)
        // Earlier patches keep their bytes.
        let encoded6 = try text(.setPresence(.vibrance, 11))
        #expect(encoded6 == #"{"setPresence":{"field":"vibrance","value":11}}"#)
        let encoded7 = try text(.setTone(.whites, -12))
        #expect(encoded7 == #"{"setTone":{"field":"whites","value":-12}}"#)
    }

    @Test("The recovered-step label is derived from what the gesture changed: one curve, one parametric field; else 'Edit'")
    func gestureLabels() throws {
        let base = pinned.with(toneCurve: ToneCurveValues.identity.with(.master, knots: Self.k2).with(.shadows, 10))
            .with(presence: try PresenceValues(vibrance: 5))
        func label(_ patch: EditPatch) -> String { HistoryLabels.gestureLabel(from: base, to: patch.applied(to: base)) }
        #expect(label(.setToneCurve(.master, Self.k5)) == "Tone Curve" && label(.setToneCurve(.red, Self.redS)) == "Red Channel Curve")
        #expect(label(.setToneCurve(.green, Self.redS)) == "Green Channel Curve" && label(.setToneCurve(.blue, Self.redS)) == "Blue Channel Curve")
        #expect(label(.setParametric(.shadows, 40)) == "Curve Shadows" && label(.setParametric(.highlights, -5)) == "Curve Highlights")
        #expect(label(.setParametric(.midtoneSplit, 60)) == "Curve Midtone Split")
        // A recovered targeted drag changed the master curve: it is named as a curve edit.
        #expect(label(.applyTargetedCurve(Self.k5)) == "Tone Curve")
        #expect(HistoryLabels.recovered(label(.setToneCurve(.master, Self.k5))) == "Recovered Tone Curve (not saved before quit)")
        // Several unrelated things changed: no single name.
        let twoCurves = base.with(toneCurve: base.toneCurve.with(.master, knots: Self.k5).with(.red, knots: Self.redS))
        #expect(HistoryLabels.gestureLabel(from: base, to: twoCurves) == "Edit")
        let curveAndField = base.with(toneCurve: base.toneCurve.with(.master, knots: Self.k5).with(.lights, 3))
        #expect(HistoryLabels.gestureLabel(from: base, to: curveAndField) == "Edit")
        let withPresence = base.with(toneCurve: base.toneCurve.with(.lights, 3)).with(presence: try PresenceValues(vibrance: 30))
        #expect(HistoryLabels.gestureLabel(from: base, to: withPresence) == "Edit")
        let withExposure = base.with(toneCurve: base.toneCurve.with(.lights, 3)).with(exposure: .clamping(hundredths: 10))
        #expect(HistoryLabels.gestureLabel(from: base, to: withExposure) == "Edit")
        // Earlier labels are unchanged.
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(presence: try PresenceValues(vibrance: 30))) == "Vibrance")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(exposure: .clamping(hundredths: 77))) == "Exposure")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(basicTone: base.basicTone.with(.whites, 30))) == "Whites")
        #expect(CurveEditLabels.gestureLabel(from: base, to: base) == nil)
    }
}
