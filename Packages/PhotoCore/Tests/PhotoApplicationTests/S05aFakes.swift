import Foundation
import PhotoContracts
import PhotoDomain

/// S05a: the in-memory store's batch semantics (S05a brief section 2.5 and option A of section
/// 3), for the facade tests. The real store is tested in PhotoCatalogTests (T5–T12).
extension FakeEditStore: BatchStore {
    func commitMetadataChunk(_ chunk: MetadataSetChunk) async throws -> BatchChunkAcknowledgement {
        await passGate()
        return try withLock {
            if let recorded = batchCommands[chunk.commandID] {
                guard recorded.intent == chunk.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return BatchChunkAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            if let failure = injectedFailure() { throw failure }
            for target in chunk.targets {
                guard let variant = variants[target.variantID], variant.head == target.baseRevisionID,
                      variant.generation == target.expectedGeneration.rawValue
                else { throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale") }
            }
            sequence += 1
            var outcomes: [BatchItemOutcome] = []
            var records: [BatchItemRecord] = []
            for target in chunk.targets {
                var variant = variants[target.variantID]!
                let base = revisions[variant.head]!
                if chunk.value.holds(in: base.metadata) {
                    outcomes.append(BatchItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: .unchanged,
                                                     beforeRevision: base.id, afterRevision: base.id, generation: variant.generation))
                    records.append(BatchItemRecord(itemIndex: target.itemIndex, variantID: target.variantID, status: .unchanged,
                                                   beforeRevision: base.id, afterRevision: base.id, beforeMetadata: base.metadata,
                                                   afterMetadata: base.metadata))
                    continue
                }
                let metadata = chunk.value.applied(to: base.metadata)
                revisions[target.newRevisionID] = Revision(id: target.newRevisionID, parent: base.id, recipe: base.recipe, hash: base.hash,
                                                           label: chunk.eventLabel, sequence: sequence, metadata: metadata, action: "metadata")
                revisionVariant[target.newRevisionID] = target.variantID
                variant.head = target.newRevisionID
                variant.generation += 1
                variant.redo = []
                variants[target.variantID] = variant
                outcomes.append(BatchItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: .applied,
                                                 beforeRevision: base.id, afterRevision: target.newRevisionID, generation: variant.generation))
                records.append(BatchItemRecord(itemIndex: target.itemIndex, variantID: target.variantID, status: .applied,
                                               beforeRevision: base.id, afterRevision: target.newRevisionID, beforeMetadata: base.metadata,
                                               afterMetadata: metadata))
            }
            if chunk.chunkIndex == 0 {
                batches[chunk.header.batchID] = (chunk.header, sequence)
                undoList.append(chunk.header.batchID)
                redoList = []
            }
            batchItemRecords[chunk.header.batchID, default: []] += records
            let ack = BatchChunkAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(sequence),
                result: BatchChunkResult(batchID: chunk.header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence, items: outcomes),
                replayed: false
            )
            batchCommands[chunk.commandID] = (chunk.intent, ack)
            return ack
        }
    }

    func commitBatchMoveChunk(_ chunk: BatchMoveChunk) async throws -> BatchChunkAcknowledgement {
        await passGate()
        return try withLock {
            if let recorded = batchCommands[chunk.commandID] {
                return BatchChunkAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            if let failure = injectedFailure() { throw failure }
            guard let source = chunk.header.sourceBatchID else { throw PhotoError(.invalidInput, safeDiagnostic: "no source") }
            let undo = chunk.header.role == .undo
            if chunk.chunkIndex == 0 {
                guard (undo ? undoList.last : redoList.last) == source else { throw PhotoError(.invalidInput, safeDiagnostic: "not on top") }
            }
            sequence += 1
            var outcomes: [BatchItemOutcome] = []
            for item in chunk.items {
                guard var variant = variants[item.variantID], variant.head == item.head, variant.generation == item.expectedGeneration.rawValue else {
                    throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale")
                }
                switch item.action {
                case .revert:
                    variant.redo.append(item.head)
                case .reapply:
                    guard variant.redo.last == item.target else { throw PhotoError(.invalidInput, safeDiagnostic: "not redo top") }
                    variant.redo.removeLast()
                case .skip, .conflict:
                    outcomes.append(BatchItemOutcome(itemIndex: item.itemIndex, variantID: item.variantID, status: item.action.status,
                                                     beforeRevision: item.head, afterRevision: item.head, generation: variant.generation))
                    continue
                }
                variant.head = item.target
                variant.generation += 1
                variants[item.variantID] = variant
                outcomes.append(BatchItemOutcome(itemIndex: item.itemIndex, variantID: item.variantID, status: item.action.status,
                                                 beforeRevision: item.head, afterRevision: item.target, generation: variant.generation))
            }
            var definition: DefinitionStatus?
            if chunk.chunkIndex == 0 {
                batches[chunk.header.batchID] = (chunk.header, sequence)
                if undo {
                    undoList.removeLast()
                    redoList.append(source)
                } else {
                    redoList.removeLast()
                    undoList.append(source)
                }
                // S19c: the keyword definition of the source moves with the first chunk.
                definition = definitionMove?(source, undo)
            }
            let ack = BatchChunkAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(sequence),
                result: BatchChunkResult(batchID: chunk.header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence, items: outcomes,
                                         definition: definition),
                replayed: false
            )
            batchCommands[chunk.commandID] = (chunk.intent, ack)
            return ack
        }
    }

    func metadataHeads(for ids: [VariantID]) async throws -> [VariantMetadataHead] {
        try withLock {
            try ids.compactMap { id in
                guard let variant = variants[id], let head = revisions[variant.head] else { return nil }
                return VariantMetadataHead(variantID: id, head: variant.head, generation: try VariantGeneration(variant.generation),
                                           metadata: head.metadata, recipeHash: head.hash, redoTop: variant.redo.last)
            }
        }
    }

    func libraryUndoState() async throws -> LibraryUndoState {
        try withLock {
            func summary(_ id: BatchID?) throws -> BatchSummary? {
                guard let id, let batch = batches[id] else { return nil }
                return BatchSummary(
                    batchID: id, kind: batch.header.kind, field: batch.header.field, value: batch.header.value, scope: batch.header.scope,
                    label: batch.header.label, targetCount: batch.header.targetCount, itemCount: batchItemRecords[id]?.count ?? 0,
                    firstSequence: try CommandSequence(batch.firstSequence), definitionOnly: definitionOnlyBatches.contains(id)
                )
            }
            if let unsupportedUndoTop {
                return LibraryUndoState(undo: nil, redo: try summary(redoList.last), undoUnsupported: unsupportedUndoTop)
            }
            return LibraryUndoState(undo: try summary(undoList.last), redo: try summary(redoList.last))
        }
    }

    func batchItems(_ batchID: BatchID) async throws -> [BatchItemRecord] {
        withLock { batchItemRecords[batchID] ?? [] }
    }

    // MARK: Test reads

    func metadata(_ variant: VariantID) -> PhotoMetadata? {
        withLock { variants[variant].flatMap { revisions[$0.head]?.metadata } }
    }

    var batchCommandCount: Int { withLock { batchCommands.count } }
    var libraryLists: (undo: [BatchID], redo: [BatchID]) { withLock { (undoList, redoList) } }
    func setUnsupportedUndoTop(_ kind: String?) { withLock { unsupportedUndoTop = kind } }
}
