/// Migration v9 (S19c): descriptive metadata, keywords and metadata templates (S19 brief section
/// 2.4, accepted with C19-1…20; ADR-041, ADR-048). Dispatched as v10 (v8 reserved for S19a's
/// index outcome, v9 for S19b); renumbered contiguously at integration (S19a needed no migration,
/// S19b is v8). Nothing here reads or writes a table of S19b's migration.
///
/// - `keywords`: one row per keyword definition. `lookup` is the name's NFC + case-folded key;
///   live siblings are unique by it (`keywords_sibling`), a tombstone (`deleted_sequence`) frees
///   its name. Rows are never deleted (old revisions name them) and a parent chain never cycles
///   (`keywords_acyclic`; the verifier re-checks, V83).
/// - `descriptive_sets`: content-addressed canonical bodies (`{"fields":…,"keywords":[…],"v":1}`),
///   immutable and shared by every revision with that set.
/// - `revisions.descriptive_hash`: the revision's set; NULL is the empty set, so existing rows
///   need no rewrite. A descriptive command creates a revision with a new hash and the base's
///   recipe bytes, flag, rating and label; every other revision-creating path copies the base's
///   hash (V86).
/// - `variant_keywords`: a mirror of each head's keyword IDs for the Keyword List counts and
///   keyword filters, refreshed by `CatalogSequencing.advanceHead` in the transaction that moves
///   the head (edit, undo, redo, batch). It is reconstructible from the heads (V85) and may
///   name a tombstoned keyword: a per-photo undo can bring one back; lists and counts ignore it.
/// - `metadata_templates`: named templates with a versioned canonical body; a delete is a tombstone.
/// - `definition_ops`: what a batch did to a keyword definition (the applied command's before
///   and after states, or the result of its Library undo/redo). A definition command without
///   photo targets is a `batches` row with `target_count` 1 (the keyword), no items and
///   `photo_targets` 0 here, so it sits on the generic Library undo list like every other batch.
///
/// Left to the application and the verifier (V83–V86), not SQL: NFC names and lookup keys, set
/// bodies in canonical form with their hash, every keyword ID of a set existing, mirror = heads.
///
/// `minimumReader: 1`, `minimumWriter: 9`: an older writer would not copy `descriptive_hash`
/// or maintain the mirror. FROZEN once shipped: `Tests/Fixtures/catalog/schema-v9.sql` must keep
/// matching.
enum V9DescriptiveSchema {
    static let version: UInt32 = 9
    static let identifier = "v9"

    // BEGIN V9 DDL
    static let ddl = """
        CREATE TABLE keywords(
         keyword_id BLOB PRIMARY KEY NOT NULL CHECK(length(keyword_id)=16),
         parent_id BLOB REFERENCES keywords(keyword_id) CHECK(parent_id IS NULL OR parent_id<>keyword_id),
         name TEXT NOT NULL CHECK(typeof(name)='text' AND length(name) BETWEEN 1 AND 256),
         lookup TEXT NOT NULL CHECK(typeof(lookup)='text' AND length(lookup) BETWEEN 1 AND 1024),
         synonyms BLOB CHECK(synonyms IS NULL OR length(synonyms) BETWEEN 2 AND 16384),
         include_on_export INTEGER NOT NULL DEFAULT 1 CHECK(include_on_export IN (0,1)),
         export_parents INTEGER NOT NULL DEFAULT 1 CHECK(export_parents IN (0,1)),
         export_synonyms INTEGER NOT NULL DEFAULT 1 CHECK(export_synonyms IN (0,1)),
         is_person INTEGER NOT NULL DEFAULT 0 CHECK(is_person IN (0,1)),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0),
         deleted_sequence INTEGER CHECK(deleted_sequence IS NULL OR deleted_sequence>=created_sequence)
        );
        CREATE UNIQUE INDEX keywords_sibling ON keywords(ifnull(parent_id,x''),lookup) WHERE deleted_sequence IS NULL;
        CREATE INDEX keywords_lookup ON keywords(lookup);
        CREATE INDEX keywords_parent ON keywords(parent_id);
        CREATE TRIGGER keywords_acyclic BEFORE UPDATE OF parent_id ON keywords
        WHEN NEW.parent_id IS NOT NULL
        BEGIN
         SELECT RAISE(ABORT,'keyword cycle') WHERE EXISTS(
          WITH RECURSIVE up(id) AS (
           SELECT NEW.parent_id
           UNION
           SELECT k.parent_id FROM keywords k JOIN up ON k.keyword_id=up.id WHERE k.parent_id IS NOT NULL)
          SELECT 1 FROM up WHERE id=NEW.keyword_id);
        END;
        CREATE TRIGGER keywords_identity BEFORE UPDATE OF keyword_id, created_sequence ON keywords
        BEGIN SELECT RAISE(ABORT,'immutable keyword identity'); END;
        CREATE TRIGGER keywords_permanent BEFORE DELETE ON keywords
        BEGIN SELECT RAISE(ABORT,'permanent keyword'); END;
        CREATE TABLE descriptive_sets(
         descriptive_hash BLOB PRIMARY KEY NOT NULL CHECK(length(descriptive_hash)=32),
         body BLOB NOT NULL CHECK(typeof(body)='blob' AND length(body) BETWEEN 2 AND 65536),
         body_version INTEGER NOT NULL CHECK(body_version>=1)
        );
        CREATE TRIGGER descriptive_sets_immutable BEFORE UPDATE ON descriptive_sets
        BEGIN SELECT RAISE(ABORT,'immutable descriptive set'); END;
        ALTER TABLE revisions ADD COLUMN descriptive_hash BLOB REFERENCES descriptive_sets(descriptive_hash);
        CREATE TABLE variant_keywords(
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         keyword_id BLOB NOT NULL REFERENCES keywords(keyword_id),
         PRIMARY KEY(variant_id, keyword_id)
        ) WITHOUT ROWID;
        CREATE INDEX variant_keywords_keyword ON variant_keywords(keyword_id, variant_id);
        CREATE TABLE metadata_templates(
         template_id BLOB PRIMARY KEY NOT NULL CHECK(length(template_id)=16),
         name TEXT NOT NULL CHECK(typeof(name)='text' AND length(name) BETWEEN 1 AND 256),
         name_key TEXT NOT NULL CHECK(typeof(name_key)='text' AND length(name_key) BETWEEN 1 AND 1024),
         version INTEGER NOT NULL CHECK(version>=1),
         body BLOB NOT NULL CHECK(typeof(body)='blob' AND length(body) BETWEEN 2 AND 65536),
         body_hash BLOB NOT NULL CHECK(length(body_hash)=32),
         updated_sequence INTEGER NOT NULL CHECK(updated_sequence>0),
         deleted_sequence INTEGER CHECK(deleted_sequence IS NULL OR deleted_sequence>0)
        );
        CREATE UNIQUE INDEX metadata_templates_name ON metadata_templates(name_key) WHERE deleted_sequence IS NULL;
        CREATE TRIGGER metadata_templates_permanent BEFORE DELETE ON metadata_templates
        BEGIN SELECT RAISE(ABORT,'permanent metadata template'); END;
        CREATE TABLE definition_ops(
         batch_id BLOB PRIMARY KEY NOT NULL REFERENCES batches(batch_id),
         command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         subject_kind TEXT NOT NULL CHECK(typeof(subject_kind)='text' AND length(subject_kind) BETWEEN 1 AND 64),
         subject_id BLOB NOT NULL CHECK(length(subject_id)=16),
         photo_targets INTEGER NOT NULL CHECK(photo_targets BETWEEN 0 AND 1000000),
         status TEXT NOT NULL CHECK(status IN ('applied','reverted','reapplied','skipped','conflict')),
         payload BLOB NOT NULL CHECK(typeof(payload)='blob' AND length(payload) BETWEEN 2 AND 1048576)
        ) WITHOUT ROWID;
        CREATE TRIGGER definition_ops_immutable BEFORE UPDATE ON definition_ops
        BEGIN SELECT RAISE(ABORT,'immutable definition op'); END;
        CREATE TRIGGER definition_ops_permanent BEFORE DELETE ON definition_ops
        BEGIN SELECT RAISE(ABORT,'permanent definition op'); END;
        """
    // END V9 DDL
}
