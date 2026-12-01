/// Migration v3 (S05): history, undo/redo, snapshots and gesture recovery checkpoints. The S05
/// brief section 3.2 DDL as accepted by the orchestrator (C5-1, C5-20; document 30 R1
/// extension rows `redo_entries`, `snapshots`, `recovery_checkpoints`):
/// - `history_events_event_variant`: the composite parent key a redo entry needs to require a
///   same-variant source event (C5-20; v1 has only `event_id` unique);
/// - `redo_entries`: per variant, a contiguous stack (positions 0…n−1, top = highest) of
///   revisions an undo left, each with the undo event that pushed it;
/// - `snapshots`: a named, immutable pin of one revision of the variant (no UI until S20);
/// - `recovery_checkpoints`: at most one row per gesture and per variant, holding the latest
///   transient recipe of an unfinished gesture; it takes no command sequence.
///
/// Left to the application and the verifier (V35–V37), not SQL: stack contiguity, each redo
/// target's parent being the target above it or the head, and an empty stack after any
/// revision-creating event. Not in v3, per "with its consuming slice" (document 30):
/// `checkpoint_artifacts`, `mask_nodes`/`mask_edges`, `backup_*`, `job_items`, `profiles`,
/// `batch_items` (S05a adds flags/ratings and batches as v4).
///
/// `minimumReader: 1`, `minimumWriter: 3`. FROZEN once shipped: the golden file
/// `Tests/Fixtures/catalog/schema-v3.sql` must keep matching. Later changes are new migrations.
enum V3HistorySchema {
    static let identifier = "v3"

    // BEGIN V3 DDL
    static let ddl = """
        CREATE UNIQUE INDEX history_events_event_variant ON history_events(event_id, variant_id);
        CREATE TABLE redo_entries(
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         position INTEGER NOT NULL CHECK(position>=0),
         target_revision BLOB NOT NULL,
         source_event BLOB NOT NULL,
         PRIMARY KEY(variant_id, position),
         UNIQUE(variant_id, target_revision),
         FOREIGN KEY(target_revision, variant_id) REFERENCES revisions(revision_id, variant_id),
         FOREIGN KEY(source_event, variant_id) REFERENCES history_events(event_id, variant_id)
        ) WITHOUT ROWID;
        CREATE TABLE snapshots(
         snapshot_id BLOB PRIMARY KEY NOT NULL CHECK(length(snapshot_id)=16),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         revision_id BLOB NOT NULL,
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         sequence INTEGER NOT NULL CHECK(sequence>0),
         name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 256),
         UNIQUE(command_id),
         FOREIGN KEY(revision_id, variant_id) REFERENCES revisions(revision_id, variant_id)
        );
        CREATE INDEX snapshots_variant ON snapshots(variant_id, sequence);
        CREATE INDEX snapshots_revision ON snapshots(revision_id);
        CREATE TABLE recovery_checkpoints(
         gesture_id BLOB PRIMARY KEY NOT NULL CHECK(length(gesture_id)=16),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         base_revision BLOB NOT NULL,
         base_generation INTEGER NOT NULL CHECK(base_generation>=0),
         checkpoint_sequence INTEGER NOT NULL CHECK(checkpoint_sequence>0),
         kind TEXT NOT NULL CHECK(kind IN ('develop.gesture')),
         recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576),
         recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32),
         recorded_at_ms INTEGER NOT NULL,
         UNIQUE(variant_id),
         FOREIGN KEY(base_revision, variant_id) REFERENCES revisions(revision_id, variant_id)
        );
        CREATE TRIGGER snapshot_immutable BEFORE UPDATE OF variant_id, revision_id, command_id, sequence ON snapshots
        BEGIN SELECT RAISE(ABORT,'immutable snapshot'); END;
        """
    // END V3 DDL
}
