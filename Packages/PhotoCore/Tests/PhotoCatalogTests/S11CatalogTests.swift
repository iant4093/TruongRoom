import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S11 catalog half: the strict codec maps `toneCurve` v1 (U-REC3), the single revision-insert
/// path stores it with graph version 3 and **no schema change**, moved splits with every region
/// value 0 survive the catalog (T-RECIPE-ID), and the independent verifier's V123–V125 accept a
/// history of S11 commands and find a faulty one.
@Suite("S11 catalog: toneCurve recipes, no migration, V123–V125", .serialized)
struct S11CatalogTests {
    struct Golden: Decodable {
        struct Curve: Decodable {
            let master: [[Int]]
            let red: [[Int]]
            let green: [[Int]]
            let blue: [[Int]]
            let parametric: [Int]
            let splits: [Int]
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let exposureHundredths: Int
            let tone: S09CatalogTests.Golden.Tone
            let curve: Curve
            let curveNode: Bool
            let kinds: [String]
        }

        let asset: String
        let recipes: [Fixture]
    }

    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }
    static let k5 = knots([(0, 10), (40, 36), (128, 130), (200, 212), (255, 245)])
    static let redS = knots([(0, 0), (70, 58), (190, 204), (255, 255)])

    // MARK: Codec

    @Test("U-REC3: every golden S11 recipe decodes to its values, re-encodes to its exact bytes and passes the write gate")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s11-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 14)
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.graphVersion == 3 && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == fixture.tone.values, "\(fixture.name)")
            let curve = recipe.toneCurve
            #expect(ToneCurveOperationElement.pairs(curve.master) == fixture.curve.master && ToneCurveOperationElement.pairs(curve.red) == fixture.curve.red
                && ToneCurveOperationElement.pairs(curve.green) == fixture.curve.green && ToneCurveOperationElement.pairs(curve.blue) == fixture.curve.blue,
                    "\(fixture.name)")
            let parametric = curve.parametric
            #expect([parametric.shadows, parametric.darks, parametric.lights, parametric.highlights] == fixture.curve.parametric
                && parametric.splits == fixture.curve.splits, "\(fixture.name)")
            #expect(curve.isRenderIdentity == !fixture.curveNode && !curve.isRecipeIdentity, "\(fixture.name)")
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name)")
        }
    }

    @Test("Every S11 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity) and is invalid at write unless ok")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(S10CatalogTests.SeedExpectations.self, from: S09CatalogTests.fixture("recipes/s11-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 41)
        for (name, outcome) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/\(name)")
            let error = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
            switch outcome.codec {
            case "ok": #expect(error == nil, "\(name)")
            case "unsupported": #expect(error?.code == .unsupportedOperation, "\(name)")
            case "integrity": #expect(error?.code == .integrityFailure, "\(name)")
            default: Issue.record("\(name): unknown expectation \(outcome.codec)")
            }
            let write = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }
            #expect((write == nil) == (outcome.codec == "ok"), "\(name)")
            if outcome.codec != "ok" { #expect(write?.code == .invalidInput, "\(name)") }
        }
    }

    @Test("The write gate: toneCurve is a graph-3 operation; moved splits alone are written and read back; the codec maps every knot")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let curve = ToneCurveValues.identity.with(.master, knots: Self.k5)
        // On a graph-1 recipe the tone curve is not a recipe at all (the edit path always upgrades).
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(toneCurve: curve)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.toneCurve])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        // T-RECIPE-ID: moved splits with every region value 0 are stored and come back.
        let splitsOnly = v3.with(toneCurve: ToneCurveValues.identity.with(.midtoneSplit, 60))
        #expect(splitsOnly.toneCurve.isRenderIdentity && !splitsOnly.toneCurve.isRecipeIdentity)
        let reopened = try codec.decode(try codec.encodeForWrite(splitsOnly), ownerAssetID: asset, context: .read)
        #expect(reopened == splitsOnly && reopened.toneCurve.parametric.splits == [25, 60, 75], "the stored splits survive a reopen")
        // A 64-knot curve and every channel.
        let longest = [CurveKnot(x: 0, y: 3)] + (1...62).map { CurveKnot(x: 4 * $0, y: 255 - 4 * $0) } + [CurveKnot(x: 255, y: 0)]
        let full = v3.with(toneCurve: curve.with(.red, knots: Self.redS).with(.green, knots: longest).with(.blue, knots: Self.k5).with(.shadows, -100)
            .with(.highlights, 100))
        #expect(try codec.decode(try codec.encodeForWrite(full), ownerAssetID: asset, context: .read) == full)
        // Back to every default: the operation leaves the recipe.
        let cleared = full.with(toneCurve: .identity)
        #expect(!String(decoding: try codec.encodeForWrite(cleared), as: UTF8.self).contains("toneCurve"))
        // The codec's mapping of the parsed curve.
        #expect(GraphRegistry.isAvailable(.toneCurve))
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "toneCurve", context: .read) } == nil)
    }

    // MARK: Store

    @Test("No migration: curve, parametric, split and targeted revisions commit on the existing schema at graph 3; the verifier's V123–V125 pass")
    func curveRevisions() async throws {
        let c = try await S05.catalog("s11-curve-revisions", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let schemaBefore = try await c.store.pool.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") }
        let inserted = Self.knots([(0, 10), (40, 36), (97, 88), (128, 130), (200, 212), (255, 245)])
        // Each step is one patch on the previous recipe, as the durable path builds it (pinned, graph 3).
        let patches: [EditPatch] = [
            .setToneCurve(.master, Self.k5),
            .setToneCurve(.red, Self.redS),
            .setParametric(.highlights, -50),
            .setParametric(.midtoneSplit, 60),
            .applyTargetedCurve(inserted),
            .setToneCurve(.master, ToneCurveValues.identityKnots),
            .setToneCurve(.red, ToneCurveValues.identityKnots),
            .setParametric(.highlights, 0),
        ]
        var recipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        var base = photo.revisionID
        var revisions: [RevisionID] = []
        for (index, patch) in patches.enumerated() {
            recipe = patch.applied(to: recipe)
            let commit = try S10CatalogTests.colorCommit(c, photo: 0, base: base, generation: Int64(index), recipe: recipe, patch: patch)
            let acknowledgement = try await c.store.commitRevision(commit)
            #expect(acknowledgement.recipeHash == commit.recipeHash && acknowledgement.generation.rawValue == Int64(index + 1))
            base = acknowledgement.revisionID
            revisions.append(base)
        }
        #expect(try await c.store.pool.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") } == schemaBefore,
                "no migration: the operation lives in the recipe bytes")
        let versions = try await c.store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT graph_version FROM revisions WHERE variant_id = ? ORDER BY sequence",
                               arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(versions == [1] + [Int64](repeating: 3, count: patches.count), "the baseline stays graph 1; S11 revisions are graph 3")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.curve'") == patches.count)

        // Develop reads the head back, strictly decoded: only the moved split remains, stored
        // without a render node (T-RECIPE-ID through the catalog).
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipe == recipe && record.recipeFailure == nil)
        #expect(record.recipe?.toneCurve.parametric.splits == [25, 60, 75] && record.recipe?.toneCurve.isRenderIdentity == true)
        #expect(record.recipe?.operationKinds == [.toneCurve])
        // History names the steps; undo walks them one by one.
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == "Curve Highlights" && state.undo?.target == revisions[patches.count - 2])
        let undo = try S05.move(c, photo: 0, .undo, from: base, to: revisions[patches.count - 2], generation: Int64(patches.count))
        _ = try await c.store.moveHead(undo)
        let afterUndo = try await c.store.historyState(for: photo.variantID)
        #expect(afterUndo.undo?.label == "Red Channel Curve" && afterUndo.redo?.label == "Curve Highlights")
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Tone Curve", "Red Channel Curve", "Curve Highlights", "Curve Midtone Split", "Tone Curve (targeted)", "Tone Curve",
                           "Red Channel Curve", "Curve Highlights"])

        // The independent verifier accepts the catalog: V33 strict recipes with toneCurve, V39 the new
        // kind, V74 graph_version, V76/V77, and V123–V125.
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }

    @Test("The verifier finds an S11 command whose recipe is not its patch (V123) or whose label is not its patch's (V124)")
    func verifierFindsFaults() async throws {
        let c = try await S05.catalog("s11-verifier-faults", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // The intent says the master curve, the recipe also carries a red curve; the label is another curve's.
        let recipe = base.with(toneCurve: ToneCurveValues.identity.with(.master, knots: Self.k5).with(.red, knots: Self.redS))
        let commit = try S10CatalogTests.colorCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                                     patch: .setToneCurve(.master, Self.k5), label: "Red Channel Curve")
        _ = try await c.store.commitRevision(commit)
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed)
        #expect(verification.failed.contains("V123-curve-edit-patches") && verification.failed.contains("V124-curve-edit-labels"),
                "\(verification.failed)")
        try await c.store.close()
    }

    @Test("A recovered S11 gesture is one revision with its 'Recovered …' label through the same insert path")
    func recoveredStep() async throws {
        let c = try await S05.catalog("s11-recovered", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let baseRecipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let recipe = EditPatch.setToneCurve(.master, Self.k5).applied(to: baseRecipe)
        let label = HistoryLabels.recovered(HistoryLabels.gestureLabel(from: baseRecipe, to: recipe))
        #expect(label == "Recovered Tone Curve (not saved before quit)")
        let commit = try S10CatalogTests.colorCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                                     patch: .setToneCurve(.master, Self.k5), action: .recover, kind: EditCommandKind.recover,
                                                     label: label)
        _ = try await c.store.commitRevision(commit)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == label && state.undo?.target == photo.revisionID, "⌘Z removes it")
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }
}
