import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S10 catalog half: the strict codec maps `presence` v1 and `colorMixer` v1 (U-REC3), the
/// single revision-insert path stores them with graph version 3 and **no schema change**, a
/// stored-but-inert mixer survives the catalog (T-RECIPE-ID), and the independent verifier's
/// V150–V152 accept a history of S10 commands.
@Suite("S10 catalog: presence and colorMixer recipes, no migration, V150–V152", .serialized)
struct S10CatalogTests {
    struct Golden: Decodable {
        struct Presence: Decodable {
            let saturation: Int
            let vibrance: Int
        }

        struct Mixer: Decodable {
            let mode: String
            let hue: [Int]
            let saturation: [Int]
            let luminance: [Int]
            let gray: [Int]
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let exposureHundredths: Int
            let tone: S09CatalogTests.Golden.Tone
            let presence: Presence
            let mixer: Mixer
            let kinds: [String]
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

    /// The intent of an S10 edit as the app writes it where the verifier reads it: the patch.
    struct ColorIntent: Encodable {
        let action = "edit"
        let base: RevisionID
        let expectedGeneration: Int64
        let newRevision: RevisionID
        let patch: EditPatch
        let variant: VariantID
    }

    // MARK: Codec

    @Test("U-REC3: every golden S10 recipe decodes to its values, re-encodes to its exact bytes and passes the write gate")
    func goldenRoundTrip() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s10-golden.json"))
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
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): passes the write-time gate")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name)")
        }
    }

    @Test("Every S10 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity) and is invalid at write unless ok")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: S09CatalogTests.fixture("recipes/s10-seed-expect.json"))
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

    @Test("The write gate: S10 operations are graph-3 operations; a stored-but-inert mixer is written and read back")
    func writeGate() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let presence = try PresenceValues(saturation: -3, vibrance: 11)
        // On a graph-1 recipe an S10 operation is not a recipe at all (the edit path always upgrades).
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(presence: presence)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.presence])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
        // T-RECIPE-ID: a B&W mix stored in Color, and HSL values stored in Black & White.
        let storedGray = v3.with(colorMixer: ColorMixerValues.identity.with(.gray, .orange, 40))
        #expect(storedGray.colorMixer.isRenderIdentity && !storedGray.colorMixer.isRecipeIdentity)
        let grayBytes = try codec.encodeForWrite(storedGray)
        let reopened = try codec.decode(grayBytes, ownerAssetID: asset, context: .read)
        #expect(reopened == storedGray && reopened.colorMixer[.gray, .orange] == 40, "the stored value survives a reopen")
        let storedHSL = v3.with(colorMixer: ColorMixerValues.identity.with(.hue, .red, 10).with(mode: .grayscale))
        #expect(try codec.decode(try codec.encodeForWrite(storedHSL), ownerAssetID: asset, context: .read).colorMixer[.hue, .red] == 10)
        // Back to every default: the operation leaves the recipe, the bytes are the plain graph-3 recipe.
        let cleared = storedGray.with(colorMixer: .identity).with(presence: .identity)
        #expect(!String(decoding: try codec.encodeForWrite(cleared), as: UTF8.self).contains("colorMixer"))
    }

    // MARK: Store

    static func colorCommit(
        _ c: S05.Catalog, photo: Int, base: RevisionID, generation: Int64, recipe: DevelopRecipe, patch: EditPatch,
        action: HistoryAction = .edit, kind: String? = nil, label: String? = nil
    ) throws -> RevisionCommit {
        let registration = c.photos[photo]
        let bytes = try RecipeEncoder.encode(recipe)
        let newRevision = RevisionID()
        let intent = try CanonicalJSON.encode(ColorIntent(
            base: base, expectedGeneration: generation, newRevision: newRevision, patch: patch, variant: registration.variantID
        ))
        return RevisionCommit(
            commandID: CommandID(), kind: kind ?? patch.commandKind, intent: intent, variantID: registration.variantID, baseRevisionID: base,
            expectedGeneration: try VariantGeneration(generation), newRevisionID: newRevision, historyEventID: HistoryEventID(),
            action: action, label: label ?? patch.historyLabel, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace),
            completesGesture: nil, provenance: CommandProvenance(osRawIdentity: "27A1")
        )
    }

    @Test("No migration: Presence, mixer, treatment and targeted revisions commit on the existing schema at graph 3; the verifier's V150–V152 pass")
    func colorRevisions() async throws {
        let c = try await S05.catalog("s10-color-revisions", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let schemaBefore = try await c.store.pool.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") }
        // Each step is one patch on the previous recipe, as the durable path builds it (pinned, graph 3).
        let patches: [EditPatch] = [
            .setPresence(.vibrance, 11),
            .setPresence(.saturation, -3),
            .setMixer(.saturation, .orange, -20),
            .setTreatment(.grayscale),
            .setMixer(.gray, .orange, 40),
            .setTreatment(.color),
            .applyTargeted(TargetedMixerChange(field: .saturation, dominant: .orange,
                                               values: [MixerBandValue(band: .red, value: 5), MixerBandValue(band: .orange, value: 0)])),
            .resetMixer(.saturation),
        ]
        var recipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        var base = photo.revisionID
        var revisions: [RevisionID] = []
        for (index, patch) in patches.enumerated() {
            recipe = patch.applied(to: recipe)
            let commit = try Self.colorCommit(c, photo: 0, base: base, generation: Int64(index), recipe: recipe, patch: patch)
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
        #expect(versions == [1] + [Int64](repeating: 3, count: patches.count), "the baseline stays graph 1; S10 revisions are graph 3")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.presence'") == 2)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.mixer'") == 4)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.treatment'") == 2)

        // Develop reads the head back, strictly decoded: after the reset only the B&W mix remains,
        // stored in Color (T-RECIPE-ID through the catalog).
        let record = try #require(try await c.store.developSource(for: photo.variantID))
        #expect(record.recipe == recipe && record.recipeFailure == nil)
        #expect(record.recipe?.colorMixer.mode == .color && record.recipe?.colorMixer[.gray, .orange] == 40)
        #expect(record.recipe?.colorMixer.isRenderIdentity == true && record.recipe?.operationKinds == [.presence, .colorMixer])
        // History names the steps; undo walks them one by one.
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == "Reset Saturation" && state.undo?.target == revisions[patches.count - 2])
        let undo = try S05.move(c, photo: 0, .undo, from: base, to: revisions[patches.count - 2], generation: Int64(patches.count))
        _ = try await c.store.moveHead(undo)
        let afterUndo = try await c.store.historyState(for: photo.variantID)
        #expect(afterUndo.undo?.label == "Targeted: Orange Saturation" && afterUndo.redo?.label == "Reset Saturation")
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? AND action = 'edit' ORDER BY sequence",
                                arguments: [StoredValues.blob(photo.variantID)])
        }
        #expect(labels == ["Vibrance", "Saturation", "Orange Saturation", "Treatment: Black & White", "Orange B&W Mix", "Treatment: Color",
                           "Targeted: Orange Saturation", "Reset Saturation"])

        // The independent verifier accepts the catalog: V33 strict recipes with presence and colorMixer,
        // V39 the new kinds, V74 graph_version, V76/V77, and V150–V152.
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        // (That V150 and V151 really run on such a catalog is shown by `verifierFindsFaults` below.)
        try await c.store.close()
    }

    @Test("The verifier finds an S10 command whose recipe is not its patch (V150) or whose label is not its patch's (V151)")
    func verifierFindsFaults() async throws {
        let c = try await S05.catalog("s10-verifier-faults", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let base = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        // The intent says Vibrance +11, the recipe also carries a mixer value; the label is another row's.
        let recipe = base.with(presence: try PresenceValues(vibrance: 11)).with(colorMixer: ColorMixerValues.identity.with(.hue, .red, 1))
        let commit = try Self.colorCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                          patch: .setPresence(.vibrance, 11), label: "Saturation")
        _ = try await c.store.commitRevision(commit)
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed)
        #expect(verification.failed.contains("V150-color-edit-patches") && verification.failed.contains("V151-color-edit-labels"),
                "\(verification.failed)")
        try await c.store.close()
    }

    @Test("A recovered S10 gesture is one revision with its 'Recovered …' label through the same insert path")
    func recoveredStep() async throws {
        let c = try await S05.catalog("s10-recovered", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let baseRecipe = try S05.recipe(asset: photo.assetID, hundredths: 0).upgradedToCurrentGraph()
        let recipe = EditPatch.setMixer(.saturation, .orange, 25).applied(to: baseRecipe)
        let label = HistoryLabels.recovered(HistoryLabels.gestureLabel(from: baseRecipe, to: recipe))
        #expect(label == "Recovered Orange Saturation (not saved before quit)")
        let commit = try Self.colorCommit(c, photo: 0, base: photo.revisionID, generation: 0, recipe: recipe,
                                          patch: .setMixer(.saturation, .orange, 25), action: .recover, kind: EditCommandKind.recover, label: label)
        _ = try await c.store.commitRevision(commit)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == label && state.undo?.target == photo.revisionID, "⌘Z removes it")
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(verification.failed) \(verification.output)")
        try await c.store.close()
    }
}
