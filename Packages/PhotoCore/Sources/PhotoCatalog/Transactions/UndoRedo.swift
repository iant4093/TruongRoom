import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Head-moving undo and redo (S05 brief section 3.1; document 21: "Undo moves the head to a
/// retained revision and records a new history/audit event; redo restores the recorded
/// target"). One writer transaction each:
/// - **undo**: the head must be `from` at the expected generation and `to` must be
///   `parent(from)` (the import baseline has none: nothing to undo). A history event
///   `action='undo'` (before `from`, after `to`) is recorded, the head moves, and `from` is
///   pushed on top of the variant's `redo_entries` with that event as its source.
/// - **redo**: `to` must be the top of `redo_entries` and `parent(to)` must be the head
///   (otherwise `integrityFailure`); the entry is popped and a `redo` event recorded.
/// Old revisions are never rewritten; a later edit branches (the redo stack is cleared by
/// ``RevisionWriter``).
enum HeadMoveTransaction {
    static func run(_ db: Database, _ move: HeadMove) throws -> EditAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: move.commandID, kind: move.kind, intent: move.intent) {
            return try EditResults.acknowledgement(recorded, commandID: move.commandID, variantID: move.variantID)
        }
        let head = try VariantHeadQuery.head(db, variant: move.variantID)
        guard head.revision == move.from, head.generation == move.expectedGeneration else {
            throw PhotoError(
                .staleGeneration, retryability: .permanent, commandID: move.commandID,
                safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(move.expectedGeneration.rawValue))"
            )
        }
        let popPosition = try validate(db, move.direction, variant: move.variantID, from: move.from, to: move.to, commandID: move.commandID)
        let recipeHash = try targetRecipeHash(db, move.to, variant: move.variantID, commandID: move.commandID)
        let generation = try move.expectedGeneration.next()
        let sequence = try CommandLedger.insert(db, id: move.commandID, kind: move.kind, intent: move.intent) { sequence in
            try CanonicalJSON.encode(EditCommandResult(
                revisionID: move.to, generation: generation.rawValue, sequence: sequence.rawValue, recipeHash: recipeHash, osRawIdentity: nil
            ))
        }
        let advanced = try apply(
            db, move.direction, variant: move.variantID, from: move.from, to: move.to, expected: move.expectedGeneration,
            event: move.historyEventID, commandID: move.commandID, sequence: sequence, label: move.label, popPosition: popPosition
        )
        guard advanced == generation else {
            throw PhotoError(.integrityFailure, commandID: move.commandID, safeDiagnostic: "head advanced to an unexpected generation")
        }
        return EditAcknowledgement(
            commandID: move.commandID, variantID: move.variantID, revisionID: move.to, sequence: sequence, generation: generation,
            recipeHash: recipeHash, replayed: false
        )
    }

    /// Checks a head move whose head the caller already compared: undo requires `to = parent(from)`
    /// (the import baseline has none); redo requires `to` = the top of `redo_entries` and
    /// `parent(to) = from`. Returns the redo entry's position to pop.
    static func validate(
        _ db: Database, _ direction: HeadMove.Direction, variant: VariantID, from: RevisionID, to: RevisionID, commandID: CommandID
    ) throws -> Int64? {
        switch direction {
        case .undo:
            guard let parent = try parent(db, of: from, variant: variant) else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "nothing to undo: the head is the import baseline")
            }
            guard parent == to else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "undo target is not the head's parent")
            }
            return nil
        case .redo:
            guard let top = try Row.fetchOne(
                db, sql: "SELECT position, target_revision FROM redo_entries WHERE variant_id = ? ORDER BY position DESC LIMIT 1",
                arguments: [StoredValues.blob(variant)]
            ) else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "nothing to redo")
            }
            let target: RevisionID = try StoredValues.entityID(top["target_revision"], column: "target_revision")
            guard target == to else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "redo target is not the top of the redo stack")
            }
            guard try parent(db, of: target, variant: variant) == from else {
                throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "the redo target's parent is not the head")
            }
            return try StoredValues.integer(top["position"], column: "position")
        }
    }

    static func targetRecipeHash(_ db: Database, _ target: RevisionID, variant: VariantID, commandID: CommandID) throws -> SHA256Digest {
        guard let targetHash = try DatabaseValue.fetchOne(
            db, sql: "SELECT recipe_hash FROM revisions WHERE revision_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(target), StoredValues.blob(variant)]
        ) else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "head-move target revision is missing")
        }
        return try StoredValues.digest(targetHash, column: "recipe_hash")
    }

    /// Records the `undo`/`redo` history event, moves the head by compare-and-advance and pushes
    /// (undo) or pops (redo) the variant's redo entry. Shared by Develop ⌘Z/⇧⌘Z and the items
    /// of a Library batch undo/redo (S05a), so both leave the same per-photo history.
    static func apply(
        _ db: Database, _ direction: HeadMove.Direction, variant: VariantID, from: RevisionID, to: RevisionID,
        expected: VariantGeneration, event: HistoryEventID, commandID: CommandID, sequence: CommandSequence, label: String,
        popPosition: Int64?
    ) throws -> VariantGeneration {
        try db.execute(
            sql: """
                INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(event), StoredValues.blob(variant), StoredValues.blob(commandID),
                sequence.rawValue, StoredValues.blob(from), StoredValues.blob(to),
                direction == .undo ? HistoryAction.undo.rawValue : HistoryAction.redo.rawValue, label,
            ]
        )
        let advanced = try CatalogSequencing.advanceHead(db, variant: variant, expected: expected, newHead: to)
        switch direction {
        case .undo:
            let next = try Int64.fetchOne(
                db, sql: "SELECT coalesce(max(position) + 1, 0) FROM redo_entries WHERE variant_id = ?",
                arguments: [StoredValues.blob(variant)]
            ) ?? 0
            try db.execute(
                sql: "INSERT INTO redo_entries(variant_id, position, target_revision, source_event) VALUES(?, ?, ?, ?)",
                arguments: [StoredValues.blob(variant), next, StoredValues.blob(from), StoredValues.blob(event)]
            )
        case .redo:
            try db.execute(
                sql: "DELETE FROM redo_entries WHERE variant_id = ? AND position = ?",
                arguments: [StoredValues.blob(variant), popPosition ?? -1]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "redo entry was not removed")
            }
        }
        return advanced
    }

    /// `parent_revision` of a revision of this variant (nil for the import baseline).
    static func parent(_ db: Database, of revision: RevisionID, variant: VariantID) throws -> RevisionID? {
        guard let value = try DatabaseValue.fetchOne(
            db, sql: "SELECT parent_revision FROM revisions WHERE revision_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(revision), StoredValues.blob(variant)]
        ) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "revision is not part of the variant")
        }
        return try StoredValues.optionalEntityID(value, column: "parent_revision")
    }
}
