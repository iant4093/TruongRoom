-- TruongRoom catalog schema golden file (normalized sqlite_master). Frozen: a registered migration must never change it.
-- application_id: 1414677332
-- object: index|artifact_reverse|revision_artifacts
CREATE INDEX artifact_reverse ON revision_artifacts(artifact_hash,revision_id);
-- object: index|assets_capture|assets
CREATE INDEX assets_capture ON assets(capture_time,asset_id);
-- object: index|revisions_variant|revisions
CREATE INDEX revisions_variant ON revisions(variant_id,sequence);
-- object: index|sqlite_autoindex_artifacts_1|artifacts
-- object: index|sqlite_autoindex_assets_1|assets
-- object: index|sqlite_autoindex_commands_1|commands
-- object: index|sqlite_autoindex_commands_2|commands
-- object: index|sqlite_autoindex_grdb_migrations_1|grdb_migrations
-- object: index|sqlite_autoindex_history_events_1|history_events
-- object: index|sqlite_autoindex_history_events_2|history_events
-- object: index|sqlite_autoindex_history_events_3|history_events
-- object: index|sqlite_autoindex_revision_artifacts_1|revision_artifacts
-- object: index|sqlite_autoindex_revisions_1|revisions
-- object: index|sqlite_autoindex_revisions_2|revisions
-- object: index|sqlite_autoindex_revisions_3|revisions
-- object: index|sqlite_autoindex_variants_1|variants
-- object: table|artifacts|artifacts
CREATE TABLE artifacts( artifact_hash BLOB PRIMARY KEY NOT NULL CHECK(length(artifact_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>0), format_id TEXT NOT NULL, format_version INTEGER NOT NULL, verified_at INTEGER NOT NULL );
-- object: table|assets|assets
CREATE TABLE assets( asset_id BLOB PRIMARY KEY NOT NULL CHECK(length(asset_id)=16), source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>=0), width INTEGER NOT NULL CHECK(width>0), height INTEGER NOT NULL CHECK(height>0), orientation INTEGER NOT NULL CHECK(orientation BETWEEN 1 AND 8), capture_time INTEGER, metadata BLOB NOT NULL );
-- object: table|catalog_info|catalog_info
CREATE TABLE catalog_info( singleton INTEGER PRIMARY KEY CHECK(singleton=1), catalog_id BLOB NOT NULL CHECK(length(catalog_id)=16), schema_version INTEGER NOT NULL CHECK(schema_version>=1), min_reader INTEGER NOT NULL, min_writer INTEGER NOT NULL, committed_sequence INTEGER NOT NULL CHECK(committed_sequence>=0) );
-- object: table|commands|commands
CREATE TABLE commands( command_id BLOB PRIMARY KEY NOT NULL CHECK(length(command_id)=16), sequence INTEGER NOT NULL UNIQUE CHECK(sequence>0), kind TEXT NOT NULL, intent BLOB NOT NULL, result BLOB NOT NULL );
-- object: table|grdb_migrations|grdb_migrations
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
-- object: table|history_events|history_events
CREATE TABLE history_events( event_id BLOB PRIMARY KEY NOT NULL CHECK(length(event_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), before_revision BLOB, after_revision BLOB NOT NULL, action TEXT NOT NULL, label TEXT NOT NULL, UNIQUE(variant_id,command_id), UNIQUE(variant_id,sequence), FOREIGN KEY(before_revision,variant_id) REFERENCES revisions(revision_id,variant_id), FOREIGN KEY(after_revision,variant_id) REFERENCES revisions(revision_id,variant_id) );
-- object: table|revision_artifacts|revision_artifacts
CREATE TABLE revision_artifacts( revision_id BLOB NOT NULL REFERENCES revisions(revision_id), artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash), role TEXT NOT NULL, PRIMARY KEY(revision_id,artifact_hash,role) );
-- object: table|revisions|revisions
CREATE TABLE revisions( revision_id BLOB PRIMARY KEY NOT NULL CHECK(length(revision_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id) DEFERRABLE INITIALLY DEFERRED, parent_revision BLOB, command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), graph_version INTEGER NOT NULL, recipe_version INTEGER NOT NULL, recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576), recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32), UNIQUE(revision_id,variant_id), UNIQUE(variant_id,sequence), FOREIGN KEY(parent_revision,variant_id) REFERENCES revisions(revision_id,variant_id) );
-- object: table|variants|variants
CREATE TABLE variants( variant_id BLOB PRIMARY KEY NOT NULL CHECK(length(variant_id)=16), asset_id BLOB NOT NULL REFERENCES assets(asset_id), head_revision BLOB NOT NULL, generation INTEGER NOT NULL CHECK(generation>=0), label TEXT NOT NULL, FOREIGN KEY(head_revision,variant_id) REFERENCES revisions(revision_id,variant_id) DEFERRABLE INITIALLY DEFERRED );
-- object: trigger|command_immutable|commands
CREATE TRIGGER command_immutable BEFORE UPDATE ON commands BEGIN SELECT RAISE(ABORT,'immutable command'); END;
-- object: trigger|revision_immutable|revisions
CREATE TRIGGER revision_immutable BEFORE UPDATE ON revisions BEGIN SELECT RAISE(ABORT,'immutable revision'); END;
-- object: trigger|revision_parent_order|revisions
CREATE TRIGGER revision_parent_order BEFORE INSERT ON revisions WHEN NEW.parent_revision IS NOT NULL BEGIN SELECT CASE WHEN NOT EXISTS( SELECT 1 FROM revisions p WHERE p.revision_id=NEW.parent_revision AND p.variant_id=NEW.variant_id AND p.sequence<NEW.sequence) THEN RAISE(ABORT,'invalid revision parent') END; END;
