/// Migration v1: the document 30 "Minimal alpha catalog DDL" (core integrity slice) with
/// the three deltas accepted by the orchestrator on 2026-09-28:
/// - Δ0 `PRAGMA application_id = 1414677332` (0x54524354, ASCII "TRCT"), checked at open.
///   The brief's decimal 1414681428 is 0x54525354 ("TRST"), a typo; the hex/"TRCT" intent
///   is used and the decimal correction is proposed for document 30.
/// - Δ1 `catalog_info.schema_version CHECK(schema_version>=1)` (doc 30 has `=1`; C-4)
/// - Δ2 `history_events.sequence CHECK(sequence>0)` (C-10)
///
/// FROZEN once shipped: the golden file `Tests/Fixtures/catalog/schema-v1.sql` must keep
/// matching. Later changes are new migrations (v2, v3, …), never edits here.
enum V1CoreSchema {
    static let identifier = "v1"

    // BEGIN V1 DDL (extracted verbatim by the golden-schema generator; keep the markers)
    static let ddl = """
        CREATE TABLE catalog_info(
         singleton INTEGER PRIMARY KEY CHECK(singleton=1),
         catalog_id BLOB NOT NULL CHECK(length(catalog_id)=16),
         schema_version INTEGER NOT NULL CHECK(schema_version>=1),
         min_reader INTEGER NOT NULL, min_writer INTEGER NOT NULL,
         committed_sequence INTEGER NOT NULL CHECK(committed_sequence>=0)
        );
        CREATE TABLE assets(
         asset_id BLOB PRIMARY KEY NOT NULL CHECK(length(asset_id)=16),
         source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32),
         byte_length INTEGER NOT NULL CHECK(byte_length>=0),
         width INTEGER NOT NULL CHECK(width>0), height INTEGER NOT NULL CHECK(height>0),
         orientation INTEGER NOT NULL CHECK(orientation BETWEEN 1 AND 8),
         capture_time INTEGER, metadata BLOB NOT NULL
        );
        CREATE TABLE commands(
         command_id BLOB PRIMARY KEY NOT NULL CHECK(length(command_id)=16),
         sequence INTEGER NOT NULL UNIQUE CHECK(sequence>0),
         kind TEXT NOT NULL, intent BLOB NOT NULL, result BLOB NOT NULL
        );
        CREATE TABLE variants(
         variant_id BLOB PRIMARY KEY NOT NULL CHECK(length(variant_id)=16),
         asset_id BLOB NOT NULL REFERENCES assets(asset_id),
         head_revision BLOB NOT NULL, generation INTEGER NOT NULL CHECK(generation>=0),
         label TEXT NOT NULL,
         FOREIGN KEY(head_revision,variant_id) REFERENCES revisions(revision_id,variant_id)
           DEFERRABLE INITIALLY DEFERRED
        );
        CREATE TABLE revisions(
         revision_id BLOB PRIMARY KEY NOT NULL CHECK(length(revision_id)=16),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id) DEFERRABLE INITIALLY DEFERRED,
         parent_revision BLOB,
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         sequence INTEGER NOT NULL CHECK(sequence>0),
         graph_version INTEGER NOT NULL, recipe_version INTEGER NOT NULL,
         recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576),
         recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32),
         UNIQUE(revision_id,variant_id), UNIQUE(variant_id,sequence),
         FOREIGN KEY(parent_revision,variant_id) REFERENCES revisions(revision_id,variant_id)
        );
        CREATE TRIGGER revision_parent_order BEFORE INSERT ON revisions
        WHEN NEW.parent_revision IS NOT NULL
        BEGIN
         SELECT CASE WHEN NOT EXISTS(
           SELECT 1 FROM revisions p WHERE p.revision_id=NEW.parent_revision
            AND p.variant_id=NEW.variant_id AND p.sequence<NEW.sequence)
         THEN RAISE(ABORT,'invalid revision parent') END;
        END;
        CREATE TRIGGER revision_immutable BEFORE UPDATE ON revisions
        BEGIN SELECT RAISE(ABORT,'immutable revision'); END;
        CREATE TRIGGER command_immutable BEFORE UPDATE ON commands
        BEGIN SELECT RAISE(ABORT,'immutable command'); END;
        CREATE TABLE artifacts(
         artifact_hash BLOB PRIMARY KEY NOT NULL CHECK(length(artifact_hash)=32),
         byte_length INTEGER NOT NULL CHECK(byte_length>0),
         format_id TEXT NOT NULL, format_version INTEGER NOT NULL,
         verified_at INTEGER NOT NULL
        );
        CREATE TABLE revision_artifacts(
         revision_id BLOB NOT NULL REFERENCES revisions(revision_id),
         artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash),
         role TEXT NOT NULL,
         PRIMARY KEY(revision_id,artifact_hash,role)
        );
        CREATE TABLE history_events(
         event_id BLOB PRIMARY KEY NOT NULL CHECK(length(event_id)=16),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         sequence INTEGER NOT NULL CHECK(sequence>0),
         before_revision BLOB, after_revision BLOB NOT NULL,
         action TEXT NOT NULL, label TEXT NOT NULL,
         UNIQUE(variant_id,command_id), UNIQUE(variant_id,sequence),
         FOREIGN KEY(before_revision,variant_id) REFERENCES revisions(revision_id,variant_id),
         FOREIGN KEY(after_revision,variant_id) REFERENCES revisions(revision_id,variant_id)
        );
        CREATE INDEX assets_capture ON assets(capture_time,asset_id);
        CREATE INDEX revisions_variant ON revisions(variant_id,sequence);
        CREATE INDEX artifact_reverse ON revision_artifacts(artifact_hash,revision_id);
        """
    // END V1 DDL

    /// The bootstrap row, inserted in the same transaction as the DDL.
    static let insertCatalogInfo = """
        INSERT INTO catalog_info(singleton, catalog_id, schema_version, min_reader, min_writer, committed_sequence)
        VALUES(1, ?, 1, 1, 1, 0)
        """
}
