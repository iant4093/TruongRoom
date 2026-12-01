/// Migration v8 (S19b; dispatched as v9, renumbered contiguously at integration): collections, collection sets, smart collections, the quick and target
/// collections, non-revision Library commands (`library_ops`), Remove from Catalog tombstones,
/// the folder journal and the generic Library undo list (S19 brief section 2.3, accepted by the
/// orchestrator with C19-1…20; ADR-048). Dispatched as v9 with 8 reserved for S19a's index outcome;
/// S19a needed no migration, so the merge renumbers it v8 and the versions stay contiguous.
///
/// - `collections`: Lightroom's four kinds. A `set` holds collections, never photos; `smart`
///   stores a validated rule (S19a's rule format), its version and SHA-256; `quick` is unique and
///   created with the first photo added to it. Names are unique among live siblings by the NFC +
///   case-folded key. A delete is a tombstone (`deleted_sequence`), so it can be undone.
/// - `collection_members`: per variant (ADR-041 item 5, C19-2), `manual` and `quick` only.
/// - `library_settings`: the target collection of `B` (NULL = the quick collection).
/// - `library_ops` / `library_op_items`: one row per Library command and one per photo of it.
///   `kind` is free text validated by the application and the verifier (V87), not a CHECK, so
///   S19c adds keyword and template kinds without a table rebuild. Ops are immutable.
/// - `removed_variants`: Remove from Catalog. Every Library query excludes these variants; the
///   variant, its history and its memberships stay (dormant), so ⌘Z restores it exactly. The
///   original file is never touched (WF-04; no Delete from Disk in Beta 1, ADR-048).
/// - `folder_ops`: the journal of in-app folder rename, move and new subfolder (brief 5.2).
/// - `catalog_folders`: folders created in the app that may still hold no photo, so New
///   Subfolder is visible in the tree (every other folder is derived from `asset_locations`).
/// - `asset_locations_folder`: the prefix range of a folder source (brief section 3.2, Q6).
/// - `library_undo_entries` is already the generic list `(stack, position, entry_kind, entry_id)`
///   since v4 (S05a's review, C19-1): this migration adds nothing to it; `op` entries name applied
///   `library_ops` (validated by the application and V87), `batch` entries S05a's applied batches.
///   (Rehearsal: S19b's own rebuild of the table from a batch-only v4 is dropped.)
///
/// Additions to the brief's DDL, both found necessary while implementing it (proposed for
/// document 30): `library_op_items.command_id` and `.position` (the chunk command that recorded
/// the item, as `batch_items` has, and the member's position for an exact undo), and the
/// `catalog_folders` table.
///
/// Left to the application and the verifier (V81, V82, V87, V92, V93): acyclic sets, sets and
/// smart collections without members, a target that is a live manual or quick collection, smart
/// rules that strict-decode at a registered version with a matching hash, contiguous item
/// indices and undo stacks, journal rows that are final, and location keys recomputed
/// independently.
///
/// `minimumReader: 1`, `minimumWriter: 8`: an older writer would neither maintain the generic
/// undo list nor exclude removed photos; an older reader shows removed photos (C19-17, accepted:
/// read-only and informational). FROZEN once shipped: `Tests/Fixtures/catalog/schema-v8.sql`
/// must keep matching.
enum V8LibrarySchema {
    static let identifier = "v8"
    /// The schema version this migration reaches (the orchestrator renumbers at integration if
    /// another slice takes the number first; everything else reads it from here).
    static let version: UInt32 = 8

    // BEGIN V8 DDL
    static let ddl = """
        CREATE TABLE collections(
         collection_id BLOB PRIMARY KEY NOT NULL CHECK(length(collection_id)=16),
         kind TEXT NOT NULL CHECK(kind IN ('set','manual','smart','quick')),
         parent_id BLOB REFERENCES collections(collection_id),
         name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 256),
         name_key TEXT NOT NULL,
         rule BLOB CHECK(rule IS NULL OR length(rule) BETWEEN 2 AND 65536),
         rule_version INTEGER,
         rule_hash BLOB CHECK(rule_hash IS NULL OR length(rule_hash)=32),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0),
         deleted_sequence INTEGER,
         CHECK((kind='smart') = (rule IS NOT NULL AND rule_version IS NOT NULL AND rule_hash IS NOT NULL)),
         CHECK(kind<>'quick' OR parent_id IS NULL),
         CHECK(parent_id IS NULL OR parent_id<>collection_id)
        );
        CREATE UNIQUE INDEX collections_sibling_name ON collections(ifnull(parent_id,x''),name_key) WHERE deleted_sequence IS NULL;
        CREATE UNIQUE INDEX collections_one_quick ON collections(kind) WHERE kind='quick';
        CREATE INDEX collections_parent ON collections(parent_id);
        CREATE TABLE collection_members(
         collection_id BLOB NOT NULL REFERENCES collections(collection_id),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         position INTEGER NOT NULL CHECK(position>=0),
         added_sequence INTEGER NOT NULL CHECK(added_sequence>0),
         PRIMARY KEY(collection_id,variant_id)
        ) WITHOUT ROWID;
        CREATE INDEX collection_members_variant ON collection_members(variant_id,collection_id);
        CREATE UNIQUE INDEX collection_members_order ON collection_members(collection_id,position);
        CREATE TABLE library_settings(
         singleton INTEGER PRIMARY KEY CHECK(singleton=1),
         target_collection_id BLOB REFERENCES collections(collection_id)
        );
        CREATE TABLE library_ops(
         op_id BLOB PRIMARY KEY NOT NULL CHECK(length(op_id)=16),
         command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64),
         subject_id BLOB CHECK(subject_id IS NULL OR length(subject_id)=16),
         payload BLOB NOT NULL CHECK(length(payload) BETWEEN 2 AND 65536),
         target_count INTEGER NOT NULL CHECK(target_count>=0),
         source_op BLOB REFERENCES library_ops(op_id),
         label TEXT NOT NULL CHECK(length(label) BETWEEN 1 AND 256),
         CHECK((kind IN ('undo','redo')) = (source_op IS NOT NULL))
        );
        CREATE TABLE library_op_items(
         op_id BLOB NOT NULL REFERENCES library_ops(op_id),
         item_index INTEGER NOT NULL CHECK(item_index>=0),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         status TEXT NOT NULL CHECK(status IN ('applied','unchanged','reverted','reapplied','skipped','conflict')),
         position INTEGER CHECK(position IS NULL OR position>=0),
         PRIMARY KEY(op_id,item_index),
         UNIQUE(op_id,variant_id)
        ) WITHOUT ROWID;
        CREATE INDEX library_op_items_variant ON library_op_items(variant_id,op_id);
        CREATE TABLE removed_variants(
         variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id),
         op_id BLOB NOT NULL REFERENCES library_ops(op_id)
        ) WITHOUT ROWID;
        CREATE TABLE folder_ops(
         folder_op_id BLOB PRIMARY KEY NOT NULL CHECK(length(folder_op_id)=16),
         command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         root_id BLOB NOT NULL REFERENCES source_roots(root_id),
         from_path TEXT NOT NULL CHECK(length(from_path)<=4096),
         to_path TEXT NOT NULL CHECK(length(to_path) BETWEEN 1 AND 4096),
         state TEXT NOT NULL CHECK(state IN ('pending','completed','rolledBack','conflict')),
         affected_count INTEGER NOT NULL CHECK(affected_count>=0)
        );
        CREATE INDEX folder_ops_pending ON folder_ops(root_id) WHERE state='pending';
        CREATE TABLE catalog_folders(
         root_id BLOB NOT NULL REFERENCES source_roots(root_id),
         relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0),
         PRIMARY KEY(root_id,relative_path)
        ) WITHOUT ROWID;
        CREATE INDEX asset_locations_folder ON asset_locations(root_id,relative_path) WHERE is_primary=1;
        CREATE TRIGGER library_ops_immutable BEFORE UPDATE ON library_ops
        BEGIN SELECT RAISE(ABORT,'immutable op'); END;
        CREATE TRIGGER library_ops_permanent BEFORE DELETE ON library_ops
        BEGIN SELECT RAISE(ABORT,'permanent op'); END;
        CREATE TRIGGER library_op_items_immutable BEFORE UPDATE ON library_op_items
        BEGIN SELECT RAISE(ABORT,'immutable op item'); END;
        CREATE TRIGGER library_op_items_permanent BEFORE DELETE ON library_op_items
        BEGIN SELECT RAISE(ABORT,'permanent op item'); END;
        """
    // END V8 DDL
}
