/// Migration v4 (S05a): flags, ratings and color labels on immutable revisions, batches over a
/// frozen target list, and the generic Library undo/redo list (S05a brief section 2.4, accepted
/// by the orchestrator with C5a-1…13; S19 prep amendment C19-1(b); ADR-041, ADR-048):
/// - `revisions.pick/rating/color_label`: every revision carries the variant's metadata at that
///   revision. A metadata change is a new revision that copies its base's recipe bytes; every
///   other revision-creating path copies the base's metadata (V46). Defaults are the import
///   values, so existing rows need no rewrite.
/// - `batches`: one header row per batch (apply, or a Library undo/redo of an applied batch).
///   `kind`, `field` and `scope` are bounded open tokens and `value` holds up to 1 MiB (the
///   recipe cap), so later kinds (S19: descriptive patches as JSON, collection membership,
///   Remove from Catalog) need no table rebuild. The application and the verifier know the
///   values per kind (V45/V47).
/// - `batch_items`: the items of **revision-producing** kinds (S05a: `metadata.set` and its
///   undo/redo): one result per frozen target with expected generation, before/after composite
///   revision keys (document 30), the chunk command and the status. A kind that creates no
///   revision keeps its items in its own table keyed by `batch_id`; nothing in `batches` or the
///   undo list assumes every batch has `batch_items` rows.
/// - `library_undo_entries`: the catalog-level Library ⌘Z / ⇧⌘Z lists, generic over what an
///   entry is: `(stack, position, entry_kind, entry_id)`, each list contiguous from position 0,
///   top = highest. There is no foreign key to one table; each entry kind is validated by its
///   own trigger (`batch` → an applied `batches` row) and by the verifier (V48), so a later
///   entry kind (for example S19's `library_op` rows) only adds its table and trigger.
/// - Batches and their items are immutable and never deleted (no pruning in R1). A later
///   physical purge (S05b clean-up) has to relax the `*_permanent` triggers in a migration.
///
/// Left to the application and the verifier (V47/V48), not SQL: list contiguity, lists holding
/// only applied entries, an empty redo list after a new applied entry, `applied` items whose
/// `after` is a child of `before` created by the item's command with an `action='metadata'`
/// history event, and contiguous `item_index` within committed chunks.
///
/// `minimumReader: 1`, `minimumWriter: 4`: a v3 writer would omit the new columns and reset
/// ratings on every edit; a v3 reader stays safe (it does not show them). FROZEN once shipped:
/// the golden file `Tests/Fixtures/catalog/schema-v4.sql` must keep matching.
enum V4MetadataSchema {
    static let identifier = "v4"

    // BEGIN V4 DDL
    static let ddl = """
        ALTER TABLE revisions ADD COLUMN pick INTEGER NOT NULL DEFAULT 0 CHECK(pick IN (-1,0,1));
        ALTER TABLE revisions ADD COLUMN rating INTEGER NOT NULL DEFAULT 0 CHECK(rating BETWEEN 0 AND 5);
        ALTER TABLE revisions ADD COLUMN color_label TEXT NOT NULL DEFAULT 'none' CHECK(color_label IN ('none','red','yellow','green','blue','purple'));
        CREATE TABLE batches(
         batch_id BLOB PRIMARY KEY NOT NULL CHECK(length(batch_id)=16),
         kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64),
         role TEXT NOT NULL CHECK(role IN ('apply','undo','redo')),
         field TEXT NOT NULL CHECK(typeof(field)='text' AND length(field) BETWEEN 1 AND 64),
         value TEXT NOT NULL CHECK(typeof(value)='text' AND length(CAST(value AS BLOB)) BETWEEN 1 AND 1048576),
         source_batch BLOB REFERENCES batches(batch_id),
         scope TEXT NOT NULL CHECK(typeof(scope)='text' AND length(scope) BETWEEN 1 AND 64),
         target_count INTEGER NOT NULL CHECK(target_count BETWEEN 1 AND 1000000),
         chunk_count INTEGER NOT NULL CHECK(chunk_count BETWEEN 1 AND 1000000),
         first_sequence INTEGER NOT NULL CHECK(first_sequence>0),
         label TEXT NOT NULL CHECK(length(label) BETWEEN 1 AND 256),
         CHECK((role='apply') = (source_batch IS NULL))
        );
        CREATE TABLE batch_items(
         batch_id BLOB NOT NULL REFERENCES batches(batch_id),
         item_index INTEGER NOT NULL CHECK(item_index>=0),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         expected_generation INTEGER NOT NULL CHECK(expected_generation>=0),
         before_revision BLOB NOT NULL,
         after_revision BLOB NOT NULL,
         status TEXT NOT NULL CHECK(status IN ('applied','unchanged','reverted','reapplied','skipped','conflict')),
         PRIMARY KEY(batch_id, item_index),
         UNIQUE(batch_id, variant_id),
         FOREIGN KEY(before_revision, variant_id) REFERENCES revisions(revision_id, variant_id),
         FOREIGN KEY(after_revision, variant_id) REFERENCES revisions(revision_id, variant_id),
         CHECK((status IN ('applied','reverted','reapplied')) = (before_revision<>after_revision))
        ) WITHOUT ROWID;
        CREATE INDEX batch_items_variant ON batch_items(variant_id, batch_id);
        CREATE TABLE library_undo_entries(
         stack TEXT NOT NULL CHECK(stack IN ('undo','redo')),
         position INTEGER NOT NULL CHECK(position>=0),
         entry_kind TEXT NOT NULL CHECK(typeof(entry_kind)='text' AND length(entry_kind) BETWEEN 1 AND 64),
         entry_id BLOB NOT NULL CHECK(length(entry_id)=16),
         PRIMARY KEY(stack, position),
         UNIQUE(entry_kind, entry_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER library_undo_batch_insert BEFORE INSERT ON library_undo_entries
        WHEN NEW.entry_kind='batch' AND NOT EXISTS(SELECT 1 FROM batches b WHERE b.batch_id=NEW.entry_id AND b.role='apply')
        BEGIN SELECT RAISE(ABORT,'a batch undo entry names an applied batch'); END;
        CREATE TRIGGER library_undo_batch_update BEFORE UPDATE ON library_undo_entries
        WHEN NEW.entry_kind='batch' AND NOT EXISTS(SELECT 1 FROM batches b WHERE b.batch_id=NEW.entry_id AND b.role='apply')
        BEGIN SELECT RAISE(ABORT,'a batch undo entry names an applied batch'); END;
        CREATE TRIGGER batches_immutable BEFORE UPDATE ON batches
        BEGIN SELECT RAISE(ABORT,'immutable batch'); END;
        CREATE TRIGGER batches_permanent BEFORE DELETE ON batches
        BEGIN SELECT RAISE(ABORT,'permanent batch'); END;
        CREATE TRIGGER batch_items_immutable BEFORE UPDATE ON batch_items
        BEGIN SELECT RAISE(ABORT,'immutable batch item'); END;
        CREATE TRIGGER batch_items_permanent BEFORE DELETE ON batch_items
        BEGIN SELECT RAISE(ABORT,'permanent batch item'); END;
        """
    // END V4 DDL
}
