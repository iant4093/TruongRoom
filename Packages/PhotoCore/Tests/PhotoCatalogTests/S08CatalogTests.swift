import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S08 catalog half: the strict codec maps `whiteBalance` v1 (U-REC, WB-F5, WB-F6), the single
/// revision-insert path stores white balance revisions with no schema change, undo restores As
/// Shot exactly, and the independent verifier (V33, V39, V120–V122) accepts what the app writes
/// and objects to what it must never write.
@Suite("S08 catalog: whiteBalance recipes, edit.whiteBalance commands, the verifier's white balance checks", .serialized)
struct S08CatalogTests {
    struct Golden: Decodable {
        struct Balance: Decodable {
            let mode: String
            let temperature: Int
            let tint: Int
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: S09CatalogTests.Golden.Tone
            let whiteBalance: Balance?
            let pinned: Bool
            let codec: String
        }

        let asset: String
        let fixtures: [Fixture]
    }

    /// The intent of an `edit.whiteBalance` command as the app writes it (`EditIntents.Edit`):
    /// the verifier's V120 reads `patch`.
    struct Intent: Encodable {
        let action = "edit"
        let base: RevisionID
        let expectedGeneration: Int64
        let newRevision: RevisionID
        let patch: EditPatch
        let variant: VariantID
        var autoWhiteBalanceAlgorithm: Int?
    }

    static func balanced(asset: AssetID, _ setting: WhiteBalanceSetting, hundredths: Int = 0) throws -> DevelopRecipe {
        try S05.recipe(asset: asset, hundredths: hundredths).with(whiteBalance: setting).upgradedToCurrentGraph()
    }

    static func commit(
        _ c: S05.Catalog, base: RevisionID, generation: Int64, recipe: DevelopRecipe, patch: EditPatch, label: String? = nil,
        kind: String = EditCommandKind.whiteBalance, action: HistoryAction = .edit, algorithm: Int? = nil
    ) throws -> RevisionCommit {
        let registration = c.photos[0]
        let bytes = try RecipeEncoder.encode(recipe)
        let newRevision = RevisionID()
        let intent = try CanonicalJSON.encode(Intent(
            base: base, expectedGeneration: generation, newRevision: newRevision, patch: patch, variant: registration.variantID,
            autoWhiteBalanceAlgorithm: algorithm
        ))
        return RevisionCommit(
            commandID: CommandID(), kind: kind, intent: intent, variantID: registration.variantID, baseRevisionID: base,
            expectedGeneration: try VariantGeneration(generation), newRevisionID: newRevision, historyEventID: HistoryEventID(),
            action: action, label: label ?? patch.historyLabel, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace),
            completesGesture: nil, provenance: CommandProvenance(osRawIdentity: "27A1")
        )
    }

    // MARK: Codec

    @Test("U-REC and WB-F5: every golden recipe decodes to its white balance and re-encodes to its exact bytes, at read and at write")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s08-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        var modes = Set<String>()
        for fixture in golden.fixtures {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            if let expected = fixture.whiteBalance {
                #expect(recipe.whiteBalance.mode?.rawValue == expected.mode && recipe.whiteBalance.temperature == expected.temperature
                    && recipe.whiteBalance.tint == expected.tint, "\(fixture.name)")
                modes.insert(expected.mode)
            } else {
                #expect(recipe.whiteBalance == .asShot, "\(fixture.name): no operation is As Shot")
            }
            #expect(recipe.graphVersion == fixture.graphVersion && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == fixture.tone.values && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name)")
        }
        #expect(modes == ["custom", "auto"], "both modes of the v1 format are read")
    }

    @Test("Every S08 fuzz seed maps to its listed codec outcome at read; at write only a clean recipe is accepted")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(G3CatalogTests.Seeds.self, from: S09CatalogTests.fixture("recipes/s08-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 20)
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

    @Test("The write-time gate: a white balance under graph 1 is refused; an upgraded one is written and read back")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let setting = WhiteBalanceSetting.clamping(temperature: 5300, tint: 16)
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(whiteBalance: setting)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.whiteBalance])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput, "graph 1 has no whiteBalance")
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains(#""operations":[{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1},{"id":"exposure""#),
                "white balance is written first")
        // The registry gate lets the available operation through, at read and at write.
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "whiteBalance", context: .write) } == nil)
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "noiseReduction", context: .read) } == nil,
                "the next provider-stage operation is available since S13")
        // S18a made the camera look available; ADR-130 Dehaze (no operation is switched off any more).
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "cameraLook", context: .read) } == nil)
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "dehaze", context: .read) } == nil)
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "pointColor", context: .read) }?.code == .unsupportedOperation,
                "an undeclared operation")
    }

    // MARK: Store

    @Test("No migration: white balance revisions commit on the existing schema; undo returns to As Shot exactly; the verifier passes")
    func whiteBalanceRevisions() async throws {
        let c = try await S05.catalog("s08-wb-revisions", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let warmer = WhiteBalanceSetting.clamping(temperature: 6200, tint: 16)
        let tinted = WhiteBalanceSetting.clamping(temperature: 6200, tint: 30)
        let picked = WhiteBalanceSetting.clamping(temperature: 4870, tint: -3)

        // A Temperature gesture from the import baseline (As Shot), then Tint, then a pick, then As Shot.
        let first = try await c.store.commitRevision(try Self.commit(
            c, base: photo.revisionID, generation: 0, recipe: try Self.balanced(asset: photo.assetID, warmer), patch: .setWhiteBalance(warmer, .temperature)
        ))
        let second = try await c.store.commitRevision(try Self.commit(
            c, base: first.revisionID, generation: 1, recipe: try Self.balanced(asset: photo.assetID, tinted), patch: .setWhiteBalance(tinted, .tint)
        ))
        let third = try await c.store.commitRevision(try Self.commit(
            c, base: second.revisionID, generation: 2, recipe: try Self.balanced(asset: photo.assetID, picked), patch: .setWhiteBalance(picked, .picker)
        ))
        let fourth = try await c.store.commitRevision(try Self.commit(
            c, base: third.revisionID, generation: 3, recipe: try Self.balanced(asset: photo.assetID, .asShot), patch: .setWhiteBalance(.asShot, .asShot)
        ))
        #expect(fourth.generation.rawValue == 4)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.whiteBalance'") == 4)
        #expect(try await S05.count(c.store, "revisions") == 5, "the baseline and one revision per command")

        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels.suffix(4) == ["Temperature", "Tint", "White Balance (picker)", "White Balance: As Shot"])

        // The head is As Shot again: no white balance operation (pinned, graph 3, no operations).
        let head = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(head.recipe?.whiteBalance == .asShot && head.recipe?.operations.isEmpty == true && head.recipeFailure == nil)
        // ⌘Z steps back through the picked value, the tint and the temperature to the baseline.
        var from = fourth.revisionID
        var generation: Int64 = 4
        for (target, expected) in [(third.revisionID, picked), (second.revisionID, tinted), (first.revisionID, warmer), (photo.revisionID, WhiteBalanceSetting.asShot)] {
            _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: from, to: target, generation: generation))
            let record = try #require(try await c.store.developSource(for: photo.variantID))
            #expect(record.recipe?.whiteBalance == expected, "undo to \(expected)")
            from = target
            generation += 1
        }
        let baseline = try #require(try await c.store.developSource(for: photo.variantID))
        let baselineBytes = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: photo.assetID))
        #expect(baseline.headRecipe == baselineBytes, "the baseline bytes were never rewritten")

        // The independent verifier: V33 parses whiteBalance v1, V39 knows the kind, V120–V122 pass.
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        for check in ["V120-white-balance-commands", "V121-white-balance-provenance", "V122-no-auto-white-balance"] {
            #expect(!verification.failed.contains(check), "\(check)")
        }
        try await c.store.close()
    }

    @Test("The verifier objects to what the app must never write: a wrong label, a recipe that is not the patch's, an Auto white balance")
    func verifierObjects() async throws {
        let setting = WhiteBalanceSetting.clamping(temperature: 6200, tint: 16)
        // 1. The label of another change.
        do {
            let c = try await S05.catalog("s08-wb-wrong-label", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            _ = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0, recipe: try Self.balanced(asset: photo.assetID, setting),
                patch: .setWhiteBalance(setting, .temperature), label: "Tint"
            ))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V120-white-balance-commands"], "\(verification.failed)")
            try await c.store.close()
        }
        // 2. The committed recipe differs from the patch (and also changes the exposure).
        do {
            let c = try await S05.catalog("s08-wb-wrong-recipe", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            let other = WhiteBalanceSetting.clamping(temperature: 6201, tint: 16)
            _ = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0, recipe: try Self.balanced(asset: photo.assetID, other, hundredths: 25),
                patch: .setWhiteBalance(setting, .temperature)
            ))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V120-white-balance-commands"], "\(verification.failed)")
            try await c.store.close()
        }
        // 3. An Auto white balance (the format allows it; this build must never store one), and a
        //    white balance changed by a command of another kind.
        do {
            let c = try await S05.catalog("s08-wb-auto", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            let auto = WhiteBalanceSetting.clamping(mode: .auto, temperature: 4850, tint: 9)
            let first = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0, recipe: try Self.balanced(asset: photo.assetID, auto),
                patch: .setWhiteBalance(auto, .auto), algorithm: WhiteBalanceFeatures.autoAlgorithmVersion
            ))
            // An `edit.exposure` command whose recipe also changes the white balance.
            let drift = try Self.balanced(asset: photo.assetID, setting, hundredths: 37)
            _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: first.revisionID, generation: 1, hundredths: 37,
                                                              recipeBytes: try RecipeEncoder.encode(drift)))
            let verification = try S05.verify(c.paths)
            #expect(Set(verification.failed) == ["V121-white-balance-provenance", "V122-no-auto-white-balance"], "\(verification.failed)")
            try await c.store.close()
        }
    }

    @Test("The verifier's own white balance self-check (parser, V120 cases, the mired table) agrees with the fixtures")
    func verifierSelfCheck() throws {
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s08_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }
}
