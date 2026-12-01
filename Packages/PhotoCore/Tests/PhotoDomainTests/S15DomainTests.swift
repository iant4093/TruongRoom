import Foundation
@_spi(Testing) import PhotoDomain
import Testing

/// The S15 golden recipe fixtures (Tests/Fixtures/recipes/s15-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S15GoldenRecipe: Decodable {
    struct Vignette: Decodable {
        let amount: Int
        let midpoint: Int
        let roundness: Int
        let feather: Int
        let highlights: Int
        let style: String
    }

    struct Grain: Decodable {
        let amount: Int
        let size: Int
        let roughness: Int
        let seed: UInt32?
    }

    let name: String
    let bytes: String
    let graphVersion: UInt32
    let vignette: Vignette
    let grain: Grain
    /// Whether the operation is in the recipe (recipe identity) and has a graph node (render identity).
    let vignettePresent: Bool
    let grainPresent: Bool
    let vignetteNode: Bool
    let grainNode: Bool
    let kinds: [String]
    /// "ok", or "unsupported" for a vignette style this build cannot render.
    let codec: String

    struct File: Decodable {
        let asset: String
        let seed: UInt32
        let styles: [String]
        let recipes: [S15GoldenRecipe]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s15-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    struct UnknownStyle: Error {}

    /// The Domain values of the two S15 operations the fixture lists.
    func effects() throws -> (vignette: VignetteValues, grain: GrainValues) {
        guard let style = VignetteStyle(rawValue: vignette.style) else { throw UnknownStyle() }
        return (
            try VignetteValues(amount: vignette.amount, midpoint: vignette.midpoint, roundness: vignette.roundness, feather: vignette.feather,
                               highlights: vignette.highlights, style: style),
            // The golden recipes are S15's: grain version 1 (ADR-103 keeps their bytes).
            try GrainValues(amount: grain.amount, size: grain.size, roughness: grain.roughness, seed: grain.seed, version: GrainValues.legacyVersion)
        )
    }
}

/// S15 domain rules: the `postCropVignette` v1 and `grain` v1 values and their recipe elements,
/// recipe identity versus render identity (operator sheet 0.6), the grain seed and its
/// derivation, the canonical order, the S15 patches, command kinds and history labels.
@Suite("S15 domain: postCropVignette and grain values, the seed, recipe/render identity, patches, labels")
struct S15DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    let variant = try! VariantID(string: "5f0e4a2c-91d3-4b7a-8c66-2d1e0f9a8b7c")
    /// SHA-256(variant ‖ "grain"), first four bytes, big-endian: computed with Python's hashlib.
    let variantSeed: UInt32 = 2_930_046_837
    var pinned: DevelopRecipe {
        DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                      exposure: .zero, graphVersion: 3)
    }

    // MARK: Vignette

    @Test("Vignette values: Lightroom's ranges and defaults, or invalidInput; one field at a time; clamping per field")
    func vignetteValues() throws {
        #expect(try VignetteValues() == .identity)
        let identity = VignetteValues.identity
        #expect(identity.amount == 0 && identity.midpoint == 50 && identity.roundness == 0 && identity.feather == 50 && identity.highlights == 0)
        #expect(identity.style == .highlightPriority && identity.isRecipeIdentity && identity.isRenderIdentity && identity.isIdentity)
        let values = try VignetteValues(amount: -2, midpoint: 45, feather: 78)
        #expect(values[.amount] == -2 && values[.midpoint] == 45 && values[.roundness] == 0 && values[.feather] == 78 && values[.highlights] == 0)
        let bad: [(VignetteField, Int)] = [
            (.amount, -101), (.amount, 101), (.midpoint, -1), (.midpoint, 101), (.roundness, -101), (.roundness, 101), (.feather, -1),
            (.feather, 101), (.highlights, -1), (.highlights, 101),
        ]
        for (field, value) in bad {
            let error = caughtPhotoError {
                _ = try VignetteValues(
                    amount: field == .amount ? value : 0, midpoint: field == .midpoint ? value : 50, roundness: field == .roundness ? value : 0,
                    feather: field == .feather ? value : 50, highlights: field == .highlights ? value : 0
                )
            }
            #expect(error?.code == .invalidInput, "\(field) \(value)")
        }
        #expect(identity.with(.amount, -250).amount == -100 && identity.with(.midpoint, -5).midpoint == 0 && identity.with(.feather, 999).feather == 100)
        #expect(identity.with(.roundness, -250).roundness == -100 && identity.with(.highlights, -1).highlights == 0)
        #expect(values.with(.amount, 0).with(.midpoint, 50).with(.feather, 50) == .identity)
        #expect(VignetteField.displayOrder == [.amount, .midpoint, .roundness, .feather, .highlights])
        #expect(VignetteField.amount.controlID == "vignette.amount" && VignetteField.highlights.controlID == "vignette.highlights")
        #expect(VignetteField.allCases.map(\.defaultValue) == [0, 50, 0, 50, 0])
        #expect(VignetteField.allCases.map(\.minimum) == [-100, 0, -100, 0, 0] && VignetteField.allCases.allSatisfy { $0.maximum == 100 })
        #expect(VignetteField.amount.historyLabel == "Vignette Amount" && VignetteField.feather.label == "Feather")
        #expect(VignetteValues.operationID == RecipeOperationKind.postCropVignette.operationID && VignetteValues.legacyVersion == 1)
        // ADR-140 P5: new vignettes record version 2 (VG-1) since the tone process ships.
        #expect(VignetteValues.algorithmVersion == 2)
        #expect(VignetteValues.displayText(-30, .amount) == "\u{2212}30" && VignetteValues.displayText(12, .roundness) == "+12")
        #expect(VignetteValues.displayText(0, .amount) == "0" && VignetteValues.displayText(50, .midpoint) == "50")
        #expect(VignetteValues.parse("\u{2212}30") == -30 && VignetteValues.parse("+12") == 12 && VignetteValues.parse(" 50 ") == 50)
        #expect(VignetteValues.parse("1.5") == nil && VignetteValues.parse("") == nil && VignetteValues.parse("abc") == nil)
    }

    @Test("Vignette identities and style: stored at amount 0 without a node; Highlights only with a negative amount; other styles are unsupported")
    func vignetteIdentitiesAndStyle() throws {
        let stored = VignetteValues.identity.with(.midpoint, 30)
        #expect(!stored.isRecipeIdentity && stored.isRenderIdentity, "recipe identity is not render identity (0.6)")
        let rendered = stored.with(.amount, -30)
        #expect(!rendered.isRecipeIdentity && !rendered.isRenderIdentity && rendered.highlightsApplies)
        #expect(!VignetteValues.identity.highlightsApplies && !rendered.with(.amount, 30).highlightsApplies, "Highlights applies to darkening only")
        // Only Highlight Priority is rendered (ADR-053 item 4, U-10); the other two are declared, never supported.
        #expect(VignetteStyle.allCases.map(\.rawValue) == ["highlightPriority", "colorPriority", "paintOverlay"])
        #expect(VignetteStyle.highlightPriority.isSupported && VignetteStyle.unsupported == [.colorPriority, .paintOverlay])
        #expect(VignetteStyle.unsupported.allSatisfy { !$0.isSupported })
        for style in VignetteStyle.unsupported {
            let other = try VignetteValues(amount: -20, style: style)
            #expect(other.usesUnsupportedStyle && !other.isRecipeIdentity)
            #expect(other.with(.amount, -40).style == style, "an edit never changes the style")
            let atZero = try VignetteValues(style: style)
            #expect(atZero.usesUnsupportedStyle && !atZero.isRecipeIdentity && atZero.isRenderIdentity,
                    "another style is in the recipe even with every number at its default")
        }
        #expect(!rendered.usesUnsupportedStyle)
    }

    // MARK: Grain and its seed

    @Test("Grain seed: SHA-256(variant id ‖ \"grain\"), first four bytes big-endian, equal to hashlib's for fixed ids; no clock, no random source")
    func seedDerivation() throws {
        // (variant id, the seed Python's hashlib gives: s15_effects.py seed <id>).
        let vectors: [(String, UInt32)] = [
            ("00112233-4455-6677-8899-aabbccddeeff", 399_284_253),
            ("00000000-0000-0000-0000-000000000000", 2_662_398_394),
            ("ffffffff-ffff-ffff-ffff-ffffffffffff", 2_288_004_682),
            ("5f0e4a2c-91d3-4b7a-8c66-2d1e0f9a8b7c", 2_930_046_837),
            ("0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0", 3_035_503_343),
        ]
        for (text, expected) in vectors {
            let id = try VariantID(string: text)
            #expect(GrainSeed.variantDerived(for: id) == expected, "\(text)")
            #expect(GrainSeed.variantDerived(for: id) == GrainSeed.variantDerived(for: id), "the same on every call")
        }
        #expect(variantSeed == GrainSeed.variantDerived(for: variant))
        // S15's rule gave two variants different patterns; recipes that stored those seeds keep them.
        let seeds = Set((0..<64).map { _ in GrainSeed.variantDerived(for: VariantID()) })
        #expect(seeds.count == 64)
        // ADR-103 (Lightroom's rule): every new operation stores the one fixed seed, "TRG1".
        #expect(GrainSeed.lightroomLike == 0x5452_4731 && GrainSeed.lightroomLike == 1_414_678_321)
        #expect(Set((0..<16).map { _ in GrainSeed.newOperation(for: VariantID()) }) == [GrainSeed.lightroomLike])
    }

    @Test("Grain values: 0…100 or invalidInput; no values without a seed; the first change stores the seed; later changes keep it")
    func grainValues() throws {
        let identity = GrainValues.identity
        #expect(identity.amount == 0 && identity.size == 25 && identity.roughness == 50 && identity.seed == nil)
        #expect(identity.isRecipeIdentity && identity.isRenderIdentity && identity.isIdentity && !identity.shapeRowsApply)
        #expect(try GrainValues(seed: nil) == .identity)
        for bad in [-1, 101, 1000] {
            #expect(caughtPhotoError { _ = try GrainValues(amount: bad, seed: 7) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try GrainValues(size: bad, seed: 7) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try GrainValues(roughness: bad, seed: 7) }?.code == .invalidInput)
        }
        #expect(caughtPhotoError { _ = try GrainValues(amount: 10, seed: nil) }?.code == .invalidInput, "grain cannot exist without a seed")
        #expect(caughtPhotoError { _ = try GrainValues(size: 26, seed: nil) }?.code == .invalidInput)
        // The edit that creates the operation stores the offered seed.
        let first = identity.with(.amount, 25, seed: 111)
        #expect(first == (try GrainValues(amount: 25, seed: 111)) && !first.isRecipeIdentity && !first.isRenderIdentity && first.shapeRowsApply)
        // A stored seed is kept, whatever seed a later patch offers.
        let second = first.with(.size, 40, seed: 222)
        #expect(second.seed == 111 && second.size == 40 && second.amount == 25)
        #expect(first.with(.roughness, 500, seed: nil).roughness == 100, "clamped")
        // Every field back at its default: the operation stays, because it carries its seed; no node.
        let reset = second.with(.size, 25, seed: nil).with(.amount, 0, seed: nil)
        #expect(reset.seed == 111 && !reset.isRecipeIdentity && reset.isRenderIdentity && reset != .identity)
        // No seed stored and none offered, or a change that leaves every default: nothing is created.
        #expect(identity.with(.amount, 25, seed: nil) == .identity)
        #expect(identity.with(.amount, 0, seed: 111) == .identity && identity.with(.size, 25, seed: 111) == .identity)
        // Size alone (amount still 0) creates the operation: stored, not rendered.
        let sized = identity.with(.size, 60, seed: 111)
        #expect(sized.seed == 111 && !sized.isRecipeIdentity && sized.isRenderIdentity && !sized.shapeRowsApply)
        #expect(GrainField.displayOrder == [.amount, .size, .roughness] && GrainField.allCases.map(\.defaultValue) == [0, 25, 50])
        #expect(GrainField.size.controlID == "grain.size" && GrainField.roughness.historyLabel == "Grain Roughness")
        // ADR-144: 5 with ProcessBump2.
        #expect(GrainValues.operationID == RecipeOperationKind.grain.operationID && GrainValues.algorithmVersion == (ProcessBump2.shipped ? 5 : 4)
            && GrainValues.legacyVersion == 1)
        // ADR-103: the creating edit records version 4 (ADR-144: the current version); a version-1 operation keeps its version through edits.
        let current = GrainValues.algorithmVersion
        #expect(first.version == current && second.version == current && reset.version == current)
        let legacy = try GrainValues(amount: 25, seed: 111, version: 1)
        #expect(legacy.with(.size, 40, seed: 222).version == 1 && legacy.with(.size, 40, seed: 222).seed == 111)
        #expect(caughtPhotoError { _ = try GrainValues(amount: 25, seed: 111, version: 3) }?.code == .invalidInput)
    }

    // MARK: Encoding

    @Test("U-REC3 (encoder): the app writes exactly the golden bytes for every S15 recipe it may write; kinds in canonical order")
    func goldenBytes() throws {
        let golden = try S15GoldenRecipe.load()
        #expect(golden.recipes.count == 18 && golden.styles == VignetteStyle.allCases.map(\.rawValue))
        let s10 = try S10GoldenRecipe.load()
        for fixture in golden.recipes {
            // The goldens record postCropVignette version 1 (before ADR-140): a stored vignette is made with the switch off (a
            // recorded version 1 encodes as itself); identity always carries the current version.
            var effects = try fixture.effects()
            if !effects.vignette.isRecipeIdentity {
                effects.vignette = try ToneProcessV3.$testOverride.withValue(false) { try fixture.effects() }.vignette
            }
            #expect(!effects.vignette.isRecipeIdentity == fixture.vignettePresent && !effects.grain.isRecipeIdentity == fixture.grainPresent, "\(fixture.name)")
            #expect(!effects.vignette.isRenderIdentity == fixture.vignetteNode, "\(fixture.name)")
            #expect((!effects.grain.isRecipeIdentity && !effects.grain.isRenderIdentity) == fixture.grainNode, "\(fixture.name)")
            #expect(effects.vignette.usesUnsupportedStyle == (fixture.codec == "unsupported"), "\(fixture.name)")
            // The other operations of "all-six" and "p-like-synthetic" are S10's and S09's: built here from the same numbers.
            var recipe = pinned.with(postCropVignette: effects.vignette).with(grain: effects.grain)
            if fixture.name == "all-six" {
                let base = try #require(s10.recipes.first { $0.name == "all-four" })
                var values = try base.values()
                values.postCropVignette = effects.vignette
                values.grain = effects.grain
                recipe = recipe.with(values: values)
            } else if fixture.name == "p-like-synthetic" {
                // The goldens record basicTone and presence version 1 (ADR-144: written before process bump 2).
                recipe = recipe.with(basicTone: try BasicToneValues(contrast: 8, whites: -6, blacks: 4, version: BasicToneValues.legacyVersion))
                    .with(presence: try PresenceValues(saturation: -5, vibrance: 18, version: PresenceValues.legacyVersion))
            }
            #expect(recipe.operationKinds.map(\.operationID) == fixture.kinds, "\(fixture.name)")
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
        }
    }

    @Test("Elements: all keys always present, sorted; a grain element without a seed cannot be encoded")
    func elements() throws {
        func text(_ value: some Encodable) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        #expect(try text(VignetteOperationElement(try VignetteValues(amount: -2, midpoint: 45, feather: 78, version: 1)))
            == #"{"id":"postCropVignette","params":{"amount":-2,"feather":78,"highlights":0,"midpoint":45,"roundness":0,"style":"highlightPriority"},"version":1}"#)
        #expect(try text(GrainOperationElement(try GrainValues(amount: 10, size: 20, roughness: 38, seed: 1_653_368_407, version: 1)))
            == #"{"id":"grain","params":{"amount":10,"roughness":38,"seed":1653368407,"size":20},"version":1}"#)
        // ADR-103: new values are version 4 with the fixed seed; a version-1 value re-encodes as version 1.
        #expect(try text(GrainOperationElement(GrainValues.identity.with(.amount, 10, seed: GrainSeed.newOperation(for: variant))))
            == #"{"id":"grain","params":{"amount":10,"roughness":50,"seed":1414678321,"size":25},"version":\#(GrainValues.algorithmVersion)}"#)
        #expect(try text(GrainOperationElement(try GrainValues(amount: 1, seed: 4_294_967_295))).contains(#""seed":4294967295"#))
        #expect(throws: (any Error).self) { _ = try text(GrainOperationElement(.identity)) }
        // The recipe never emits an operation at recipe identity.
        #expect(pinned.operations.isEmpty && pinned.with(grain: .identity).with(postCropVignette: .identity).operations.isEmpty)
        let both = pinned.with(grain: GrainValues.identity.with(.amount, 25, seed: 9)).with(postCropVignette: VignetteValues.identity.with(.amount, -30))
        #expect(both.operationKinds == [.postCropVignette, .grain], "canonical order whatever order the fields were set in")
        #expect(both.disallowedOperationKinds.isEmpty)
        #expect(pinned.with(postCropVignette: VignetteValues.identity.with(.amount, -30)).graphVersion == 3)
    }

    @Test("The carrier: values round-trip through the recipe, and the two fields are part of recipe identity")
    func carrier() throws {
        var values = DevelopValues.identity
        values.postCropVignette = VignetteValues.identity.with(.amount, -30).with(.feather, 60)
        values.grain = GrainValues.identity.with(.amount, 25, seed: variantSeed)
        #expect(!values.isIdentity)
        let recipe = pinned.with(values: values)
        #expect(recipe.values == values && recipe.postCropVignette == values.postCropVignette && recipe.grain == values.grain)
        #expect(try recipe.encoded() != pinned.encoded())
        // A stored-but-inert operation still changes the recipe bytes (so the hash, so the frame identity).
        let inert = pinned.with(grain: values.grain.with(.amount, 0, seed: nil))
        #expect(try inert.encoded() != pinned.encoded() && inert.operationKinds == [.grain])
    }

    // MARK: Patches, kinds, labels

    @Test("Patches: one field per patch, composing against the head; the first grain patch stores the seed; kinds and labels")
    func patches() throws {
        let vignettePatch = EditPatch.setVignette(.amount, -30)
        let grainPatch = EditPatch.setGrain(.amount, 25, seed: variantSeed)
        #expect(vignettePatch.commandKind == "edit.vignette" && grainPatch.commandKind == "edit.grain")
        #expect(vignettePatch.historyLabel == "Vignette Amount" && grainPatch.historyLabel == "Grain Amount")
        #expect(EditPatch.setVignette(.highlights, 50).historyLabel == "Vignette Highlights" && EditPatch.setGrain(.size, 40, seed: nil).historyLabel == "Grain Size")
        #expect(EditCommandKind.all.isSuperset(of: ["edit.vignette", "edit.grain"]) && EditCommandKind.developEdits.isSuperset(of: ["edit.vignette", "edit.grain"]))
        #expect(vignettePatch.autoToneAlgorithm == nil && !vignettePatch.setsUnavailableField(on: pinned))

        // Field-level patches compose (PATCH): each takes the other fields from its base.
        let a = vignettePatch.applied(to: pinned)
        let b = EditPatch.setVignette(.feather, 60).applied(to: a)
        let c = EditPatch.setVignette(.highlights, 50).applied(to: b)
        #expect(c.postCropVignette == (try VignetteValues(amount: -30, feather: 60, highlights: 50)) && c.grain == .identity)
        #expect(c.exposure == pinned.exposure && c.basicTone == pinned.basicTone && c.presence == pinned.presence && c.colorMixer == pinned.colorMixer)
        // Grain: the first patch creates the operation with the offered seed; the next keeps it even if offered another.
        let d = grainPatch.applied(to: c)
        #expect(d.grain == (try GrainValues(amount: 25, seed: variantSeed)) && d.postCropVignette == c.postCropVignette)
        let e = EditPatch.setGrain(.size, 40, seed: 12345).applied(to: d)
        #expect(e.grain.seed == variantSeed && e.grain.size == 40)
        // A grain patch without a seed on a head without one changes nothing (nothing is invented).
        #expect(EditPatch.setGrain(.amount, 25, seed: nil).applied(to: c) == c)
        // Undo is a head move: the base recipe has no grain operation and so no seed; redo's recipe has the same seed.
        #expect(c.grain.seed == nil && d.grain.seed == variantSeed)
        // Out-of-range values are clamped by the values type.
        #expect(EditPatch.setVignette(.midpoint, 500).applied(to: pinned).postCropVignette.midpoint == 100)
        #expect(EditPatch.setGrain(.amount, 500, seed: 1).applied(to: pinned).grain.amount == 100)
    }

    @Test("Patch intents encode as {setVignette:{field,value}} and {setGrain:{field,seed,value}} (seed omitted when none was offered)")
    func patchEncoding() throws {
        func text(_ patch: EditPatch) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(patch), as: UTF8.self)
        }
        #expect(try text(.setVignette(.amount, -30)) == #"{"setVignette":{"field":"amount","value":-30}}"#)
        #expect(try text(.setVignette(.highlights, 50)) == #"{"setVignette":{"field":"highlights","value":50}}"#)
        #expect(try text(.setGrain(.amount, 25, seed: 1_653_368_407)) == #"{"setGrain":{"field":"amount","seed":1653368407,"value":25}}"#)
        #expect(try text(.setGrain(.roughness, 38, seed: nil)) == #"{"setGrain":{"field":"roughness","value":38}}"#)
    }

    @Test("Recovered-step labels: one vignette or grain field names the step; anything more is \"Edit\"")
    func gestureLabels() throws {
        let base = pinned.with(exposure: .clamping(hundredths: 20)).with(postCropVignette: VignetteValues.identity.with(.amount, -30))
        #expect(HistoryLabels.gestureLabel(from: base, to: EditPatch.setVignette(.feather, 60).applied(to: base)) == "Vignette Feather")
        #expect(HistoryLabels.gestureLabel(from: base, to: EditPatch.setVignette(.amount, 10).applied(to: base)) == "Vignette Amount")
        // The first grain gesture also stores the seed: still one field.
        let grained = EditPatch.setGrain(.amount, 25, seed: variantSeed).applied(to: base)
        #expect(HistoryLabels.gestureLabel(from: base, to: grained) == "Grain Amount")
        #expect(HistoryLabels.gestureLabel(from: grained, to: EditPatch.setGrain(.roughness, 10, seed: nil).applied(to: grained)) == "Grain Roughness")
        #expect(HistoryLabels.recovered("Grain Size") == "Recovered Grain Size (not saved before quit)")
        // Two fields, both operations, or another operation too: "Edit".
        let two = EditPatch.setVignette(.midpoint, 40).applied(to: EditPatch.setVignette(.feather, 60).applied(to: base))
        #expect(HistoryLabels.gestureLabel(from: base, to: two) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: base, to: EditPatch.setVignette(.feather, 60).applied(to: grained)) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: base, to: grained.with(exposure: .clamping(hundredths: 77))) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: base, to: grained.with(presence: try PresenceValues(vibrance: 11))) == "Edit")
        // Earlier labels are unchanged.
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(exposure: .clamping(hundredths: 77))) == "Exposure")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(presence: try PresenceValues(vibrance: 11))) == "Vibrance")
    }

    @Test("Registry: postCropVignette and grain are available, last in the canonical order, graph 3 only")
    func registry() throws {
        #expect(GraphRegistry.isAvailable(.postCropVignette) && GraphRegistry.isAvailable(.grain))
        #expect(GraphRegistry.entry(for: .postCropVignette).slot == .postCropVignette && GraphRegistry.entry(for: .grain).slot == .grain)
        #expect(GraphRegistry.entry(for: .grain).firstGraphVersion == 3 && GraphRegistry.entry(for: .postCropVignette).owner == "S15")
        #expect(RecipeOperationKind.allCases.suffix(2) == [.postCropVignette, .grain])
        #expect(GraphSlot.allCases.suffix(2) == [.postCropVignette, .grain] && GraphSlot.geometry < GraphSlot.postCropVignette)
        // A graph-2 recipe that got one of them is a recipe the app never builds: it is reported as disallowed.
        let old = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 2)
            .with(postCropVignette: VignetteValues.identity.with(.amount, -30))
        #expect(old.disallowedOperationKinds == [.postCropVignette] && old.upgradedToCurrentGraph().disallowedOperationKinds.isEmpty)
    }
}
