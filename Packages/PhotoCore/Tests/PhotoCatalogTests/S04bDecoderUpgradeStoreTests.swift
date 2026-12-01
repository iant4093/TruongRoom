import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S04b: the `decoder.upgrade` chunk on real v4+ catalogs created by the production factory: a new
/// revision per changed photo whose recipe differs from its base only in the pin, one history
/// step with its label, the batch on the Library undo list, replay, refusals (another value, an
/// unpinned base, a stale head), Library undo/redo and Develop undo of one item. Every test ends
/// with the independent verifier (V01…, V144–V146).
@Suite("S04b store: decoder upgrade revisions, batch, replay, refusals, undo", .serialized)
struct S04bDecoderUpgradeStoreTests {
    static let codec = StrictRecipeCodec()
    static let provider = "apple.cirawfilter"

    struct Intent: Encodable {
        let batch: BatchID
        let chunk: Int
        let items: [String]
        let salt: String
    }

    /// Commits an exposure edit pinned to `version` on photo `index` (its first edit).
    static func pinnedEdit(_ c: S05.Catalog, _ index: Int, version: String, hundredths: Int = 25) async throws -> EditAcknowledgement {
        let asset = c.photos[index].assetID
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
            .with(exposure: try ExposureValue(hundredths: hundredths)).pinning(providerID: provider, decoderVersion: version)
        return try await c.store.commitRevision(try S05.edit(c, photo: index, base: c.photos[index].revisionID, generation: 0,
                                                            hundredths: hundredths, recipeBytes: try RecipeEncoder.encode(recipe)))
    }

    /// One chunk re-pinning every listed photo to `to` (a photo whose head is not pinned to `from`
    /// is an unchanged target), planned from the persisted heads as the main actor plans it.
    static func chunk(
        _ c: S05.Catalog, _ variants: [VariantID], from: String, to: String, batchID: BatchID = BatchID(), commandID: CommandID = CommandID(),
        mutate: ((DevelopRecipe) -> DevelopRecipe)? = nil, salt: String = ""
    ) async throws -> DecoderUpgradeChunk {
        let heads = try await S05a.heads(c.store, variants)
        var targets: [DecoderUpgradeTarget] = []
        for (index, variant) in variants.enumerated() {
            let head = try #require(heads[variant])
            let state = try await c.store.historyState(for: variant)
            let recipe = try codec.decode(state.headRecipe, ownerAssetID: state.assetID, context: .read)
            var bytes: Data?
            var hash: SHA256Digest?
            if recipe.providerConfig.isPinned, recipe.providerConfig.decoderVersion == from {
                var upgraded = recipe.repinned(providerID: provider, decoderVersion: to)
                if let mutate { upgraded = mutate(upgraded) }
                let encoded = try RecipeEncoder.encode(upgraded)
                bytes = encoded
                hash = try S03.sha256(encoded, workspace: c.workspace)
            }
            targets.append(DecoderUpgradeTarget(
                itemIndex: index, variantID: variant, baseRevisionID: head.head, expectedGeneration: head.generation, newRevisionID: RevisionID(),
                recipe: bytes, recipeHash: hash, eventLabel: DecoderUpgradeText.historyLabel(from: from, to: to)
            ))
        }
        let header = BatchHeader(
            batchID: batchID, kind: BatchKindName.decoderUpgrade, role: .apply, field: DecoderUpgradeText.batchField,
            value: DecoderUpgradeText.batchValue, sourceBatchID: nil, scope: variants.count == 1 ? .active : .selection,
            targetCount: variants.count, chunkCount: 1, label: DecoderUpgradeText.batchLabel(targets: [to], count: variants.count)
        )
        let intent = try CanonicalJSON.encode(Intent(batch: batchID, chunk: 0, items: targets.map {
            "\($0.itemIndex):\($0.variantID):\($0.baseRevisionID):\($0.newRevisionID):\($0.recipeHash?.hex ?? "-")"
        }, salt: salt))
        return DecoderUpgradeChunk(commandID: commandID, intent: intent, header: header, chunkIndex: 0, targets: targets)
    }

    static func pin(_ c: S05.Catalog, _ variant: VariantID) async throws -> String? {
        let state = try await c.store.historyState(for: variant)
        let recipe = try codec.decode(state.headRecipe, ownerAssetID: state.assetID, context: .read)
        return recipe.providerConfig.isPinned ? recipe.providerConfig.decoderVersion : nil
    }

    static func expectVerified(_ c: S05.Catalog) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1500))")
        for id in ["V144-decoder-upgrade-only-pin", "V145-decoder-upgrade-batches", "V146-no-silent-decoder-change"] {
            #expect(verification.output.contains(id), "\(id) ran")
        }
    }

    @Test("Two photos pinned 8 → 9: one revision each (only the pin differs), one history step, the batch on the Library undo list; an unpinned photo is unchanged; the old revisions are untouched")
    func upgrade() async throws {
        let c = try await S05.catalog("s04b-upgrade", photos: 3)
        defer { c.workspace.remove() }
        let a = try await Self.pinnedEdit(c, 0, version: "8")
        let b = try await Self.pinnedEdit(c, 1, version: "8", hundredths: -40)
        let oldBytes = try await c.store.revisionRecord(a.revisionID)?.recipe
        let chunk = try await Self.chunk(c, c.variants, from: "8", to: "9")
        let ack = try await c.store.commitDecoderUpgradeChunk(chunk)
        #expect(!ack.replayed)
        #expect(ack.result.items.map(\.status) == [.applied, .applied, .unchanged])
        for (index, base) in [(0, a), (1, b)] {
            let state = try await c.store.historyState(for: c.variants[index])
            #expect(state.head == chunk.targets[index].newRevisionID && state.generation.rawValue == 2)
            #expect(state.undo?.target == base.revisionID && state.undo?.label == "Update to Apple RAW decoder 9 (from 8)")
            let upgraded = try Self.codec.decode(state.headRecipe, ownerAssetID: state.assetID, context: .read)
            let previous = try Self.codec.decode(try #require(try await c.store.revisionRecord(base.revisionID)?.recipe),
                                                 ownerAssetID: state.assetID, context: .read)
            #expect(upgraded.providerConfig.decoderVersion == "9" && upgraded.differsOnlyInProviderConfig(from: previous))
        }
        #expect(try await Self.pin(c, c.variants[2]) == nil, "the unpinned photo keeps following the default")
        #expect(try await c.store.revisionRecord(a.revisionID)?.recipe == oldBytes, "the old revision is never rewritten")
        let state = try await c.store.libraryUndoState()
        #expect(state.undo?.batchID == chunk.header.batchID && state.undo?.kind == BatchKindName.decoderUpgrade)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'decoder.upgrade'") == 1)
        #expect(try await S05.count(c.store, "history_events", where: "label = 'Update to Apple RAW decoder 9 (from 8)' AND action = 'edit'") == 2)
        // Replay: the same command and intent return the recorded outcome; another intent is refused.
        let replay = try await c.store.commitDecoderUpgradeChunk(chunk)
        #expect(replay.replayed && replay.result == ack.result)
        await #expect(throws: PhotoError.self) {
            _ = try await c.store.commitDecoderUpgradeChunk(DecoderUpgradeChunk(
                commandID: chunk.commandID, intent: Data("{}".utf8), header: chunk.header, chunkIndex: 0, targets: chunk.targets
            ))
        }
        try await Self.expectVerified(c)
    }

    @Test("Refused with nothing written: another value with the pin, an unpinned base, a stale head")
    func refusals() async throws {
        let c = try await S05.catalog("s04b-refusals", photos: 2)
        defer { c.workspace.remove() }
        _ = try await Self.pinnedEdit(c, 0, version: "8")
        let revisions = try await S05.count(c.store, "revisions")
        // A value changes too: the upgrade may change only the pin.
        let sneaky = try await Self.chunk(c, [c.variants[0]], from: "8", to: "9") { $0.with(exposure: .zero) }
        do {
            _ = try await c.store.commitDecoderUpgradeChunk(sneaky)
            Issue.record("a value change was accepted")
        } catch let error as PhotoError {
            #expect(error.code == .invalidInput)
        }
        // An unpinned base (the baseline): forged bytes pinned to 9.
        let baseline = try await Self.chunk(c, [c.variants[1]], from: "8", to: "9")
        let forged = try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: c.photos[1].assetID), exposure: .zero)
            .pinning(providerID: Self.provider, decoderVersion: "9"))
        let target = baseline.targets[0]
        let forgedChunk = DecoderUpgradeChunk(
            commandID: CommandID(), intent: baseline.intent, header: baseline.header, chunkIndex: 0,
            targets: [DecoderUpgradeTarget(itemIndex: 0, variantID: target.variantID, baseRevisionID: target.baseRevisionID,
                                           expectedGeneration: target.expectedGeneration, newRevisionID: target.newRevisionID, recipe: forged,
                                           recipeHash: try S03.sha256(forged, workspace: c.workspace), eventLabel: target.eventLabel)]
        )
        do {
            _ = try await c.store.commitDecoderUpgradeChunk(forgedChunk)
            Issue.record("an unpinned base was re-pinned")
        } catch let error as PhotoError {
            #expect(error.code == .invalidInput)
        }
        // A stale head (planned, then the photo was edited again).
        let stale = try await Self.chunk(c, [c.variants[0]], from: "8", to: "9")
        let head = try await c.store.historyState(for: c.variants[0])
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: head.head, generation: head.generation.rawValue, hundredths: 40,
                                                          recipeBytes: try RecipeEncoder.encode(DevelopRecipe(
                                                              baseline: BaselineRecipe(sourceAssetID: c.photos[0].assetID), exposure: .zero)
                                                              .with(exposure: try ExposureValue(hundredths: 40))
                                                              .pinning(providerID: Self.provider, decoderVersion: "8"))))
        do {
            _ = try await c.store.commitDecoderUpgradeChunk(stale)
            Issue.record("a stale chunk was accepted")
        } catch let error as PhotoError {
            #expect(error.code == .staleGeneration)
        }
        #expect(try await S05.count(c.store, "revisions") == revisions + 1, "only the later edit was written")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'decoder.upgrade'") == 0)
        try await Self.expectVerified(c)
    }

    @Test("Library ⌘Z reverts the whole upgrade, ⇧⌘Z reapplies it; Develop ⌘Z undoes one photo's step")
    func undoRedo() async throws {
        let c = try await S05.catalog("s04b-undo", photos: 2)
        defer { c.workspace.remove() }
        let a = try await Self.pinnedEdit(c, 0, version: "7")
        let b = try await Self.pinnedEdit(c, 1, version: "7")
        let chunk = try await Self.chunk(c, c.variants, from: "7", to: "9")
        _ = try await c.store.commitDecoderUpgradeChunk(chunk)
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        #expect(try await c.store.historyState(for: c.variants[0]).head == a.revisionID)
        #expect(try await c.store.historyState(for: c.variants[1]).head == b.revisionID)
        #expect(try await Self.pin(c, c.variants[0]) == "7")
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .redo))
        #expect(try await Self.pin(c, c.variants[0]) == "9")
        #expect(try await Self.pin(c, c.variants[1]) == "9")
        // Develop ⌘Z of photo 1 only.
        let state = try await c.store.historyState(for: c.variants[1])
        _ = try await c.store.moveHead(try S05.move(c, photo: 1, .undo, from: state.head, to: b.revisionID, generation: state.generation.rawValue))
        #expect(try await Self.pin(c, c.variants[1]) == "7")
        #expect(try await Self.pin(c, c.variants[0]) == "9")
        try await Self.expectVerified(c)
    }
}
