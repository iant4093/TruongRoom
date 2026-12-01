import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S05a store tests: `metadata.set` chunks planned from the persisted heads,
/// and Library undo/redo chunks planned exactly as the main actor plans them
/// (``BatchMoveAction/classify``), on real v4 catalogs created by the production factory.
enum S05a {
    struct Intent: Encodable {
        let batch: BatchID
        let chunk: Int
        let command: String
        let items: [String]
    }

    static func intent(_ batch: BatchID, chunk: Int, command: String, items: [String]) throws -> Data {
        try CanonicalJSON.encode(Intent(batch: batch, chunk: chunk, command: command, items: items))
    }

    static func heads(_ store: GRDBCatalogStore, _ variants: [VariantID]) async throws -> [VariantID: VariantMetadataHead] {
        Dictionary(uniqueKeysWithValues: try await store.metadataHeads(for: variants).map { ($0.variantID, $0) })
    }

    /// One `metadata.set` chunk over `variants` (item indices from `firstIndex`), based on their
    /// persisted heads.
    static func setChunk(
        _ store: GRDBCatalogStore, _ value: MetadataValue, _ variants: [VariantID], batchID: BatchID = BatchID(), chunkIndex: Int = 0,
        chunkCount: Int = 1, targetCount: Int? = nil, firstIndex: Int = 0, scope: BatchScope = .selection, commandID: CommandID = CommandID(),
        intentSalt: String = ""
    ) async throws -> MetadataSetChunk {
        let current = try await heads(store, variants)
        let count = targetCount ?? variants.count
        let targets = try variants.enumerated().map { offset, variant in
            let head = try #require(current[variant])
            return MetadataSetTarget(itemIndex: firstIndex + offset, variantID: variant, baseRevisionID: head.head,
                                     expectedGeneration: head.generation, newRevisionID: RevisionID())
        }
        let header = BatchHeader(
            batchID: batchID, kind: BatchKindName.metadataSet, role: .apply, field: value.field.rawValue, value: value.storedValue,
            sourceBatchID: nil, scope: scope, targetCount: count, chunkCount: chunkCount, label: MetadataLabels.batch(value, count: count)
        )
        let items = targets.map { "\($0.itemIndex):\($0.variantID):\($0.baseRevisionID):\($0.expectedGeneration.rawValue):\($0.newRevisionID)" }
        return MetadataSetChunk(
            commandID: commandID, intent: try intent(batchID, chunk: chunkIndex, command: "metadata.set" + intentSalt, items: items),
            header: header, value: value, chunkIndex: chunkIndex, eventLabel: MetadataLabels.event(value, count: count), targets: targets
        )
    }

    /// The whole batch in chunks of `size`.
    static func setChunks(
        _ store: GRDBCatalogStore, _ value: MetadataValue, _ variants: [VariantID], size: Int, batchID: BatchID = BatchID()
    ) async throws -> [MetadataSetChunk] {
        let slices = stride(from: 0, to: variants.count, by: size).map { Array(variants[$0..<min($0 + size, variants.count)]) }
        var chunks: [MetadataSetChunk] = []
        var first = 0
        for (index, slice) in slices.enumerated() {
            chunks.append(try await setChunk(store, value, slice, batchID: batchID, chunkIndex: index, chunkCount: slices.count,
                                             targetCount: variants.count, firstIndex: first))
            first += slice.count
        }
        return chunks
    }

    /// The Library undo (or redo) of the batch on top of its list, as one chunk.
    static func moveChunk(
        _ store: GRDBCatalogStore, _ direction: HeadMove.Direction, batchID: BatchID = BatchID(), commandID: CommandID = CommandID()
    ) async throws -> BatchMoveChunk {
        let state = try await store.libraryUndoState()
        let source = try #require(direction == .undo ? state.undo : state.redo, "nothing on the Library \(direction) list")
        let items = try await store.batchItems(source.batchID)
        let current = try await heads(store, items.map(\.variantID))
        let planned = try items.map { item in
            let head = try #require(current[item.variantID])
            let action = BatchMoveAction.classify(direction, sourceStatus: item.status, before: item.beforeRevision, after: item.afterRevision,
                                                  head: head.head, redoTop: head.redoTop)
            let target = switch action {
            case .revert: item.beforeRevision
            case .reapply: item.afterRevision
            case .skip, .conflict: head.head
            }
            return BatchMoveItem(itemIndex: item.itemIndex, variantID: item.variantID, action: action, head: head.head,
                                 expectedGeneration: head.generation, target: target)
        }
        let label = direction == .undo ? MetadataLabels.undo(source.label) : MetadataLabels.redo(source.label)
        let header = BatchHeader(
            batchID: batchID, kind: source.kind, role: direction == .undo ? .undo : .redo, field: source.field, value: source.value,
            sourceBatchID: source.batchID, scope: source.scope, targetCount: planned.count, chunkCount: 1, label: label
        )
        return BatchMoveChunk(
            commandID: commandID,
            intent: try intent(batchID, chunk: 0, command: direction == .undo ? "batch.undo" : "batch.redo",
                               items: planned.map { "\($0.itemIndex):\($0.action.rawValue):\($0.head):\($0.target)" }),
            header: header, chunkIndex: 0, eventLabel: label, items: planned
        )
    }

    static func metadata(_ store: GRDBCatalogStore, _ variant: VariantID) async throws -> PhotoMetadata {
        try #require(try await store.metadataHeads(for: [variant]).first).metadata
    }

    static func hex(_ id: some CustomStringConvertible) -> String { id.description }

    static func blobLiteral<Kind>(_ id: EntityID<Kind>) -> String {
        "x'" + id.networkOrderBytes.map { String(format: "%02x", $0) }.joined() + "'"
    }
}
