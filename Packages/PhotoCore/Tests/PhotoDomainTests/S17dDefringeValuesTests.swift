import Foundation
import PhotoDomain
import Testing

/// Tests/Fixtures/recipes/s17d-golden.json, written by make_recipe_fixtures.py with json.dumps.
struct S17dDefringeGoldenRecipes: Decodable {
    struct Params: Decodable, Hashable {
        let purpleAmount: Int
        let purpleHueLo: Int
        let purpleHueHi: Int
        let greenAmount: Int
        let greenHueLo: Int
        let greenHueHi: Int

        var values: DefringeValues {
            get throws {
                try DefringeValues(purpleAmount: purpleAmount, purpleHueLo: purpleHueLo, purpleHueHi: purpleHueHi, greenAmount: greenAmount,
                                   greenHueLo: greenHueLo, greenHueHi: greenHueHi)
            }
        }
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let defringe: Params
        let operation: String
        let kinds: [String]
        let renders: Bool
    }

    let asset: String
    let defaults: Params
    let amountRange: [Int]
    let hueRange: [Int]
    let recipes: [Recipe]

    static func load() throws -> S17dDefringeGoldenRecipes {
        try JSONDecoder().decode(S17dDefringeGoldenRecipes.self, from: Data(contentsOf: S16GeometryFixtures.url("recipes/s17d-golden.json")))
    }
}

/// The independent oracle's fixture (Tests/IndependentVerifier/s17d_defringe_oracle.py fixtures): the
/// parts the Domain needs (the fringe eyedropper's mapping and the constants).
struct S17dOracleSampler: Decodable {
    struct Sample: Decodable {
        let hue: Double
        let chroma: Double
        let params: S17dDefringeGoldenRecipes.Params
        let outcome: String
        let color: String?
        let amount: Int?
        let hueLo: Int?
        let hueHi: Int?
    }

    struct Constants: Decodable {
        let hueBase: [String: Int]
        let defaults: S17dDefringeGoldenRecipes.Params
        let sampleHalfWidth: Int
        let sampleAmountWhenZero: Int
        let chromaStart: Double
    }

    let constants: Constants
    let sampler: [Sample]

    static func load() throws -> S17dOracleSampler {
        try JSONDecoder().decode(S17dOracleSampler.self, from: Data(contentsOf: S16GeometryFixtures.url("s17d/defringe-oracle.json")))
    }
}

/// S17d domain: OP-DEFRINGE-1 `defringe` v1 (a candidate until E-DF) — values and validation, the
/// encoder against the independent goldens, recipe identity against render identity (DF-1, the
/// recipe half), the `edit.lens` patches and their labels, the fringe eyedropper's mapping against
/// the independent oracle, the Option view's identity, the Copy/Sync row, and the Lightroom mapping
/// (`crs:Defringe*`).
@Suite("S17d domain: defringe values, encoder goldens, patches and labels, eyedropper, settings row, XMP")
struct S17dDefringeValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    static let pinned = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    // MARK: Values and encoding

    @Test("Fields: Lightroom's names, ranges and defaults; labels as the brief names them; six rows in display order")
    func fields() {
        #expect(DefringeField.allCases.map(\.rawValue) == ["purpleAmount", "purpleHueLo", "purpleHueHi", "greenAmount", "greenHueLo", "greenHueHi"])
        #expect(DefringeField.displayOrder == DefringeField.allCases)
        #expect(DefringeField.allCases.map(\.range) == [0...20, 0...100, 0...100, 0...20, 0...100, 0...100])
        #expect(DefringeField.allCases.map(\.defaultValue) == [0, 30, 70, 0, 40, 60])
        #expect(DefringeField.allCases.map(\.historyLabel) == ["Purple Amount", "Purple Hue", "Purple Hue", "Green Amount", "Green Hue", "Green Hue"])
        #expect(DefringeField.allCases.map(\.label) == ["Purple Amount", "Purple Hue Lo", "Purple Hue Hi", "Green Amount", "Green Hue Lo", "Green Hue Hi"])
        #expect(DefringeField.allCases.map(\.controlID) == ["defringe.purpleAmount", "defringe.purpleHueLo", "defringe.purpleHueHi",
                                                           "defringe.greenAmount", "defringe.greenHueLo", "defringe.greenHueHi"])
        #expect(Set(DefringeField.allCases.map(\.controlID)).count == 6)
        for field in DefringeField.allCases {
            #expect(field.recipeKey == field.rawValue)
            #expect(DefringeValues.identity[field] == field.defaultValue, "\(field)")
            switch field.part {
            case .amount: #expect(field.color.amountField == field)
            case .hueLo: #expect(field.color.hueLoField == field)
            case .hueHi: #expect(field.color.hueHiField == field)
            }
        }
        #expect(DefringeColor.purple.hueBase == 250 && DefringeColor.green.hueBase == 90)
        let purple = DefringeValues.identity.hueWindowDegrees(.purple), green = DefringeValues.identity.hueWindowDegrees(.green)
        #expect(purple.lo == 280 && purple.hi == 320 && green.lo == 130 && green.hi == 150,
                "the brief: Lightroom's defaults 30–70 and 40–60 give 280–320° and 130–150°")
        #expect(DefringeValues.operationID == "defringe" && DefringeValues.algorithmVersion == 1)
    }

    @Test("Validation: a value outside its range or an inverted window is invalidInput; equal endpoints are valid")
    func validation() throws {
        let defaults = try DefringeValues()
        #expect(defaults == .identity)
        let ends = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        #expect(ends.purpleHueHi == 100 && ends.greenAmount == 20)
        let equal = try DefringeValues(purpleHueLo: 50, purpleHueHi: 50)
        #expect(equal.purpleHueLo == 50 && equal.purpleHueHi == 50)
        func refused(_ make: () throws -> DefringeValues) -> Bool {
            do {
                _ = try make()
                return false
            } catch {
                return ((error as Any) as? PhotoError)?.code == .invalidInput
            }
        }
        let cases: [(String, () throws -> DefringeValues)] = [
            ("purple amount 21", { try DefringeValues(purpleAmount: 21) }), ("purple amount -1", { try DefringeValues(purpleAmount: -1) }),
            ("green amount 21", { try DefringeValues(greenAmount: 21) }), ("purple hue 101", { try DefringeValues(purpleHueHi: 101) }),
            ("green hue -1", { try DefringeValues(greenHueLo: -1) }), ("low above high (70)", { try DefringeValues(purpleHueLo: 71) }),
            ("high below low (40)", { try DefringeValues(greenHueHi: 39) }),
        ]
        for (name, make) in cases {
            let wasRefused = refused(make)
            #expect(wasRefused, "\(name)")
        }
    }

    @Test("with(field): clamped to the range; a hue endpoint stops at the colour's other endpoint; nothing else changes")
    func withField() {
        let base = DefringeValues.identity
        #expect(base.with(.purpleAmount, 99).purpleAmount == 20 && base.with(.purpleAmount, -5).purpleAmount == 0)
        #expect(base.with(.purpleHueLo, 90).purpleHueLo == 70, "stops at the high endpoint")
        #expect(base.with(.purpleHueHi, 10).purpleHueHi == 30, "stops at the low endpoint")
        #expect(base.with(.greenHueLo, -9).greenHueLo == 0 && base.with(.greenHueHi, 400).greenHueHi == 100)
        #expect(base.with(.greenHueLo, 60).greenHueLo == 60 && base.with(.greenHueHi, 40).greenHueHi == 40, "equal endpoints are reachable")
        for field in DefringeField.allCases {
            let changed = base.with(field, field.range.upperBound)
            for other in DefringeField.allCases where other != field { #expect(changed[other] == base[other], "\(field) changed \(other)") }
            #expect(changed.clamped(field, 7) == changed.with(field, 7)[field])
        }
        // Every reachable state is valid for the throwing initializer.
        var rng = G3Random(seed: 0x17D0_0001)
        var values = base
        for _ in 0..<2_000 {
            let field = DefringeField.allCases[Int(rng.next() % 6)]
            values = values.with(field, Int(rng.next() % 151) - 20)
            #expect(values.purpleHueLo <= values.purpleHueHi && values.greenHueLo <= values.greenHueHi)
            let rebuilt = try? DefringeValues(purpleAmount: values.purpleAmount, purpleHueLo: values.purpleHueLo, purpleHueHi: values.purpleHueHi,
                                              greenAmount: values.greenAmount, greenHueLo: values.greenHueLo, greenHueHi: values.greenHueHi)
            #expect(rebuilt == values)
        }
    }

    @Test("with(color, window): one colour's three numbers together, or nil; the other colour is untouched")
    func withWindow() throws {
        let base = try DefringeValues(purpleAmount: 3, greenAmount: 4)
        let moved = try #require(base.with(.purple, DefringeWindow(amount: 5, hueLo: 80, hueHi: 95)))
        #expect(moved[.purple] == DefringeWindow(amount: 5, hueLo: 80, hueHi: 95) && moved[.green] == base[.green])
        #expect(moved.hueWindowDegrees(.purple).lo == 330 && moved.hueWindowDegrees(.purple).hi == 345)
        // Setting the endpoints one at a time would have clamped the first against the old window.
        #expect(base.with(.purpleHueLo, 80).purpleHueLo == 70)
        #expect(base.with(.green, DefringeWindow(amount: 5, hueLo: 60, hueHi: 59)) == nil)
        #expect(base.with(.green, DefringeWindow(amount: 21, hueLo: 10, hueHi: 20)) == nil)
        #expect(base.with(.green, DefringeWindow(amount: 5, hueLo: -1, hueHi: 20)) == nil)
        #expect(base.with(.green, DefringeWindow(amount: 5, hueLo: 10, hueHi: 101)) == nil)
    }

    @Test("The app's encoder reproduces every S17d golden byte for byte; recipe identity is not render identity (DF-1, recipe half)")
    func goldenBytes() throws {
        let file = try S17dDefringeGoldenRecipes.load()
        #expect(file.asset == asset.description && file.recipes.count >= 9)
        let generatorDefaults = try file.defaults.values
        #expect(generatorDefaults == DefringeValues.identity, "the generator's defaults are the Domain's")
        #expect(file.amountRange == [0, 20] && file.hueRange == [0, 100])
        for fixture in file.recipes {
            let defringe = try fixture.defringe.values
            var recipe = DevelopRecipe(sourceAssetID: asset, providerConfig: Self.pinned, exposure: .zero, graphVersion: 3, defringe: defringe)
            if fixture.kinds.contains("crop") {
                recipe = recipe.with(exposure: try ExposureValue(hundredths: 37))
                    // The goldens record caAuto version 1 (before ADR-131); a recorded version 1 encodes as itself.
                    .with(caAuto: CAAutoValues(enabled: true, resolved: try CAAutoResolution(
                        status: .estimated, c1R: 0.00031, c3R: 0.00019, c1B: -0.00029, c3B: -0.00021, version: 1)))
                    // The goldens record perspective version 1 (before ADR-099.2a); a recorded version 1 encodes as itself.
                    .with(perspective: try PerspectiveValues(vertical: -24, version: 1))
                    .with(crop: try S17bLensGoldenRecipes.everythingCrop)
                    // The goldens record postCropVignette version 1 (before ADR-140); a recorded version 1 encodes as itself.
                    .with(postCropVignette: try VignetteValues(amount: -30, version: 1))
                    // The goldens record grain version 1 (before ADR-103); a recorded version 1 encodes as itself.
                    .with(grain: try GrainValues(amount: 25, seed: 1_653_368_407, version: 1))
            }
            let text = String(decoding: try recipe.encoded(), as: UTF8.self)
            #expect(text == fixture.bytes, "\(fixture.name)")
            #expect(text.contains(fixture.operation), "\(fixture.name): the defringe element")
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty, "\(fixture.name): defringe is available in this build")
            #expect(!defringe.isRecipeIdentity && defringe.isRenderIdentity == !fixture.renders, "\(fixture.name)")
            #expect(recipe.values.defringe == defringe && recipe.with(values: recipe.values) == recipe, "\(fixture.name)")
        }
        // Every field at its default is no operation.
        #expect(DefringeValues.identity.isRecipeIdentity && DefringeValues.identity.isRenderIdentity)
        let none = baseline.with(defringe: .identity).upgradedToCurrentGraph()
        #expect(!String(decoding: try none.encoded(), as: UTF8.self).contains("defringe"))
        // A moved window with both amounts 0 is stored and renders nothing.
        let windowOnly = DefringeValues.identity.with(.purpleHueLo, 42)
        #expect(!windowOnly.isRecipeIdentity && windowOnly.isRenderIdentity)
        #expect(GraphRegistry.entry(for: .defringe).isAvailable && GraphRegistry.entry(for: .defringe).owner == "S17d")
        #expect(GraphRegistry.entry(for: .defringe).slot == .defringe && GraphRegistry.entry(for: .defringe).alsoIn.isEmpty)
        #expect(RecipeOperationKind.crop < .defringe && RecipeOperationKind.defringe < .postCropVignette, "after the geometry contributors, before the effects")
        #expect(GraphSlot.geometry.rawValue + 1 == GraphSlot.defringe.rawValue, "the first stage after the geometry node (C17-1)")
    }

    // MARK: The Defringe patches (edit.lens)

    @Test("A Defringe row is one edit.lens step with the row's label; queued rows compose; the crop is never refitted")
    func rowPatch() throws {
        let start = baseline.upgradedToCurrentGraph()
        let amount = EditPatch.lens(.setDefringe(.purpleAmount, 7))
        #expect(amount.historyLabel == "Purple Amount" && amount.commandKind == EditCommandKind.lens)
        #expect(EditPatch.lens(.setDefringe(.greenHueHi, 80)).historyLabel == "Green Hue")
        let first = amount.applied(to: start)
        let seven = try DefringeValues(purpleAmount: 7)
        #expect(first.defringe == seven)
        // A second row queued behind it applies to the predicted head: both survive.
        let second = EditPatch.lens(.setDefringe(.greenHueLo, 20)).applied(to: first)
        let sevenAndGreen = try DefringeValues(purpleAmount: 7, greenHueLo: 20)
        #expect(second.defringe == sevenAndGreen)
        // A hue endpoint is clamped against the head it is applied to.
        #expect(EditPatch.lens(.setDefringe(.purpleHueLo, 95)).applied(to: second).defringe.purpleHueLo == 70)
        // Nothing else changes; a crop with Constrain on is not refitted.
        let cropped = start.with(crop: try CropValues(left: 100_000, top: 100_000, right: 900_000, bottom: 900_000, aspect: .free, constrain: true))
            .with(exposure: try ExposureValue(hundredths: 37))
        var expected = cropped.values
        expected.defringe = seven
        #expect(amount.applied(to: cropped).values == expected)
        // Back to the defaults removes the operation.
        #expect(EditPatch.lens(.setDefringe(.purpleAmount, 0)).applied(to: first).defringe.isRecipeIdentity)
        // Intent JSON (sorted keys).
        let json = String(decoding: try JSONEncoder.s17cSorted.encode(amount), as: UTF8.self)
        #expect(json == #"{"lens":{"edit":"setDefringe","field":"purpleAmount","value":7}}"#, "\(json)")
        // Recovered-step labels (named from the two recipes alone).
        #expect(HistoryLabels.gestureLabel(from: start, to: first) == "Purple Amount")
        #expect(HistoryLabels.gestureLabel(from: first, to: second) == "Green Hue")
        #expect(HistoryLabels.gestureLabel(from: start, to: second) == "Defringe", "two colours changed")
        let exposed = first.with(exposure: try ExposureValue(hundredths: 10))
        #expect(HistoryLabels.gestureLabel(from: start, to: exposed) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: start, to: first.with(lensManual: LensManualValues.identity.with(.distortion, 5))) == "Lens Corrections")
    }

    @Test("The eyedropper's step sets one colour's window and amount together, in one edit.lens step")
    func samplePatch() throws {
        let start = baseline.upgradedToCurrentGraph().with(defringe: try DefringeValues(greenAmount: 9))
        let window = DefringeWindow(amount: 5, hueLo: 42, hueHi: 62)
        let patch = EditPatch.lens(.sampleDefringe(.purple, window))
        #expect(patch.historyLabel == "Sample Purple Fringe" && patch.commandKind == EditCommandKind.lens)
        #expect(EditPatch.lens(.sampleDefringe(.green, window)).historyLabel == "Sample Green Fringe")
        let applied = patch.applied(to: start)
        #expect(applied.defringe[.purple] == window && applied.defringe[.green] == start.defringe[.green])
        let sampled = try DefringeValues(purpleAmount: 5, purpleHueLo: 42, purpleHueHi: 62, greenAmount: 9)
        #expect(applied.defringe == sampled)
        // A window that is not valid changes nothing (the app never builds one).
        #expect(EditPatch.lens(.sampleDefringe(.purple, DefringeWindow(amount: 5, hueLo: 62, hueHi: 42))).applied(to: start) == start)
        let json = String(decoding: try JSONEncoder.s17cSorted.encode(patch), as: UTF8.self)
        #expect(json == #"{"lens":{"amount":5,"color":"purple","edit":"sampleDefringe","hueHi":62,"hueLo":42}}"#, "\(json)")
        #expect(HistoryLabels.gestureLabel(from: start, to: applied) == "Sample Purple Fringe")
    }

    // MARK: The fringe eyedropper

    @Test("The eyedropper's mapping equals the independent oracle's on every case: hue ± 10, amount 5 if it was 0, refusals")
    func samplerAgainstOracle() throws {
        let oracle = try S17dOracleSampler.load()
        #expect(oracle.constants.hueBase == ["purple": DefringeColor.purple.hueBase, "green": DefringeColor.green.hueBase])
        let oracleDefaults = try oracle.constants.defaults.values
        #expect(oracleDefaults == DefringeValues.identity)
        #expect(oracle.constants.sampleHalfWidth == DefringeSampling.halfWidth && oracle.constants.sampleAmountWhenZero == DefringeSampling.amountWhenZero)
        #expect(oracle.constants.chromaStart == DefringeSampling.minimumChroma)
        #expect(oracle.sampler.count >= 14)
        var kinds = Set<String>()
        for sample in oracle.sampler {
            let values = try sample.params.values
            let outcome = DefringeSampling.outcome(hue: sample.hue, chroma: sample.chroma, in: values)
            kinds.insert(sample.outcome)
            switch outcome {
            case .window(let color, let window):
                #expect(sample.outcome == "window" && sample.color == color.rawValue, "hue \(sample.hue)")
                #expect(window == DefringeWindow(amount: sample.amount ?? -1, hueLo: sample.hueLo ?? -1, hueHi: sample.hueHi ?? -1), "hue \(sample.hue)")
                #expect(values.with(color, window) != nil, "a sampled window is always valid")
                #expect(DefringeSampling.message(outcome) == nil)
            case .neutral:
                #expect(sample.outcome == "neutral", "hue \(sample.hue) chroma \(sample.chroma)")
                #expect(DefringeSampling.message(outcome) != nil)
            case .notAFringeColor:
                #expect(sample.outcome == "notAFringeColor", "hue \(sample.hue)")
                #expect(DefringeSampling.message(outcome) != nil)
            }
        }
        #expect(kinds == ["window", "neutral", "notAFringeColor"])
        // Non-finite input never sets anything.
        #expect(DefringeSampling.outcome(hue: .nan, chroma: 0.2, in: .identity) == .neutral)
        #expect(DefringeSampling.outcome(hue: 300, chroma: .infinity, in: .identity) == .neutral)
    }

    // MARK: The Option view

    @Test("The Defringe view is presentation identity only: its kind, names and labels; never a recipe field")
    func diagnosticView() throws {
        let gesture = UUID()
        let purple = DefringeDiagnosticView(.purple).kind(controlID: "defringe.purpleAmount", gestureID: gesture)
        #expect(purple == .defringe(.purple, controlID: "defringe.purpleAmount", gestureID: gesture))
        #expect(purple.isActive && purple.defringeView == .purple && purple.sharpenView == nil && purple.isOperatorView && !purple.isShadow)
        #expect(purple.description == "defringePurple" && DiagnosticKind.defringe(.green, controlID: "x", gestureID: gesture).description == "defringeGreen")
        #expect(DiagnosticKind.none.defringeView == nil && !DiagnosticKind.none.isOperatorView)
        #expect(DiagnosticKind.highlightClipping(controlID: "exposure", gestureID: gesture).isOperatorView == false)
        #expect(DiagnosticKind.sharpening(.mask, controlID: "sharpen.masking", gestureID: gesture).isOperatorView)
        #expect(DefringeDiagnosticView.allCases.map(\.color) == DefringeColor.allCases)
        #expect(DefringeDiagnosticView.purple.label.contains("Purple") && DefringeDiagnosticView.green.label.contains("Green"))
        // The view is no part of a recipe: two recipes that differ only by what is shown do not exist.
        let recipe = baseline.upgradedToCurrentGraph().with(defringe: try DefringeValues(purpleAmount: 5))
        #expect(!String(decoding: try recipe.encoded(), as: UTF8.self).contains("diagnostic"))
    }

    // MARK: Copy / Paste / Sync

    /// ADR-096: the registry of a build that renders Defringe (R1): every Beta 1 entry. The row's own
    /// behaviour is checked on it whatever the switch says; ``SettingsRegistry/current`` leaves it out while
    /// Defringe is inert.
    static let renderingRegistry = SettingsRegistry(operations: OperationSettings.beta1)

    @Test("The Defringe row: one row in Lens Corrections after Chromatic Aberration; each colour pasted as a whole window")
    func settingsRow() throws {
        let registry = DefringeAvailability.isEnabled ? SettingsRegistry.current : Self.renderingRegistry
        #expect(registry.defects.isEmpty, "\(registry.defects)")
        let lens = registry.groups.first { $0.id == .lensCorrections }?.items.map(\.id) ?? []
        #expect(lens == [.lensProfileCorrections, .lensChromaticAberration, .lensDefringe, .lensManualDistortion, .lensVignetting])
        let row = try #require(registry.item(.lensDefringe))
        #expect(row.title == "Defringe" && row.fields.map(\.path.description) == ["defringe.purple", "defringe.green"])
        #expect(registry.claimedRecipeProperties.contains("defringe") && registry.defaultItemIDs.contains(.lensDefringe))
        #expect(Set(Mirror(reflecting: baseline).children.compactMap(\.label)).contains("defringe"))
        let source = baseline.upgradedToCurrentGraph().with(defringe: try DefringeValues(purpleAmount: 6, purpleHueLo: 80, purpleHueHi: 95, greenAmount: 2))
        let destination = baseline.upgradedToCurrentGraph().with(exposure: try ExposureValue(hundredths: 25))
            .with(defringe: try DefringeValues(purpleAmount: 1, purpleHueLo: 10, purpleHueHi: 20, greenAmount: 9, greenHueLo: 0, greenHueHi: 5))
        #expect(row.fields.map { $0.read(source) } == [.token("6/80/95"), .token("2/40/60")])
        var pasted = destination
        for field in row.fields { pasted = field.assign(source, pasted) }
        #expect(pasted.defringe == source.defringe, "a window entirely above the destination's is pasted whole, not clamped")
        #expect(pasted.exposure == destination.exposure, "nothing else of the destination changes")
        // Absolute assignment: a source at identity assigns identity.
        var reset = pasted
        for field in row.fields { reset = field.assign(baseline, reset) }
        #expect(reset.defringe.isRecipeIdentity)
    }

    @Test("ADR-096: while Defringe is inert there is no Defringe row; Paste, Sync, Reset and Reset to Defaults keep a photo's own values and never write the source's",
          .enabled(if: !DefringeAvailability.isEnabled))
    func inertSettingsRow() throws {
        let registry = SettingsRegistry.current
        #expect(registry.defects.isEmpty, "\(registry.defects)")
        #expect(registry.item(.lensDefringe) == nil && !registry.operationIDs.contains(DefringeValues.operationID))
        let lens = registry.groups.first { $0.id == .lensCorrections }
        #expect(lens?.items.map(\.id) == [.lensProfileCorrections, .lensChromaticAberration, .lensManualDistortion, .lensVignetting])
        #expect(lens?.unavailable.isEmpty == true, "not even a disabled row: Develop shows no Defringe rows either")
        #expect(!registry.claimedRecipeProperties.contains("defringe") && SettingsRegistry.inertRecipeProperties == ["defringe"])
        let source = baseline.upgradedToCurrentGraph().with(exposure: try ExposureValue(hundredths: -10))
            .with(defringe: try DefringeValues(purpleAmount: 6, purpleHueLo: 80, purpleHueHi: 95, greenAmount: 2))
        let mine = try DefringeValues(purpleAmount: 1, purpleHueLo: 10, purpleHueHi: 20, greenAmount: 9, greenHueLo: 0, greenHueHi: 5)
        let destination = baseline.upgradedToCurrentGraph().with(exposure: try ExposureValue(hundredths: 25)).with(defringe: mine)
        // Every row checked (Paste, Sync, Reset to the baseline, Reset to Defaults all merge this way).
        for from in [source, baseline.upgradedToCurrentGraph()] {
            switch SettingsMerge.merge(destination: destination, source: from, items: registry.allItemIDs) {
            case .merged(let result, _):
                #expect(result.defringe == mine, "the destination keeps its own Defringe values")
                #expect(result.exposure == from.exposure, "the other rows are copied")
            case let other:
                Issue.record("expected a merge: \(other)")
            }
        }
        // A photo without Defringe never gains the source's.
        let plain = baseline.upgradedToCurrentGraph().with(exposure: try ExposureValue(hundredths: 25))
        if case .merged(let result, _) = SettingsMerge.merge(destination: plain, source: source, items: registry.allItemIDs) {
            #expect(result.defringe.isRecipeIdentity && !result.operationKinds.contains(.defringe))
        } else {
            Issue.record("expected a merge")
        }
        // A clipboard or remembered checklist naming the row (written by a build that rendered Defringe) is reported, never applied.
        if case .merged(let result, let notes) = SettingsMerge.merge(destination: plain, source: source, items: [.exposure, .lensDefringe]) {
            #expect(result.defringe.isRecipeIdentity && notes.map(\.item) == [.lensDefringe])
        } else {
            Issue.record("expected a merge")
        }
    }

    // MARK: ADR-096: the one switch

    @Test("ADR-096: one switch decides whether Defringe renders; the operation stays available (carried) either way, at version 1")
    func theSwitch() throws {
        let entry = GraphRegistry.entry(for: .defringe)
        #expect(entry.isAvailable, "a recipe that carries defringe is supported (decoded, kept, re-encoded), never refused")
        #expect(entry.isRendered == DefringeAvailability.isEnabled && GraphRegistry.isRendered(.defringe) == DefringeAvailability.isEnabled)
        #expect(GraphRegistry.inertKinds == (DefringeAvailability.isEnabled ? [] : [.defringe]), "Defringe is the only inert operation")
        #expect(GraphRegistry.renderedKinds == GraphRegistry.availableKinds.filter { $0 != .defringe || DefringeAvailability.isEnabled })
        #expect(DefringeValues.algorithmVersion == 1 && DefringeValues.operationID == "defringe")
        #expect(!DefringeAvailability.isEnabled, "Beta 1: E-DF failed (rule C); R1 sets the switch after a new acceptance")
        #expect(DefringeAvailability.notAppliedNote == "Defringe not applied in this build (planned for R1)")
        #expect(DefringeAvailability.deferredReason == "Defringe deferred to R1")
        // A recipe that already holds defringe keeps it: the values carrier and the recipe carry it unchanged.
        let held = baseline.upgradedToCurrentGraph().with(defringe: try DefringeValues(purpleAmount: 5, greenHueLo: 20))
        #expect(held.operationKinds.contains(.defringe) && held.values.defringe == held.defringe && held.disallowedOperationKinds.isEmpty)
    }

    // MARK: Lightroom mapping (structural, unverified units)

    @Test("crs:Defringe* ↔ defringe: row ids and names, import (integers in range only), export, the preset delta's whole windows")
    func xmpMapping() throws {
        #expect(DefringeField.allCases.map(DefringeXMPMapping.rowID) == ["FT-186", "FT-187", "FT-188", "FT-189", "FT-190", "FT-191"])
        #expect(DefringeField.allCases.map(DefringeXMPMapping.crsName) == ["DefringePurpleAmount", "DefringePurpleHueLo", "DefringePurpleHueHi",
                                                                           "DefringeGreenAmount", "DefringeGreenHueLo", "DefringeGreenHueHi"])
        for field in DefringeField.allCases { #expect(DefringeXMPMapping.field(rowID: DefringeXMPMapping.rowID(field)) == field) }
        #expect(DefringeXMPMapping.field(rowID: "FT-177") == nil)
        // Import: integers inside the range are taken; everything else is ignored with a note.
        let imported = DefringeXMPMapping.importFields([.purpleAmount: 5, .purpleHueLo: 20, .purpleHueHi: 60, .greenAmount: 2.5, .greenHueLo: 101,
                                                        .greenHueHi: .infinity])
        #expect(imported.delta == DefringePresetDelta(purpleAmount: 5, purpleHueLo: 20, purpleHueHi: 60) && imported.notes.count == 3)
        #expect(imported.label == DefringeXMPMapping.unverifiedLabel)
        let inverted = DefringeXMPMapping.importFields([.greenAmount: 3, .greenHueLo: 80, .greenHueHi: 20])
        #expect(inverted.delta == DefringePresetDelta(greenAmount: 3) && inverted.notes.count == 1, "an inverted window sets no window")
        #expect(DefringeXMPMapping.importFields([:]).delta.isEmpty)
        // A finite number beyond Int's range is ignored with a note like any other out-of-range value (never a trap).
        let huge = DefringeXMPMapping.importFields([.purpleAmount: 1e300, .greenHueLo: -1e300])
        #expect(huge.delta.isEmpty && huge.notes.count == 2)
        // Export: the six numbers in field-table order, plain integers.
        let values = try DefringeValues(purpleAmount: 5, purpleHueLo: 20, purpleHueHi: 60, greenAmount: 0)
        #expect(DefringeXMPMapping.exportFields(values).map(\.field) == DefringeField.allCases.map(DefringeXMPMapping.crsName))
        #expect(DefringeXMPMapping.exportFields(values).map(\.value) == ["5", "20", "60", "0", "40", "60"])
        // Import → apply → export round trip.
        #expect(DefringeXMPMapping.exportFields(imported.delta.applied(to: .identity)).map(\.value) == ["5", "20", "60", "0", "40", "60"])
        let other = try DefringeValues(greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        #expect(DefringePresetDelta(values).applied(to: other) == values)
        // The delta: absent fields untouched; one endpoint is clamped to the destination's other one; both together are a whole window.
        let destination = try DefringeValues(purpleAmount: 9, purpleHueLo: 10, purpleHueHi: 20)
        #expect(DefringePresetDelta().applied(to: destination) == destination)
        #expect(DefringePresetDelta(purpleAmount: 0).applied(to: destination).purpleAmount == 0, "0 is an explicit value")
        #expect(DefringePresetDelta(purpleHueLo: 60).applied(to: destination)[.purple] == DefringeWindow(amount: 9, hueLo: 20, hueHi: 20))
        #expect(DefringePresetDelta(purpleHueLo: 60, purpleHueHi: 90).applied(to: destination)[.purple] == DefringeWindow(amount: 9, hueLo: 60, hueHi: 90))
        #expect(DefringePresetDelta(purpleHueLo: 90, purpleHueHi: 60).applied(to: destination) == destination, "an inverted pair sets no window")
        #expect(DefringePresetDelta(purpleAmount: 3).merging(DefringePresetDelta(purpleAmount: 4, greenHueHi: 77))
            == DefringePresetDelta(purpleAmount: 4, greenHueHi: 77))
        // Batch B1-J: in a develop preset the six numbers are INT-3 table fields; the delta applies the windows whole.
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.defringePath(.purpleAmount): .integer(5),
                                                 PresetFieldTable.defringePath(.greenHueHi): .integer(77)])
        let applied = delta.applied(to: baseline.upgradedToCurrentGraph().values)
        #expect(applied.defringe == (try DefringeValues(purpleAmount: 5, greenHueHi: 77)))
        #expect(PresetFieldTable.all.filter { $0.operation == DefringeValues.operationID }.map(\.path)
            == DefringeField.displayOrder.map(PresetFieldTable.defringePath))
        // ADR-096: rendered (and applied from presets) only when the switch is on; carried either way.
        #expect(DevelopCapabilitySet.current.renders(DefringeValues.operationID, version: DefringeValues.algorithmVersion) == DefringeAvailability.isEnabled)
        #expect(DevelopCapabilitySet.inert.renders(DefringeValues.operationID, version: DefringeValues.algorithmVersion) == !DefringeAvailability.isEnabled)
        #expect(DevelopCapabilitySet.renderedVersions[DefringeValues.operationID] == DefringeValues.algorithmVersion)
    }

    @Test("A 100 % frame's source region holds the halo of the operators after the geometry node (Defringe: 4 shown pixels), clipped to the frame")
    func frameSourceRegion() throws {
        #expect(ViewGeometry.outputOperatorHalo == 4, "Defringe: r = 3 source pixels at scale 1, plus 1 for the centered difference")
        let frame = PixelRect(x: 0, y: 0, width: 6960, height: 4640)
        #expect(ViewGeometry.regionWithOperatorHalo(PixelRect(x: 100, y: 200, width: 10, height: 20), frameWidth: 6960, frameHeight: 4640)
            == PixelRect(x: 96, y: 196, width: 18, height: 28))
        #expect(ViewGeometry.regionWithOperatorHalo(PixelRect(x: 0, y: 2, width: 10, height: 20), frameWidth: 6960, frameHeight: 4640)
            == PixelRect(x: 0, y: 0, width: 14, height: 26), "clipped at the frame's left and top")
        #expect(ViewGeometry.regionWithOperatorHalo(PixelRect(x: 6950, y: 4630, width: 10, height: 10), frameWidth: 6960, frameHeight: 4640)
            == PixelRect(x: 6946, y: 4626, width: 14, height: 14), "clipped at the frame's right and bottom")
        #expect(ViewGeometry.regionWithOperatorHalo(frame, frameWidth: 6960, frameHeight: 4640) == frame)
        #expect(ViewGeometry.regionWithOperatorHalo(PixelRect(x: 5, y: 5, width: 0, height: 9), frameWidth: 6960, frameHeight: 4640).isEmpty)
        #expect(ViewGeometry.regionWithOperatorHalo(PixelRect(x: 100, y: 200, width: 10, height: 20), frameWidth: 6960, frameHeight: 4640, halo: 0)
            == PixelRect(x: 100, y: 200, width: 10, height: 20))
        // Without a geometry node the frame's source region is the widened region itself.
        let identity = GeometryPlan(crop: .identity, sourceWidth: 6960, sourceHeight: 4640)
        let region = PixelRect(x: 1000, y: 800, width: 2048, height: 1536)
        #expect(identity.sourceRegion(forFrame: region) == PixelRect(x: 996, y: 796, width: 2056, height: 1544))
        #expect(identity.sourceRegion(forFrame: region, outputHalo: 0) == region)
        #expect(identity.sourceRegion(forFrame: frame) == frame && identity.sourceRegion(forFrame: PixelRect(x: 0, y: 0, width: 0, height: 0)).isEmpty)
        // A 100 % view's request (visible ± 512) on a surface materialized around the visible part's own
        // frame source region (± 512, clipped): the surface holds the request's frame source region, at
        // the image border as well.
        let whole = PixelRect(x: 0, y: 0, width: 6960, height: 4640)
        for visible in [PixelRect(x: 2000, y: 1500, width: 1600, height: 1000), PixelRect(x: 0, y: 0, width: 1600, height: 1000),
                        PixelRect(x: 5360, y: 3640, width: 1600, height: 1000)] {
            let surface = identity.sourceRegion(forFrame: visible).insetBy(-ViewGeometry.panMargin).intersection(whole)
            let request = visible.insetBy(-ViewGeometry.panMargin).intersection(whole)
            #expect(surface.contains(identity.sourceRegion(forFrame: request)), "\(visible)")
            // A surface of the request alone (no halo) is not enough: the frame's outermost pixels would read a mirrored border.
            #expect(!request.contains(identity.sourceRegion(forFrame: request)), "\(visible)")
        }
        // With a geometry node: the source of the widened region (never less than the region's own source).
        let crop = try CropValues(left: 100_000, top: 150_000, right: 800_000, bottom: 900_000, angleHundredths: 172, aspect: .free)
        let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
        let shown = PixelRect(x: 300, y: 200, width: 1024, height: 768)
        let widened = ViewGeometry.regionWithOperatorHalo(shown, frameWidth: plan.outputWidth, frameHeight: plan.outputHeight)
        #expect(widened == PixelRect(x: 296, y: 196, width: 1032, height: 776))
        #expect(plan.sourceRegion(forFrame: shown) == plan.sourceBounds(ofOutput: widened))
        #expect(plan.sourceRegion(forFrame: shown).contains(plan.sourceBounds(ofOutput: shown)) && plan.sourceRegion(forFrame: shown) != plan.sourceBounds(ofOutput: shown))
        #expect(plan.sourceRegion(forFrame: shown, outputHalo: 0) == plan.sourceBounds(ofOutput: shown))
    }
}
