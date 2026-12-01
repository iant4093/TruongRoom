import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S20a store tests: develop batches (Paste, Sync, Reset, streamed Auto Tone)
/// planned from the persisted heads with the pure merge and the production strict codec, on real
/// catalogs created by the production factory. PhotoCatalogTests cannot import PhotoApplication,
/// so the chunk intent is written here in the documented form (S20 brief section 2.3), which is
/// what the independent verifier (V100/V101) reads.
enum S20a {
    struct Intent: Encodable {
        struct Chunk: Encodable {
            let count: Int
            let index: Int
        }

        struct Target: Encodable {
            let baseRevision: RevisionID
            let expectedGeneration: Int64
            let index: Int
            let newRevisionID: RevisionID
            let variant: VariantID
        }

        let action: String
        let batchID: BatchID
        let chunk: Chunk
        let eventLabel: String
        let items: [SettingsItemID]
        let label: String
        let scope: BatchScope
        let source: DevelopBatchValue.Source
        let targetCount: Int
        let targets: [Target]
        /// Test only: makes another intent for the same command ID.
        let salt: String?
    }

    /// One develop batch as its chunks share it.
    struct Batch {
        let batchID: BatchID
        let kind: DevelopBatchKind
        let items: Set<SettingsItemID>
        let source: DevelopBatchValue.Source
        /// The frozen source recipe; nil for Reset (each target's own baseline).
        let sourceRecipe: DevelopRecipe?
        let targetCount: Int
        let chunkCount: Int
        var scope: BatchScope = .selection

        var label: String { kind.batchLabel(count: targetCount, allItems: true) }
        var eventLabel: String { kind.eventLabel(count: targetCount, allItems: true) }

        func header() throws -> BatchHeader {
            BatchHeader(
                batchID: batchID, kind: kind.rawValue, role: .apply, field: DevelopBatchKind.field,
                value: try DevelopBatchValue(items: items, source: source).storedText(), sourceBatchID: nil, scope: scope,
                targetCount: targetCount, chunkCount: chunkCount, label: label
            )
        }
    }

    /// The exposure (hundredths) and decoder pin of a variant's head recipe.
    static func head(_ store: GRDBCatalogStore, _ variant: VariantID) async throws -> (hundredths: Int, decoder: String?, head: DevelopHead) {
        let head = try #require(try await store.developHeads(for: [variant]).first)
        let recipe = try StrictRecipeCodec().decode(head.recipe, ownerAssetID: head.assetID, context: .read)
        return (recipe.exposure.hundredths, recipe.providerConfig.decoderVersion, head)
    }

    /// A Sync (or Paste) batch whose source is the current head of `photo`.
    static func revisionBatch(
        _ c: S05.Catalog, kind: DevelopBatchKind = .sync, sourcePhoto photo: Int, targets: Int, chunkCount: Int = 1
    ) async throws -> Batch {
        let source = try await head(c.store, c.variants[photo]).head
        let recipe = try StrictRecipeCodec().decode(source.recipe, ownerAssetID: source.assetID, context: .read)
        return Batch(
            batchID: BatchID(), kind: kind, items: [.exposure],
            source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.revisionKind, variant: c.variants[photo], revision: source.head,
                                             recipeHash: source.recipeHash),
            sourceRecipe: recipe, targetCount: targets, chunkCount: chunkCount
        )
    }

    static func resetBatch(targets: Int) -> Batch {
        Batch(batchID: BatchID(), kind: .reset, items: [.exposure], source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.baselineKind),
              sourceRecipe: nil, targetCount: targets, chunkCount: 1)
    }

    /// One chunk over `variants` (item indices from `firstIndex`), based on their persisted heads.
    static func chunk(
        _ store: GRDBCatalogStore, _ batch: Batch, _ variants: [VariantID], chunkIndex: Int = 0, firstIndex: Int = 0,
        commandID: CommandID = CommandID(), salt: String? = nil
    ) async throws -> DevelopBatchChunk {
        let heads = Dictionary(uniqueKeysWithValues: try await store.developHeads(for: variants).map { ($0.variantID, $0) })
        let targets = try variants.enumerated().map { offset, variant in
            let head = try #require(heads[variant])
            return DevelopBatchTarget(itemIndex: firstIndex + offset, variantID: variant, baseRevisionID: head.head,
                                      expectedGeneration: head.generation, newRevisionID: RevisionID())
        }
        let intent = try CanonicalJSON.encode(Intent(
            action: batch.kind.rawValue, batchID: batch.batchID, chunk: .init(count: batch.chunkCount, index: chunkIndex),
            eventLabel: batch.eventLabel, items: batch.items.sorted(), label: batch.label, scope: batch.scope, source: batch.source,
            targetCount: batch.targetCount,
            targets: targets.map { Intent.Target(baseRevision: $0.baseRevisionID, expectedGeneration: $0.expectedGeneration.rawValue,
                                                 index: $0.itemIndex, newRevisionID: $0.newRevisionID, variant: $0.variantID) },
            salt: salt
        ))
        return DevelopBatchChunk(commandID: commandID, intent: intent, header: try batch.header(), chunkIndex: chunkIndex,
                                 eventLabel: batch.eventLabel, targets: targets)
    }

    /// The chunk's outcomes as the application computes them: the pure merge of the source's
    /// checked rows into each head, the photo's own pin when it has none, the write-time gate and
    /// the real SHA-256 (`override` replaces the source recipe of one photo: streamed Auto Tone).
    static func plans(
        _ c: S05.Catalog, _ batch: Batch, _ chunk: DevelopBatchChunk, override: [VariantID: DevelopRecipe] = [:]
    ) async throws -> [DevelopTargetPlan] {
        let heads = Dictionary(uniqueKeysWithValues: try await c.store.developHeads(for: chunk.targets.map(\.variantID)).map { ($0.variantID, $0) })
        var plans: [DevelopTargetPlan] = []
        for target in chunk.targets {
            let head = try #require(heads[target.variantID])
            let destination = try StrictRecipeCodec().decode(head.recipe, ownerAssetID: head.assetID, context: .read)
            let source: DevelopRecipe
            if let recipe = override[target.variantID] ?? batch.sourceRecipe {
                source = recipe
            } else {
                source = try StrictRecipeCodec().decode(try #require(head.baselineRecipe), ownerAssetID: head.assetID, context: .read)
            }
            switch SettingsMerge.merge(destination: destination, source: source, items: batch.items) {
            case .skipped(let reason):
                plans.append(DevelopTargetPlan(itemIndex: target.itemIndex, outcome: .skip(reason: reason.rawValue)))
            case .unchanged:
                plans.append(DevelopTargetPlan(itemIndex: target.itemIndex, outcome: .unchanged))
            case .merged(let merged, _):
                let pinned = merged.pinning(providerID: S05.pin.providerID, decoderVersion: S05.pin.decoderVersion)
                let bytes = try StrictRecipeCodec().encodeForWrite(pinned)
                plans.append(DevelopTargetPlan(itemIndex: target.itemIndex,
                                               outcome: .apply(recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace))))
            }
        }
        return plans
    }

    /// Commits the whole batch over `variants` in chunks of `size`; returns every acknowledgement.
    @discardableResult
    static func commit(_ c: S05.Catalog, _ batch: Batch, _ variants: [VariantID], size: Int = 500, upTo limit: Int? = nil) async throws
        -> [BatchChunkAcknowledgement] {
        var acknowledgements: [BatchChunkAcknowledgement] = []
        var first = 0
        for (index, start) in stride(from: 0, to: variants.count, by: size).enumerated() {
            if let limit, index >= limit { break }
            let slice = Array(variants[start..<min(start + size, variants.count)])
            let piece = try await Self.chunk(c.store, batch, slice, chunkIndex: index, firstIndex: first)
            let outcomes = try await Self.plans(c, batch, piece)
            acknowledgements.append(try await c.store.commitDevelopChunk(piece, plans: outcomes))
            first += slice.count
        }
        return acknowledgements
    }

    /// An Exposure edit of `photo` on its current head (Develop pins the decoder).
    @discardableResult
    static func edit(_ c: S05.Catalog, photo: Int, hundredths: Int) async throws -> EditAcknowledgement {
        let state = try await c.store.historyState(for: c.variants[photo])
        return try await c.store.commitRevision(try S05.edit(c, photo: photo, base: state.head, generation: state.generation.rawValue,
                                                             hundredths: hundredths))
    }

    /// The UI-test Auto double's value for a photo (the verifier's V100 replays the same rule).
    static func testAutoHundredths(_ variant: VariantID) -> Int {
        (Int(variant.networkOrderBytes[15]) % 41 - 20) * 5
    }
}
