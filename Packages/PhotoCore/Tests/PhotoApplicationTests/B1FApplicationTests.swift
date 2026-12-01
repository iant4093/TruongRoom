import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// Reads the rendered-file provider configuration (`provider`, `version`; S19d-1), which the
/// shared ``FakeRecipeCodec`` does not know, and Exposure; every other recipe goes to that fake.
struct B1FRenderedCodec: RecipeCodec {
    func decode(_ bytes: Data, ownerAssetID: AssetID, context: RecipeDecodeContext) throws(PhotoError) -> DevelopRecipe {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              object["sourceAssetID"] as? String == ownerAssetID.description,
              let provider = object["providerConfig"] as? [String: Any], provider["provider"] != nil
        else { return try FakeRecipeCodec().decode(bytes, ownerAssetID: ownerAssetID, context: context) }
        var hundredths = 0
        for operation in object["operations"] as? [[String: Any]] ?? [] where operation["id"] as? String == "exposure" {
            if let params = operation["params"] as? [String: Any], let ev = params["ev"] as? Double { hundredths = Int((ev * 100).rounded()) }
        }
        return DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: ownerAssetID, providerConfig: .rendered()),
                             exposure: .clamping(hundredths: hundredths))
    }
}

/// Batch B1-F integration: S20a develop batches with S19d-1 rendered sources; S20b's History rows
/// with S20c's virtual copies and S19c's metadata steps.
@Suite("Batch B1-F application: develop batches on rendered files; History row kinds")
struct B1FApplicationTests {
    static func head(_ variant: VariantID, asset: AssetID) throws -> DevelopHead {
        let bytes = Data("{}".utf8)
        return DevelopHead(variantID: variant, assetID: asset, head: RevisionID(), generation: try VariantGeneration(0), recipe: bytes,
                           recipeHash: FakeDigester.digest(bytes), baselineRevision: nil, baselineRecipe: nil)
    }

    @Test("A synced JPEG is written with its own rendered configuration and no inspection, also when its original is offline; a camera RAW without a pin still needs one")
    func renderedTargetsNeedNoPin() async throws {
        let asset = AssetID()
        let variant = VariantID()
        // No pin can be resolved for this photo (as when its original is offline).
        let pins = FakePinResolver(unresolved: [variant])
        let head = try Self.head(variant, asset: asset)
        let rendered = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .rendered)), exposure: .zero)
        #expect(!rendered.providerConfig.isPinned && !rendered.providerConfig.needsDecoderPin, "a rendered recipe is never pinned and never needs a pin")
        let plan = await SettingsChunkPlanner.finish(
            itemIndex: 0, recipe: rendered.with(exposure: .clamping(hundredths: 70)), head: head, notes: [], codec: B1FRenderedCodec(),
            digester: FakeDigester(), pins: pins
        )
        guard case .apply(let bytes, let hash) = plan.outcome else {
            Issue.record("a rendered target must be applied, got \(plan.outcome)")
            return
        }
        #expect(pins.requests.isEmpty, "nothing is inspected for a rendered file")
        #expect(hash == FakeDigester.digest(bytes))
        let written = try B1FRenderedCodec().decode(bytes, ownerAssetID: asset, context: .read)
        #expect(written.providerConfig == .rendered() && written.exposure.hundredths == 70)

        // The rule for camera RAW files is unchanged: an unpinned destination asks for its own pin
        // and is skipped with the reason when the original cannot be inspected.
        let raw = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero).with(exposure: .clamping(hundredths: 70))
        let rawPlan = await SettingsChunkPlanner.finish(
            itemIndex: 1, recipe: raw, head: head, notes: [], codec: FakeRecipeCodec(), digester: FakeDigester(), pins: pins
        )
        #expect(rawPlan.outcome == .skip(reason: SettingsSkipReason.decoderUnresolved.rawValue))
        #expect(pins.requests == [variant])
    }

    static func rowKind(_ action: String) throws -> HistoryRowKind {
        HistoryRowKind(HistoryRow(
            revisionID: RevisionID(), parentRevisionID: nil, sequence: try CommandSequence(1), actionName: action, label: "Step",
            state: .current, recipeHash: FakeDigester.digest(Data())
        ))
    }

    @Test("S20b with S20c and S19c: every action that creates a revision has its own History row kind; a virtual copy's first step and a metadata step are named as what they are")
    func historyRowKinds() throws {
        let creating: [HistoryAction] = [.importBaseline, .edit, .recover, .snapshotApply, .metadata, .variantCreate]
        let kinds = try creating.map { try Self.rowKind($0.rawValue) }
        #expect(Set(kinds).count == creating.count && !kinds.contains(.other), "\(kinds)")
        let copy = try Self.rowKind("variant.create")
        #expect(copy == .virtualCopy && copy.spokenName == "virtual copy step")
        // S19c's title, caption and keyword changes of a photo are `metadata` events, like a rating.
        let metadata = try Self.rowKind(HistoryAction.metadata.rawValue)
        #expect(metadata == .metadata && metadata.spokenName == "metadata step")
        let newer = try Self.rowKind("somethingNewer")
        #expect(newer == .other && newer.spokenName == "step", "an action a newer build wrote is still a row")
    }
}
