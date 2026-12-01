import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Snapshot commands (S05 brief section 3.1, C5-1; no UI until S20):
/// - `snapshot.create` pins a revision of the variant under a name. It is no head move: no
///   history event, no generation change.
/// - `snapshot.apply` creates a new revision **copying the snapshot revision's recipe bytes
///   and artifacts** whose parent is the current head (through ``RevisionWriter``), so ⌘Z
///   returns to the previous head. Its flag, rating and label are the current head's (S05a,
///   V46): a snapshot pins develop settings, not culling decisions.
/// - `snapshot.delete` removes only the snapshot row; its revision is never deleted.
/// - `snapshot.rename` (S20b) changes only the name (the v3 trigger freezes everything else).
/// - `snapshot.update` (S20b, "Update with Current Settings") deletes the snapshot and inserts
///   one with the same name that pins another revision, in one transaction: a pin is immutable.
///   The revision the old snapshot pinned stays.
/// Rename, update, create and delete move no head: no history event, no generation change,
/// and they are on no undo list (the panel confirms a delete).
enum SnapshotTransactions {
    struct CreateResult: Codable {
        let snapshotID: SnapshotID
        let revisionID: RevisionID
        let sequence: Int64
        /// The stored (trimmed) name; recorded since S20b so the verifier can replay names (V103).
        var name: String?
    }

    struct RenameResult: Codable {
        let snapshotID: SnapshotID
        /// The revision the snapshot pinned when it was renamed, and the snapshot's own sequence.
        let revisionID: RevisionID
        let snapshotSequence: Int64
        let name: String
        let sequence: Int64
    }

    struct UpdateResult: Codable {
        /// The snapshot the command left.
        let snapshotID: SnapshotID
        let replacedSnapshotID: SnapshotID
        let revisionID: RevisionID
        let name: String
        let sequence: Int64
    }

    struct DeleteResult: Codable {
        let snapshotID: SnapshotID
        let sequence: Int64
    }

    static func create(_ db: Database, _ create: SnapshotCreate) throws -> SnapshotRecord {
        if let recorded = try CommandLedger.replay(db, id: create.commandID, kind: EditCommandKind.snapshotCreate, intent: create.intent) {
            let result = try CanonicalJSON.decode(CreateResult.self, from: recorded.result)
            return SnapshotRecord(
                snapshotID: result.snapshotID, variantID: create.variantID, revisionID: result.revisionID, name: result.name ?? create.name,
                sequence: recorded.sequence
            )
        }
        let name = try validName(create.name, commandID: create.commandID)
        let sequence = try CommandLedger.insert(db, id: create.commandID, kind: EditCommandKind.snapshotCreate, intent: create.intent) { sequence in
            try CanonicalJSON.encode(CreateResult(snapshotID: create.snapshotID, revisionID: create.revisionID, sequence: sequence.rawValue, name: name))
        }
        // The composite FK requires the revision to belong to the variant.
        try db.execute(
            sql: "INSERT INTO snapshots(snapshot_id, variant_id, revision_id, command_id, sequence, name) VALUES(?, ?, ?, ?, ?, ?)",
            arguments: [
                StoredValues.blob(create.snapshotID), StoredValues.blob(create.variantID), StoredValues.blob(create.revisionID),
                StoredValues.blob(create.commandID), sequence.rawValue, name,
            ]
        )
        return SnapshotRecord(snapshotID: create.snapshotID, variantID: create.variantID, revisionID: create.revisionID, name: name, sequence: sequence)
    }

    static func apply(_ db: Database, _ apply: SnapshotApply) throws -> EditAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: apply.commandID, kind: EditCommandKind.snapshotApply, intent: apply.intent) {
            return try EditResults.acknowledgement(recorded, commandID: apply.commandID, variantID: apply.variantID)
        }
        guard let snapshot = try Row.fetchOne(
            db,
            sql: """
                SELECT s.name, r.recipe, r.recipe_hash, r.revision_id FROM snapshots s
                JOIN revisions r ON r.revision_id = s.revision_id AND r.variant_id = s.variant_id
                WHERE s.snapshot_id = ? AND s.variant_id = ?
                """,
            arguments: [StoredValues.blob(apply.snapshotID), StoredValues.blob(apply.variantID)]
        ) else {
            throw PhotoError(.invalidInput, commandID: apply.commandID, safeDiagnostic: "no such snapshot of this variant")
        }
        let name: String = snapshot["name"]
        let recipe: Data = snapshot["recipe"]
        let recipeHash = try StoredValues.digest(snapshot["recipe_hash"], column: "recipe_hash")
        let source: RevisionID = try StoredValues.entityID(snapshot["revision_id"], column: "revision_id")
        let artifacts = try RevisionWriter.artifacts(db, of: source)
        let commit = RevisionCommit(
            commandID: apply.commandID, kind: EditCommandKind.snapshotApply, intent: apply.intent, variantID: apply.variantID,
            baseRevisionID: apply.baseRevisionID, expectedGeneration: apply.expectedGeneration, newRevisionID: apply.newRevisionID,
            historyEventID: apply.historyEventID, action: .snapshotApply, label: HistoryLabels.snapshotApply(name), recipe: recipe,
            recipeHash: recipeHash, artifacts: artifacts
        )
        return try CommitEditTransaction.run(db, commit)
    }

    static func delete(_ db: Database, _ delete: SnapshotDelete) throws -> CommandSequence {
        if let recorded = try CommandLedger.replay(db, id: delete.commandID, kind: EditCommandKind.snapshotDelete, intent: delete.intent) {
            return recorded.sequence
        }
        let sequence = try CommandLedger.insert(db, id: delete.commandID, kind: EditCommandKind.snapshotDelete, intent: delete.intent) { sequence in
            try CanonicalJSON.encode(DeleteResult(snapshotID: delete.snapshotID, sequence: sequence.rawValue))
        }
        try db.execute(sql: "DELETE FROM snapshots WHERE snapshot_id = ?", arguments: [StoredValues.blob(delete.snapshotID)])
        guard db.changesCount == 1 else {
            throw PhotoError(.invalidInput, commandID: delete.commandID, safeDiagnostic: "no such snapshot")
        }
        return sequence
    }

    /// The trimmed name, 1…256 UTF-8 bytes (the column CHECK counts characters; bytes are stricter).
    static func validName(_ name: String, commandID: CommandID) throws -> String {
        guard let valid = SnapshotNames.normalized(name) else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "snapshot name must be 1...256 bytes")
        }
        return valid
    }

    // MARK: S20b: rename and update

    static func rename(_ db: Database, _ rename: SnapshotRename) throws -> SnapshotCommandOutcome {
        if let recorded = try CommandLedger.replay(db, id: rename.commandID, kind: EditCommandKind.snapshotRename, intent: rename.intent) {
            // The recorded outcome (the snapshot may have been renamed, updated or deleted since).
            let result = try CanonicalJSON.decode(RenameResult.self, from: recorded.result)
            let record = SnapshotRecord(
                snapshotID: result.snapshotID, variantID: rename.variantID, revisionID: result.revisionID, name: result.name,
                sequence: try CommandSequence(result.snapshotSequence)
            )
            return SnapshotCommandOutcome(commandID: rename.commandID, kind: EditCommandKind.snapshotRename, sequence: recorded.sequence,
                                          snapshotID: result.snapshotID, snapshot: record)
        }
        let name = try validName(rename.name, commandID: rename.commandID)
        guard let existing = try record(db, snapshot: rename.snapshotID, variant: rename.variantID) else {
            throw PhotoError(.invalidInput, commandID: rename.commandID, safeDiagnostic: "no such snapshot of this variant")
        }
        let sequence = try CommandLedger.insert(db, id: rename.commandID, kind: EditCommandKind.snapshotRename, intent: rename.intent) { sequence in
            try CanonicalJSON.encode(RenameResult(
                snapshotID: rename.snapshotID, revisionID: existing.revisionID, snapshotSequence: existing.sequence.rawValue, name: name,
                sequence: sequence.rawValue
            ))
        }
        try db.execute(
            sql: "UPDATE snapshots SET name = ? WHERE snapshot_id = ? AND variant_id = ?",
            arguments: [name, StoredValues.blob(rename.snapshotID), StoredValues.blob(rename.variantID)]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: rename.commandID, safeDiagnostic: "snapshot rename changed \(db.changesCount) rows")
        }
        let record = SnapshotRecord(
            snapshotID: existing.snapshotID, variantID: existing.variantID, revisionID: existing.revisionID, name: name, sequence: existing.sequence
        )
        return SnapshotCommandOutcome(commandID: rename.commandID, kind: EditCommandKind.snapshotRename, sequence: sequence,
                                      snapshotID: existing.snapshotID, snapshot: record)
    }

    static func update(_ db: Database, _ update: SnapshotUpdate) throws -> SnapshotCommandOutcome {
        if let recorded = try CommandLedger.replay(db, id: update.commandID, kind: EditCommandKind.snapshotUpdate, intent: update.intent) {
            let result = try CanonicalJSON.decode(UpdateResult.self, from: recorded.result)
            let record = SnapshotRecord(
                snapshotID: result.snapshotID, variantID: update.variantID, revisionID: result.revisionID, name: result.name,
                sequence: recorded.sequence
            )
            return SnapshotCommandOutcome(commandID: update.commandID, kind: EditCommandKind.snapshotUpdate, sequence: recorded.sequence,
                                          snapshotID: result.snapshotID, snapshot: record)
        }
        guard update.newSnapshotID != update.snapshotID else {
            throw PhotoError(.invalidInput, commandID: update.commandID, safeDiagnostic: "a snapshot update needs a new snapshot ID")
        }
        guard let existing = try record(db, snapshot: update.snapshotID, variant: update.variantID) else {
            throw PhotoError(.invalidInput, commandID: update.commandID, safeDiagnostic: "no such snapshot of this variant")
        }
        let sequence = try CommandLedger.insert(db, id: update.commandID, kind: EditCommandKind.snapshotUpdate, intent: update.intent) { sequence in
            try CanonicalJSON.encode(UpdateResult(
                snapshotID: update.newSnapshotID, replacedSnapshotID: update.snapshotID, revisionID: update.revisionID, name: existing.name,
                sequence: sequence.rawValue
            ))
        }
        try db.execute(sql: "DELETE FROM snapshots WHERE snapshot_id = ?", arguments: [StoredValues.blob(update.snapshotID)])
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: update.commandID, safeDiagnostic: "the replaced snapshot was not removed")
        }
        // The composite FK requires the pinned revision to belong to the variant.
        try db.execute(
            sql: "INSERT INTO snapshots(snapshot_id, variant_id, revision_id, command_id, sequence, name) VALUES(?, ?, ?, ?, ?, ?)",
            arguments: [
                StoredValues.blob(update.newSnapshotID), StoredValues.blob(update.variantID), StoredValues.blob(update.revisionID),
                StoredValues.blob(update.commandID), sequence.rawValue, existing.name,
            ]
        )
        let record = SnapshotRecord(
            snapshotID: update.newSnapshotID, variantID: update.variantID, revisionID: update.revisionID, name: existing.name, sequence: sequence
        )
        return SnapshotCommandOutcome(commandID: update.commandID, kind: EditCommandKind.snapshotUpdate, sequence: sequence,
                                      snapshotID: update.newSnapshotID, snapshot: record)
    }

    /// One snapshot of `variant`, or nil.
    static func record(_ db: Database, snapshot: SnapshotID, variant: VariantID) throws -> SnapshotRecord? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT revision_id, name, sequence FROM snapshots WHERE snapshot_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(snapshot), StoredValues.blob(variant)]
        ) else { return nil }
        return SnapshotRecord(
            snapshotID: snapshot, variantID: variant, revisionID: try StoredValues.entityID(row["revision_id"], column: "revision_id"),
            name: row["name"], sequence: try CommandSequence(try StoredValues.integer(row["sequence"], column: "sequence"))
        )
    }

    static func list(_ db: Database, variant: VariantID) throws -> [SnapshotRecord] {
        try Row.fetchAll(
            db, sql: "SELECT snapshot_id, revision_id, name, sequence FROM snapshots WHERE variant_id = ? ORDER BY sequence",
            arguments: [StoredValues.blob(variant)]
        ).map { row in
            SnapshotRecord(
                snapshotID: try StoredValues.entityID(row["snapshot_id"], column: "snapshot_id"), variantID: variant,
                revisionID: try StoredValues.entityID(row["revision_id"], column: "revision_id"), name: row["name"],
                sequence: try CommandSequence(try StoredValues.integer(row["sequence"], column: "sequence"))
            )
        }
    }
}
