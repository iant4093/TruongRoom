import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S17b catalog half: the strict codec maps `lensProfile` v1 and `lensManual` v1 (read and write),
/// the parser's documented flag list is the Domain's, Lens Corrections edits are ordinary `edit.lens`
/// revisions on the existing schema (no migration), and the independent verifier's lens rules
/// (V170–V174) accept what the store writes and catch a lens edit that changed something else, terms
/// resolved for another orientation, and a profile named after an Adobe file.
@Suite("S17b catalog: lens recipes, edit.lens revisions, verifier V170-V174", .serialized)
struct S17bCatalogTests {
    struct Golden: Decodable {
        struct Recipe: Decodable {
            let name: String
            let bytes: String
            let kinds: [String]
            let profileRenders: [String]
            let manualRenders: Bool
            let profileOperation: String?
        }

        let asset: String
        let flags: [String]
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

    static func golden() throws -> Golden {
        try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s17b-golden.json"))
    }

    /// The `lensProfile` values of a golden, read through the strict codec.
    static func lensProfile(_ name: String) throws -> LensProfileValues {
        let golden = try golden()
        let fixture = try #require(golden.recipes.first { $0.name == name })
        return try StrictRecipeCodec().decode(Data(fixture.bytes.utf8), ownerAssetID: try AssetID(string: golden.asset), context: .read).lensProfile
    }

    static func assignment(_ values: LensProfileValues) throws -> LensAssignment {
        LensAssignment(profile: try #require(values.profile), resolved: values.resolved, selection: values.selection, shot: values.shot)
    }

    // MARK: Codec

    @Test("Parity: the parser's documented flag list and rule-ID rule are the Domain's")
    func parity() {
        #expect(RecipeDecoder.lensResolutionFlags == Set(LensResolutionFlag.allCases.map(\.rawValue)))
        for text in ["rule-a", "rule-r7-no-lens-data", "rule-", "rule-A", "Rule-a", "rule-a_b", "rule-" + String(repeating: "a", count: 48),
                     "rule-" + String(repeating: "a", count: 49), "", "rule-é"] {
            #expect(RecipeDecoder.isLensRuleID(text) == LensRuleID.isValid(text), "\(text)")
        }
        #expect(RecipeDecoder.parsedOperationVersions["lensProfile"] == [1] && RecipeDecoder.parsedOperationVersions["lensManual"] == [1])
        #expect(GraphRegistry.isAvailable(.lensProfile) && GraphRegistry.isAvailable(.lensManual))
    }

    @Test("Every golden lens recipe decodes, re-encodes to its bytes and passes the write gate; what renders is the documented rule")
    func goldenRecipes() throws {
        let golden = try Self.golden()
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 12 && golden.flags == LensResolutionFlag.allCases.map(\.rawValue))
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.graphVersion == 3, "\(fixture.name)")
            #expect(recipe.lensProfile.isRecipeIdentity == (fixture.profileOperation == nil), "\(fixture.name)")
            #expect(Set(recipe.lensProfile.renderedComponents.map(\.rawValue)) == Set(fixture.profileRenders), "\(fixture.name)")
            #expect(recipe.lensManual.isRenderIdentity == !fixture.manualRenders, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name)")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name): the write context accepts it")
        }
        let lcp = try Self.lensProfile("lcp-acm-manual-other-mount")
        #expect(lcp.profile?.source == .userLCP && lcp.profile?.mountRelation == .otherMount && lcp.selection.mode == .manual && lcp.resolved?.isLCP == true)
        let rule = try Self.lensProfile("rule-selection")
        #expect(rule.selection.ruleID == "rule-r7-no-lens-data" && rule.shot.focalSource == .rule && rule.shot.apertureSource == .manual)
    }

    @Test("Every S17b fuzz seed maps to its listed codec outcome at read; at write only a clean recipe passes")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/s17b-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count >= 45)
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

    @Test("The codec refuses to write a lens operation the recipe's graph does not have, and maps the app's own encodings back")
    func writeGate() throws {
        let asset = try AssetID(string: try Self.golden().asset)
        let codec = StrictRecipeCodec()
        let profile = try Self.lensProfile("lensfun-ptlens-pa-auto")
        let manual = try LensManualValues(distortion: -20, vignettingAmount: 15, vignettingMidpoint: 30)
        // Graph 2 declares no lens operation: never written.
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"), exposure: .zero,
                                  graphVersion: 2, lensProfile: profile)
        #expect(older.disallowedOperationKinds == [.lensProfile])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(older) }?.code == .invalidInput)
        // The app's own encodings round-trip through the write context.
        for values in [(profile, manual), (profile.with(enabled: false), LensManualValues.identity), (LensProfileValues.identity, manual),
                       (profile.withoutProfile, LensManualValues.identity.with(.vignettingMidpoint, 70))] {
            let recipe = older.upgradedToCurrentGraph().with(lensProfile: values.0).with(lensManual: values.1)
            let bytes = try codec.encodeForWrite(recipe)
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe)
        }
    }

    // MARK: Store

    @Test("No migration: lens edits are edit.lens revisions (assignment, amount, Manual control with a crop refit, switch, removal); undo restores; V170–V174 pass")
    func lensRevisions() async throws {
        let c = try await S05.catalog("s17b-lens-revisions", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let constrained = try await S16CatalogTests.commit(c, .setCrop(CropValues.identity.with(constrain: true), .constrain), on: base,
                                                           head: photo.revisionID, generation: 0)
        let assigned = try await S16CatalogTests.commit(
            c, .lens(.assign(try Self.assignment(try Self.lensProfile("lensfun-ptlens-pa-auto")), .assign, source: Self.r7)),
            on: constrained.recipe, head: constrained.revision, generation: 1
        )
        #expect(assigned.recipe.lensProfile.enabled && assigned.recipe.lensProfile.rendersGeometry)
        let scaled = try await S16CatalogTests.commit(c, .lens(.setScale(.distortion, 150, source: Self.r7)), on: assigned.recipe,
                                                      head: assigned.revision, generation: 2)
        let manual = try await S16CatalogTests.commit(c, .lens(.setManual(.distortion, -100, source: Self.r7)), on: scaled.recipe,
                                                      head: scaled.revision, generation: 3)
        let frame = CropFrame(manual.recipe.crop, sourceWidth: 6960, sourceHeight: 4640, perspective: manual.recipe.perspective, lens: manual.recipe.values.lens)
        #expect(frame.isValid(manual.recipe.crop.rect), "Constrain on: no fill under the lens map")
        let disabled = try await S16CatalogTests.commit(c, .lens(.setEnabled(false, source: Self.r7)), on: manual.recipe, head: manual.revision,
                                                        generation: 4)
        let removed = try await S16CatalogTests.commit(c, .lens(.removeProfile(source: Self.r7)), on: disabled.recipe, head: disabled.revision,
                                                       generation: 5)
        #expect(removed.recipe.lensProfile.profile == nil && removed.recipe.lensManual.distortion == -100)
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Constrain Crop", "Lens Profile", "Distortion Amount", "Manual Distortion", "Disable Profile Corrections",
                           "Remove Lens Profile"])
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.lens'") == 5)
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: removed.revision, to: disabled.revision, generation: 6))
        let undone = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(undone.recipe?.lensProfile == disabled.recipe.lensProfile && undone.recipe?.lensManual == disabled.recipe.lensManual)
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output.prefix(4000))")
        try await c.store.close()
    }

    @Test("V171: an edit.lens revision that also changed the exposure is found")
    func verifierFindsForeignChange() async throws {
        let c = try await S05.catalog("s17b-foreign-change", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let patch = EditPatch.lens(.setManual(.vignettingAmount, 40, source: Self.r7))
        let wrong = patch.applied(to: base).with(exposure: .clamping(hundredths: 25))
        _ = try await c.store.commitRevision(
            try S16CatalogTests.geometryCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: wrong, patch: patch)
        )
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V171-lens-commands"), "\(verification.failed)")
        #expect(!verification.failed.contains("V170-lens-operations"), "the lens operations themselves are valid")
        try await c.store.close()
    }

    @Test("V172 and V174: terms resolved for another orientation, and a profile named after an .lcp file, are found")
    func verifierFindsOrientationAndAdobeName() async throws {
        let c = try await S05.catalog("s17b-orientation-name", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // The photo is orientation 1; these terms were resolved for orientation 6.
        let portrait = try await S16CatalogTests.commit(
            c, .lens(.assign(try Self.assignment(try Self.lensProfile("portrait-orientation-6")), .assign, source: nil)),
            on: base, head: photo.revisionID, generation: 0
        )
        var verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V172-lens-resolution"), "\(verification.failed)")
        #expect(!verification.failed.contains("V171-lens-commands") && !verification.failed.contains("V174-lens-no-adobe-file"))
        // A profile whose name is an Adobe file name.
        let adobe = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "userLCP|0123456789abcdef", mountRelation: .native,
                                             name: "Canon (Canon RF 50mm F1.8 STM) - RAW.lcp", source: .userLCP, sourceVersion: String(repeating: "ab", count: 32))
        let named = LensAssignment(profile: adobe, resolved: nil, selection: .auto, shot: .none)
        _ = try await S16CatalogTests.commit(c, .lens(.assign(named, .assign, source: nil)), on: portrait.recipe, head: portrait.revision, generation: 1)
        verification = try S05.verify(c.paths)
        #expect(verification.failed.contains("V174-lens-no-adobe-file"), "\(verification.failed)")
        try await c.store.close()
    }

    @Test("The S17b verifier self-test passes (synthetic catalogs, each rule's fault injected once)")
    func verifierSelfTest() throws {
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/catalog_lens_checks.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", ["-B", script, "--self-test"])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }
}
