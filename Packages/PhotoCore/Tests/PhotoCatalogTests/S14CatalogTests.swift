import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
import PhotoParsers
@testable import PhotoCatalog

/// S14 catalog half: the strict codec maps `detailBand` v1 (U-REC) and refuses a later `dehaze` version (ADR-130 ships
/// version 1; `ADR130DehazeCodecTests`): unsupported at read, invalid at write, never skipped; the single revision-insert
/// path stores Clarity and Texture with no schema change and refuses such a Dehaze recipe or checkpoint; undo restores
/// them exactly; and the independent verifier (V33, V39, V77, V136–V138) accepts what the app writes
/// and objects to what it must never write.
@Suite("S14 catalog: detailBand recipes, edit.detailBand commands, a later Dehaze version refused, the verifier's checks", .serialized)
struct S14CatalogTests {
    struct Golden: Decodable {
        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let detailBand: [String: Int]?
            let detailBandVersion: Int?
            let dehaze: Int?
            let codec: String
        }

        let asset: String
        let fixtures: [Fixture]
    }

    /// A graph-3 recipe pinned to decoder 8 with these Clarity/Texture values.
    static func recipe(asset: AssetID, band: DetailBandValues, hundredths: Int = 0) throws -> DevelopRecipe {
        try S05.recipe(asset: asset, hundredths: hundredths, pinned: false)
            .pinning(providerID: "apple.cirawfilter", decoderVersion: "8").with(detailBand: band).upgradedToCurrentGraph()
    }

    static func commit(_ c: S05.Catalog, base: RevisionID, generation: Int64, recipe: DevelopRecipe, patch: EditPatch, label: String? = nil)
        throws -> RevisionCommit {
        try S13CatalogTests.commit(c, base: base, generation: generation, recipe: recipe, patch: patch, label: label)
    }

    /// The bytes of a pinned graph-3 recipe carrying a Dehaze version this build does not render (2; the app can never
    /// produce one).
    static func dehazeBytes(asset: AssetID, amount: Int = 16) -> Data {
        Data(("{\"acceptedArtifacts\":[],\"graphVersion\":3,\"maskRoots\":[],\"operations\":[{\"id\":\"dehaze\",\"params\":{\"amount\":\(amount)},"
            + "\"version\":2},{\"id\":\"detailBand\",\"params\":{\"clarity\":8,\"texture\":11},\"version\":1}],\"profileDependencies\":[],"
            + "\"providerConfig\":{\"decoderSelection\":\"pinned\",\"decoderVersion\":\"8\",\"kind\":\"cameraRaw\",\"providerID\":\"apple.cirawfilter\"},"
            + "\"schemaVersion\":1,\"sourceAssetID\":\"\(asset.description)\"}").utf8)
    }

    // MARK: Codec

    @Test("U-REC: every golden recipe decodes to its values and re-encodes to its exact bytes; the later-version Dehaze recipes are refused whole")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s14-golden.json"))
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        var refused = 0
        for fixture in golden.fixtures {
            let bytes = Data(fixture.bytes.utf8)
            if fixture.codec == "unsupported" {
                refused += 1
                let read = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
                // The later-version Dehaze goldens, and (while DetailBandV2Switch is off) the two version-2 detailBand goldens.
                let refusedOperation = fixture.dehaze != nil ? "operation dehaze version 2" : "operation detailBand version 2"
                #expect(read?.code == .unsupportedOperation && read?.safeDiagnostic.contains("\(refusedOperation) is not available") == true,
                        "\(fixture.name): \(String(describing: read))")
                #expect(caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }?.code == .invalidInput, "\(fixture.name)")
                continue
            }
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.detailBand.texture == (fixture.detailBand?["texture"] ?? 0) && recipe.detailBand.clarity == (fixture.detailBand?["clarity"] ?? 0),
                    "\(fixture.name)")
            #expect(recipe.graphVersion == fixture.graphVersion && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(fixture.detailBand == nil || recipe.detailBand.version == fixture.detailBandVersion, "\(fixture.name): the recorded version")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
        }
        #expect(refused == (DetailBandV2Switch.isEnabled ? 2 : 4), "the two Dehaze goldens, and the two version-2 goldens while the switch is off")
    }

    @Test("Every S14 fuzz seed maps to its listed codec outcome at read; at write only a clean recipe is accepted")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(G3CatalogTests.Seeds.self, from: S09CatalogTests.fixture("recipes/s14-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 25, "s14-25 follows DetailBandV2Switch")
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

    @Test("The write-time gate: under graph 1 detailBand is refused; upgraded, it is written after exposure and read back; a later Dehaze version never passes")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(detailBand: try DetailBandValues(texture: 11, clarity: -12))
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.detailBand])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        // ADR-134: new values record detailBand version 1.
        #expect(String(decoding: bytes, as: UTF8.self).contains(#"{"id":"exposure","params":{"ev":0.1},"version":1},{"id":"detailBand","params":{"clarity":-12,"texture":11},"version":1}"#))
        let versionTwo = v3.with(detailBand: try DetailBandValues(texture: 11, clarity: -12, version: 2))
        if DetailBandV2Switch.isEnabled {
            let v2Bytes = try codec.encodeForWrite(versionTwo)
            #expect(try codec.decode(v2Bytes, ownerAssetID: asset, context: .read) == versionTwo, "a version-2 value reads back at version 2")
            #expect(String(decoding: v2Bytes, as: UTF8.self).contains(#""params":{"clarity":-12,"texture":11},"version":2}"#))
        } else {
            // Switch off (since the merge into main): a recorded version 2 is unsupported, so it is never written.
            #expect(caughtPhotoError { _ = try codec.encodeForWrite(versionTwo) } != nil, "a version-2 value is not written while the switch is off")
            let v2Bytes = Data(String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: #""params":{"clarity":-12,"texture":11},"version":1}"#, with: #""params":{"clarity":-12,"texture":11},"version":2}"#).utf8)
            #expect(caughtPhotoError { _ = try codec.decode(v2Bytes, ownerAssetID: asset, context: .read) }?.code == .unsupportedOperation,
                    "a stored version 2 reads as unsupported, as before the merge")
        }
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "detailBand", context: .write) } == nil)
        // ADR-130: the operation is available; its later version is what is refused.
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "dehaze", context: .write) } == nil)
        let dehaze = Self.dehazeBytes(asset: asset)
        #expect(caughtPhotoError { _ = try codec.decode(dehaze, ownerAssetID: asset, context: .write) }?.code == .invalidInput)
    }

    // MARK: Store

    @Test("No migration: Clarity and Texture revisions commit on the existing schema; undo restores them; the verifier passes (V136–V138)")
    func detailBandRevisions() async throws {
        let c = try await S05.catalog("s14-detailband-revisions", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let steps: [(DetailBandValues, EditPatch)] = [
            (try DetailBandValues(texture: 50), .setDetailBand(.texture, 50)),
            (try DetailBandValues(texture: 50, clarity: -20), .setDetailBand(.clarity, -20)),
            (try DetailBandValues(texture: 0, clarity: -20), .setDetailBand(.texture, 0)),
        ]
        var base = photo.revisionID
        var revisions: [RevisionID] = [photo.revisionID]
        for (generation, step) in steps.enumerated() {
            let acknowledged = try await c.store.commitRevision(try Self.commit(
                c, base: base, generation: Int64(generation), recipe: try Self.recipe(asset: photo.assetID, band: step.0), patch: step.1
            ))
            base = acknowledged.revisionID
            revisions.append(base)
        }
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.detailBand'") == 3)
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels.suffix(3) == ["Texture", "Clarity", "Texture"])
        let head = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(head.recipe?.detailBand == (try DetailBandValues(clarity: -20)) && head.recipeFailure == nil)
        #expect(head.recipe?.operationKinds == [.detailBand])
        var from = base
        var generation = Int64(steps.count)
        for (index, target) in revisions.dropLast().enumerated().reversed() {
            _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: from, to: target, generation: generation))
            let record = try #require(try await c.store.developSource(for: photo.variantID))
            #expect(record.recipe?.detailBand == (index == 0 ? .identity : steps[index - 1].0), "undo to step \(index)")
            from = target
            generation += 1
        }
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        for check in ["V136-detailband-commands", "V137-detailband-provenance", "V138-dehaze-v1"] {
            #expect(!verification.failed.contains(check), "\(check)")
        }
        #expect(verification.output.contains("V136-detailband-commands"), "the S14 checks ran")
        try await c.store.close()
    }

    @Test("The store refuses a recipe carrying a later Dehaze version, as a revision and as a recovery checkpoint (invalidInput; nothing written)")
    func dehazeRefusedByStore() async throws {
        let c = try await S05.catalog("s14-dehaze-refused", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let bytes = Self.dehazeBytes(asset: photo.assetID)
        let commit = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 37, recipeBytes: bytes)
        let error = await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(commit) }
        #expect(error?.code == .invalidInput, "\(String(describing: error))")
        #expect(try await S05.count(c.store, "revisions", where: "recipe LIKE '%\"dehaze\"%'") == 0)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.exposure'") == 0, "nothing was written")
        let verification = try S05.verify(c.paths)
        #expect(verification.passed && !verification.failed.contains("V138-dehaze-v1"), "\(verification.failed)")
        try await c.store.close()
    }

    @Test("The verifier objects to what the app must never write: a wrong label, the other field changed, a drift")
    func verifierObjects() async throws {
        // 1. The label of the other field.
        do {
            let c = try await S05.catalog("s14-wrong-label", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            _ = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0, recipe: try Self.recipe(asset: photo.assetID, band: try DetailBandValues(texture: 50)),
                patch: .setDetailBand(.texture, 50), label: "Clarity"
            ))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V136-detailband-commands"], "\(verification.failed)")
            try await c.store.close()
        }
        // 2. A command whose revision changes the other field too.
        do {
            let c = try await S05.catalog("s14-two-fields", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            _ = try await c.store.commitRevision(try Self.commit(
                c, base: photo.revisionID, generation: 0,
                recipe: try Self.recipe(asset: photo.assetID, band: try DetailBandValues(texture: 50, clarity: 10)), patch: .setDetailBand(.texture, 50)
            ))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V136-detailband-commands"], "\(verification.failed)")
            try await c.store.close()
        }
        // 3. Clarity changed by an `edit.exposure` command (provenance).
        do {
            let c = try await S05.catalog("s14-drift", photos: 1)
            defer { c.workspace.remove() }
            let photo = c.photos[0]
            let drift = try Self.recipe(asset: photo.assetID, band: try DetailBandValues(clarity: 30), hundredths: 37)
            _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 37,
                                                              recipeBytes: try RecipeEncoder.encode(drift)))
            let verification = try S05.verify(c.paths)
            #expect(verification.failed == ["V137-detailband-provenance"], "\(verification.failed)")
            try await c.store.close()
        }
    }

    @Test("The verifier's own S14 self-check (parser, V136 cases, V138 on a synthetic database, the operator oracle) agrees with the fixtures")
    func verifierSelfCheck() throws {
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s14_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }
}
