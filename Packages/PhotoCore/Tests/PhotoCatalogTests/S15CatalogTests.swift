import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S15 catalog half: the strict codec maps `postCropVignette` v1 and `grain` v1 (U-REC3) and
/// refuses the two vignette styles this build cannot render (U-10); the single revision-insert
/// path stores them with graph version 3 and **no schema change**; the grain seed is stored with
/// the first grain revision and read back unchanged (GR-F3, seed persistence); the independent
/// verifier's V129–V131 accept a history of S15 commands and find a wrong one.
@Suite("S15 catalog: postCropVignette and grain recipes, the stored seed, no migration, V129–V131", .serialized)
struct S15CatalogTests {
    struct Golden: Decodable {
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

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let vignette: Vignette
            let grain: Grain
            let kinds: [String]
            let codec: String
        }

        let asset: String
        let recipes: [Fixture]
    }

    struct SeedExpectations: Decodable {
        struct Outcome: Decodable {
            let codec: String
        }

        let asset: String
        let seeds: [String: Outcome]
    }

    /// The intent of an S15 edit as the app writes it where the verifier reads it: the patch.
    struct EffectsIntent: Encodable {
        let action = "edit"
        let base: RevisionID
        let expectedGeneration: Int64
        let newRevision: RevisionID
        let patch: EditPatch
        let variant: VariantID
    }

    // MARK: Codec

    @Test("U-REC3: every golden S15 recipe decodes to its values, re-encodes to its exact bytes and passes the write gate; another style is refused")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s15-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count == 18)
        var refused = 0
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            if fixture.codec == "unsupported" {
                // Color Priority or Paint Overlay (U-10): never rendered as Highlight Priority, never written.
                let read = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
                #expect(read?.code == .unsupportedOperation && read?.safeDiagnostic.contains(VignetteValues.unsupportedStyleDiagnostic) == true,
                        "\(fixture.name)")
                #expect(caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }?.code == .invalidInput, "\(fixture.name)")
                refused += 1
                continue
            }
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            let vignette = recipe.postCropVignette, grain = recipe.grain
            #expect(recipe.graphVersion == 3, "\(fixture.name)")
            #expect(vignette.amount == fixture.vignette.amount && vignette.midpoint == fixture.vignette.midpoint
                && vignette.roundness == fixture.vignette.roundness && vignette.feather == fixture.vignette.feather
                && vignette.highlights == fixture.vignette.highlights && vignette.style.rawValue == fixture.vignette.style, "\(fixture.name)")
            #expect(grain.amount == fixture.grain.amount && grain.size == fixture.grain.size && grain.roughness == fixture.grain.roughness
                && grain.seed == fixture.grain.seed, "\(fixture.name)")
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name)")
        }
        #expect(refused == 3)
    }

    @Test("Every S15 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity) and is invalid at write unless ok")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: S09CatalogTests.fixture("recipes/s15-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 38)
        var counts: [String: Int] = [:]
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
            counts[outcome.codec, default: 0] += 1
        }
        #expect(counts == ["ok": 8, "unsupported": 5, "integrity": 25], "\(counts)")
    }

    @Test("The write gate: S15 operations are graph-3 operations; stored-but-inert values and the seed are written and read back; another style is never written")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let vignette = try VignetteValues(amount: -30, feather: 60, highlights: 50)
        // On a graph-1 recipe an S15 operation is not a recipe at all (the edit path always upgrades).
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(postCropVignette: vignette)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.postCropVignette])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        #expect(try codec.decode(try codec.encodeForWrite(v3), ownerAssetID: asset, context: .read) == v3)
        // Stored at amount 0 (T-RECIPE-ID): the fields and the seed survive a reopen; there is no node.
        let stored = v3.with(postCropVignette: VignetteValues.identity.with(.midpoint, 30))
            .with(grain: GrainValues.identity.with(.size, 60, seed: 4_294_967_295))
        #expect(stored.postCropVignette.isRenderIdentity && stored.grain.isRenderIdentity)
        let reopened = try codec.decode(try codec.encodeForWrite(stored), ownerAssetID: asset, context: .read)
        #expect(reopened == stored && reopened.postCropVignette.midpoint == 30 && reopened.grain.size == 60 && reopened.grain.seed == 4_294_967_295)
        // Every grain field back at its default: the operation stays with its seed (GR-F3).
        let reset = stored.with(grain: stored.grain.with(.size, 25, seed: nil))
        let resetBytes = try codec.encodeForWrite(reset)
        #expect(String(decoding: resetBytes, as: UTF8.self).contains(#""seed":4294967295"#))
        #expect(try codec.decode(resetBytes, ownerAssetID: asset, context: .read).grain.seed == 4_294_967_295)
        // Back to recipe identity: the operations leave the recipe.
        let cleared = stored.with(postCropVignette: .identity).with(grain: .identity)
        let clearedText = String(decoding: try codec.encodeForWrite(cleared), as: UTF8.self)
        #expect(!clearedText.contains("postCropVignette") && !clearedText.contains("grain"))
        // Another style can be built as a value; the write gate refuses it (the app never stores one).
        for style in VignetteStyle.unsupported {
            let other = v3.with(postCropVignette: try VignetteValues(amount: -30, style: style))
            #expect(caughtPhotoError { _ = try codec.encodeForWrite(other) }?.code == .invalidInput, "\(style)")
        }
    }

    // MARK: Store

    static func effectsCommit(
        _ c: S05.Catalog, photo: Int, base: RevisionID, generation: Int64, recipe: DevelopRecipe, patch: EditPatch,
        action: HistoryAction = .edit, kind: String? = nil, label: String? = nil
    ) throws -> RevisionCommit {
        let registration = c.photos[photo]
        let bytes = try RecipeEncoder.encode(recipe)
        let newRevision = RevisionID()
        let intent = try CanonicalJSON.encode(EffectsIntent(
            base: base, expectedGeneration: generation, newRevision: newRevision, patch: patch, variant: registration.variantID
        ))
        return RevisionCommit(
            commandID: CommandID(), kind: kind ?? patch.commandKind, intent: intent, variantID: registration.variantID, baseRevisionID: base,
            expectedGeneration: try VariantGeneration(generation), newRevisionID: newRevision, historyEventID: HistoryEventID(),
            action: action, label: label ?? patch.historyLabel, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace),
            completesGesture: nil, provenance: CommandProvenance(osRawIdentity: "27A1")
        )
    }

    @Test("No migration: vignette and grain revisions commit on the existing schema at graph 3; the seed is stored once and kept; V129–V131 pass")
    func effectsRevisions() async throws {
        let c = try await S05.catalog("s15-effects-revisions", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let seed = GrainSeed.newOperation(for: photo.variantID)
        let schemaBefore = try await c.store.pool.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") }
        // Each step is one patch on the previous recipe, as the durable path builds it (pinned, graph 3).
        // The real-use values (RU-1): Vignette −30/50/0/60/50, Grain 25/25/50; then Size and back.
        let patches: [EditPatch] = [
            .setVignette(.amount, -30),
            .setVignette(.feather, 60),
            .setVignette(.highlights, 50),
            .setGrain(.amount, 25, seed: seed),
            .setGrain(.size, 40, seed: seed),
            .setGrain(.size, 25, seed: seed),
            .setGrain(.amount, 0, seed: seed),
        ]
        var recipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        var base = photo.revisionID
        var revisions: [RevisionID] = []
        for (index, patch) in patches.enumerated() {
            recipe = patch.applied(to: recipe)
            let commit = try Self.effectsCommit(c, photo: 0, base: base, generation: Int64(index), recipe: recipe, patch: patch)
            let acknowledgement = try await c.store.commitRevision(commit)
            #expect(acknowledgement.recipeHash == commit.recipeHash && acknowledgement.generation.rawValue == Int64(index + 1))
            base = acknowledgement.revisionID
            revisions.append(base)
        }
        #expect(try await c.store.pool.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") } == schemaBefore,
                "no migration: the operations live in the recipe bytes")
        let versions = try await c.store.pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT graph_version FROM revisions WHERE variant_id = ? ORDER BY sequence",
                               arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(versions == [1] + [Int64](repeating: 3, count: patches.count), "the baseline stays graph 1; S15 revisions are graph 3")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.vignette'") == 3)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.grain'") == 4)

        // Develop reads the head back, strictly decoded: grain is at its defaults and still carries the seed.
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipe == recipe && record.recipeFailure == nil)
        #expect(record.recipe?.grain.seed == seed && record.recipe?.grain.isRenderIdentity == true)
        #expect(record.recipe?.postCropVignette == (try VignetteValues(amount: -30, feather: 60, highlights: 50)))
        #expect(record.recipe?.operationKinds == [.postCropVignette, .grain])
        // History names the steps. Undo to before the first grain edit: that recipe has no grain operation and no
        // seed; redo returns the revision whose bytes hold the same seed (it is never derived again).
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == "Grain Amount" && state.undo?.target == revisions[patches.count - 2])
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Vignette Amount", "Vignette Feather", "Vignette Highlights", "Grain Amount", "Grain Size", "Grain Size", "Grain Amount"])
        let stored = try await c.store.pool.read { db in
            try Data.fetchAll(db, sql: "SELECT recipe FROM revisions WHERE variant_id = ? ORDER BY sequence", arguments: [StoredValues.blob(photo.variantID)])
        }
        let codec = StrictRecipeCodec()
        let seeds = try stored.map { try codec.decode($0, ownerAssetID: photo.assetID, context: .read).grain.seed }
        #expect(seeds == [nil, nil, nil, nil, seed, seed, seed, seed], "assigned by the first grain revision, kept by every later one")

        // The independent verifier accepts the catalog: V33 strict recipes with the two operations, V39 the new
        // kinds, V74 graph_version, V76/V77, and V129–V131 (including the seed rule, recomputed with hashlib).
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }

    @Test("The verifier finds an S15 command whose recipe is not its patch (V129), whose label is wrong (V130), or whose seed is not the variant's (V131)")
    func verifierFindsFaults() async throws {
        let c = try await S05.catalog("s15-verifier-faults", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // The intent says Vignette Amount −30; the recipe also moved the midpoint; the label is another row's.
        let recipe = base.with(postCropVignette: try VignetteValues(amount: -30, midpoint: 40))
        let commit = try Self.effectsCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                            patch: .setVignette(.amount, -30), label: "Vignette Feather")
        _ = try await c.store.commitRevision(commit)
        // On the second photo: a first grain edit that stored a seed that is not its variant's.
        let other = c.photos[1]
        let foreign = GrainSeed.newOperation(for: other.variantID) &+ 1
        let grained = try S05.recipe(asset: other.assetID, hundredths: 0).upgradedToCurrentGraph()
            .with(grain: GrainValues.identity.with(.amount, 25, seed: foreign))
        let grainCommit = try Self.effectsCommit(c, photo: 1, base: other.revisionID, generation: 0, recipe: grained,
                                                 patch: .setGrain(.amount, 25, seed: foreign))
        _ = try await c.store.commitRevision(grainCommit)
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed)
        #expect(verification.failed.contains("V129-effects-edit-patches") && verification.failed.contains("V130-effects-edit-labels")
            && verification.failed.contains("V131-effects-recipe-identity"), "\(verification.failed)")
        try await c.store.close()
    }

    @Test("A recovered S15 gesture is one revision with its 'Recovered …' label through the same insert path; ⌘Z removes it")
    func recoveredStep() async throws {
        let c = try await S05.catalog("s15-recovered", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let seed = GrainSeed.newOperation(for: photo.variantID)
        let baseRecipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // The checkpointed transient recipe of a first grain gesture: it already carries the seed.
        let recipe = EditPatch.setGrain(.amount, 25, seed: seed).applied(to: baseRecipe)
        let label = HistoryLabels.recovered(HistoryLabels.gestureLabel(from: baseRecipe, to: recipe))
        #expect(label == "Recovered Grain Amount (not saved before quit)")
        let commit = try Self.effectsCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                            patch: .setGrain(.amount, 25, seed: seed), action: .recover, kind: EditCommandKind.recover, label: label)
        _ = try await c.store.commitRevision(commit)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == label && state.undo?.target == photo.revisionID, "⌘Z removes it")
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipe?.grain == (try GrainValues(amount: 25, seed: seed)))
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }
}
