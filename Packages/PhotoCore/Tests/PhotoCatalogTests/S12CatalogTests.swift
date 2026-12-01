import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S12 catalog half: the strict codec maps `colorGrade` v1 (U-REC3), the single revision-insert
/// path stores it with graph version 3 and **no schema change**, a stored-but-inert grading
/// (a hue at saturation 0, an imported Blending) survives the catalog (T-RECIPE-ID), and the
/// independent verifier's V126–V128 accept a history of `edit.grade` commands.
@Suite("S12 catalog: colorGrade recipes, no migration, V126–V128", .serialized)
struct S12CatalogTests {
    struct Golden: Decodable {
        struct RangeValues: Decodable {
            let hue: Int
            let sat: Int
            let lum: Int
        }

        struct Grade: Decodable {
            let shadows: RangeValues
            let midtones: RangeValues
            let highlights: RangeValues
            let global: RangeValues
            let balance: Int
            let blending: Int
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let exposureHundredths: Int
            let tone: S09CatalogTests.Golden.Tone
            let presence: S10CatalogTests.Golden.Presence
            let mixer: S10CatalogTests.Golden.Mixer
            let grade: Grade
            let gradeNode: Bool
            let kinds: [String]
        }

        let asset: String
        let recipes: [Fixture]
    }

    static func matches(_ values: GradeRangeValues, _ fixture: Golden.RangeValues) -> Bool {
        values.hue == fixture.hue && values.saturation == fixture.sat && values.luminance == fixture.lum
    }

    // MARK: Codec

    @Test("U-REC3: every golden S12 recipe decodes to its values, re-encodes to its exact bytes and passes the write gate")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s12-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 12)
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.graphVersion == 3 && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == fixture.tone.values, "\(fixture.name)")
            #expect(recipe.presence.saturation == fixture.presence.saturation && recipe.presence.vibrance == fixture.presence.vibrance,
                    "\(fixture.name)")
            let mixer = recipe.colorMixer
            #expect(mixer.mode.rawValue == fixture.mixer.mode && mixer.hue == fixture.mixer.hue && mixer.saturation == fixture.mixer.saturation
                && mixer.luminance == fixture.mixer.luminance && mixer.gray == fixture.mixer.gray, "\(fixture.name)")
            let grade = recipe.colorGrade
            #expect(Self.matches(grade.shadows, fixture.grade.shadows) && Self.matches(grade.midtones, fixture.grade.midtones)
                && Self.matches(grade.highlights, fixture.grade.highlights) && Self.matches(grade.global, fixture.grade.global),
                    "\(fixture.name)")
            #expect(grade.balance == fixture.grade.balance && grade.blending == fixture.grade.blending, "\(fixture.name)")
            #expect(grade.isRenderIdentity == !fixture.gradeNode && !grade.isRecipeIdentity, "\(fixture.name): recipe versus render identity")
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name)")
        }
    }

    @Test("Every S12 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity) and is invalid at write unless ok")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(S10CatalogTests.SeedExpectations.self,
                                                    from: S09CatalogTests.fixture("recipes/s12-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 29)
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

    @Test("The write gate: colorGrade is a graph-3 operation; a stored-but-inert grading is written and read back")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let grade = try ColorGradeValues(shadows: try GradeRangeValues(hue: 220, saturation: 20),
                                         highlights: try GradeRangeValues(hue: 40, saturation: 25), balance: 20)
        // On a graph-1 recipe the operation is not a recipe at all (the edit path always upgrades).
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(colorGrade: grade)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.colorGrade])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        // T-RECIPE-ID: a hue stored at saturation 0, and a Blending of 100 with nothing else.
        for stored in [ColorGradeValues.identity.with(.range(.shadows, .hue), 215), ColorGradeValues.identity.with(.blending, 100),
                       ColorGradeValues.identity.with(.balance, 35)] {
            let recipe = v3.with(colorGrade: stored)
            #expect(recipe.colorGrade.isRenderIdentity && !recipe.colorGrade.isRecipeIdentity)
            let reopened = try codec.decode(try codec.encodeForWrite(recipe), ownerAssetID: asset, context: .read)
            #expect(reopened == recipe && reopened.colorGrade == stored, "the stored value survives a reopen: \(stored)")
        }
        // Back to every default: the operation leaves the recipe, the bytes are the plain graph-3 recipe.
        let cleared = v3.with(colorGrade: .identity)
        #expect(!String(decoding: try codec.encodeForWrite(cleared), as: UTF8.self).contains("colorGrade"))
    }

    // MARK: Store

    @Test("No migration: edit.grade revisions commit on the existing schema at graph 3; the verifier's V126–V128 pass")
    func gradeRevisions() async throws {
        let c = try await S05.catalog("s12-grade-revisions", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let schemaBefore = try await c.store.pool.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") }
        // Each step is one patch on the previous recipe, as the durable path builds it (graph 3). The first
        // stores a hue while every saturation is still 0 (no render node yet).
        let patches: [EditPatch] = [
            .setGrade(.range(.shadows, .hue), 220),
            .setGrade(.range(.shadows, .saturation), 20),
            .setGrade(.range(.highlights, .hue), 40),
            .setGrade(.range(.highlights, .saturation), 25),
            .setGrade(.balance, 30),
            .setGrade(.blending, 30),
            .setGrade(.range(.global, .luminance), -10),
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
        #expect(versions == [1] + [Int64](repeating: 3, count: patches.count), "the baseline stays graph 1; S12 revisions are graph 3")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.grade'") == patches.count)

        // Develop reads the head back, strictly decoded (RU-1's values).
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        let expected = try ColorGradeValues(
            shadows: try GradeRangeValues(hue: 220, saturation: 20), highlights: try GradeRangeValues(hue: 40, saturation: 25),
            global: try GradeRangeValues(luminance: -10), balance: 30, blending: 30
        )
        #expect(record.recipe == recipe && record.recipeFailure == nil && record.recipe?.colorGrade == expected)
        #expect(record.recipe?.operationKinds == [.colorGrade] && record.recipe?.colorGrade.isRenderIdentity == false)
        // History names the steps; undo walks them one by one.
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == "Global Luminance" && state.undo?.target == revisions[patches.count - 2])
        let undo = try S05.move(c, photo: 0, .undo, from: base, to: revisions[patches.count - 2], generation: Int64(patches.count))
        _ = try await c.store.moveHead(undo)
        let afterUndo = try await c.store.historyState(for: photo.variantID)
        #expect(afterUndo.undo?.label == "Color Grading Blending" && afterUndo.redo?.label == "Global Luminance")
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Shadows Hue", "Shadows Saturation", "Highlights Hue", "Highlights Saturation", "Color Grading Balance",
                           "Color Grading Blending", "Global Luminance"])

        // The independent verifier accepts the catalog: V33 strict recipes with colorGrade, V39 the new kind,
        // V74 graph_version, V76/V77, and V126–V128.
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        // (That V126 and V127 really run on such a catalog is shown by `verifierFindsFaults` below.)
        try await c.store.close()
    }

    @Test("The verifier finds an edit.grade command whose recipe is not its patch (V126) or whose label is not its patch's (V127)")
    func verifierFindsFaults() async throws {
        let c = try await S05.catalog("s12-verifier-faults", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // The intent says Shadows Hue 220, the recipe also carries a saturation; the label is another row's.
        let recipe = base.with(colorGrade: ColorGradeValues.identity.with(.range(.shadows, .hue), 220).with(.range(.shadows, .saturation), 1))
        let commit = try S10CatalogTests.colorCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                                     patch: .setGrade(.range(.shadows, .hue), 220), label: "Shadows Saturation")
        _ = try await c.store.commitRevision(commit)
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed)
        #expect(verification.failed.contains("V126-grade-edit-patches") && verification.failed.contains("V127-grade-edit-labels"),
                "\(verification.failed)")
        try await c.store.close()
    }

    @Test("A recovered grading gesture is one revision with its 'Recovered …' label through the same insert path")
    func recoveredStep() async throws {
        let c = try await S05.catalog("s12-recovered", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let baseRecipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let recipe = EditPatch.setGrade(.range(.shadows, .saturation), 25).applied(to: baseRecipe)
        let label = HistoryLabels.recovered(HistoryLabels.gestureLabel(from: baseRecipe, to: recipe))
        #expect(label == "Recovered Shadows Saturation (not saved before quit)")
        // The app's recover intent carries no patch (EditIntents.Recover); this test-side intent does, and V126
        // reads only edit.grade commands and patches under another edit kind, so the recovered step passes.
        let commit = try S10CatalogTests.colorCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                                     patch: .setGrade(.range(.shadows, .saturation), 25), action: .recover,
                                                     kind: EditCommandKind.recover, label: label)
        _ = try await c.store.commitRevision(commit)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == label && state.undo?.target == photo.revisionID, "⌘Z removes it")
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }

    @Test("The verifier's own colorGrade rules agree with the fixtures (s12_selfcheck.py)")
    func verifierSelfCheck() throws {
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s12_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", ["-B", script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
        #expect(result.output.contains(#""recipes": 12"#) && result.output.contains(#""seeds": 29"#), "\(result.output.prefix(2000))")
    }
}
