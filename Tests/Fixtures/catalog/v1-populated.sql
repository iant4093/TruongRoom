-- Synthetic populated v1 catalog (S03, orchestrator decision C-1). A catalog written by an
-- S02 build: schema 1 with one asset, its Master variant, baseline revision, command and
-- history event. Synthetic IDs and hashes only; nothing private. Expected behavior of an S03
-- (v2) build: writable open refused (unsupportedOperation / migrationRequiresBackup) with the
-- file bytes unchanged; read-only open allowed; the Library reports needsMigration.
-- Build a package with Tests/Fixtures/catalog/build_fixture_package.py --kind v1-populated.
PRAGMA application_id = 1414677332; -- 0x54524354 "TRCT"
PRAGMA journal_mode = WAL;
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
BEGIN;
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
INSERT INTO catalog_info VALUES(1, X'00112233445566778899AABBCCDDEE01', 1, 1, 1, 1);
INSERT INTO commands VALUES(X'C0000000000040008000000000000001', 1, 'import.registerAsset', X'7B7D', X'7B7D');
INSERT INTO assets VALUES(X'A0000000000040008000000000000001', X'1111111111111111111111111111111111111111111111111111111111111111', 1234, 6960, 4640, 1, 1719000000000, X'7B22686569676874223A343634302C2276223A312C227769647468223A363936307D');
INSERT INTO variants VALUES(X'B0000000000040008000000000000001', X'A0000000000040008000000000000001', X'D0000000000040008000000000000001', 0, '');
INSERT INTO revisions VALUES(X'D0000000000040008000000000000001', X'B0000000000040008000000000000001', NULL, X'C0000000000040008000000000000001', 1, 1, 1, X'7B226163636570746564417274696661637473223A5B5D2C22677261706856657273696F6E223A312C226D61736B526F6F7473223A5B5D2C226F7065726174696F6E73223A5B5D2C2270726F66696C65446570656E64656E63696573223A5B5D2C2270726F7669646572436F6E666967223A7B226465636F64657253656C656374696F6E223A2270726F766964657244656661756C74222C226B696E64223A2263616D657261526177227D2C22736368656D6156657273696F6E223A312C22736F7572636541737365744944223A2261303030303030302D303030302D343030302D383030302D303030303030303030303031227D', X'00B9D4716D1CEB4F6710607D48C044D8626C811B9E004554CC71D149DB52962F');
INSERT INTO history_events VALUES(X'E0000000000040008000000000000001', X'B0000000000040008000000000000001', X'C0000000000040008000000000000001', 1, NULL, X'D0000000000040008000000000000001', 'import', 'Import');
INSERT INTO grdb_migrations VALUES('v1');
COMMIT;
