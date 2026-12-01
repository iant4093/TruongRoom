import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S13 catalog half: the strict codec maps `sharpen` v1 and `noiseReduction` v1 (U-REC), refuses
/// the reserved noise-reduction fields (unsupported at read, invalid at write), the single
/// revision-insert path stores both with no schema change, undo restores them exactly, and the
/// independent verifier (V33, V39, V132–V135) accepts what the app writes and objects to what it
/// must never write.
@Suite("S13 catalog: sharpen and noiseReduction recipes, edit.detail and edit.noise commands, the verifier's detail checks", .serialized)
struct S13CatalogTests {
    struct Golden: Decodable {
        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: S09CatalogTests.Golden.Tone
            let sharpen: [String: Int]?
            let noiseReduction: [String: Int]?
            let codec: String
        }

        let asset: String
        let fixtures: [Fixture]
    }

    /// The intent of an `edit.detail` or `edit.noise` command as the app writes it (`EditIntents.Edit`).
    struct Intent: Encodable {
        let action = "edit"
        let base: RevisionID
        let expectedGeneration: Int64
        let newRevision: RevisionID
        let patch: EditPatch
        let variant: VariantID
    }

    /// A graph-3 recipe pinned to `decoder` with these values.
    static func recipe(asset: AssetID, sharpen: SharpenValues = .defaults, noise: NoiseReductionValues = .defaults, hundredths: Int = 0,
                       decoder: String = "8") throws -> DevelopRecipe {
        try S05.recipe(asset: asset, hundredths: hundredths, pinned: false)
            .pinning(providerID: "apple.cirawfilter", decoderVersion: decoder)
            .with(sharpen: sharpen).with(noiseReduction: noise).upgradedToCurrentGraph()
    }

    static func commit(_ c: S05.Catalog, base: RevisionID, generation: Int64, recipe: DevelopRecipe, patch: EditPatch, label: String? = nil,
                       kind: String? = nil) throws -> RevisionCommit {
        let registration = c.photos[0]
        let bytes = try RecipeEncoder.encode(recipe)
        let newRevision = RevisionID()
        let intent = try CanonicalJSON.encode(Intent(base: base, expectedGeneration: generation, newRevision: newRevision, patch: patch,
                                                     variant: registration.variantID))
        return RevisionCommit(
            commandID: CommandID(), kind: kind ?? patch.commandKind, intent: intent, variantID: registration.variantID, baseRevisionID: base,
            expectedGeneration: try VariantGeneration(generation), newRevisionID: newRevision, historyEventID: HistoryEventID(),
            action: .edit, label: label ?? patch.historyLabel, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace),
            completesGesture: nil, provenance: CommandProvenance(osRawIdentity: "27A1")
        )
    }

    // MARK: Codec

    @Test("U-REC: every golden recipe decodes to its values and re-encodes to its exact bytes; the reserved fields are refused")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s13-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        var refused = 0
        for fixture in golden.fixtures {
            let bytes = Data(fixture.bytes.utf8)
            if fixture.codec == "refused" {
                refused += 1
                let read = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
                #expect(read?.code == .unsupportedOperation && read?.safeDiagnostic.contains(NoiseReductionValues.unavailableFieldsDiagnostic) == true,
                        "\(fixture.name)")
                #expect(caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }?.code == .invalidInput, "\(fixture.name)")
                continue
            }
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            let s = fixture.sharpen
            #expect(recipe.sharpen.amount == (s?["amount"] ?? 0) && recipe.sharpen.radiusTenths == (s?["radiusTenths"] ?? 10)
                && recipe.sharpen.detail == (s?["detail"] ?? 25) && recipe.sharpen.masking == (s?["masking"] ?? 0), "\(fixture.name)")
            let n = fixture.noiseReduction
            #expect(NoiseReductionField.allCases.allSatisfy { recipe.noiseReduction[$0] == (n?[$0.rawValue] ?? $0.defaultValue) }, "\(fixture.name)")
            #expect(recipe.graphVersion == fixture.graphVersion && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == fixture.tone.values && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
        }
        #expect(refused == 3, "the three reserved-field goldens")
    }

    @Test("Every S13 fuzz seed maps to its listed codec outcome at read; at write only a clean recipe is accepted")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(G3CatalogTests.Seeds.self, from: S09CatalogTests.fixture("recipes/s13-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 37)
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

    @Test("The write-time gate: under graph 1 both operations are refused; upgraded, they are written and read back; the registry lets both through")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(sharpen: try SharpenValues(amount: 40)).with(noiseReduction: try NoiseReductionValues(color: 60))
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.noiseReduction, .sharpen])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#"{"id":"exposure","params":{"ev":0.1},"version":1},{"id":"sharpen""#))
        for kind in ["noiseReduction", "sharpen"] {
            #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: kind, context: .write) } == nil, "\(kind)")
        }
        // A stored Radius with Amount 0 survives a round trip (recipe identity is not render identity).
        let inert = v3.with(sharpen: try SharpenValues(radiusTenths: 15))
        #expect(try codec.decode(try codec.encodeForWrite(inert), ownerAssetID: asset, context: .read).sharpen.radiusTenths == 15)
        // A reserved noise field is never written.
        let reserved = v3.with(noiseReduction: try NoiseReductionValues(colorDetail: 10))
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(reserved) }?.code == .invalidInput)
    }

    // MARK: Store

    @Test("No migration: sharpening and noise reduction revisions commit on the existing schema; undo restores them; the verifier passes")
    func detailRevisions() async throws {
        let c = try await S05.catalog("s13-detail-revisions", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let amount = try SharpenValues(amount: 60)
        let radius = try SharpenValues(amount: 60, radiusTenths: 12)
        let color = try NoiseReductionValues(color: 60)
        let luminance = try NoiseReductionValues(luminance: 40, color: 60)
        let steps: [(SharpenValues, NoiseReductionValues, EditPatch)] = [
            (amount, .defaults, .setSharpen(.amount, 60)),
            (radius, .defaults, .setSharpen(.radius, 12)),
            (radius, color, .setNoiseReduction(.color, 60)),
            (radius, luminance, .setNoiseReduction(.luminance, 40)),
        ]
        var base = photo.revisionID
        var revisions: [RevisionID] = [photo.revisionID]
        for (generation, step) in steps.enumerated() {
            let acknowledged = try await c.store.commitRevision(try Self.commit(
                c, base: base, generation: Int64(generation), recipe: try Self.recipe(asset: photo.assetID, sharpen: step.0, noise: step.1), patch: step.2
            ))
            base = acknowledged.revisionID
            revisions.append(base)
        }
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.detail'") == 2)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.noise'") == 2)
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels.suffix(4) == ["Sharpening Amount", "Sharpening Radius", "Color Noise Reduction", "Luminance Noise Reduction"])
        let head = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(head.recipe?.sharpen == radius && head.recipe?.noiseReduction == luminance && head.recipeFailure == nil)
        #expect(head.recipe?.operationKinds == [.noiseReduction, .sharpen])
        // ⌘Z back to the baseline, one step at a time.
        var from = base
        var generation = Int64(steps.count)
        for (index, target) in revisions.dropLast().enumerated().reversed() {
            _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: from, to: target, generation: generation))
            let record = try #require(try await c.store.developSource(for: photo.variantID))
            let expected = index == 0 ? (SharpenValues.defaults, NoiseReductionValues.defaults) : (steps[index - 1].0, steps[index - 1].1)
            #expect(record.recipe?.sharpen == expected.0 && record.recipe?.noiseReduction == expected.1, "undo to step \(index)")
            from = target
            generation += 1
        }
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        for check in ["V132-detail-commands", "V133-detail-provenance", "V134-noise-reserved-fields", "V135-luminance-noise-decoder"] {
            #expect(!verification.failed.contains(check), "\(check)")
        }
        try await c.store.close()
    }

    @Test("The verifier objects to what the app must never write: a wrong label, a second field changed, a drift, Luminance on another decoder")
    func verifierObjects() async throws {
        // 1. The label of another field.
        do {
            let c = try await S05.catalog("s13-wrong-label", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            _ = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0, recipe: try Self.recipe(asset: photo.assetID, sharpen: try SharpenValues(amount: 60)),
                patch: .setSharpen(.amount, 60), label: "Sharpening Radius"
            ))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V132-detail-commands"], "\(verification.failed)")
            try await c.store.close()
        }
        // 2. A command whose revision changes a second field.
        do {
            let c = try await S05.catalog("s13-two-fields", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            _ = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0, recipe: try Self.recipe(asset: photo.assetID, sharpen: try SharpenValues(amount: 60, detail: 40)),
                patch: .setSharpen(.amount, 60)
            ))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V132-detail-commands"], "\(verification.failed)")
            try await c.store.close()
        }
        // 3. Sharpening changed by an `edit.exposure` command (provenance), and Luminance noise reduction
        //    stored for a photo pinned to decoder 9 (ADR-060 item 2: decoder 8 only).
        do {
            let c = try await S05.catalog("s13-drift-decoder", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            let first = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0,
                recipe: try Self.recipe(asset: photo.assetID, noise: try NoiseReductionValues(luminance: 40), decoder: "9"),
                patch: .setNoiseReduction(.luminance, 40)
            ))
            let drift = try Self.recipe(asset: photo.assetID, sharpen: try SharpenValues(amount: 30), noise: try NoiseReductionValues(luminance: 40),
                                        hundredths: 37, decoder: "9")
            _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: first.revisionID, generation: 1, hundredths: 37,
                                                              recipeBytes: try RecipeEncoder.encode(drift)))
            let verification = try S05.verify(c.paths)
            #expect(Set(verification.failed) == ["V133-detail-provenance", "V135-luminance-noise-decoder"], "\(verification.failed)")
            try await c.store.close()
        }
    }

    @Test("The verifier's own S13 self-check (parser, V132 cases, reserved fields, the operator oracle) agrees with the fixtures")
    func verifierSelfCheck() throws {
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s13_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }
}
