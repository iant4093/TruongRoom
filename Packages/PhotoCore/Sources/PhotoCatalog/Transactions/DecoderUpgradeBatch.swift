import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S04b: **`decoder.upgrade`** (an applied batch; Develop's command is a batch of one) on schema 4
/// catalogs. One chunk (≤500 targets) is one command and one writer transaction:
/// 1. `CommandLedger.replay`: the same command ID and intent returns the recorded result; the
///    same ID with another intent is `invalidInput`.
/// 2. Per target, the head and generation must equal the intent's, otherwise `staleGeneration`
///    rolls back the whole chunk (revisions are immutable: the head names the base recipe).
///    A target without new bytes is `unchanged` (no revision, no event).
/// 3. Each new recipe is decoded strictly and must equal its base except for the provider
///    configuration, which must be a pin of another version (`invalidInput` otherwise): the
///    upgrade changes nothing but the decoder, and never rewrites an existing revision.
/// 4. The command row, then chunk 0 inserts the `batches` row, pushes it on the Library undo list
///    and clears the Library redo list (exactly as `metadata.set`).
/// 5. Each changing target gets a new revision through ``RevisionWriter`` (the single insert
///    path): the new bytes, the base's artifacts, `parent` = base, an `action='edit'` history
///    event with its label, the head advanced, the variant's redo stack cleared. Then one
///    `batch_items` row per target.
/// Library ⌘Z / ⇧⌘Z of it is the generic `batch.undo` / `batch.redo` (``BatchTransactions/commitMove``).
extension BatchTransactions {
    static let decoderUpgradeCodec = StrictRecipeCodec()

    static func commitDecoderUpgrade(_ db: Database, _ chunk: DecoderUpgradeChunk) throws -> BatchChunkAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: EditCommandKind.decoderUpgrade, intent: chunk.intent) {
            return try acknowledgement(recorded, commandID: chunk.commandID, batchID: chunk.header.batchID)
        }
        let header = chunk.header
        guard header.kind == BatchKindName.decoderUpgrade, header.role == .apply, header.sourceBatchID == nil,
              header.field == DecoderUpgradeText.batchField, header.value == DecoderUpgradeText.batchValue
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "decoder.upgrade header is not a decoder upgrade")
        }
        try validateShape(header, chunkIndex: chunk.chunkIndex, indices: chunk.targets.map(\.itemIndex),
                          variants: chunk.targets.map(\.variantID), commandID: chunk.commandID)

        struct Planned {
            let target: DecoderUpgradeTarget
            let changes: Bool
        }
        var planned: [Planned] = []
        planned.reserveCapacity(chunk.targets.count)
        for target in chunk.targets {
            let head = try VariantHeadQuery.head(db, variant: target.variantID)
            guard head.revision == target.baseRevisionID, head.generation == target.expectedGeneration else {
                throw PhotoError(
                    .staleGeneration, retryability: .permanent, commandID: chunk.commandID,
                    safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(target.expectedGeneration.rawValue))"
                )
            }
            guard let row = try Row.fetchOne(
                db, sql: "SELECT recipe, recipe_hash FROM revisions WHERE revision_id = ? AND variant_id = ?",
                arguments: [StoredValues.blob(head.revision), StoredValues.blob(target.variantID)]
            ) else {
                throw PhotoError(.integrityFailure, commandID: chunk.commandID, safeDiagnostic: "base revision is missing")
            }
            let baseHash = try StoredValues.digest(row["recipe_hash"], column: "recipe_hash")
            guard let bytes = target.recipe else {
                guard target.recipeHash == nil else {
                    throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a recipe hash without recipe bytes")
                }
                planned.append(Planned(target: target, changes: false))
                continue
            }
            guard let newHash = target.recipeHash, newHash != baseHash else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "an upgrade target without a new recipe hash")
            }
            let base = try decoderUpgradeCodec.decode(row["recipe"], ownerAssetID: head.assetID, context: .read)
            let upgraded = try decoderUpgradeCodec.decode(bytes, ownerAssetID: head.assetID, context: .write)
            guard upgraded.providerConfig.isPinned, base.providerConfig.isPinned,
                  upgraded.providerConfig.decoderVersion != base.providerConfig.decoderVersion
                    || upgraded.providerConfig.providerID != base.providerConfig.providerID,
                  upgraded.differsOnlyInProviderConfig(from: base)
            else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID,
                                 safeDiagnostic: "a decoder upgrade may change only a pinned decoder to another pinned decoder")
            }
            planned.append(Planned(target: target, changes: true))
        }
        let outcomes: [BatchItemOutcome] = try planned.map { item in
            let advanced = try item.target.expectedGeneration.next().rawValue
            return BatchItemOutcome(
                itemIndex: item.target.itemIndex, variantID: item.target.variantID, status: item.changes ? .applied : .unchanged,
                beforeRevision: item.target.baseRevisionID,
                afterRevision: item.changes ? item.target.newRevisionID : item.target.baseRevisionID,
                generation: item.changes ? advanced : item.target.expectedGeneration.rawValue
            )
        }
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: EditCommandKind.decoderUpgrade, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(BatchChunkResult(batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes))
        }
        try recordBatch(db, header, chunkIndex: chunk.chunkIndex, sequence: sequence, commandID: chunk.commandID)
        if chunk.chunkIndex == 0 {
            try db.execute(sql: "DELETE FROM library_undo_entries WHERE stack = 'redo'")
            try push(db, header.batchID, on: "undo")
        }
        for item in planned where item.changes {
            guard let bytes = item.target.recipe, let hash = item.target.recipeHash else { continue }
            let base = item.target.baseRevisionID
            let commit = RevisionCommit(
                commandID: chunk.commandID, kind: EditCommandKind.decoderUpgrade, intent: chunk.intent, variantID: item.target.variantID,
                baseRevisionID: base, expectedGeneration: item.target.expectedGeneration, newRevisionID: item.target.newRevisionID,
                historyEventID: HistoryEventID(), action: .edit, label: item.target.eventLabel, recipe: bytes, recipeHash: hash,
                artifacts: try RevisionWriter.artifacts(db, of: base)
            )
            _ = try RevisionWriter.insertAndAdvance(db, commit, sequence: sequence)
        }
        for (item, outcome) in zip(planned, outcomes) {
            try insertItem(db, batch: header.batchID, outcome: outcome, commandID: chunk.commandID, expected: item.target.expectedGeneration)
        }
        return BatchChunkAcknowledgement(
            commandID: chunk.commandID, sequence: sequence,
            result: BatchChunkResult(batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes),
            replayed: false
        )
    }
}
