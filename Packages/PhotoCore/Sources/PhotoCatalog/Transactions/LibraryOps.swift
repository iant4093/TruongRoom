import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Non-revision Library commands on schema 8 catalogs (S19b; S19 brief section 2.3; documents 21,
/// 26, 30; ADR-048): collections, membership, Remove from Catalog, and the Library undo/redo of
/// them. One chunk (≤500 photos) is one command and one writer transaction:
///
/// 1. `CommandLedger.replay`: the same command ID and intent returns the recorded result; the
///    same ID with another intent is `invalidInput`.
/// 2. **Plan** from the persisted state, before anything is written: every rule is checked and
///    each photo's outcome decided (`applied`/`unchanged`; undo/redo: `reverted`, `reapplied`,
///    `skipped`, `conflict`). A refused op throws and the transaction rolls back.
/// 3. The command row (its result is final at insert), then chunk 0 inserts the immutable
///    `library_ops` row and updates the generic Library undo list (``LibraryUndoList``): an
///    undoable op pushes the undo list and clears the redo list; an undo or redo moves its source
///    op, which must be on top, to the other list.
/// 4. The rows of the plan, then one `library_op_items` row per photo.
///
/// Nothing here touches a revision, a recipe or a history event (V96), and nothing touches a
/// file: Remove from Catalog is a tombstone row, the original stays where it is (WF-04).
enum LibraryOpTransactions {
    /// One photo's planned outcome.
    struct PlannedItem {
        let target: LibraryOpTarget
        let status: BatchItemStatus
        /// The member's position: assigned (add), or before removal (remove).
        var position: Int64?
    }

    /// What a chunk does, decided before anything is written.
    struct Plan {
        /// Collection definition ops and their undo/redo: what happens. nil for photo chunks.
        var outcome: BatchItemStatus?
        var items: [PlannedItem] = []
        /// What the `library_ops` row records (undo/redo: with the outcome filled in).
        var payload: LibraryOpPayload
        /// The writes, given the command's sequence.
        var apply: (Database, CommandSequence) throws -> Void = { _, _ in }
        /// S20c `variant.create`: what each new copy got (recorded in the chunk's result).
        var created: [CreatedCopy]?
    }

    static func commit(_ db: Database, _ chunk: LibraryOpChunk) throws -> LibraryOpAcknowledgement {
        let commandKind = chunk.commandKind
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: commandKind, intent: chunk.intent) {
            return try acknowledgement(recorded, chunk: chunk)
        }
        let header = chunk.header
        try validateShape(chunk)
        let existing = try LibraryOpRows.fetch(db, op: header.opID)
        if chunk.chunkIndex == 0 {
            guard existing == nil else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a Library op with this ID already exists")
            }
        } else {
            guard let existing, existing.kind == header.kind, existing.targetCount == header.targetCount, existing.sourceOpID == header.sourceOpID,
                  existing.label == header.label, existing.payload.chunks == header.payload.chunks
            else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "chunk \(chunk.chunkIndex) of an op whose first chunk is missing or differs")
            }
        }
        let plan = try self.plan(db, chunk)
        let outcomes = plan.items.map { LibraryOpItemOutcome(itemIndex: $0.target.itemIndex, variantID: $0.target.variantID, status: $0.status) }
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: commandKind, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(LibraryOpChunkResult(
                opID: header.opID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, outcome: plan.outcome, items: outcomes,
                created: plan.created
            ))
        }
        if chunk.chunkIndex == 0 {
            try LibraryOpRows.insert(db, header, payload: plan.payload, commandID: chunk.commandID)
            try updateLists(db, header, commandID: chunk.commandID)
        }
        try plan.apply(db, sequence)
        for item in plan.items {
            try db.execute(
                sql: "INSERT INTO library_op_items(op_id, item_index, variant_id, command_id, status, position) VALUES(?, ?, ?, ?, ?, ?)",
                arguments: [
                    StoredValues.blob(header.opID), Int64(item.target.itemIndex), StoredValues.blob(item.target.variantID),
                    StoredValues.blob(chunk.commandID), item.status.rawValue, item.position,
                ]
            )
        }
        return LibraryOpAcknowledgement(
            commandID: chunk.commandID, sequence: sequence,
            result: LibraryOpChunkResult(
                opID: header.opID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, outcome: plan.outcome, items: outcomes, created: plan.created
            ),
            replayed: false
        )
    }

    // MARK: Shape

    /// A known kind, bounded label and payload, a chunk inside the op, ≤500 distinct photos with
    /// indices in range; photos only on kinds that have them; a source exactly on undo and redo.
    static func validateShape(_ chunk: LibraryOpChunk) throws {
        let header = chunk.header
        let indices = chunk.targets.map(\.itemIndex)
        let labelScalars = header.label.unicodeScalars.count
        let isMove = header.kind == LibraryOpKind.undo || header.kind == LibraryOpKind.redo
        guard LibraryOpKind.all.contains(header.kind), header.payload.v == LibraryOpPayload.currentVersion,
              (1...256).contains(labelScalars), (0...LibraryOpLimits.maximumTargets).contains(header.targetCount),
              header.chunkCount >= 1, (0..<header.chunkCount).contains(chunk.chunkIndex),
              chunk.targets.count <= LibraryOpLimits.maximumChunkSize, indices.allSatisfy({ (0..<header.targetCount).contains($0) }),
              Set(indices).count == indices.count, Set(chunk.targets.map(\.variantID)).count == chunk.targets.count,
              isMove == (header.sourceOpID != nil)
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "Library op chunk shape is invalid")
        }
        let hasPhotos = LibraryOpKind.itemKinds.contains(header.kind) || isMove
        if !hasPhotos, header.targetCount != 0 || header.chunkCount != 1 {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a collection definition op has no photos and one chunk")
        }
        if header.targetCount == 0, header.chunkCount != 1 || !chunk.targets.isEmpty {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "an op without photos has one empty chunk")
        }
        if header.targetCount > 0, chunk.targets.isEmpty {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a chunk of an op with photos is never empty")
        }
        let membershipOnly: Set<String> = [LibraryOpKind.collectionAdd, LibraryOpKind.collectionRemove, LibraryOpKind.collectionClear, LibraryOpKind.catalogRemove]
        if membershipOnly.contains(header.kind), header.targetCount == 0 {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a membership op names at least one photo")
        }
    }

    // MARK: Plan

    static func plan(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        switch chunk.header.kind {
        case LibraryOpKind.collectionCreate: return try CollectionCommands.planCreate(db, chunk)
        case LibraryOpKind.collectionRename: return try CollectionCommands.planRename(db, chunk)
        case LibraryOpKind.collectionMove: return try CollectionCommands.planMove(db, chunk)
        case LibraryOpKind.collectionDelete: return try CollectionCommands.planDelete(db, chunk)
        case LibraryOpKind.collectionSetRule: return try CollectionCommands.planSetRule(db, chunk)
        case LibraryOpKind.collectionSetTarget: return try CollectionCommands.planSetTarget(db, chunk)
        case LibraryOpKind.collectionAdd: return try CollectionCommands.planAdd(db, chunk)
        case LibraryOpKind.collectionRemove, LibraryOpKind.collectionClear: return try CollectionCommands.planRemove(db, chunk)
        case LibraryOpKind.catalogRemove: return try RemoveFromCatalog.plan(db, chunk)
        // S20c: virtual copies and stacks.
        case LibraryOpKind.variantCreate: return try VirtualCopies.planCreate(db, chunk)
        case LibraryOpKind.variantRename: return try VirtualCopies.planRename(db, chunk)
        case LibraryOpKind.stackSetCollapsed: return try StackCommands.planSetCollapsed(db, chunk)
        case let kind where LibraryOpKind.stackReplaceKinds.contains(kind): return try StackCommands.planReplace(db, chunk)
        // S19d: Synchronize Folder's availability marks.
        case LibraryOpKind.folderSyncMark: return try SyncMarks.plan(db, chunk)
        case LibraryOpKind.undo: return try planUndoRedo(db, chunk, undo: true)
        case LibraryOpKind.redo: return try planUndoRedo(db, chunk, undo: false)
        default:
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "unknown Library op kind")
        }
    }

    /// Library ⌘Z / ⇧⌘Z of one applied op. Chunk 0 requires the source on top of its list; every
    /// chunk re-reads the source op and decides each photo from the persisted state.
    static func planUndoRedo(_ db: Database, _ chunk: LibraryOpChunk, undo: Bool) throws -> Plan {
        let header = chunk.header
        guard let sourceID = header.sourceOpID, let source = try LibraryOpRows.fetch(db, op: sourceID),
              LibraryOpKind.undoable.contains(source.kind)
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the source is not an applied, undoable Library op")
        }
        if chunk.chunkIndex == 0 {
            let stack = undo ? "undo" : "redo"
            guard try LibraryUndoList.topOp(db, of: stack) == sourceID else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the source op is not on top of the Library \(stack) list")
            }
        }
        let recorded = try LibraryOpRows.itemCount(db, op: sourceID)
        let sourceHasPhotos = source.kind != LibraryOpKind.collectionCreate && LibraryOpKind.itemKinds.contains(source.kind)
        guard header.targetCount == (sourceHasPhotos ? recorded : 0) else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the undo does not cover exactly the source op's recorded photos")
        }
        switch source.kind {
        case LibraryOpKind.collectionAdd:
            return try CollectionCommands.planMembershipMove(db, chunk, source: source, undo: undo, sourceAdded: true)
        case LibraryOpKind.collectionRemove, LibraryOpKind.collectionClear:
            return try CollectionCommands.planMembershipMove(db, chunk, source: source, undo: undo, sourceAdded: false)
        case LibraryOpKind.catalogRemove:
            return try RemoveFromCatalog.planMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.collectionCreate:
            return try CollectionCommands.planCreateMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.collectionRename:
            return try CollectionCommands.planRenameMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.collectionMove:
            return try CollectionCommands.planParentMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.collectionDelete:
            return try CollectionCommands.planDeleteMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.collectionSetRule:
            return try CollectionCommands.planSetRuleMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.variantCreate:
            return try VirtualCopies.planCreateMove(db, chunk, source: source, undo: undo)
        case LibraryOpKind.variantRename:
            return try VirtualCopies.planRenameMove(db, chunk, source: source, undo: undo)
        case let kind where LibraryOpKind.stackReplaceKinds.contains(kind):
            return try StackCommands.planReplaceMove(db, chunk, source: source, undo: undo)
        default:
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "this op kind cannot be undone")
        }
    }

    /// The source op's recorded outcome of one photo of an undo/redo chunk.
    static func sourceItem(_ db: Database, source: LibraryOpID, target: LibraryOpTarget, commandID: CommandID) throws -> (status: BatchItemStatus, position: Int64?) {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT status, position FROM library_op_items WHERE op_id = ? AND item_index = ? AND variant_id = ?",
            arguments: [StoredValues.blob(source), Int64(target.itemIndex), StoredValues.blob(target.variantID)]
        ), let status = BatchItemStatus(rawValue: row["status"]) else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "no such photo in the source op")
        }
        let position: Int64? = row["position"]
        return (status, position)
    }

    // MARK: Lists

    static func updateLists(_ db: Database, _ header: LibraryOpHeader, commandID: CommandID) throws {
        switch header.kind {
        case LibraryOpKind.undo:
            guard let source = header.sourceOpID else { return }
            try LibraryUndoList.remove(db, .op, source, from: "undo", commandID: commandID)
            try LibraryUndoList.push(db, .op, source, on: "redo")
        case LibraryOpKind.redo:
            guard let source = header.sourceOpID else { return }
            try LibraryUndoList.remove(db, .op, source, from: "redo", commandID: commandID)
            try LibraryUndoList.push(db, .op, source, on: "undo")
        default:
            guard LibraryOpKind.undoable.contains(header.kind) else { return }
            // A new applied op joins the generic Library undo list; the redo list is cleared.
            try LibraryUndoList.clearRedo(db)
            try LibraryUndoList.push(db, .op, header.opID, on: "undo")
        }
    }

    static func acknowledgement(_ recorded: CommandLedger.Recorded, chunk: LibraryOpChunk) throws -> LibraryOpAcknowledgement {
        let result = try CanonicalJSON.decode(LibraryOpChunkResult.self, from: recorded.result)
        guard result.sequence == recorded.sequence.rawValue, result.opID == chunk.header.opID, result.chunkIndex == chunk.chunkIndex else {
            throw PhotoError(.integrityFailure, commandID: chunk.commandID, safeDiagnostic: "recorded Library op result differs from the command row")
        }
        return LibraryOpAcknowledgement(commandID: chunk.commandID, sequence: recorded.sequence, result: result, replayed: true)
    }
}

/// `library_ops` rows.
enum LibraryOpRows {
    struct Stored: Equatable {
        let opID: LibraryOpID
        let kind: String
        let subjectID: CollectionID?
        let payload: LibraryOpPayload
        let targetCount: Int
        let sourceOpID: LibraryOpID?
        let label: String
        /// The sequence of the op's first chunk command.
        let sequence: Int64
    }

    static func fetch(_ db: Database, op: LibraryOpID) throws -> Stored? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT o.kind, o.subject_id, o.payload, o.target_count, o.source_op, o.label, c.sequence
                FROM library_ops o JOIN commands c ON c.command_id = o.command_id WHERE o.op_id = ?
                """,
            arguments: [StoredValues.blob(op)]
        ) else { return nil }
        guard case .blob(let payload) = (row["payload"] as DatabaseValue).storage else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "Library op payload is not a BLOB")
        }
        return Stored(
            opID: op, kind: row["kind"], subjectID: try StoredValues.optionalEntityID(row["subject_id"], column: "subject_id"),
            payload: try CanonicalJSON.decode(LibraryOpPayload.self, from: payload), targetCount: Int(row["target_count"] as Int64),
            sourceOpID: try StoredValues.optionalEntityID(row["source_op"], column: "source_op"), label: row["label"],
            sequence: try StoredValues.integer(row["sequence"], column: "sequence")
        )
    }

    static func insert(_ db: Database, _ header: LibraryOpHeader, payload: LibraryOpPayload, commandID: CommandID) throws {
        let bytes = try CanonicalJSON.encode(payload)
        guard (2...65536).contains(bytes.count) else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "Library op payload is \(bytes.count) bytes; at most 65536 allowed")
        }
        try db.execute(
            sql: "INSERT INTO library_ops(op_id, command_id, kind, subject_id, payload, target_count, source_op, label) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                StoredValues.blob(header.opID), StoredValues.blob(commandID), header.kind, payload.subjectBytes.map { Data($0) },
                bytes, Int64(header.targetCount), header.sourceOpID.map { StoredValues.blob($0) }, header.label,
            ]
        )
    }

    static func itemCount(_ db: Database, op: LibraryOpID) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM library_op_items WHERE op_id = ?", arguments: [StoredValues.blob(op)]) ?? 0
    }

    static func summary(_ db: Database, op: LibraryOpID) throws -> LibraryOpSummary? {
        guard let stored = try fetch(db, op: op) else { return nil }
        return LibraryOpSummary(
            opID: op, kind: stored.kind, payload: stored.payload, label: stored.label, targetCount: stored.targetCount,
            itemCount: try itemCount(db, op: op), sequence: try CommandSequence(stored.sequence)
        )
    }

    static func items(_ db: Database, op: LibraryOpID, from: Int, limit: Int) throws -> [LibraryOpItemOutcome] {
        try Row.fetchAll(
            db, sql: "SELECT item_index, variant_id, status FROM library_op_items WHERE op_id = ? AND item_index >= ? ORDER BY item_index LIMIT ?",
            arguments: [StoredValues.blob(op), Int64(from), Int64(limit)]
        ).map { row in
            guard let status = BatchItemStatus(rawValue: row["status"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "Library op item status outside its domain")
            }
            return LibraryOpItemOutcome(
                itemIndex: Int(row["item_index"] as Int64), variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"), status: status
            )
        }
    }
}
