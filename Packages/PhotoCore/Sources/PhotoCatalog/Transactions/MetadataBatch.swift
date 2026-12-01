import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Batch commands on schema 4 catalogs (S05a brief sections 2.4–3; documents 21, 26, 30). One
/// chunk (≤500 targets) is one command and one writer transaction:
///
/// **`metadata.set`** (an applied batch):
/// 1. `CommandLedger.replay`: the same command ID and intent returns the recorded result; the
///    same ID with another intent is `invalidInput`.
/// 2. Per target, the head and generation must equal the intent's, otherwise `staleGeneration`
///    rolls back the whole chunk (a defect in the single-writer design; the queue halts).
///    A target whose value already holds is `unchanged` (no revision, no event).
/// 3. The command row (result final at insert), then chunk 0 inserts the `batches` row, pushes
///    it on the Library undo list and clears the Library redo list.
/// 4. Each changing target gets a new revision through ``RevisionWriter`` (the single insert
///    path): recipe bytes, hash and artifacts copied from the base, `parent` = base, the new
///    metadata, an `action='metadata'` history event, the head advanced and the variant's redo
///    stack cleared (the branch point). Then one `batch_items` row per target.
///
/// **`batch.undo` / `batch.redo`** (Library ⌘Z / ⇧⌘Z of a whole applied batch): chunk 0 moves the
/// source batch from the top of one generic Library list (``LibraryUndoList``; S19b: it also holds
/// collection and Remove from Catalog ops) to the other; each item is re-classified
/// (``BatchMoveAction/classify``) and must match the main actor's plan; reverted/reapplied
/// items move the head exactly like Develop ⌘Z/⇧⌘Z (``HeadMoveTransaction/apply``), so each
/// photo's own history shows the step; skipped and conflicting items change nothing.
enum BatchTransactions {
    // MARK: metadata.set

    static func commitSet(_ db: Database, _ chunk: MetadataSetChunk) throws -> BatchChunkAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: EditCommandKind.metadataSet, intent: chunk.intent) {
            return try acknowledgement(recorded, commandID: chunk.commandID, batchID: chunk.header.batchID)
        }
        let header = chunk.header
        guard header.kind == BatchKindName.metadataSet, header.role == .apply, header.sourceBatchID == nil,
              header.field == chunk.value.field.rawValue, header.value == chunk.value.storedValue
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "metadata.set header does not match its value")
        }
        try validateShape(header, chunkIndex: chunk.chunkIndex, indices: chunk.targets.map(\.itemIndex),
                          variants: chunk.targets.map(\.variantID), commandID: chunk.commandID)

        // Classify against the persisted heads before anything is written.
        struct Planned {
            let target: MetadataSetTarget
            let assetID: AssetID
            let metadata: PhotoMetadata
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
            let current = try MetadataColumns.read(db, revision: head.revision, variant: target.variantID)
            planned.append(Planned(target: target, assetID: head.assetID, metadata: chunk.value.applied(to: current),
                                   changes: !chunk.value.holds(in: current)))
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
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: EditCommandKind.metadataSet, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(BatchChunkResult(batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes))
        }
        try recordBatch(db, header, chunkIndex: chunk.chunkIndex, sequence: sequence, commandID: chunk.commandID)
        if chunk.chunkIndex == 0 {
            // A new applied batch joins the generic Library undo list; the redo list is cleared.
            try LibraryUndoList.clearRedo(db)
            try push(db, header.batchID, on: "undo")
        }
        for item in planned where item.changes {
            let base = item.target.baseRevisionID
            guard let row = try Row.fetchOne(
                db, sql: "SELECT recipe, recipe_hash FROM revisions WHERE revision_id = ? AND variant_id = ?",
                arguments: [StoredValues.blob(base), StoredValues.blob(item.target.variantID)]
            ) else {
                throw PhotoError(.integrityFailure, commandID: chunk.commandID, safeDiagnostic: "base revision is missing")
            }
            let commit = RevisionCommit(
                commandID: chunk.commandID, kind: EditCommandKind.metadataSet, intent: chunk.intent, variantID: item.target.variantID,
                baseRevisionID: base, expectedGeneration: item.target.expectedGeneration, newRevisionID: item.target.newRevisionID,
                historyEventID: HistoryEventID(), action: .metadata, label: chunk.eventLabel, recipe: row["recipe"],
                recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
                artifacts: try RevisionWriter.artifacts(db, of: base), metadata: item.metadata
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

    // MARK: batch.undo / batch.redo

    static func commitMove(_ db: Database, _ chunk: BatchMoveChunk) throws -> BatchChunkAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: chunk.kind, intent: chunk.intent) {
            return try acknowledgement(recorded, commandID: chunk.commandID, batchID: chunk.header.batchID)
        }
        let header = chunk.header
        guard header.role != .apply, let source = header.sourceBatchID else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a batch undo/redo names its source batch")
        }
        // Head moves along `batch_items` are defined for the revision-producing kinds only
        // (``movesHere(_:)``: metadata.set, S04b's decoder.upgrade, S19c's descriptive and keyword kinds, S20a's develop batches);
        // other kinds bring their own undo/redo transaction.
        guard movesHere(header.kind) else {
            throw PhotoError(.unsupportedOperation, commandID: chunk.commandID, safeDiagnostic: "this version cannot undo or redo a \(header.kind) batch")
        }
        let direction: HeadMove.Direction = header.role == .undo ? .undo : .redo
        // S19c: a source batch may carry a keyword definition change (`definition_ops`); one
        // without photo targets has no items, so its undo/redo chunk has none either.
        let definition = try DefinitionOps.read(db, batch: source)
        try validateShape(header, chunkIndex: chunk.chunkIndex, indices: chunk.items.map(\.itemIndex),
                          variants: chunk.items.map(\.variantID), commandID: chunk.commandID,
                          allowsNoItems: definition?.photoTargets == 0)
        guard let sourceRow = try Row.fetchOne(
            db, sql: "SELECT kind, role, field, value FROM batches WHERE batch_id = ?", arguments: [StoredValues.blob(source)]
        ), sourceRow["role"] as String == BatchRole.apply.rawValue, sourceRow["kind"] as String == header.kind,
              sourceRow["field"] as String == header.field, sourceRow["value"] as String == header.value
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the source is not a matching applied batch")
        }
        if chunk.chunkIndex == 0 {
            let from = direction == .undo ? "undo" : "redo"
            guard try topBatch(db, of: from) == source else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the source batch is not on top of the Library \(from) list")
            }
        }

        struct Planned {
            let item: BatchMoveItem
            let popPosition: Int64?
        }
        var planned: [Planned] = []
        planned.reserveCapacity(chunk.items.count)
        for item in chunk.items {
            let head = try VariantHeadQuery.head(db, variant: item.variantID)
            guard head.revision == item.head, head.generation == item.expectedGeneration else {
                throw PhotoError(
                    .staleGeneration, retryability: .permanent, commandID: chunk.commandID,
                    safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(item.expectedGeneration.rawValue))"
                )
            }
            guard let sourceItem = try Row.fetchOne(
                db, sql: "SELECT status, before_revision, after_revision FROM batch_items WHERE batch_id = ? AND item_index = ? AND variant_id = ?",
                arguments: [StoredValues.blob(source), Int64(item.itemIndex), StoredValues.blob(item.variantID)]
            ), let status = BatchItemStatus(rawValue: sourceItem["status"]) else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "no such item in the source batch")
            }
            let before: RevisionID = try StoredValues.entityID(sourceItem["before_revision"], column: "before_revision")
            let after: RevisionID = try StoredValues.entityID(sourceItem["after_revision"], column: "after_revision")
            let redoTop: RevisionID? = try DatabaseValue.fetchOne(
                db, sql: "SELECT target_revision FROM redo_entries WHERE variant_id = ? ORDER BY position DESC LIMIT 1",
                arguments: [StoredValues.blob(item.variantID)]
            ).map { try StoredValues.entityID($0, column: "target_revision") }
            let action = BatchMoveAction.classify(direction, sourceStatus: status, before: before, after: after, head: head.revision, redoTop: redoTop)
            let expectedTarget = switch action {
            case .revert: before
            case .reapply: after
            case .skip, .conflict: head.revision
            }
            guard action == item.action, item.target == expectedTarget else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the planned \(item.action.rawValue) does not match the catalog")
            }
            var popPosition: Int64?
            if action == .revert || action == .reapply {
                popPosition = try HeadMoveTransaction.validate(db, direction, variant: item.variantID, from: head.revision, to: item.target,
                                                               commandID: chunk.commandID)
            }
            planned.append(Planned(item: item, popPosition: popPosition))
        }
        let outcomes: [BatchItemOutcome] = try planned.map { entry in
            let moves = entry.item.action == .revert || entry.item.action == .reapply
            let advanced = try entry.item.expectedGeneration.next().rawValue
            return BatchItemOutcome(
                itemIndex: entry.item.itemIndex, variantID: entry.item.variantID, status: entry.item.action.status,
                beforeRevision: entry.item.head, afterRevision: entry.item.target,
                generation: moves ? advanced : entry.item.expectedGeneration.rawValue
            )
        }
        // The definition part of the source moves with the first chunk; what it can do now
        // (reverted, reapplied, skipped or conflict) is decided before the command row is final.
        var definitionStatus: DefinitionStatus?
        if chunk.chunkIndex == 0, let definition {
            definitionStatus = try KeywordDefinitions.planMove(db, direction, definition.changes, photoTargets: definition.photoTargets)
        }
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: chunk.kind, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(BatchChunkResult(
                batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes, definition: definitionStatus
            ))
        }
        try recordBatch(db, header, chunkIndex: chunk.chunkIndex, sequence: sequence, commandID: chunk.commandID)
        if chunk.chunkIndex == 0 {
            let (from, to) = direction == .undo ? ("undo", "redo") : ("redo", "undo")
            try LibraryUndoList.remove(db, .batch, source, from: from, commandID: chunk.commandID)
            try push(db, source, on: to)
            if let definition, let definitionStatus {
                try DefinitionOps.move(
                    db, direction, source: definition, status: definitionStatus, batch: header.batchID, command: chunk.commandID, sequence: sequence
                )
            }
        }
        for entry in planned where entry.item.action == .revert || entry.item.action == .reapply {
            _ = try HeadMoveTransaction.apply(
                db, direction, variant: entry.item.variantID, from: entry.item.head, to: entry.item.target,
                expected: entry.item.expectedGeneration, event: HistoryEventID(), commandID: chunk.commandID, sequence: sequence,
                label: chunk.eventLabel, popPosition: entry.popPosition
            )
        }
        for (entry, outcome) in zip(planned, outcomes) {
            try insertItem(db, batch: header.batchID, outcome: outcome, commandID: chunk.commandID, expected: entry.item.expectedGeneration)
        }
        return BatchChunkAcknowledgement(
            commandID: chunk.commandID, sequence: sequence,
            result: BatchChunkResult(
                batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes, definition: definitionStatus
            ),
            replayed: false
        )
    }

    // MARK: Shared

    /// Bounded tokens, a chunk inside the batch, ≤500 distinct targets with indices in range.
    /// `allowsNoItems` (S19c): the undo/redo of a keyword definition command without photo
    /// targets is one chunk without items (`target_count` 1 names the keyword).
    static func validateShape(
        _ header: BatchHeader, chunkIndex: Int, indices: [Int], variants: [VariantID], commandID: CommandID, allowsNoItems: Bool = false
    ) throws {
        if allowsNoItems {
            let tokens = [header.kind, header.field]
            guard tokens.allSatisfy({ token in (1...64).contains(token.utf8.count) && token.allSatisfy { $0.isASCII && !$0.isWhitespace } }),
                  (1...4096).contains(header.value.utf8.count), (1...256).contains(header.label.utf8.count),
                  header.targetCount == 1, header.chunkCount == 1, chunkIndex == 0, indices.isEmpty, variants.isEmpty
            else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "definition batch chunk shape is invalid")
            }
            return
        }
        let tokens = [header.kind, header.field]
        let validToken: (String) -> Bool = { token in
            (1...64).contains(token.utf8.count) && token.allSatisfy { character in character.isASCII && !character.isWhitespace }
        }
        guard tokens.allSatisfy(validToken),
              (1...BatchTransactions.maximumValueBytes).contains(header.value.utf8.count), (1...256).contains(header.label.utf8.count),
              (1...BatchLimits.maximumTargets).contains(header.targetCount), header.chunkCount >= 1, (0..<header.chunkCount).contains(chunkIndex),
              !indices.isEmpty, indices.count <= BatchLimits.maximumChunkSize, indices.allSatisfy({ (0..<header.targetCount).contains($0) }),
              Set(indices).count == indices.count, Set(variants).count == variants.count
        else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "batch chunk shape is invalid")
        }
    }

    /// Chunk 0 inserts the `batches` row; a later chunk requires it, identical.
    static func recordBatch(_ db: Database, _ header: BatchHeader, chunkIndex: Int, sequence: CommandSequence, commandID: CommandID) throws {
        if chunkIndex == 0 {
            try db.execute(
                sql: """
                    INSERT INTO batches(batch_id, kind, role, field, value, source_batch, scope, target_count, chunk_count, first_sequence, label)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    StoredValues.blob(header.batchID), header.kind, header.role.rawValue, header.field, header.value,
                    header.sourceBatchID.map { StoredValues.blob($0) }, header.scope.rawValue, Int64(header.targetCount),
                    Int64(header.chunkCount), sequence.rawValue, header.label,
                ]
            )
            return
        }
        guard let row = try Row.fetchOne(
            db, sql: "SELECT kind, role, field, value, source_batch, scope, target_count, chunk_count, label FROM batches WHERE batch_id = ?",
            arguments: [StoredValues.blob(header.batchID)]
        ) else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "chunk \(chunkIndex) of a batch whose first chunk is missing")
        }
        let source: BatchID? = try StoredValues.optionalEntityID(row["source_batch"], column: "source_batch")
        guard row["kind"] as String == header.kind, row["role"] as String == header.role.rawValue, row["field"] as String == header.field,
              row["value"] as String == header.value, source == header.sourceBatchID, row["scope"] as String == header.scope.rawValue,
              row["target_count"] as Int64 == Int64(header.targetCount), row["chunk_count"] as Int64 == Int64(header.chunkCount),
              row["label"] as String == header.label
        else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "chunk header differs from its batch")
        }
    }

    static func insertItem(_ db: Database, batch: BatchID, outcome: BatchItemOutcome, commandID: CommandID, expected: VariantGeneration) throws {
        try db.execute(
            sql: """
                INSERT INTO batch_items(batch_id, item_index, variant_id, command_id, expected_generation, before_revision, after_revision, status)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(batch), Int64(outcome.itemIndex), StoredValues.blob(outcome.variantID), StoredValues.blob(commandID),
                expected.rawValue, StoredValues.blob(outcome.beforeRevision), StoredValues.blob(outcome.afterRevision), outcome.status.rawValue,
            ]
        )
    }

    /// `batches.value` holds up to 1 MiB of UTF-8 (the recipe cap; C19-1(b): descriptive patches).
    static let maximumValueBytes = 1_048_576

    /// The batch on top of a Library list, or nil when the list is empty or its top entry is
    /// another entry kind (the undo list is generic: C19-1(b)).
    static func topBatch(_ db: Database, of stack: String) throws -> BatchID? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT entry_kind, entry_id FROM library_undo_entries WHERE stack = ? ORDER BY position DESC LIMIT 1", arguments: [stack]
        ), row["entry_kind"] as String == LibraryUndoEntryKind.batch else { return nil }
        return try StoredValues.entityID(row["entry_id"], column: "entry_id")
    }

    static func push(_ db: Database, _ batch: BatchID, on stack: String) throws {
        try LibraryUndoList.push(db, .batch, batch, on: stack)
    }

    static func acknowledgement(_ recorded: CommandLedger.Recorded, commandID: CommandID, batchID: BatchID) throws -> BatchChunkAcknowledgement {
        let result = try CanonicalJSON.decode(BatchChunkResult.self, from: recorded.result)
        guard result.sequence == recorded.sequence.rawValue, result.batchID == batchID else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "recorded batch result differs from the command row")
        }
        return BatchChunkAcknowledgement(commandID: commandID, sequence: recorded.sequence, result: result, replayed: true)
    }

    // MARK: Reads

    static func heads(_ db: Database, variants: ArraySlice<VariantID>) throws -> [VariantMetadataHead] {
        guard !variants.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: variants.count).joined(separator: ",")
        return try Row.fetchAll(
            db,
            sql: """
                SELECT v.variant_id, v.head_revision, v.generation, r.recipe_hash, \(MetadataColumns.select("r", available: true)),
                       (SELECT e.target_revision FROM redo_entries e WHERE e.variant_id = v.variant_id ORDER BY e.position DESC LIMIT 1) AS redo_top
                FROM variants v JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                WHERE v.variant_id IN (\(placeholders))
                """,
            arguments: StatementArguments(variants.map { StoredValues.blob($0) })
        ).map { row in
            VariantMetadataHead(
                variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                head: try StoredValues.entityID(row["head_revision"], column: "head_revision"),
                generation: try VariantGeneration(try StoredValues.integer(row["generation"], column: "generation")),
                metadata: try MetadataColumns.decode(row), recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
                redoTop: try StoredValues.optionalEntityID(row["redo_top"], column: "redo_top")
            )
        }
    }

    /// Batch kinds whose Library undo and redo are the head moves along `batch_items` of
    /// ``commitMove(_:_:)``: `metadata.set`; S04b's `decoder.upgrade` (one `edit` revision per
    /// applied photo, undone and redone exactly like a metadata batch); S19c's descriptive and
    /// keyword kinds (a keyword definition without photo targets moves its `definition_ops` row
    /// only); and S20a's develop batches (Paste, Sync, Reset, Auto Tone: one `edit` revision per
    /// applied photo). Other kinds bring their own undo/redo transaction and show as unsupported here.
    static func movesHere(_ kind: String) -> Bool {
        kind == BatchKindName.metadataSet || kind == BatchKindName.decoderUpgrade || DescriptiveBatchKind.all.contains(kind)
            || DevelopBatchKind(rawValue: kind) != nil
    }

    /// S19b's ``LibraryUndoList`` reads the batch on top of a list through this (S05a's review
    /// already made the list generic in v4; ``listTop(_:stack:)`` is the one reader).
    static func summary(_ db: Database, stack: String) throws -> BatchSummary? {
        try listTop(db, stack: stack).summary
    }

    /// S19b's name for ``topBatch(_:of:)`` (the batch on top of a list, nil for a Library op).
    static func top(_ db: Database, of stack: String) throws -> BatchID? {
        try LibraryUndoList.topBatch(db, of: stack)
    }

    static func undoState(_ db: Database) throws -> LibraryUndoState {
        let undo = try listTop(db, stack: "undo")
        let redo = try listTop(db, stack: "redo")
        return LibraryUndoState(undo: undo.summary, redo: redo.summary, undoUnsupported: undo.unsupported, redoUnsupported: redo.unsupported)
    }

    /// The top of one Library list: an undoable batch (``movesHere(_:)``), or a description of an
    /// entry this version does not undo (another entry kind, or a batch kind or scope it does
    /// not know). Batches of other kinds may have no `batch_items` rows at all.
    static func listTop(_ db: Database, stack: String) throws -> (summary: BatchSummary?, unsupported: String?) {
        guard let entry = try Row.fetchOne(
            db, sql: "SELECT entry_kind, entry_id FROM library_undo_entries WHERE stack = ? ORDER BY position DESC LIMIT 1", arguments: [stack]
        ) else { return (nil, nil) }
        let entryKind: String = entry["entry_kind"]
        guard entryKind == LibraryUndoEntryKind.batch else { return (nil, entryKind) }
        // S19c: a keyword definition command without photo targets has no items by design.
        let definitionOnly = try DescriptiveSchema.isPresent(db)
            ? "EXISTS(SELECT 1 FROM definition_ops d WHERE d.batch_id = b.batch_id AND d.photo_targets = 0)" : "0"
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT b.batch_id, b.kind, b.role, b.field, b.value, b.scope, b.label, b.target_count, b.first_sequence,
                       (SELECT count(*) FROM batch_items i WHERE i.batch_id = b.batch_id) AS item_count,
                       \(definitionOnly) AS definition_only
                FROM batches b WHERE b.batch_id = ?
                """,
            arguments: [entry["entry_id"] as DatabaseValue]
        ), row["role"] as String == BatchRole.apply.rawValue else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a Library \(stack) entry names no applied batch")
        }
        let kind: String = row["kind"]
        guard movesHere(kind), let scope = BatchScope(rawValue: row["scope"]) else {
            return (nil, "\(LibraryUndoEntryKind.batch):\(kind)")
        }
        let summary = BatchSummary(
            batchID: try StoredValues.entityID(row["batch_id"], column: "batch_id"), kind: kind, field: row["field"],
            value: row["value"], scope: scope, label: row["label"], targetCount: Int(row["target_count"] as Int64),
            itemCount: Int(row["item_count"] as Int64),
            firstSequence: try CommandSequence(try StoredValues.integer(row["first_sequence"], column: "first_sequence")),
            definitionOnly: row["definition_only"] as Int64 == 1
        )
        return (summary, nil)
    }

    static func items(_ db: Database, batch: BatchID) throws -> [BatchItemRecord] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT i.item_index, i.variant_id, i.status, i.before_revision, i.after_revision,
                       rb.pick AS before_pick, rb.rating AS before_rating, rb.color_label AS before_label,
                       ra.pick AS pick, ra.rating AS rating, ra.color_label AS color_label
                FROM batch_items i
                JOIN revisions rb ON rb.revision_id = i.before_revision AND rb.variant_id = i.variant_id
                JOIN revisions ra ON ra.revision_id = i.after_revision AND ra.variant_id = i.variant_id
                WHERE i.batch_id = ? ORDER BY i.item_index
                """,
            arguments: [StoredValues.blob(batch)]
        ).map { row in
            guard let status = BatchItemStatus(rawValue: row["status"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "batch item status outside its domain")
            }
            let before = try MetadataColumns.decode(Row([
                "pick": row["before_pick"] as DatabaseValue, "rating": row["before_rating"] as DatabaseValue,
                "color_label": row["before_label"] as DatabaseValue,
            ]))
            return BatchItemRecord(
                itemIndex: Int(row["item_index"] as Int64), variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                status: status, beforeRevision: try StoredValues.entityID(row["before_revision"], column: "before_revision"),
                afterRevision: try StoredValues.entityID(row["after_revision"], column: "after_revision"),
                beforeMetadata: before, afterMetadata: try MetadataColumns.decode(row)
            )
        }
    }
}
