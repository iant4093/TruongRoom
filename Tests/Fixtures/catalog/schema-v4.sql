-- TruongRoom catalog schema golden file (normalized sqlite_master). Frozen: a registered migration must never change it.
-- application_id: 1414677332
-- object: index|artifact_reverse|revision_artifacts
CREATE INDEX artifact_reverse ON revision_artifacts(artifact_hash,revision_id);
-- object: index|asset_locations_asset|asset_locations
CREATE INDEX asset_locations_asset ON asset_locations(asset_id);
-- object: index|asset_locations_primary|asset_locations
CREATE UNIQUE INDEX asset_locations_primary ON asset_locations(asset_id) WHERE is_primary=1;
-- object: index|assets_capture|assets
CREATE INDEX assets_capture ON assets(capture_time,asset_id);
-- object: index|assets_fingerprint|assets
CREATE INDEX assets_fingerprint ON assets(byte_length,capture_time);
-- object: index|assets_source_hash|assets
CREATE INDEX assets_source_hash ON assets(source_hash);
-- object: index|batch_items_variant|batch_items
CREATE INDEX batch_items_variant ON batch_items(variant_id, batch_id);
-- object: index|history_events_event_variant|history_events
CREATE UNIQUE INDEX history_events_event_variant ON history_events(event_id, variant_id);
-- object: index|import_items_pending|import_items
CREATE INDEX import_items_pending ON import_items(job_id,state,ordinal);
-- object: index|import_items_reservation|import_items
CREATE UNIQUE INDEX import_items_reservation ON import_items(destination_root_id,destination_key) WHERE destination_key IS NOT NULL;
-- object: index|import_items_source_location|import_items
CREATE INDEX import_items_source_location ON import_items(source_location_key) WHERE source_location_key IS NOT NULL;
-- object: index|jobs_admission|jobs
CREATE INDEX jobs_admission ON jobs(state,priority,enqueue_sequence);
-- object: index|revisions_variant|revisions
CREATE INDEX revisions_variant ON revisions(variant_id,sequence);
-- object: index|snapshots_revision|snapshots
CREATE INDEX snapshots_revision ON snapshots(revision_id);
-- object: index|snapshots_variant|snapshots
CREATE INDEX snapshots_variant ON snapshots(variant_id, sequence);
-- object: index|sqlite_autoindex_artifacts_1|artifacts
-- object: index|sqlite_autoindex_asset_locations_1|asset_locations
-- object: index|sqlite_autoindex_asset_locations_2|asset_locations
-- object: index|sqlite_autoindex_assets_1|assets
-- object: index|sqlite_autoindex_batch_items_2|batch_items
-- object: index|sqlite_autoindex_batches_1|batches
-- object: index|sqlite_autoindex_commands_1|commands
-- object: index|sqlite_autoindex_commands_2|commands
-- object: index|sqlite_autoindex_grdb_migrations_1|grdb_migrations
-- object: index|sqlite_autoindex_history_events_1|history_events
-- object: index|sqlite_autoindex_history_events_2|history_events
-- object: index|sqlite_autoindex_history_events_3|history_events
-- object: index|sqlite_autoindex_import_items_1|import_items
-- object: index|sqlite_autoindex_import_items_2|import_items
-- object: index|sqlite_autoindex_import_items_3|import_items
-- object: index|sqlite_autoindex_jobs_1|jobs
-- object: index|sqlite_autoindex_jobs_2|jobs
-- object: index|sqlite_autoindex_jobs_3|jobs
-- object: index|sqlite_autoindex_library_undo_entries_2|library_undo_entries
-- object: index|sqlite_autoindex_recovery_checkpoints_1|recovery_checkpoints
-- object: index|sqlite_autoindex_recovery_checkpoints_2|recovery_checkpoints
-- object: index|sqlite_autoindex_redo_entries_2|redo_entries
-- object: index|sqlite_autoindex_revision_artifacts_1|revision_artifacts
-- object: index|sqlite_autoindex_revisions_1|revisions
-- object: index|sqlite_autoindex_revisions_2|revisions
-- object: index|sqlite_autoindex_revisions_3|revisions
-- object: index|sqlite_autoindex_snapshots_1|snapshots
-- object: index|sqlite_autoindex_snapshots_2|snapshots
-- object: index|sqlite_autoindex_source_roots_1|source_roots
-- object: index|sqlite_autoindex_variants_1|variants
-- object: index|variants_asset|variants
CREATE INDEX variants_asset ON variants(asset_id,variant_id);
-- object: table|artifacts|artifacts
CREATE TABLE artifacts( artifact_hash BLOB PRIMARY KEY NOT NULL CHECK(length(artifact_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>0), format_id TEXT NOT NULL, format_version INTEGER NOT NULL, verified_at INTEGER NOT NULL );
-- object: table|asset_locations|asset_locations
CREATE TABLE asset_locations( location_id BLOB PRIMARY KEY NOT NULL CHECK(length(location_id)=16), asset_id BLOB NOT NULL REFERENCES assets(asset_id), root_id BLOB NOT NULL REFERENCES source_roots(root_id), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), location_key BLOB NOT NULL UNIQUE CHECK(length(location_key)=32), volume_uuid TEXT, verified_size INTEGER NOT NULL CHECK(verified_size>=0), verified_mtime_ns INTEGER, verified_hash BLOB NOT NULL CHECK(length(verified_hash)=32), verified_sequence INTEGER NOT NULL CHECK(verified_sequence>0), availability TEXT NOT NULL CHECK(availability IN ('available','offline','missing','changed')), is_primary INTEGER NOT NULL CHECK(is_primary IN (0,1)) );
-- object: table|assets|assets
CREATE TABLE assets( asset_id BLOB PRIMARY KEY NOT NULL CHECK(length(asset_id)=16), source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>=0), width INTEGER NOT NULL CHECK(width>0), height INTEGER NOT NULL CHECK(height>0), orientation INTEGER NOT NULL CHECK(orientation BETWEEN 1 AND 8), capture_time INTEGER, metadata BLOB NOT NULL );
-- object: table|batch_items|batch_items
CREATE TABLE batch_items( batch_id BLOB NOT NULL REFERENCES batches(batch_id), item_index INTEGER NOT NULL CHECK(item_index>=0), variant_id BLOB NOT NULL REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), expected_generation INTEGER NOT NULL CHECK(expected_generation>=0), before_revision BLOB NOT NULL, after_revision BLOB NOT NULL, status TEXT NOT NULL CHECK(status IN ('applied','unchanged','reverted','reapplied','skipped','conflict')), PRIMARY KEY(batch_id, item_index), UNIQUE(batch_id, variant_id), FOREIGN KEY(before_revision, variant_id) REFERENCES revisions(revision_id, variant_id), FOREIGN KEY(after_revision, variant_id) REFERENCES revisions(revision_id, variant_id), CHECK((status IN ('applied','reverted','reapplied')) = (before_revision<>after_revision)) ) WITHOUT ROWID;
-- object: table|batches|batches
CREATE TABLE batches( batch_id BLOB PRIMARY KEY NOT NULL CHECK(length(batch_id)=16), kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64), role TEXT NOT NULL CHECK(role IN ('apply','undo','redo')), field TEXT NOT NULL CHECK(typeof(field)='text' AND length(field) BETWEEN 1 AND 64), value TEXT NOT NULL CHECK(typeof(value)='text' AND length(CAST(value AS BLOB)) BETWEEN 1 AND 1048576), source_batch BLOB REFERENCES batches(batch_id), scope TEXT NOT NULL CHECK(typeof(scope)='text' AND length(scope) BETWEEN 1 AND 64), target_count INTEGER NOT NULL CHECK(target_count BETWEEN 1 AND 1000000), chunk_count INTEGER NOT NULL CHECK(chunk_count BETWEEN 1 AND 1000000), first_sequence INTEGER NOT NULL CHECK(first_sequence>0), label TEXT NOT NULL CHECK(length(label) BETWEEN 1 AND 256), CHECK((role='apply') = (source_batch IS NULL)) );
-- object: table|catalog_info|catalog_info
CREATE TABLE catalog_info( singleton INTEGER PRIMARY KEY CHECK(singleton=1), catalog_id BLOB NOT NULL CHECK(length(catalog_id)=16), schema_version INTEGER NOT NULL CHECK(schema_version>=1), min_reader INTEGER NOT NULL, min_writer INTEGER NOT NULL, committed_sequence INTEGER NOT NULL CHECK(committed_sequence>=0) );
-- object: table|commands|commands
CREATE TABLE commands( command_id BLOB PRIMARY KEY NOT NULL CHECK(length(command_id)=16), sequence INTEGER NOT NULL UNIQUE CHECK(sequence>0), kind TEXT NOT NULL, intent BLOB NOT NULL, result BLOB NOT NULL );
-- object: table|grdb_migrations|grdb_migrations
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
-- object: table|history_events|history_events
CREATE TABLE history_events( event_id BLOB PRIMARY KEY NOT NULL CHECK(length(event_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), before_revision BLOB, after_revision BLOB NOT NULL, action TEXT NOT NULL, label TEXT NOT NULL, UNIQUE(variant_id,command_id), UNIQUE(variant_id,sequence), FOREIGN KEY(before_revision,variant_id) REFERENCES revisions(revision_id,variant_id), FOREIGN KEY(after_revision,variant_id) REFERENCES revisions(revision_id,variant_id) );
-- object: table|import_items|import_items
CREATE TABLE import_items( job_id BLOB NOT NULL REFERENCES jobs(job_id), ordinal INTEGER NOT NULL CHECK(ordinal>=0), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), discovered_size INTEGER NOT NULL CHECK(discovered_size>=0), discovered_mtime_ns INTEGER, file_class TEXT NOT NULL CHECK(file_class IN ('raw','rendered','sidecar','other','symlink')), state TEXT NOT NULL CHECK(state IN ('pending','imported','alreadyImported','duplicate', 'unsupported','unavailable','transferError','failed','cancelled')), attempt INTEGER NOT NULL CHECK(attempt>=0), command_id BLOB NOT NULL UNIQUE CHECK(length(command_id)=16), source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32), source_location_key BLOB CHECK(source_location_key IS NULL OR length(source_location_key)=32), asset_id BLOB REFERENCES assets(asset_id), matched_asset_id BLOB REFERENCES assets(asset_id), destination_root_id BLOB REFERENCES source_roots(root_id), destination_relpath TEXT, destination_key TEXT, outcome_code TEXT, outcome_detail TEXT, PRIMARY KEY(job_id,ordinal), UNIQUE(job_id,relative_path), CHECK((state='imported') = (asset_id IS NOT NULL)), CHECK((destination_relpath IS NULL) = (destination_key IS NULL)) );
-- object: table|jobs|jobs
CREATE TABLE jobs( job_id BLOB PRIMARY KEY NOT NULL CHECK(length(job_id)=16), kind TEXT NOT NULL CHECK(kind IN ('import')), state TEXT NOT NULL CHECK(state IN ('discovering','running','interrupted','cancelled','completed','failed')), generation INTEGER NOT NULL CHECK(generation>=0), intent BLOB NOT NULL CHECK(length(intent) BETWEEN 2 AND 65536), intent_hash BLOB NOT NULL CHECK(length(intent_hash)=32), priority INTEGER NOT NULL, enqueue_sequence INTEGER NOT NULL UNIQUE CHECK(enqueue_sequence>0), start_command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), error_code TEXT, retry_count INTEGER NOT NULL CHECK(retry_count>=0), discovery_complete INTEGER NOT NULL CHECK(discovery_complete IN (0,1)) );
-- object: table|library_undo_entries|library_undo_entries
CREATE TABLE library_undo_entries( stack TEXT NOT NULL CHECK(stack IN ('undo','redo')), position INTEGER NOT NULL CHECK(position>=0), entry_kind TEXT NOT NULL CHECK(typeof(entry_kind)='text' AND length(entry_kind) BETWEEN 1 AND 64), entry_id BLOB NOT NULL CHECK(length(entry_id)=16), PRIMARY KEY(stack, position), UNIQUE(entry_kind, entry_id) ) WITHOUT ROWID;
-- object: table|recovery_checkpoints|recovery_checkpoints
CREATE TABLE recovery_checkpoints( gesture_id BLOB PRIMARY KEY NOT NULL CHECK(length(gesture_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), base_revision BLOB NOT NULL, base_generation INTEGER NOT NULL CHECK(base_generation>=0), checkpoint_sequence INTEGER NOT NULL CHECK(checkpoint_sequence>0), kind TEXT NOT NULL CHECK(kind IN ('develop.gesture')), recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576), recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32), recorded_at_ms INTEGER NOT NULL, UNIQUE(variant_id), FOREIGN KEY(base_revision, variant_id) REFERENCES revisions(revision_id, variant_id) );
-- object: table|redo_entries|redo_entries
CREATE TABLE redo_entries( variant_id BLOB NOT NULL REFERENCES variants(variant_id), position INTEGER NOT NULL CHECK(position>=0), target_revision BLOB NOT NULL, source_event BLOB NOT NULL, PRIMARY KEY(variant_id, position), UNIQUE(variant_id, target_revision), FOREIGN KEY(target_revision, variant_id) REFERENCES revisions(revision_id, variant_id), FOREIGN KEY(source_event, variant_id) REFERENCES history_events(event_id, variant_id) ) WITHOUT ROWID;
-- object: table|revision_artifacts|revision_artifacts
CREATE TABLE revision_artifacts( revision_id BLOB NOT NULL REFERENCES revisions(revision_id), artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash), role TEXT NOT NULL, PRIMARY KEY(revision_id,artifact_hash,role) );
-- object: table|revisions|revisions
CREATE TABLE revisions( revision_id BLOB PRIMARY KEY NOT NULL CHECK(length(revision_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id) DEFERRABLE INITIALLY DEFERRED, parent_revision BLOB, command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), graph_version INTEGER NOT NULL, recipe_version INTEGER NOT NULL, recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576), recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32), pick INTEGER NOT NULL DEFAULT 0 CHECK(pick IN (-1,0,1)), rating INTEGER NOT NULL DEFAULT 0 CHECK(rating BETWEEN 0 AND 5), color_label TEXT NOT NULL DEFAULT 'none' CHECK(color_label IN ('none','red','yellow','green','blue','purple')), UNIQUE(revision_id,variant_id), UNIQUE(variant_id,sequence), FOREIGN KEY(parent_revision,variant_id) REFERENCES revisions(revision_id,variant_id) );
-- object: table|snapshots|snapshots
CREATE TABLE snapshots( snapshot_id BLOB PRIMARY KEY NOT NULL CHECK(length(snapshot_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), revision_id BLOB NOT NULL, command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 256), UNIQUE(command_id), FOREIGN KEY(revision_id, variant_id) REFERENCES revisions(revision_id, variant_id) );
-- object: table|source_roots|source_roots
CREATE TABLE source_roots( root_id BLOB PRIMARY KEY NOT NULL CHECK(length(root_id)=16), role TEXT NOT NULL CHECK(role IN ('addSource','copySource','copyDestination')), bookmark BLOB NOT NULL CHECK(length(bookmark) BETWEEN 1 AND 65536), read_only INTEGER NOT NULL CHECK(read_only IN (0,1)), volume_uuid TEXT, display_path TEXT NOT NULL CHECK(length(display_path) BETWEEN 1 AND 4096), created_sequence INTEGER NOT NULL CHECK(created_sequence>0) );
-- object: table|variants|variants
CREATE TABLE variants( variant_id BLOB PRIMARY KEY NOT NULL CHECK(length(variant_id)=16), asset_id BLOB NOT NULL REFERENCES assets(asset_id), head_revision BLOB NOT NULL, generation INTEGER NOT NULL CHECK(generation>=0), label TEXT NOT NULL, FOREIGN KEY(head_revision,variant_id) REFERENCES revisions(revision_id,variant_id) DEFERRABLE INITIALLY DEFERRED );
-- object: trigger|batch_items_immutable|batch_items
CREATE TRIGGER batch_items_immutable BEFORE UPDATE ON batch_items BEGIN SELECT RAISE(ABORT,'immutable batch item'); END;
-- object: trigger|batch_items_permanent|batch_items
CREATE TRIGGER batch_items_permanent BEFORE DELETE ON batch_items BEGIN SELECT RAISE(ABORT,'permanent batch item'); END;
-- object: trigger|batches_immutable|batches
CREATE TRIGGER batches_immutable BEFORE UPDATE ON batches BEGIN SELECT RAISE(ABORT,'immutable batch'); END;
-- object: trigger|batches_permanent|batches
CREATE TRIGGER batches_permanent BEFORE DELETE ON batches BEGIN SELECT RAISE(ABORT,'permanent batch'); END;
-- object: trigger|command_immutable|commands
CREATE TRIGGER command_immutable BEFORE UPDATE ON commands BEGIN SELECT RAISE(ABORT,'immutable command'); END;
-- object: trigger|library_undo_batch_insert|library_undo_entries
CREATE TRIGGER library_undo_batch_insert BEFORE INSERT ON library_undo_entries WHEN NEW.entry_kind='batch' AND NOT EXISTS(SELECT 1 FROM batches b WHERE b.batch_id=NEW.entry_id AND b.role='apply') BEGIN SELECT RAISE(ABORT,'a batch undo entry names an applied batch'); END;
-- object: trigger|library_undo_batch_update|library_undo_entries
CREATE TRIGGER library_undo_batch_update BEFORE UPDATE ON library_undo_entries WHEN NEW.entry_kind='batch' AND NOT EXISTS(SELECT 1 FROM batches b WHERE b.batch_id=NEW.entry_id AND b.role='apply') BEGIN SELECT RAISE(ABORT,'a batch undo entry names an applied batch'); END;
-- object: trigger|revision_immutable|revisions
CREATE TRIGGER revision_immutable BEFORE UPDATE ON revisions BEGIN SELECT RAISE(ABORT,'immutable revision'); END;
-- object: trigger|revision_parent_order|revisions
CREATE TRIGGER revision_parent_order BEFORE INSERT ON revisions WHEN NEW.parent_revision IS NOT NULL BEGIN SELECT CASE WHEN NOT EXISTS( SELECT 1 FROM revisions p WHERE p.revision_id=NEW.parent_revision AND p.variant_id=NEW.variant_id AND p.sequence<NEW.sequence) THEN RAISE(ABORT,'invalid revision parent') END; END;
-- object: trigger|snapshot_immutable|snapshots
CREATE TRIGGER snapshot_immutable BEFORE UPDATE OF variant_id, revision_id, command_id, sequence ON snapshots BEGIN SELECT RAISE(ABORT,'immutable snapshot'); END;
