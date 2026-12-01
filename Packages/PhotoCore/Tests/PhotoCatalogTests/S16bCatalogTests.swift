import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S16b catalog half: the strict codec maps `perspective` v1, Transform edits are ordinary
/// `edit.geometry` revisions on the existing schema (no migration), and the independent verifier's
/// perspective rules (V140–V142) accept what the store writes and catch a Transform revision whose
/// crop shows fill with Constrain on, and a perspective changed by a non-geometry command.
@Suite("S16b catalog: perspective recipes, Transform revisions, verifier V140-V142", .serialized)
struct S16bCatalogTests {
    struct Golden: Decodable {
        struct Values: Decodable {
            let vertical: Int
            let horizontal: Int
            let rotateTenths: Int
            let aspect: Int
            let scale: Int
            let xTenths: Int
            let yTenths: Int
            let version: Int
        }

        struct Recipe: Decodable {
            let name: String
            let bytes: String
            let perspective: Values
            let withCrop: Bool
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

    static let r7 = GeometrySourceSize(width: 6960, height: 4640)

    @Test("Every golden perspective recipe decodes to its values, re-encodes to its bytes and passes the write gate")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s16b-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 7)
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            let v = fixture.perspective
            #expect(recipe.perspective == (try PerspectiveValues(vertical: v.vertical, horizontal: v.horizontal, rotateTenths: v.rotateTenths,
                                                                aspect: v.aspect, scale: v.scale, xTenths: v.xTenths, yTenths: v.yTenths,
                                                                version: v.version)), "\(fixture.name)")
            #expect(recipe.perspective.version == v.version, "\(fixture.name): the recorded version is kept (ADR-099.3)")
            #expect(!recipe.crop.isIdentity == fixture.withCrop && recipe.graphVersion == 3, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name)")
        }
    }

    @Test("Every S16b fuzz seed maps to its listed codec outcome at read; at write only a clean recipe passes")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/s16b-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 22)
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
        }
    }

    @Test("No migration: Transform gestures (with a crop refit) and Reset Transform are edit.geometry revisions; undo restores; V140–V142 pass")
    func transformRevisions() async throws {
        let c = try await S05.catalog("s16b-transform-revisions", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // Constrain Crop on first: one "Constrain Crop" step (ADR-067: the flag is off by default).
        let constrained = try await S16CatalogTests.commit(c, .setCrop(CropValues.identity.with(constrain: true), .constrain), on: base,
                                                           head: photo.revisionID, generation: 0)
        let vertical = try await S16CatalogTests.commit(c, .setPerspective(.vertical, -40, source: Self.r7), on: constrained.recipe,
                                                        head: constrained.revision, generation: 1)
        #expect(vertical.recipe.perspective.vertical == -40 && !vertical.recipe.crop.isFullFrame, "Constrain on refits the crop")
        let rotate = try await S16CatalogTests.commit(c, .setPerspective(.rotate, 15, source: Self.r7), on: vertical.recipe,
                                                      head: vertical.revision, generation: 2)
        let straightened = rotate.recipe.crop.with(angleHundredths: 50)
        let cropped = try await S16CatalogTests.commit(c, .setCrop(CropEditing.resolved(straightened, sourceWidth: 6960, sourceHeight: 4640,
                                                                                        perspective: rotate.recipe.perspective), .straighten),
                                                       on: rotate.recipe, head: rotate.revision, generation: 3)
        let reset = try await S16CatalogTests.commit(c, .resetPerspective(source: Self.r7), on: cropped.recipe, head: cropped.revision, generation: 4)
        #expect(reset.recipe.perspective.isIdentity && reset.recipe.operationKinds == [.crop])
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Constrain Crop", "Transform Vertical", "Transform Rotate", "Straighten", "Reset Transform"])
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.geometry'") == 5)
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: reset.revision, to: cropped.revision, generation: 5))
        let undone = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(undone.recipe?.perspective == cropped.recipe.perspective && undone.recipe?.crop == cropped.recipe.crop)
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }

    @Test("V141: a Transform revision whose crop shows fill with Constrain on is found (constrain-to-image under the warp)")
    func verifierFindsFill() async throws {
        let c = try await S05.catalog("s16b-fill-with-constrain", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let constrained = try await S16CatalogTests.commit(c, .setCrop(CropValues.identity.with(constrain: true), .constrain), on: base,
                                                           head: photo.revisionID, generation: 0)
        // Constrain is on and the intent says "refit with this size", but the stored recipe keeps the whole frame.
        let patch = EditPatch.setPerspective(.vertical, -40, source: Self.r7)
        let wrong = constrained.recipe.with(perspective: PerspectiveValues.identity.with(.vertical, -40))
        _ = try await c.store.commitRevision(
            try S16CatalogTests.geometryCommit(c, photo: 0, base: constrained.revision, generation: 1, recipe: wrong, patch: patch)
        )
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V141-transform-commands"), "\(verification.failed)")
        #expect(!verification.failed.contains("V140-perspective-operations"), "the perspective itself is valid")
        try await c.store.close()
    }

    @Test("Constrain off (the default, ADR-067): a Transform keeps the crop and V141 accepts it; a refit made anyway is found")
    func constrainOffKeepsTheCrop() async throws {
        let c = try await S05.catalog("s16b-constrain-off", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let kept = try await S16CatalogTests.commit(c, .setPerspective(.vertical, -40, source: Self.r7), on: base, head: photo.revisionID, generation: 0)
        #expect(kept.recipe.perspective.vertical == -40 && kept.recipe.crop.isIdentity && !kept.recipe.crop.constrain)
        var verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        // A revision that refits the crop although Constrain is off.
        let patch = EditPatch.setPerspective(.horizontal, 30, source: Self.r7)
        let refitted = kept.recipe.with(crop: CropEditing.resolved(CropValues.identity.with(constrain: true), sourceWidth: 6960, sourceHeight: 4640,
                                                                   perspective: kept.recipe.perspective.with(.horizontal, 30)).with(constrain: false))
            .with(perspective: kept.recipe.perspective.with(.horizontal, 30))
        #expect(!refitted.crop.isFullFrame)
        _ = try await c.store.commitRevision(
            try S16CatalogTests.geometryCommit(c, photo: 0, base: kept.revision, generation: 1, recipe: refitted, patch: patch)
        )
        verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V141-transform-commands"), "\(verification.failed)")
        try await c.store.close()
    }

    @Test("V142: a perspective changed by a command that is not a geometry edit is found")
    func verifierFindsForeignChange() async throws {
        let c = try await S05.catalog("s16b-foreign-change", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let recipe = try S05.recipe(asset: photo.assetID, hundredths: 37).with(perspective: PerspectiveValues.identity.with(.scale, 120))
            .upgradedToCurrentGraph()
        let exposure = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 37, recipeBytes: try RecipeEncoder.encode(recipe))
        _ = try await c.store.commitRevision(exposure)
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V142-perspective-changes"), "\(verification.failed)")
        try await c.store.close()
    }

    @Test("The oracle's perspective self-test and the S16b verifier self-check pass")
    func verifierSelfCheck() throws {
        let oracle = repositoryRoot.appending(path: "Tests/IndependentVerifier/s16_oracle.py").path(percentEncoded: false)
        let selftest = try runProcess("/usr/bin/python3", ["-B", oracle, "perspective-selftest"])
        #expect(selftest.status == 0 && selftest.output.contains("PASS"), "\(selftest.output.prefix(2000))")
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s16b_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", ["-B", script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }
}
