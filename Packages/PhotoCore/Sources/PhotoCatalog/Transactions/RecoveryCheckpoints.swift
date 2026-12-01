import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Gesture recovery checkpoints (S05 brief sections 2.4–2.5; document 21: "Long gestures
/// maintain a separate checkpoint keyed to base revision … Gesture end promotes one final
/// revision and deletes its checkpoint transactionally").
///
/// A checkpoint write takes no command sequence and no history row. It is skipped when the
/// variant's head or generation is no longer its base, and never replaces a newer write of
/// the same gesture. A newer gesture on the same variant supersedes an older gesture's row
/// (at most one live gesture per variant). Recovery and discard at launch are commands.
enum RecoveryCheckpointTransactions {
    static let kind = "develop.gesture"

    static func write(_ db: Database, _ checkpoint: GestureCheckpoint) throws -> CheckpointWriteOutcome {
        let head = try VariantHeadQuery.head(db, variant: checkpoint.variantID)
        guard head.revision == checkpoint.baseRevisionID, head.generation == checkpoint.baseGeneration else {
            return .skippedStaleBase
        }
        guard checkpoint.checkpointSequence > 0 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "checkpoint sequence must be > 0")
        }
        _ = try RevisionWriter.codec.decode(checkpoint.recipe, ownerAssetID: head.assetID, context: .write)
        try db.execute(
            sql: "DELETE FROM recovery_checkpoints WHERE variant_id = ? AND gesture_id <> ?",
            arguments: [StoredValues.blob(checkpoint.variantID), StoredValues.blob(checkpoint.gestureID)]
        )
        try db.execute(
            sql: """
                INSERT INTO recovery_checkpoints(gesture_id, variant_id, base_revision, base_generation, checkpoint_sequence, kind,
                    recipe, recipe_hash, recorded_at_ms)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(gesture_id) DO UPDATE SET
                    base_revision = excluded.base_revision, base_generation = excluded.base_generation,
                    checkpoint_sequence = excluded.checkpoint_sequence, recipe = excluded.recipe,
                    recipe_hash = excluded.recipe_hash, recorded_at_ms = excluded.recorded_at_ms
                WHERE excluded.checkpoint_sequence > recovery_checkpoints.checkpoint_sequence
                    AND excluded.variant_id = recovery_checkpoints.variant_id
                """,
            arguments: [
                StoredValues.blob(checkpoint.gestureID), StoredValues.blob(checkpoint.variantID), StoredValues.blob(checkpoint.baseRevisionID),
                checkpoint.baseGeneration.rawValue, checkpoint.checkpointSequence, kind, checkpoint.recipe,
                StoredValues.blob(checkpoint.recipeHash), checkpoint.recordedAtMilliseconds,
            ]
        )
        return db.changesCount == 1 ? .written : .superseded
    }

    static func delete(_ db: Database, gestures: [GestureID]) throws {
        for gesture in gestures {
            try db.execute(sql: "DELETE FROM recovery_checkpoints WHERE gesture_id = ?", arguments: [StoredValues.blob(gesture)])
        }
    }

    static func all(_ db: Database) throws -> [GestureCheckpoint] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT gesture_id, variant_id, base_revision, base_generation, checkpoint_sequence, recipe, recipe_hash, recorded_at_ms
                FROM recovery_checkpoints ORDER BY recorded_at_ms, gesture_id
                """
        ).map { row in
            GestureCheckpoint(
                gestureID: try StoredValues.entityID(row["gesture_id"], column: "gesture_id"),
                variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                baseRevisionID: try StoredValues.entityID(row["base_revision"], column: "base_revision"),
                baseGeneration: try VariantGeneration(try StoredValues.integer(row["base_generation"], column: "base_generation")),
                checkpointSequence: try StoredValues.integer(row["checkpoint_sequence"], column: "checkpoint_sequence"),
                recipe: row["recipe"], recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
                recordedAtMilliseconds: try StoredValues.integer(row["recorded_at_ms"], column: "recorded_at_ms")
            )
        }
    }

    struct DiscardResult: Codable {
        let gestureID: GestureID
        let deleted: Int
        let sequence: Int64
    }

    /// `edit.discardCheckpoint`: a logged command that deletes a stale checkpoint.
    static func discard(_ db: Database, _ discard: CheckpointDiscard) throws -> CommandSequence {
        if let recorded = try CommandLedger.replay(db, id: discard.commandID, kind: EditCommandKind.discardCheckpoint, intent: discard.intent) {
            return recorded.sequence
        }
        let existing = try Int.fetchOne(
            db, sql: "SELECT count(*) FROM recovery_checkpoints WHERE gesture_id = ?", arguments: [StoredValues.blob(discard.gestureID)]
        ) ?? 0
        let sequence = try CommandLedger.insert(db, id: discard.commandID, kind: EditCommandKind.discardCheckpoint, intent: discard.intent) { sequence in
            try CanonicalJSON.encode(DiscardResult(gestureID: discard.gestureID, deleted: existing, sequence: sequence.rawValue))
        }
        try db.execute(sql: "DELETE FROM recovery_checkpoints WHERE gesture_id = ?", arguments: [StoredValues.blob(discard.gestureID)])
        return sequence
    }
}
