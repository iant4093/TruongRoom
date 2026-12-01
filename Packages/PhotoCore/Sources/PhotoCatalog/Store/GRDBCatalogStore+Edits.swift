import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S05 durable edits on schema 3 catalogs. Each mutating call is one writer transaction that
/// returns only after COMMIT (the WAL frame is synced: `synchronous=FULL`, `fullfsync`,
/// re-asserted on every connection; document 26). Read-only sessions are refused by
/// ``GRDBCatalogStore/write(_:constraintCode:_:)`` before the database is touched.
///
/// Error mapping (brief section 2.3): SQLite FULL → `diskFull`; an I/O or open error on a
/// volume where a probe write also fails with ENOSPC → `diskFull`; other I/O → `ioFailure`;
/// a violated constraint or trigger → `integrityFailure`; a moved head → `staleGeneration`.
extension GRDBCatalogStore: EditStore {
    public var editStore: (any EditStore)? {
        summary.schemaVersion.rawValue >= 3 ? self : nil
    }

    /// Schema 4 (S05a) has `revisions.pick/rating/color_label`, batches and the Library undo list.
    var hasMetadataColumns: Bool { summary.schemaVersion.rawValue >= 4 }

    /// One edit transaction with the S05 error mapping and an optional pause-only barrier
    /// reached after the rows are written and before COMMIT.
    func editWrite<T: Sendable>(
        _ operation: String, barrier: FaultBarrier? = nil, _ updates: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        let barriers = self.barriers
        do {
            return try await write(operation, constraintCode: .integrityFailure) { db in
                let value = try updates(db)
                if let barrier { barriers?.reach(barrier) }
                return value
            }
        } catch let error as PhotoError {
            throw GRDBCatalogStoreFactory.reclassifyIfVolumeFull(error, paths)
        }
    }

    public func commitRevision(_ commit: RevisionCommit) async throws -> EditAcknowledgement {
        let barrier: FaultBarrier? = switch commit.action {
        case .edit: .e2
        case .recover: .k1
        default: nil
        }
        let package = paths
        return try await editWrite("commit \(commit.kind)", barrier: barrier) { db in
            try CommitEditTransaction.run(db, commit, package: package)
        }
    }

    public func moveHead(_ move: HeadMove) async throws -> EditAcknowledgement {
        try await editWrite("commit \(move.kind)", barrier: move.direction == .undo ? .u1 : nil) { db in
            try HeadMoveTransaction.run(db, move)
        }
    }

    public func historyState(for variantID: VariantID) async throws -> VariantHistoryState {
        let metadata = hasMetadataColumns
        return try await read("read history state") { db in try HistoryQueries.state(db, variant: variantID, metadata: metadata) }
    }

    public func revisionRecord(_ revisionID: RevisionID) async throws -> RevisionRecord? {
        let metadata = hasMetadataColumns
        return try await read("read revision") { db in try HistoryQueries.revision(db, id: revisionID, metadata: metadata) }
    }

    public func writeCheckpoint(_ checkpoint: GestureCheckpoint) async throws -> CheckpointWriteOutcome {
        try await editWrite("write recovery checkpoint") { db in
            try RecoveryCheckpointTransactions.write(db, checkpoint)
        }
    }

    public func deleteCheckpoints(gestures: [GestureID]) async throws {
        guard !gestures.isEmpty else { return }
        try await editWrite("delete recovery checkpoints") { db in
            try RecoveryCheckpointTransactions.delete(db, gestures: gestures)
        }
    }

    public func recoveryCheckpoints() async throws -> [GestureCheckpoint] {
        try await read("read recovery checkpoints") { db in try RecoveryCheckpointTransactions.all(db) }
    }

    public func discardCheckpoint(_ discard: CheckpointDiscard) async throws -> CommandSequence {
        try await editWrite("discard recovery checkpoint") { db in
            try RecoveryCheckpointTransactions.discard(db, discard)
        }
    }

    public func createSnapshot(_ create: SnapshotCreate) async throws -> SnapshotRecord {
        try await editWrite("create snapshot") { db in try SnapshotTransactions.create(db, create) }
    }

    public func applySnapshot(_ apply: SnapshotApply) async throws -> EditAcknowledgement {
        try await editWrite("apply snapshot") { db in try SnapshotTransactions.apply(db, apply) }
    }

    public func deleteSnapshot(_ delete: SnapshotDelete) async throws -> CommandSequence {
        try await editWrite("delete snapshot") { db in try SnapshotTransactions.delete(db, delete) }
    }

    public func snapshots(for variantID: VariantID) async throws -> [SnapshotRecord] {
        try await read("read snapshots") { db in try SnapshotTransactions.list(db, variant: variantID) }
    }
}

/// S20b: the History panel's reads, history moves (a click on a step) and snapshot rename/update,
/// on the S05 tables (schema ≥ 3; no migration). A history move is one writer transaction with
/// the S05 error mapping; barrier H1 pauses after every step is written and before COMMIT
/// (UI-test launches only).
extension GRDBCatalogStore: HistoryStore {
    public var historyStore: (any HistoryStore)? {
        summary.schemaVersion.rawValue >= 3 ? self : nil
    }

    public func historyPage(for variantID: VariantID, from cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage {
        let metadata = hasMetadataColumns
        return try await read("read history page") { db in
            try HistoryQueries.page(db, variant: variantID, cursor: cursor, limit: limit, metadata: metadata)
        }
    }

    public func planHistoryMove(for variantID: VariantID, to target: RevisionID) async throws -> HistoryMovePlan {
        let metadata = hasMetadataColumns
        return try await read("plan history move") { db in
            try HistoryQueries.plan(db, variant: variantID, target: target, metadata: metadata)
        }
    }

    public func moveHistory(_ move: HistoryMove) async throws -> EditAcknowledgement {
        try await editWrite("commit \(EditCommandKind.historyMove)", barrier: .h1) { db in
            try HistoryMoveTransaction.run(db, move)
        }
    }

    public func renameSnapshot(_ rename: SnapshotRename) async throws -> SnapshotCommandOutcome {
        try await editWrite("rename snapshot") { db in try SnapshotTransactions.rename(db, rename) }
    }

    public func updateSnapshot(_ update: SnapshotUpdate) async throws -> SnapshotCommandOutcome {
        try await editWrite("update snapshot") { db in try SnapshotTransactions.update(db, update) }
    }
}

/// S05a batches (flags, ratings, labels; Library undo/redo) on schema 4 catalogs. Each chunk is
/// one writer transaction with the S05 error mapping; barrier B2 pauses after its rows are
/// written and before COMMIT (UI-test launches only).
extension GRDBCatalogStore: BatchStore {
    public var batchStore: (any BatchStore)? {
        hasMetadataColumns ? self : nil
    }

    public func commitMetadataChunk(_ chunk: MetadataSetChunk) async throws -> BatchChunkAcknowledgement {
        try await editWrite("commit \(EditCommandKind.metadataSet)", barrier: .b2) { db in
            try BatchTransactions.commitSet(db, chunk)
        }
    }

    public func commitBatchMoveChunk(_ chunk: BatchMoveChunk) async throws -> BatchChunkAcknowledgement {
        try await editWrite("commit \(chunk.kind)", barrier: .b2) { db in
            try BatchTransactions.commitMove(db, chunk)
        }
    }

    public func metadataHeads(for variants: [VariantID]) async throws -> [VariantMetadataHead] {
        guard hasMetadataColumns else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "flags and ratings need catalog schema 4")
        }
        guard !variants.isEmpty else { return [] }
        return try await read("read metadata heads") { db in
            var heads: [VariantMetadataHead] = []
            heads.reserveCapacity(variants.count)
            var start = 0
            while start < variants.count {
                let slice = variants[start..<min(start + 256, variants.count)]
                start += slice.count
                heads += try BatchTransactions.heads(db, variants: slice)
            }
            return heads
        }
    }

    public func libraryUndoState() async throws -> LibraryUndoState {
        guard hasMetadataColumns else { return .empty }
        return try await read("read the Library undo list") { db in try BatchTransactions.undoState(db) }
    }

    public func batchItems(_ batchID: BatchID) async throws -> [BatchItemRecord] {
        guard hasMetadataColumns else { return [] }
        return try await read("read batch items") { db in try BatchTransactions.items(db, batch: batchID) }
    }
}

/// S04b: the decoder upgrade (`decoder.upgrade`) as an S05a batch chunk on schema 4 catalogs: one
/// writer transaction with the S05 error mapping; barrier B2 pauses after its rows are written and
/// before COMMIT (UI-test launches and the DurabilityHost only).
extension GRDBCatalogStore: DecoderUpgradeStore {
    public func commitDecoderUpgradeChunk(_ chunk: DecoderUpgradeChunk) async throws -> BatchChunkAcknowledgement {
        guard hasMetadataColumns else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "decoder upgrades need catalog schema 4")
        }
        return try await editWrite("commit \(EditCommandKind.decoderUpgrade)", barrier: .b2) { db in
            try BatchTransactions.commitDecoderUpgrade(db, chunk)
        }
    }
}
