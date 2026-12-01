import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S09 catalog half: the strict codec maps `basicTone` v1 and the graph version (U-REC), the
/// single revision-insert path stores a tone revision with its graph version and no schema
/// change, and Highlights/Shadows are refused at read and at write (ADR-058.2).
@Suite("S09 catalog: basicTone recipes, graph_version, Highlights/Shadows gate", .serialized)
struct S09CatalogTests {
    struct Golden: Decodable {
        struct Tone: Decodable {
            let contrast: Int
            let highlights: Int
            let shadows: Int
            let whites: Int
            let blacks: Int

            /// The goldens record version 1 (ADR-144: written before process bump 2); all zero is no operation.
            var values: BasicToneValues {
                (try? BasicToneValues(contrast: contrast, highlights: highlights, shadows: shadows, whites: whites, blacks: blacks,
                                      version: BasicToneValues.legacyVersion)) ?? .identity
            }
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: Tone
            let pinned: Bool
            let codec: String
        }

        let asset: String
        let fixtures: [Fixture]
    }

    struct SeedExpectations: Decodable {
        struct Outcome: Decodable {
            let codec: String
        }

        let asset: String
        let seeds: [String: Outcome]
    }

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/\(name)"))
    }

    static func toneRecipe(asset: AssetID, hundredths: Int = 0, tone: BasicToneValues) throws -> DevelopRecipe {
        try S05.recipe(asset: asset, hundredths: 0).with(exposure: try ExposureValue(hundredths: hundredths)).with(basicTone: tone)
            .upgradedToCurrentGraph()
    }

    // MARK: Codec

    @Test("U-REC: every golden recipe decodes to its values (all five tone fields) and re-encodes to its exact bytes")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Self.fixture("recipes/s09-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        var withLocalTone = 0
        for fixture in golden.fixtures {
            let bytes = Data(fixture.bytes.utf8)
            #expect(fixture.codec == "ok", "\(fixture.name): no golden is refused since S09b")
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.graphVersion == fixture.graphVersion && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == fixture.tone.values && recipe.providerConfig.isPinned == fixture.pinned, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
            if recipe.basicTone.highlights != 0 || recipe.basicTone.shadows != 0 { withLocalTone += 1 }
        }
        #expect(withLocalTone >= 3, "the goldens with Highlights or Shadows decode like the others")
    }

    @Test("The write-time gate accepts Highlights and Shadows (S09b) and still refuses a tone under graph 1")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        for field in [ToneField.highlights, .shadows] {
            let recipe = try Self.toneRecipe(asset: asset, tone: BasicToneValues.identity.with(field, -30))
            let bytes = try codec.encodeForWrite(recipe)
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == recipe, "\(field)")
            #expect(String(decoding: bytes, as: UTF8.self).contains(#""\#(field.rawValue)":-30"#), "\(field)")
        }
        // A tone on a graph-1 recipe is not a recipe at all (the edit path always upgrades).
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(basicTone: try BasicToneValues(contrast: 12))
        #expect(v1.graphVersion == 1)
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let ok = try Self.toneRecipe(asset: asset, hundredths: 37, tone: try BasicToneValues(contrast: 12, whites: 9, blacks: -5))
        let bytes = try codec.encodeForWrite(ok)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == ok)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#""graphVersion":3"#))
    }

    @Test("Every S09 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: Self.fixture("recipes/s09-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        for (name, outcome) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try Self.fixture("fuzz-seeds/recipe/\(name)")
            let error = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
            switch outcome.codec {
            case "ok": #expect(error == nil, "\(name)")
            case "unsupported": #expect(error?.code == .unsupportedOperation, "\(name)")
            default: #expect(error?.code == .integrityFailure, "\(name)")
            }
            // At write every rejection is invalidInput.
            if outcome.codec != "ok" {
                #expect(caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }?.code == .invalidInput, "\(name)")
            }
        }
    }

    // MARK: Store

    static func toneCommit(
        _ c: S05.Catalog, photo: Int, base: RevisionID, generation: Int64, recipe: DevelopRecipe, kind: String = EditCommandKind.tone,
        label: String = "Contrast", gesture: GestureID? = nil, action: HistoryAction = .edit
    ) throws -> RevisionCommit {
        let registration = c.photos[photo]
        let bytes = try RecipeEncoder.encode(recipe)
        let newRevision = RevisionID()
        let intent = try CanonicalJSON.encode([
            "base": base.description, "newRevision": newRevision.description, "variant": registration.variantID.description,
            "kind": kind,
        ])
        return RevisionCommit(
            commandID: CommandID(), kind: kind, intent: intent, variantID: registration.variantID, baseRevisionID: base,
            expectedGeneration: try VariantGeneration(generation), newRevisionID: newRevision, historyEventID: HistoryEventID(),
            action: action, label: label, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace),
            completesGesture: gesture, provenance: CommandProvenance(osRawIdentity: "27A1")
        )
    }

    @Test("No migration: a tone revision and an Auto Tone revision commit on the existing schema; graph_version follows the recipe")
    func toneRevisions() async throws {
        let c = try await S05.catalog("s09-tone-revisions", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        // An S05-style exposure edit stays graph 1 (its bytes say so).
        let exposureV1 = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 37)
        let first = try await c.store.commitRevision(exposureV1)
        // A tone gesture on top of it: the current graph (3), exposure kept.
        let toneRecipe = try Self.toneRecipe(asset: photo.assetID, hundredths: 37, tone: try BasicToneValues(contrast: 12))
        let tone = try Self.toneCommit(c, photo: 0, base: first.revisionID, generation: 1, recipe: toneRecipe)
        let second = try await c.store.commitRevision(tone)
        // Auto Tone: exposure and tone in one revision.
        let autoRecipe = try Self.toneRecipe(asset: photo.assetID, hundredths: -30, tone: try BasicToneValues(whites: 40, blacks: -12))
        let auto = try Self.toneCommit(c, photo: 0, base: second.revisionID, generation: 2, recipe: autoRecipe,
                                       kind: EditCommandKind.autoTone, label: "Auto Tone")
        let third = try await c.store.commitRevision(auto)
        #expect(third.generation.rawValue == 3 && third.recipeHash == auto.recipeHash)

        let versions = try await c.store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT graph_version, recipe_version FROM revisions WHERE variant_id = ? ORDER BY sequence",
                             arguments: [StoredValues.blob(photo.variantID)]).map { [$0[0] as Int64, $0[1] as Int64] }
        }
        #expect(versions == [[1, 1], [1, 1], [3, 1], [3, 1]], "baseline and the v1 edit stay 1; new revisions are written at graph 3; the recipe schema is 1")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.tone'") == 1)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.autoTone'") == 1)

        // Develop reads the head back, strictly decoded, with the same bytes and hash.
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipe == autoRecipe && record.headRecipeHash == auto.recipeHash && record.recipeFailure == nil)
        // History names the steps; undo goes to the tone step's revision.
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == "Auto Tone" && state.undo?.target == second.revisionID)
        let undo = try S05.move(c, photo: 0, .undo, from: third.revisionID, to: second.revisionID, generation: 3)
        _ = try await c.store.moveHead(undo)
        let afterUndo = try await c.store.historyState(for: photo.variantID)
        #expect(afterUndo.undo?.label == "Contrast" && afterUndo.redo?.label == "Auto Tone")
        let undone = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(undone.recipe == toneRecipe, "⌘Z restores the tone step's values exactly")

        // The independent verifier accepts the catalog (V33 strict recipes with basicTone,
        // V39 the new command kinds, V74 graph_version = the recipe's graphVersion).
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }

    @Test("The store commits a Highlights/Shadows revision like any tone revision, and Develop reads it back (S09b)")
    func highlightsShadowsRevision() async throws {
        let c = try await S05.catalog("s09b-local-tone", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let recipe = try Self.toneRecipe(asset: photo.assetID, tone: BasicToneValues.identity.with(.highlights, -30).with(.shadows, 18))
        let commit = try Self.toneCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe, label: "Highlights")
        let result = try await c.store.commitRevision(commit)
        #expect(result.recipeHash == commit.recipeHash)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.tone'") == 1)
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipeFailure == nil && record.recipe == recipe, "decoded and renderable")
        #expect(record.recipe?.basicTone.highlights == -30 && record.recipe?.basicTone.shadows == 18)
        // The independent verifier accepts it (V33 parses all five fields; V75 is the range check).
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }
}
