import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// `keywords` rows.
enum KeywordRows {
    static let columns = "keyword_id, parent_id, name, synonyms, include_on_export, export_parents, export_synonyms, is_person, deleted_sequence"

    static func decode(_ row: Row) throws -> KeywordState {
        let name: String = row["name"]
        let synonyms = try StrictDescriptiveCodec.synonyms(row["synonyms"] as Data?)
        func flag(_ column: String) throws -> Bool {
            try StoredValues.integer(row[column], column: column) == 1
        }
        return KeywordState(
            id: try StoredValues.entityID(row["keyword_id"], column: "keyword_id"),
            parentID: try StoredValues.optionalEntityID(row["parent_id"], column: "parent_id"),
            attributes: KeywordAttributes(
                name: name, synonyms: synonyms, includeOnExport: try flag("include_on_export"), exportParents: try flag("export_parents"),
                exportSynonyms: try flag("export_synonyms"), isPerson: try flag("is_person")
            ),
            isDeleted: !(row["deleted_sequence"] as DatabaseValue).isNull
        )
    }

    /// The row's state, tombstones included; nil when there is no such row.
    static func state(_ db: Database, id: KeywordID) throws -> KeywordState? {
        try Row.fetchOne(db, sql: "SELECT \(columns) FROM keywords WHERE keyword_id = ?", arguments: [StoredValues.blob(id)]).map { try decode($0) }
    }

    static func insert(_ db: Database, _ state: KeywordState, sequence: CommandSequence) throws {
        let attributes = state.attributes
        try db.execute(
            sql: """
                INSERT INTO keywords(keyword_id, parent_id, name, lookup, synonyms, include_on_export, export_parents, export_synonyms,
                    is_person, created_sequence, deleted_sequence)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(state.id), state.parentID.map { StoredValues.blob($0) }, attributes.name, KeywordName.lookup(attributes.name),
                StrictDescriptiveCodec.storedSynonyms(attributes.synonyms), attributes.includeOnExport, attributes.exportParents,
                attributes.exportSynonyms, attributes.isPerson, sequence.rawValue, state.isDeleted ? sequence.rawValue : nil,
            ]
        )
    }

    /// Sets every mutable column to `state`. A tombstone keeps the sequence that first made it one.
    static func update(_ db: Database, to state: KeywordState, sequence: CommandSequence) throws {
        let attributes = state.attributes
        try db.execute(
            sql: """
                UPDATE keywords SET parent_id = ?, name = ?, lookup = ?, synonyms = ?, include_on_export = ?, export_parents = ?,
                    export_synonyms = ?, is_person = ?,
                    deleted_sequence = CASE WHEN ? THEN coalesce(deleted_sequence, ?) ELSE NULL END
                WHERE keyword_id = ?
                """,
            arguments: [
                state.parentID.map { StoredValues.blob($0) }, attributes.name, KeywordName.lookup(attributes.name),
                StrictDescriptiveCodec.storedSynonyms(attributes.synonyms), attributes.includeOnExport, attributes.exportParents,
                attributes.exportSynonyms, attributes.isPerson, state.isDeleted, sequence.rawValue, StoredValues.blob(state.id),
            ]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "keyword update changed \(db.changesCount) rows")
        }
    }

    /// Every ID names a live keyword, else `invalidInput` (nothing is assigned to a tombstone
    /// or an unknown keyword).
    static func requireLive(_ db: Database, _ ids: [KeywordID], commandID: CommandID) throws {
        for id in ids {
            let live = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM keywords WHERE keyword_id = ? AND deleted_sequence IS NULL", arguments: [StoredValues.blob(id)]
            ) ?? 0
            guard live == 1 else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a keyword of the change does not exist any more")
            }
        }
    }

    /// The keywords a descriptive change introduces (parents before children), as live rows.
    static func create(_ db: Database, _ drafts: [KeywordDraft], sequence: CommandSequence, commandID: CommandID) throws {
        guard !drafts.isEmpty else { return }
        guard drafts.count <= KeywordEntryParser.maximumEntries * KeywordTree.maximumDepth else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "too many new keywords in one change")
        }
        let changes = drafts.map { draft in
            KeywordChange(before: nil, after: KeywordState(id: draft.id, parentID: draft.parentID, attributes: KeywordAttributes(name: draft.name), isDeleted: false))
        }
        try KeywordDefinitions.validateApply(db, changes, commandID: commandID)
        try KeywordDefinitions.write(db, changes.map(\.after), sequence: sequence)
    }
}

/// Keyword definition changes: validation against the persisted rows and their execution.
///
/// A change set names, per keyword, the state before (nil: the command creates the row) and
/// after. **Apply** requires every row to be exactly in its `before` state and the `after`
/// states to be valid together. **Library undo** requires every row to be exactly in its `after`
/// state and puts it in its reverted state (`before`, or a tombstone of a created row); **redo**
/// is the reverse. If the rows are in neither state, or the target states are no longer valid
/// together (a sibling took the name, the parent was deleted, the keyword is in use), the move
/// is a `conflict`: nothing changes and the user is told.
enum KeywordDefinitions {
    /// Why `targets` cannot hold together with the other rows, or nil.
    static func problem(_ db: Database, targets: [KeywordState], forbidInUse: Bool) throws -> String? {
        var byID: [KeywordID: KeywordState] = [:]
        for state in targets {
            guard byID.updateValue(state, forKey: state.id) == nil else { return "a keyword is changed twice" }
        }
        func current(_ id: KeywordID) throws -> KeywordState? {
            if let target = byID[id] { return target }
            return try KeywordRows.state(db, id: id)
        }
        var liveSiblings = Set<SiblingKey>()
        for state in targets {
            if state.isDeleted {
                // A tombstone must not orphan live keywords or (for an undone create) photos.
                let children = try Row.fetchAll(
                    db, sql: "SELECT keyword_id FROM keywords WHERE parent_id = ? AND deleted_sequence IS NULL", arguments: [StoredValues.blob(state.id)]
                )
                for row in children {
                    let child: KeywordID = try StoredValues.entityID(row["keyword_id"], column: "keyword_id")
                    if byID[child]?.isDeleted != true { return "a keyword with live children cannot be deleted alone" }
                }
                if forbidInUse {
                    let carried = try Int.fetchOne(
                        db, sql: "SELECT count(*) FROM (SELECT 1 FROM variant_keywords WHERE keyword_id = ? LIMIT 1)", arguments: [StoredValues.blob(state.id)]
                    ) ?? 0
                    if carried > 0 { return "the keyword is on photos" }
                }
                continue
            }
            guard state.attributes.isValid else { return "a keyword name or synonym is not valid" }
            // The parent chain: every ancestor live, no cycle, bounded depth.
            var ancestor = state.parentID
            var depth = 0
            while let next = ancestor {
                depth += 1
                guard depth <= KeywordTree.maximumDepth else { return "the keyword hierarchy is deeper than \(KeywordTree.maximumDepth)" }
                guard next != state.id else { return "a keyword cannot be inside itself" }
                guard let parent = try current(next), !parent.isDeleted else { return "the parent keyword does not exist any more" }
                ancestor = parent.parentID
            }
            // Sibling uniqueness by lookup key, among the targets and the other live rows.
            let lookup = KeywordName.lookup(state.attributes.name)
            guard liveSiblings.insert(SiblingKey(parent: state.parentID, lookup: lookup)).inserted else { return "two keywords would share a name" }
            let rows: [Row]
            if let parent = state.parentID {
                rows = try Row.fetchAll(
                    db, sql: "SELECT keyword_id FROM keywords WHERE parent_id = ? AND lookup = ? AND deleted_sequence IS NULL",
                    arguments: [StoredValues.blob(parent), lookup]
                )
            } else {
                rows = try Row.fetchAll(
                    db, sql: "SELECT keyword_id FROM keywords WHERE parent_id IS NULL AND lookup = ? AND deleted_sequence IS NULL", arguments: [lookup]
                )
            }
            for row in rows {
                let other: KeywordID = try StoredValues.entityID(row["keyword_id"], column: "keyword_id")
                // A row of this change set is judged by its own target state above.
                if byID[other] == nil { return "a keyword with this name already exists here" }
            }
        }
        return nil
    }

    private struct SiblingKey: Hashable {
        let parent: KeywordID?
        let lookup: String
    }

    /// Apply: every row is in its `before` state (absent for a create) and the `after` states
    /// are valid together; else `invalidInput` and nothing is written. `forbidInUse`: a keyword
    /// the change tombstones must not be on any Saved head (a delete without photo targets).
    static func validateApply(_ db: Database, _ changes: [KeywordChange], commandID: CommandID, forbidInUse: Bool = false) throws {
        guard !changes.isEmpty, changes.count <= 4096 else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a keyword command changes 1...4096 keywords")
        }
        for change in changes {
            let stored = try KeywordRows.state(db, id: change.keywordID)
            guard stored == change.before, change.before.map({ $0.id == change.after.id }) ?? true else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a keyword changed since the command was planned")
            }
            guard change.before != change.after, !(change.before == nil && change.after.isDeleted) else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a keyword change that changes nothing")
            }
        }
        if let reason = try problem(db, targets: changes.map(\.after), forbidInUse: forbidInUse) {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "keyword change refused: \(reason)")
        }
    }

    /// Writes the target states: rows that exist are updated, the others inserted. Tombstones
    /// are written last and live rows in the given order (parents first), so the sibling index
    /// and the parent references hold at every statement.
    static func write(_ db: Database, _ targets: [KeywordState], sequence: CommandSequence) throws {
        let ordered = targets.filter { !$0.isDeleted } + targets.filter(\.isDeleted)
        for state in ordered {
            if try KeywordRows.state(db, id: state.id) == nil {
                try KeywordRows.insert(db, state, sequence: sequence)
            } else {
                try KeywordRows.update(db, to: state, sequence: sequence)
            }
        }
    }

    /// What a Library undo or redo of `changes` does now. Reads only. `photoTargets` is the
    /// source batch's: a command without photo targets never tombstones a keyword a Saved head
    /// carries (a per-photo step may have put it back since); a delete with photo targets moves
    /// its photos in the same Library step, after the definition.
    static func planMove(_ db: Database, _ direction: HeadMove.Direction, _ changes: [KeywordChange], photoTargets: Int) throws -> DefinitionStatus {
        var inSource = true
        var inTarget = true
        for change in changes {
            let stored = try KeywordRows.state(db, id: change.keywordID)
            let (source, target) = direction == .undo ? (change.after, change.reverted) : (change.reverted, change.after)
            if stored != source { inSource = false }
            if stored != target { inTarget = false }
        }
        if inTarget { return .skipped }
        guard inSource else { return .conflict }
        let targets = changes.map { direction == .undo ? $0.reverted : $0.after }
        // An undone create, or a redone delete without photo targets, must not leave its keyword on photos.
        if try problem(db, targets: targets, forbidInUse: direction == .undo || photoTargets == 0) != nil { return .conflict }
        return direction == .undo ? .reverted : .reapplied
    }

    /// Makes the move ``planMove(_:_:_:photoTargets:)`` planned (`reverted` or `reapplied` only).
    static func executeMove(_ db: Database, _ direction: HeadMove.Direction, _ changes: [KeywordChange], sequence: CommandSequence) throws {
        try write(db, changes.map { direction == .undo ? $0.reverted : $0.after }, sequence: sequence)
    }
}

/// `definition_ops`: what a batch did to a keyword definition.
enum DefinitionOps {
    static let keywordSubject = "keyword"

    struct Record {
        let subjectID: KeywordID
        let photoTargets: Int
        let status: DefinitionStatus
        let payload: Data
        let changes: [KeywordChange]
    }

    /// The definition row of a batch, or nil (no such row, or a catalog without the table).
    static func read(_ db: Database, batch: BatchID) throws -> Record? {
        guard try DescriptiveSchema.isPresent(db) else { return nil }
        guard let row = try Row.fetchOne(
            db, sql: "SELECT subject_kind, subject_id, photo_targets, status, payload FROM definition_ops WHERE batch_id = ?",
            arguments: [StoredValues.blob(batch)]
        ) else { return nil }
        guard row["subject_kind"] as String == keywordSubject, let status = DefinitionStatus(rawValue: row["status"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "definition op outside its domain")
        }
        let payload: Data = row["payload"]
        return Record(
            subjectID: try StoredValues.entityID(row["subject_id"], column: "subject_id"),
            photoTargets: Int(try StoredValues.integer(row["photo_targets"], column: "photo_targets")), status: status, payload: payload,
            changes: try DescriptiveSets.codec.decodeKeywordChanges(payload, context: .read)
        )
    }

    static func insert(
        _ db: Database, batch: BatchID, command: CommandID, subject: KeywordID, photoTargets: Int, status: DefinitionStatus, payload: Data
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO definition_ops(batch_id, command_id, subject_kind, subject_id, photo_targets, status, payload)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(batch), StoredValues.blob(command), keywordSubject, StoredValues.blob(subject), Int64(photoTargets),
                status.rawValue, payload,
            ]
        )
    }

    /// The Library undo/redo of a batch with a definition row, inside `batch.undo`/`batch.redo`'s
    /// first chunk: the planned move is made and recorded for the undo/redo batch.
    static func move(
        _ db: Database, _ direction: HeadMove.Direction, source: Record, status: DefinitionStatus, batch: BatchID, command: CommandID,
        sequence: CommandSequence
    ) throws {
        if status == .reverted || status == .reapplied {
            try KeywordDefinitions.executeMove(db, direction, source.changes, sequence: sequence)
        }
        try insert(db, batch: batch, command: command, subject: source.subjectID, photoTargets: source.photoTargets, status: status,
                   payload: source.payload)
    }
}

/// Keyword definition commands without photo targets (S19c): create, rename, move, edit, or the
/// delete of a keyword no head carries. One command and one writer transaction:
/// replay → the header and the changes are checked against the persisted rows → the command row
/// (result final at insert) → the `batches` row (`target_count` 1, no items) pushed on the Library
/// undo list, the redo list cleared → the keyword rows written → the `definition_ops` row.
enum KeywordDefinitionTransactions {
    static func commit(_ db: Database, _ chunk: KeywordDefinitionChunk) throws -> BatchChunkAcknowledgement {
        let header = chunk.header
        let kind = header.kind
        guard DescriptiveBatchKind.definitionKinds.contains(kind) else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "not a keyword definition kind")
        }
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: kind, intent: chunk.intent) {
            return try BatchTransactions.acknowledgement(recorded, commandID: chunk.commandID, batchID: header.batchID)
        }
        guard try DescriptiveSchema.isPresent(db) else {
            throw PhotoError(
                .unsupportedOperation, detail: .migrationRequiresBackup, commandID: chunk.commandID,
                safeDiagnostic: "keywords need a newer catalog schema"
            )
        }
        let changes = chunk.definition.changes
        guard header.role == .apply, header.sourceBatchID == nil, header.field == DescriptiveBatchKind.keywordField,
              header.value == chunk.definition.subjectID.description, header.targetCount == 1, header.chunkCount == 1,
              (1...256).contains(header.label.utf8.count), changes.contains(where: { $0.keywordID == chunk.definition.subjectID }),
              shapeMatches(kind, changes)
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "keyword command header does not match its changes")
        }
        // A delete without photo targets was planned when no head carried the keywords; if one does
        // now, the plan is stale (photos would keep a tombstone), so nothing is written.
        try KeywordDefinitions.validateApply(db, changes, commandID: chunk.commandID, forbidInUse: kind == DescriptiveBatchKind.keywordDelete)
        let payload = try DescriptiveSets.codec.encode(changes)
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: kind, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(BatchChunkResult(batchID: header.batchID, chunkIndex: 0, sequence: sequence.rawValue, items: [], definition: .applied))
        }
        try BatchTransactions.recordBatch(db, header, chunkIndex: 0, sequence: sequence, commandID: chunk.commandID)
        try LibraryUndoList.clearRedo(db)  // rehearsal: the one generic list's writer (S19b)
        try BatchTransactions.push(db, header.batchID, on: "undo")
        try KeywordDefinitions.write(db, changes.map(\.after), sequence: sequence)
        try DefinitionOps.insert(
            db, batch: header.batchID, command: chunk.commandID, subject: chunk.definition.subjectID, photoTargets: 0, status: .applied,
            payload: payload
        )
        return BatchChunkAcknowledgement(
            commandID: chunk.commandID, sequence: sequence,
            result: BatchChunkResult(batchID: header.batchID, chunkIndex: 0, sequence: sequence.rawValue, items: [], definition: .applied),
            replayed: false
        )
    }

    /// The changes have the shape their kind names.
    static func shapeMatches(_ kind: String, _ changes: [KeywordChange]) -> Bool {
        switch kind {
        case DescriptiveBatchKind.keywordCreate:
            return changes.allSatisfy { $0.before == nil && !$0.after.isDeleted }
        case DescriptiveBatchKind.keywordDelete:
            return changes.allSatisfy { $0.before?.isDeleted == false && $0.after == $0.before?.deleted(true) }
        case DescriptiveBatchKind.keywordRename:
            guard changes.count == 1, let before = changes[0].before else { return false }
            var renamed = before
            renamed.attributes.name = changes[0].after.attributes.name
            return renamed == changes[0].after && !before.isDeleted
        case DescriptiveBatchKind.keywordMove:
            guard changes.count == 1, let before = changes[0].before else { return false }
            var moved = before
            moved.parentID = changes[0].after.parentID
            return moved == changes[0].after && !before.isDeleted
        case DescriptiveBatchKind.keywordEdit:
            guard changes.count == 1, let before = changes[0].before else { return false }
            return before.parentID == changes[0].after.parentID && !before.isDeleted && !changes[0].after.isDeleted
        default:
            return false
        }
    }
}
