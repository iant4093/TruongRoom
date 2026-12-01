import Foundation
import PhotoDomain
import Testing

/// The G3 fixtures (Tests/Fixtures/recipes/g3-golden.json, written by make_recipe_fixtures.py
/// independently of the Swift tables): the canonical kind list and the recipes this build
/// writes at graph 3.
struct G3DomainGolden: Decodable {
    struct Kind: Decodable {
        let id: String
        let since: UInt32
        let available: Bool
    }

    let asset: String
    let kinds: [Kind]
    let recipes: [S09GoldenRecipe]

    static func load(filePath: String = #filePath) throws -> G3DomainGolden {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/g3-golden.json")
        return try JSONDecoder().decode(G3DomainGolden.self, from: Data(contentsOf: url))
    }
}

/// A small deterministic generator for the property tests (SplitMix64).
struct G3Random: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// G3: graph v3 declares every slot once. The registry is the one table (operation kind → slot
/// → canonical order → available in this build); these tests pin it against literals written
/// from the accepted sheets (S10–S15 operator sheets 0.7 and 0.10, C16-1, C17-1) and against
/// the independently written fixture list.
@Suite("G3 domain: graph v3 registry, canonical order, graph versions")
struct G3GraphRegistryTests {
    /// The canonical recipe array order, by hand.
    static let canonical = [
        "whiteBalance", "noiseReduction", "lensProfile", "lensManual", "cameraLook", "exposure", "dehaze", "detailBand",
        "basicTone", "presence", "toneCurve", "colorMixer", "colorGrade", "sharpen", "caAuto", "perspective", "crop",
        "defringe", "postCropVignette", "grain",
    ]
    /// The slots in execution order, by hand. ADR-140: `sceneStage` right after `exposure`.
    static let slots = [
        "providerDecode", "lensVignette", "cameraLook", "exposure", "sceneStage", "dehaze", "detailBand", "basicTone", "presence",
        "toneCurve", "colorMixer", "colorGrade", "sharpen", "geometry", "defringe", "postCropVignette", "grain",
    ]
    /// kind → (slot of the first node, later slots, first graph version, owner), by hand.
    static let rows: [String: (slot: String, alsoIn: [String], since: UInt32, owner: String)] = [
        "whiteBalance": ("providerDecode", [], 2, "S08"),
        "noiseReduction": ("providerDecode", [], 3, "S13"),
        "lensProfile": ("lensVignette", ["geometry"], 3, "S17b"),
        "lensManual": ("lensVignette", ["geometry"], 3, "S17b"),
        "cameraLook": ("cameraLook", [], 3, "S18"),
        "exposure": ("exposure", [], 1, "S04"),
        "dehaze": ("dehaze", [], 3, "S14"),
        "detailBand": ("detailBand", [], 3, "S14"),
        "basicTone": ("basicTone", [], 2, "S09"),
        "presence": ("presence", [], 3, "S10"),
        "toneCurve": ("toneCurve", [], 3, "S11"),
        "colorMixer": ("colorMixer", [], 3, "S10"),
        "colorGrade": ("colorGrade", [], 3, "S12"),
        "sharpen": ("sharpen", [], 3, "S13"),
        "caAuto": ("geometry", [], 3, "S17c"),
        "perspective": ("geometry", [], 3, "S16b"),
        "crop": ("geometry", [], 3, "S16"),
        "defringe": ("defringe", [], 3, "S17d"),
        "postCropVignette": ("postCropVignette", ["sceneStage"], 3, "S15"),
        "grain": ("grain", [], 3, "S15"),
    ]
    /// The operations this build renders. A slice that fills a slot adds its kind here.
    /// In canonical order (`availableKinds` is the registry filtered). S17b: lensProfile and lensManual. S17c: caAuto. S18a: cameraLook. S17d: defringe.
    static let available = ["whiteBalance", "noiseReduction", "lensProfile", "lensManual", "cameraLook", "exposure", "dehaze", "detailBand", "basicTone", "presence",
                            "toneCurve", "colorMixer", "colorGrade", "sharpen", "caAuto", "perspective", "crop", "defringe",
                            "postCropVignette", "grain"]

    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    // MARK: The table

    @Test("The registry declares exactly the twenty kinds, in the canonical order, one row each")
    func canonicalOrder() throws {
        #expect(RecipeOperationKind.allCases.map(\.rawValue) == Self.canonical)
        #expect(GraphRegistry.entries.map(\.kind.rawValue) == Self.canonical)
        #expect(GraphRegistry.entries.map(\.canonicalOrder) == Array(0..<20))
        for (index, kind) in RecipeOperationKind.allCases.enumerated() {
            #expect(kind.canonicalOrder == index && kind.operationID == Self.canonical[index], "\(kind)")
            #expect(GraphRegistry.entry(for: kind).kind == kind)
            #expect(GraphRegistry.entry(operationID: kind.rawValue)?.kind == kind)
        }
        #expect(GraphRegistry.entry(operationID: "contrast") == nil && GraphRegistry.entry(operationID: "") == nil)
        #expect(RecipeOperationKind.exposure < .basicTone && RecipeOperationKind.whiteBalance < .noiseReduction)
        #expect(RecipeOperationKind.allCases.sorted() == RecipeOperationKind.allCases)
        // The independently written list of the fixture generator agrees row by row.
        let golden = try G3DomainGolden.load()
        #expect(golden.kinds.map(\.id) == Self.canonical)
        for (entry, kind) in zip(GraphRegistry.entries, golden.kinds) {
            #expect(entry.firstGraphVersion == kind.since && entry.isAvailable == kind.available, "\(kind.id)")
        }
        #expect(WhiteBalanceSetting.operationID == RecipeOperationKind.whiteBalance.operationID)
        #expect(NoiseReductionValues.operationID == RecipeOperationKind.noiseReduction.operationID)
        #expect(SharpenValues.operationID == RecipeOperationKind.sharpen.operationID)
        #expect(ExposureValue.operationID == RecipeOperationKind.exposure.operationID)
        #expect(BasicToneValues.operationID == RecipeOperationKind.basicTone.operationID)
    }

    @Test("Slots: seventeen, in execution order; each kind sits at its first node; the canonical order never runs backwards through the slots")
    func slotOrder() {
        #expect(GraphSlot.allCases.map(\.name) == Self.slots)
        #expect(GraphSlot.allCases.map(\.rawValue) == Array(0..<17))
        for entry in GraphRegistry.entries {
            let expected = Self.rows[entry.kind.rawValue]
            #expect(entry.slot.name == expected?.slot && entry.alsoIn.map(\.name) == expected?.alsoIn, "\(entry.kind)")
            #expect(entry.firstGraphVersion == expected?.since && entry.owner == expected?.owner, "\(entry.kind)")
            // ADR-140's one exception (the fixed canonical-order convention): postCropVignette version 2 runs in the
            // earlier scene stage, while the kind keeps its canonical position.
            #expect(entry.alsoIn.allSatisfy { $0 > entry.slot || (entry.kind == .postCropVignette && $0 == .sceneStage) },
                    "\(entry.kind): a later node is in a later slot")
        }
        // Canonical order = the position of the first node (C16-1): slots are non-decreasing.
        for (earlier, later) in zip(GraphRegistry.entries, GraphRegistry.entries.dropFirst()) {
            #expect(earlier.slot <= later.slot, "\(earlier.kind) → \(later.kind)")
        }
        // Every slot has an operation, and the shared slots have their fixed sub-order.
        for slot in GraphSlot.allCases {
            #expect(!GraphRegistry.kinds(in: slot).isEmpty, "\(slot)")
        }
        #expect(GraphRegistry.kinds(in: .providerDecode) == [.whiteBalance, .noiseReduction])
        #expect(GraphRegistry.kinds(in: .lensVignette) == [.lensProfile, .lensManual])
        #expect(GraphRegistry.kinds(in: .geometry) == [.lensProfile, .lensManual, .caAuto, .perspective, .crop])
        #expect(GraphRegistry.entries.filter { $0.slot == .geometry }.map(\.kind) == [.caAuto, .perspective, .crop])
        #expect(GraphRegistry.kinds(in: .sceneStage) == [.postCropVignette] && !GraphRegistry.entries.contains { $0.slot == .sceneStage })
        // The order the sheets fix around tone: exposure → (ADR-140) sceneStage → dehaze → detailBand → basicTone → presence
        // → toneCurve → colorMixer → colorGrade → sharpen → geometry → defringe → vignette → grain.
        let tail: [GraphSlot] = [.exposure, .sceneStage, .dehaze, .detailBand, .basicTone, .presence, .toneCurve, .colorMixer, .colorGrade,
                                 .sharpen, .geometry, .defringe, .postCropVignette, .grain]
        #expect(tail == tail.sorted() && Array(GraphSlot.allCases.suffix(14)) == tail)
    }

    @Test("Graph versions: 1 has exposure; 2 adds whiteBalance and basicTone; 3 declares all twenty; 3 is written")
    func graphVersions() {
        #expect(GraphRegistry.currentGraphVersion == 3 && GraphRegistry.readableGraphVersions == [1, 2, 3])
        #expect(DevelopRecipe.currentGraphVersion == 3 && DevelopRecipe.readableGraphVersions == [1, 2, 3])
        #expect(BaselineRecipe.graphVersion == 1, "import baselines stay graph 1")
        #expect(GraphRegistry.kinds(inGraph: 1) == [.exposure])
        #expect(GraphRegistry.kinds(inGraph: 2) == [.whiteBalance, .exposure, .basicTone])
        #expect(GraphRegistry.kinds(inGraph: 3) == RecipeOperationKind.allCases)
        #expect(GraphRegistry.kinds(inGraph: 0).isEmpty)
    }

    @Test("Availability: this build renders whiteBalance (S08), noiseReduction and sharpen (S13), detailBand (S14), exposure, basicTone and (S10) presence and colorMixer (S11) toneCurve and (S12) colorGrade and (S15) postCropVignette and grain; every other declared kind is switched off")
    func availability() {
        #expect(GraphRegistry.availableKinds.map(\.rawValue) == Self.available)
        for kind in RecipeOperationKind.allCases {
            #expect(GraphRegistry.isAvailable(kind) == Self.available.contains(kind.rawValue), "\(kind)")
        }
        #expect(GraphRegistry.entries.filter { !$0.isAvailable }.count == 20 - Self.available.count)
        #expect(GraphRegistry.isAvailable(.dehaze) && GraphRegistry.isRendered(.dehaze), "ADR-130: Dehaze ships approximate")
    }

    // MARK: Canonical order (properties)

    @Test("canonicallyOrdered: 2,000 random lists come out sorted, stable, complete and unchanged by a second pass")
    func canonicallyOrderedProperty() {
        var rng = G3Random(seed: 0x6733_0001)
        let kinds = RecipeOperationKind.allCases
        for _ in 0..<2000 {
            let count = Int(rng.next() % 9)
            let input = (0..<count).map { tag in (kind: kinds[Int(rng.next() % UInt64(kinds.count))], tag: tag) }
            let output = GraphRegistry.canonicallyOrdered(input) { $0.kind }
            #expect(output.count == input.count)
            #expect(Set(output.map { $0.tag }) == Set(input.map { $0.tag }), "a permutation of the input")
            for (earlier, later) in zip(output, output.dropFirst()) {
                let ordered = earlier.kind.canonicalOrder < later.kind.canonicalOrder
                    || (earlier.kind == later.kind && earlier.tag < later.tag)
                #expect(ordered, "sorted by canonical order; equal kinds keep their input order")
            }
            let again = GraphRegistry.canonicallyOrdered(output) { $0.kind }
            #expect(again.map { $0.tag } == output.map { $0.tag }, "idempotent")
            let hasDuplicate = Set(input.map { $0.kind }).count != input.count
            #expect(GraphRegistry.isCanonical(output.map { $0.kind }) == !hasDuplicate)
        }
        #expect(GraphRegistry.isCanonical([]) && GraphRegistry.isCanonical([.grain]))
        #expect(GraphRegistry.isCanonical(kinds) && !GraphRegistry.isCanonical(Array(kinds.reversed())))
        #expect(!GraphRegistry.isCanonical([.crop, .perspective]) && GraphRegistry.isCanonical([.caAuto, .perspective, .crop]))
        #expect(!GraphRegistry.isCanonical([.cameraLook, .lensProfile]) && !GraphRegistry.isCanonical([.exposure, .exposure]))
    }

    /// The `id`s of the `operations` array of encoded recipe bytes, read with JSONSerialization.
    static func writtenOperationIDs(_ recipe: DevelopRecipe) throws -> [String] {
        let object = try JSONSerialization.jsonObject(with: try recipe.encoded()) as? [String: Any]
        let operations = object?["operations"] as? [[String: Any]] ?? []
        return operations.compactMap { $0["id"] as? String }
    }

    @Test("Write order: whatever the values, a recipe's operations are written in the canonical order")
    func writeOrder() throws {
        var rng = G3Random(seed: 0x6733_0002)
        for index in 0..<300 {
            let hundredths = index % 3 == 0 ? 0 : Int(rng.next() % 1001) - 500
            let contrast = index % 4 == 0 ? 0 : Int(rng.next() % 201) - 100
            let whites = index % 5 == 0 ? 0 : Int(rng.next() % 201) - 100
            let graph = UInt32(1 + rng.next() % 3)
            let tone = try BasicToneValues(contrast: contrast, whites: whites)
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .clamping(hundredths: hundredths), basicTone: tone, graphVersion: graph
            )
            let kinds = recipe.operationKinds
            #expect(GraphRegistry.isCanonical(kinds), "\(kinds)")
            #expect(try Self.writtenOperationIDs(recipe) == kinds.map(\.rawValue))
            var expected: [RecipeOperationKind] = []
            if hundredths != 0 { expected.append(.exposure) }
            if contrast != 0 || whites != 0 { expected.append(.basicTone) }
            #expect(kinds == expected)
            // The only recipe a caller can build that its graph does not allow: a tone at graph 1.
            #expect(recipe.disallowedOperationKinds == (graph == 1 && !tone.isIdentity ? [.basicTone] : []))
        }
    }

    // MARK: Graph v3 recipes

    @Test("New edits are written at graph 3; graph-1 and graph-2 recipes keep their version until an edit upgrades them")
    func newEditsWriteGraphThree() throws {
        let tone = try BasicToneValues(contrast: 12, whites: 9, blacks: -5)
        let edited = baseline.with(exposure: .clamping(hundredths: 37)).with(basicTone: tone).upgradedToCurrentGraph()
        #expect(edited.graphVersion == 3 && edited.disallowedOperationKinds.isEmpty)
        #expect(String(decoding: try edited.encoded(), as: UTF8.self).contains(#""graphVersion":3"#))
        for version in [UInt32(1), 2, 3] {
            let stored = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .clamping(hundredths: 37),
                                       graphVersion: version)
            // Values change without touching the version: only the edit path upgrades.
            #expect(stored.with(exposure: .clamping(hundredths: 50)).graphVersion == version)
            #expect(stored.with(acceptedArtifacts: []).graphVersion == version)
            #expect(String(decoding: try stored.encoded(), as: UTF8.self).contains(#""graphVersion":\#(version)"#))
            let upgraded = stored.upgradedToCurrentGraph()
            #expect(upgraded.graphVersion == 3 && upgraded.operations == stored.operations, "the upgrade changes only the version")
            #expect(upgraded.exposure == stored.exposure && upgraded.basicTone == stored.basicTone)
        }
    }

    @Test("T-V3 (recipe half): the same values at graph 1, 2 and 3 encode to the same bytes except the version number")
    func sameValuesAcrossGraphs() throws {
        let tone = try BasicToneValues(contrast: 12, whites: 9)
        func bytes(_ version: UInt32, tone: BasicToneValues) throws -> String {
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .clamping(hundredths: -150), basicTone: tone, graphVersion: version
            )
            return String(decoding: try recipe.encoded(), as: UTF8.self)
        }
        let v1 = try bytes(1, tone: .identity), v2 = try bytes(2, tone: .identity), v3 = try bytes(3, tone: .identity)
        #expect(v1.replacingOccurrences(of: #""graphVersion":1"#, with: #""graphVersion":3"#) == v3)
        #expect(v2.replacingOccurrences(of: #""graphVersion":2"#, with: #""graphVersion":3"#) == v3)
        #expect(try bytes(2, tone: tone).replacingOccurrences(of: #""graphVersion":2"#, with: #""graphVersion":3"#) == bytes(3, tone: tone))
    }

    @Test("U-REC (graph 3): the encoder writes exactly the golden graph-3 bytes")
    func goldenGraphThree() throws {
        let golden = try G3DomainGolden.load()
        #expect(golden.recipes.count >= 5)
        for fixture in golden.recipes {
            let tone = try BasicToneValues(contrast: fixture.tone.contrast, highlights: fixture.tone.highlights,
                shadows: fixture.tone.shadows, whites: fixture.tone.whites, blacks: fixture.tone.blacks, version: BasicToneValues.legacyVersion)
            let recipe = DevelopRecipe(
                sourceAssetID: try AssetID(string: golden.asset),
                providerConfig: fixture.pinned ? .pinned(providerID: "apple.cirawfilter", decoderVersion: "9") : RecipeProviderConfig(),
                exposure: try ExposureValue(hundredths: fixture.exposureHundredths), basicTone: tone, graphVersion: fixture.graphVersion
            )
            #expect(fixture.graphVersion == 3, "\(fixture.name)")
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
        }
    }
}
