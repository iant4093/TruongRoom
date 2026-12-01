import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S16 catalog half: the strict codec maps `crop` v1 (P-1), geometry edits are ordinary
/// revisions on the existing schema (no migration), grid descriptors carry the head's crop, and
/// the independent verifier's crop rules (V153–V155) accept what the store writes and catch a
/// crop changed by a command that may not change it.
@Suite("S16 catalog: crop recipes, edit.geometry revisions, descriptors, verifier V153-V155", .serialized)
struct S16CatalogTests {
    struct Golden: Decodable {
        struct Values: Decodable {
            let left: Int
            let top: Int
            let right: Int
            let bottom: Int
            let angleHundredths: Int
            let aspect: String
            let quarterTurns: Int
            let flipH: Bool
            let constrain: Bool

            var crop: CropValues {
                get throws {
                    let parsed: CropAspect
                    switch aspect {
                    case "free": parsed = .free
                    case "original": parsed = .original
                    default:
                        let terms = aspect.split(separator: "x").compactMap { Int($0) }
                        parsed = .ratio(width: terms[0], height: terms[1])
                    }
                    return try CropValues(left: left, top: top, right: right, bottom: bottom, angleHundredths: angleHundredths, aspect: parsed,
                                          dihedral: DihedralTransform(quarterTurns: quarterTurns, flipH: flipH), constrain: constrain)
                }
            }
        }

        struct Recipe: Decodable {
            let name: String
            let bytes: String
            let crop: Values
            let exposureHundredths: Int
            let withTone: Bool
        }

        let asset: String
        let recipes: [Recipe]
    }

    struct Seeds: Decodable {
        struct Seed: Decodable {
            let codec: String
        }

        let asset: String
        let seeds: [String: Seed]
    }

    // MARK: Codec

    @Test("P-1: every golden crop recipe decodes to its values, re-encodes to its bytes and passes the write gate")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s16-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 13)
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            let crop = try fixture.crop.crop
            #expect(recipe.crop == crop && recipe.graphVersion == 3, "\(fixture.name)")
            #expect(recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == (fixture.withTone ? (try BasicToneValues(contrast: 12, version: BasicToneValues.legacyVersion)) : .identity), "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name)")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name)")
        }
    }

    @Test("Every S16 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity); at write only a clean recipe passes")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/s16-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 33)
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/\(name)")
            let error = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
            switch seed.codec {
            case "ok": #expect(error == nil, "\(name)")
            case "unsupported": #expect(error?.code == .unsupportedOperation, "\(name)")
            case "integrity": #expect(error?.code == .integrityFailure, "\(name)")
            default: Issue.record("\(name): unknown expectation \(seed.codec)")
            }
            let write = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }
            #expect((write == nil) == (seed.codec == "ok"), "\(name)")
            if seed.codec != "ok" { #expect(write?.code == .invalidInput, "\(name)") }
        }
    }

    @Test("The write gate: a crop in a graph-1 recipe is refused; at the current graph it is stored and read back equal")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let crop = try CropValues(left: 21336, top: 21336, right: 978_664, bottom: 978_664, angleHundredths: 172, constrain: true)
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(crop: crop)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.crop])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#"{"id":"crop","params":{"angle":1.72,"aspect":"original","bottom":0.978664,"constrain":true,"flipH":false,"left":0.021336,"quarterTurns":0,"right":0.978664,"top":0.021336},"version":1}"#))
        // Tool state alone (aspect, constrain) is stored too: it is part of the recipe, not of the picture.
        let toolState = try S05.recipe(asset: asset, hundredths: 0).with(crop: try CropValues(aspect: .free, constrain: false)).upgradedToCurrentGraph()
        #expect(try codec.decode(try codec.encodeForWrite(toolState), ownerAssetID: asset, context: .read).crop == toolState.crop)
        #expect(GraphRegistry.entry(for: .crop).isAvailable)
    }

    // MARK: Store

    struct GeometryIntent: Encodable {
        let action = "edit"
        let base: RevisionID
        let expectedGeneration: Int64
        let newRevision: RevisionID
        let patch: EditPatch
        let variant: VariantID
    }

    /// An `edit.geometry` command as the durable edit path writes it: the intent carries the patch.
    static func geometryCommit(_ c: S05.Catalog, photo: Int, base: RevisionID, generation: Int64, recipe: DevelopRecipe, patch: EditPatch) throws -> RevisionCommit {
        let registration = c.photos[photo]
        let bytes = try RecipeEncoder.encode(recipe)
        let newRevision = RevisionID()
        let intent = try CanonicalJSON.encode(GeometryIntent(
            base: base, expectedGeneration: generation, newRevision: newRevision, patch: patch, variant: registration.variantID
        ))
        return RevisionCommit(
            commandID: CommandID(), kind: patch.commandKind, intent: intent, variantID: registration.variantID, baseRevisionID: base,
            expectedGeneration: try VariantGeneration(generation), newRevisionID: newRevision, historyEventID: HistoryEventID(),
            action: .edit, label: patch.historyLabel, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace),
            completesGesture: nil, provenance: CommandProvenance(osRawIdentity: "27A1")
        )
    }

    /// Commits `patch` on top of `head` and returns the recipe and revision it made.
    static func commit(
        _ c: S05.Catalog, _ patch: EditPatch, on recipe: DevelopRecipe, head: RevisionID, generation: Int64
    ) async throws -> (recipe: DevelopRecipe, revision: RevisionID) {
        let edited = patch.applied(to: recipe)
        let committed = try await c.store.commitRevision(
            try geometryCommit(c, photo: 0, base: head, generation: generation, recipe: edited, patch: patch)
        )
        #expect(committed.generation.rawValue == generation + 1)
        return (edited, committed.revisionID)
    }

    @Test("No migration: crop, turn, flip and reset are edit.geometry revisions on the existing schema; undo restores the crop; the verifier accepts them")
    func geometryRevisions() async throws {
        let c = try await S05.catalog("s16-geometry-revisions", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let straightened = try CropValues(left: 21336, top: 21336, right: 978_664, bottom: 978_664, angleHundredths: 172)

        let cropped = try await Self.commit(c, .setCrop(straightened, .straighten), on: base, head: photo.revisionID, generation: 0)
        let turned = try await Self.commit(c, .rotateQuarter(1), on: cropped.recipe, head: cropped.revision, generation: 1)
        // An exposure edit keeps the crop (its recipe carries it unchanged).
        let exposedRecipe = turned.recipe.with(exposure: try ExposureValue(hundredths: 37))
        let exposure = try S05.edit(c, photo: 0, base: turned.revision, generation: 2, hundredths: 37,
                                    recipeBytes: try RecipeEncoder.encode(exposedRecipe))
        let exposed = try await c.store.commitRevision(exposure).revisionID
        let flipped = try await Self.commit(c, .flip(.vertical), on: exposedRecipe, head: exposed, generation: 3)
        let flippedCrop = flipped.recipe.crop
        #expect(flippedCrop.dihedral == DihedralTransform.turns(1).flippedVertically() && flippedCrop.left == 21336)

        // Grid descriptors carry the head's crop (the camera-preview approximation reads it).
        let descriptors = try await c.store.variantDescriptors(for: c.variants)
        let crops = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.variantID, $0.crop) })
        #expect(crops[photo.variantID] == flippedCrop && crops[c.photos[1].variantID] == CropValues.identity && crops.count == 2)

        let reset = try await Self.commit(c, .resetCrop, on: flipped.recipe, head: flipped.revision, generation: 4)
        #expect(reset.recipe.crop.isIdentity && reset.recipe.exposure.hundredths == 37 && reset.recipe.operationKinds == [.exposure])

        let versions = try await c.store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT graph_version FROM revisions WHERE variant_id = ? ORDER BY sequence",
                               arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(versions == [1, 3, 3, 3, 3, 3], "the import baseline stays graph 1; every edit is written at graph 3")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.geometry'") == 4)

        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipe == reset.recipe && record.recipeFailure == nil)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.head == reset.revision && state.undo?.label == "Reset Crop" && state.undo?.target == flipped.revision)
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Straighten", "Rotate Right", "Exposure", "Flip Vertical", "Reset Crop"])

        // ⌘Z after Reset Crop restores the crop exactly; the descriptor follows the head.
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: reset.revision, to: flipped.revision, generation: 5))
        let undone = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(undone.recipe?.crop == flippedCrop && undone.recipe?.exposure.hundredths == 37)
        let afterUndo = try await c.store.variantDescriptors(for: [photo.variantID])
        #expect(afterUndo.first?.crop == flippedCrop)

        // The independent verifier accepts the catalog: V33 strict recipes with crop, V39 the
        // new command kind, V153 crop operations, V154 each geometry command against its own
        // intent, V155 no crop change outside a geometry command.
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }

    @Test("The store refuses a crop it cannot have written: a graph-1 recipe with a crop is invalidInput, nothing committed")
    func refusedAtWrite() async throws {
        let c = try await S05.catalog("s16-refused-write", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let crop = try CropValues(dihedral: .turns(1))
        let graphOne = try S05.recipe(asset: photo.assetID, hundredths: 0).with(crop: crop)
        let commit = try Self.geometryCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: graphOne, patch: .rotateQuarter(1))
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(commit) }?.code == .invalidInput)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.geometry'") == 0)
        #expect(try await S05.count(c.store, "revisions") == 1, "only the import baseline")
        try await c.store.close()
    }

    @Test("V155: a crop changed by a command that is not a geometry edit is found by the verifier")
    func verifierFindsForeignCropChange() async throws {
        let c = try await S05.catalog("s16-foreign-crop-change", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let recipe = try S05.recipe(asset: photo.assetID, hundredths: 0).with(crop: try CropValues(dihedral: .turns(1))).upgradedToCurrentGraph()
        let bytes = try RecipeEncoder.encode(recipe)
        let hash = try S03.sha256(bytes, workspace: c.workspace)
        let command = CommandID(), revision = RevisionID(), event = HistoryEventID()
        // Written directly (test-side SQL): an exposure command whose revision turns the photo.
        try await c.store.pool.write { db in
            let sequence = (try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM commands") ?? 0) + 1
            try db.execute(sql: "INSERT INTO commands VALUES(?, ?, 'edit.exposure', ?, ?)",
                           arguments: [StoredValues.blob(command), sequence, Data("{}".utf8), Data("{}".utf8)])
            try db.execute(
                sql: """
                    INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version,
                        recipe, recipe_hash, pick, rating, color_label) VALUES(?, ?, ?, ?, ?, 3, 1, ?, ?, 0, 0, 'none')
                    """,
                arguments: [StoredValues.blob(revision), StoredValues.blob(photo.variantID), StoredValues.blob(photo.revisionID),
                            StoredValues.blob(command), sequence, bytes, StoredValues.blob(hash)]
            )
            try db.execute(sql: "INSERT INTO history_events VALUES(?, ?, ?, ?, ?, ?, 'edit', 'Exposure')",
                           arguments: [StoredValues.blob(event), StoredValues.blob(photo.variantID), StoredValues.blob(command), sequence,
                                       StoredValues.blob(photo.revisionID), StoredValues.blob(revision)])
            try db.execute(sql: "UPDATE variants SET head_revision = ?, generation = generation + 1 WHERE variant_id = ?",
                           arguments: [StoredValues.blob(revision), StoredValues.blob(photo.variantID)])
        }
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V155-crop-changes"), "\(verification.failed)")
        #expect(!verification.failed.contains("V153-crop-operations"), "the crop itself is a valid crop v1")
        try await c.store.close()
    }

    // MARK: Verifier and oracle

    @Test("The independent oracle reproduces the brief's numbers, and the verifier's crop parser agrees with the fixtures")
    func verifierSelfCheck() throws {
        let oracle = repositoryRoot.appending(path: "Tests/IndependentVerifier/s16_oracle.py").path(percentEncoded: false)
        let selftest = try runProcess("/usr/bin/python3", ["-B", oracle, "selftest"])
        #expect(selftest.status == 0 && selftest.output.contains("PASS"), "\(selftest.output.prefix(2000))")
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s16_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", ["-B", script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }
}
