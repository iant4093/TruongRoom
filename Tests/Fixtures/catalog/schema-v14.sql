-- TruongRoom catalog schema golden file (normalized sqlite_master). Frozen: a registered migration must never change it.
-- application_id: 1414677332
-- object: index|artifact_reverse|revision_artifacts
CREATE INDEX artifact_reverse ON revision_artifacts(artifact_hash,revision_id);
-- object: index|asset_locations_asset|asset_locations
CREATE INDEX asset_locations_asset ON asset_locations(asset_id);
-- object: index|asset_locations_folder|asset_locations
CREATE INDEX asset_locations_folder ON asset_locations(root_id,relative_path) WHERE is_primary=1;
-- object: index|asset_locations_primary|asset_locations
CREATE UNIQUE INDEX asset_locations_primary ON asset_locations(asset_id) WHERE is_primary=1;
-- object: index|asset_sidecars_asset|asset_sidecars
CREATE INDEX asset_sidecars_asset ON asset_sidecars(asset_id);
-- object: index|asset_sidecars_folder|asset_sidecars
CREATE INDEX asset_sidecars_folder ON asset_sidecars(root_id,relative_path);
-- object: index|assets_capture|assets
CREATE INDEX assets_capture ON assets(capture_time,asset_id);
-- object: index|assets_fingerprint|assets
CREATE INDEX assets_fingerprint ON assets(byte_length,capture_time);
-- object: index|assets_source_hash|assets
CREATE INDEX assets_source_hash ON assets(source_hash);
-- object: index|backup_artifacts_reverse|backup_artifacts
CREATE INDEX backup_artifacts_reverse ON backup_artifacts(artifact_hash, backup_id);
-- object: index|backup_manifests_chain|backup_manifests
CREATE INDEX backup_manifests_chain ON backup_manifests(source_catalog_id, state, started_at_ms);
-- object: index|backup_one_running|backup_manifests
CREATE UNIQUE INDEX backup_one_running ON backup_manifests(source_catalog_id) WHERE state='running';
-- object: index|batch_items_variant|batch_items
CREATE INDEX batch_items_variant ON batch_items(variant_id, batch_id);
-- object: index|collection_members_order|collection_members
CREATE UNIQUE INDEX collection_members_order ON collection_members(collection_id,position);
-- object: index|collection_members_variant|collection_members
CREATE INDEX collection_members_variant ON collection_members(variant_id,collection_id);
-- object: index|collections_one_quick|collections
CREATE UNIQUE INDEX collections_one_quick ON collections(kind) WHERE kind='quick';
-- object: index|collections_parent|collections
CREATE INDEX collections_parent ON collections(parent_id);
-- object: index|collections_sibling_name|collections
CREATE UNIQUE INDEX collections_sibling_name ON collections(ifnull(parent_id,x''),name_key) WHERE deleted_sequence IS NULL;
-- object: index|folder_ops_pending|folder_ops
CREATE INDEX folder_ops_pending ON folder_ops(root_id) WHERE state='pending';
-- object: index|history_events_event_variant|history_events
CREATE UNIQUE INDEX history_events_event_variant ON history_events(event_id, variant_id);
-- object: index|import_items_pair|import_items
CREATE INDEX import_items_pair ON import_items(job_id,pair_key) WHERE pair_key IS NOT NULL;
-- object: index|import_items_pending|import_items
CREATE INDEX import_items_pending ON import_items(job_id,state,ordinal);
-- object: index|import_items_phase|import_items
CREATE INDEX import_items_phase ON import_items(job_id,state,phase,ordinal);
-- object: index|import_items_reservation|import_items
CREATE UNIQUE INDEX import_items_reservation ON import_items(destination_root_id,destination_key) WHERE destination_key IS NOT NULL;
-- object: index|import_items_source_location|import_items
CREATE INDEX import_items_source_location ON import_items(source_location_key) WHERE source_location_key IS NOT NULL;
-- object: index|import_second_copies_reservation|import_second_copies
CREATE UNIQUE INDEX import_second_copies_reservation ON import_second_copies(output_root_id,path_key);
-- object: index|job_items_name_reservation|job_items
CREATE UNIQUE INDEX job_items_name_reservation ON job_items(output_root_id,output_key) WHERE state IN ('pending','promoting','failed');
-- object: index|job_items_pending|job_items
CREATE INDEX job_items_pending ON job_items(job_id,state,item_id);
-- object: index|job_items_promoting|job_items
CREATE INDEX job_items_promoting ON job_items(state) WHERE state='promoting';
-- object: index|job_items_variant|job_items
CREATE INDEX job_items_variant ON job_items(variant_id);
-- object: index|jobs_admission|jobs
CREATE INDEX jobs_admission ON jobs(state,priority,enqueue_sequence);
-- object: index|jobs_kind|jobs
CREATE INDEX jobs_kind ON jobs(kind,state,enqueue_sequence);
-- object: index|keywords_lookup|keywords
CREATE INDEX keywords_lookup ON keywords(lookup);
-- object: index|keywords_parent|keywords
CREATE INDEX keywords_parent ON keywords(parent_id);
-- object: index|keywords_sibling|keywords
CREATE UNIQUE INDEX keywords_sibling ON keywords(ifnull(parent_id,x''),lookup) WHERE deleted_sequence IS NULL;
-- object: index|library_op_items_variant|library_op_items
CREATE INDEX library_op_items_variant ON library_op_items(variant_id,op_id);
-- object: index|lightroom_import_map_import|lightroom_import_map
CREATE INDEX lightroom_import_map_import ON lightroom_import_map(import_id, lr_id_local);
-- object: index|metadata_templates_name|metadata_templates
CREATE UNIQUE INDEX metadata_templates_name ON metadata_templates(name_key) WHERE deleted_sequence IS NULL;
-- object: index|revisions_variant|revisions
CREATE INDEX revisions_variant ON revisions(variant_id,sequence);
-- object: index|snapshots_revision|snapshots
CREATE INDEX snapshots_revision ON snapshots(revision_id);
-- object: index|snapshots_variant|snapshots
CREATE INDEX snapshots_variant ON snapshots(variant_id, sequence);
-- object: index|sqlite_autoindex_artifacts_1|artifacts
-- object: index|sqlite_autoindex_asset_locations_1|asset_locations
-- object: index|sqlite_autoindex_asset_locations_2|asset_locations
-- object: index|sqlite_autoindex_asset_sidecars_1|asset_sidecars
-- object: index|sqlite_autoindex_asset_sidecars_2|asset_sidecars
-- object: index|sqlite_autoindex_assets_1|assets
-- object: index|sqlite_autoindex_backup_manifests_1|backup_manifests
-- object: index|sqlite_autoindex_batch_items_2|batch_items
-- object: index|sqlite_autoindex_batches_1|batches
-- object: index|sqlite_autoindex_catalog_events_1|catalog_events
-- object: index|sqlite_autoindex_collection_origins_2|collection_origins
-- object: index|sqlite_autoindex_collections_1|collections
-- object: index|sqlite_autoindex_commands_1|commands
-- object: index|sqlite_autoindex_commands_2|commands
-- object: index|sqlite_autoindex_definition_ops_2|definition_ops
-- object: index|sqlite_autoindex_descriptive_sets_1|descriptive_sets
-- object: index|sqlite_autoindex_folder_ops_1|folder_ops
-- object: index|sqlite_autoindex_folder_ops_2|folder_ops
-- object: index|sqlite_autoindex_grdb_migrations_1|grdb_migrations
-- object: index|sqlite_autoindex_history_events_1|history_events
-- object: index|sqlite_autoindex_history_events_2|history_events
-- object: index|sqlite_autoindex_history_events_3|history_events
-- object: index|sqlite_autoindex_import_items_1|import_items
-- object: index|sqlite_autoindex_import_items_2|import_items
-- object: index|sqlite_autoindex_import_items_3|import_items
-- object: index|sqlite_autoindex_job_items_1|job_items
-- object: index|sqlite_autoindex_job_items_3|job_items
-- object: index|sqlite_autoindex_jobs_1|jobs
-- object: index|sqlite_autoindex_jobs_2|jobs
-- object: index|sqlite_autoindex_jobs_3|jobs
-- object: index|sqlite_autoindex_keywords_1|keywords
-- object: index|sqlite_autoindex_library_op_items_2|library_op_items
-- object: index|sqlite_autoindex_library_ops_1|library_ops
-- object: index|sqlite_autoindex_library_ops_2|library_ops
-- object: index|sqlite_autoindex_library_undo_entries_2|library_undo_entries
-- object: index|sqlite_autoindex_lightroom_import_map_1|lightroom_import_map
-- object: index|sqlite_autoindex_lightroom_import_map_2|lightroom_import_map
-- object: index|sqlite_autoindex_lightroom_imports_1|lightroom_imports
-- object: index|sqlite_autoindex_lightroom_imports_2|lightroom_imports
-- object: index|sqlite_autoindex_lightroom_imports_3|lightroom_imports
-- object: index|sqlite_autoindex_lightroom_merged_variants_2|lightroom_merged_variants
-- object: index|sqlite_autoindex_lightroom_roots_1|lightroom_roots
-- object: index|sqlite_autoindex_lightroom_roots_2|lightroom_roots
-- object: index|sqlite_autoindex_metadata_templates_1|metadata_templates
-- object: index|sqlite_autoindex_output_roots_1|output_roots
-- object: index|sqlite_autoindex_preview_build_jobs_2|preview_build_jobs
-- object: index|sqlite_autoindex_preview_build_scope_2|preview_build_scope
-- object: index|sqlite_autoindex_recovery_checkpoints_1|recovery_checkpoints
-- object: index|sqlite_autoindex_recovery_checkpoints_2|recovery_checkpoints
-- object: index|sqlite_autoindex_redo_entries_2|redo_entries
-- object: index|sqlite_autoindex_revision_artifacts_1|revision_artifacts
-- object: index|sqlite_autoindex_revisions_1|revisions
-- object: index|sqlite_autoindex_revisions_2|revisions
-- object: index|sqlite_autoindex_revisions_3|revisions
-- object: index|sqlite_autoindex_sidecar_reads_1|sidecar_reads
-- object: index|sqlite_autoindex_snapshots_1|snapshots
-- object: index|sqlite_autoindex_snapshots_2|snapshots
-- object: index|sqlite_autoindex_source_roots_1|source_roots
-- object: index|sqlite_autoindex_stack_members_2|stack_members
-- object: index|sqlite_autoindex_stack_members_3|stack_members
-- object: index|sqlite_autoindex_stacks_1|stacks
-- object: index|sqlite_autoindex_stacks_2|stacks
-- object: index|sqlite_autoindex_variants_1|variants
-- object: index|stack_members_variant|stack_members
CREATE INDEX stack_members_variant ON stack_members(variant_id, stack_id);
-- object: index|variant_keywords_keyword|variant_keywords
CREATE INDEX variant_keywords_keyword ON variant_keywords(keyword_id, variant_id);
-- object: index|variants_asset|variants
CREATE INDEX variants_asset ON variants(asset_id,variant_id);
-- object: index|variants_asset_order|variants
CREATE UNIQUE INDEX variants_asset_order ON variants(asset_id, created_sequence, variant_id);
-- object: index|variants_copy_of|variants
CREATE INDEX variants_copy_of ON variants(copy_of_variant) WHERE copy_of_variant IS NOT NULL;
-- object: index|variants_label|variants
CREATE UNIQUE INDEX variants_label ON variants(asset_id, label);
-- object: table|artifacts|artifacts
CREATE TABLE artifacts( artifact_hash BLOB PRIMARY KEY NOT NULL CHECK(length(artifact_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>0), format_id TEXT NOT NULL, format_version INTEGER NOT NULL, verified_at INTEGER NOT NULL );
-- object: table|asset_locations|asset_locations
CREATE TABLE asset_locations( location_id BLOB PRIMARY KEY NOT NULL CHECK(length(location_id)=16), asset_id BLOB NOT NULL REFERENCES assets(asset_id), root_id BLOB NOT NULL REFERENCES source_roots(root_id), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), location_key BLOB NOT NULL UNIQUE CHECK(length(location_key)=32), volume_uuid TEXT, verified_size INTEGER NOT NULL CHECK(verified_size>=0), verified_mtime_ns INTEGER, verified_hash BLOB NOT NULL CHECK(length(verified_hash)=32), verified_sequence INTEGER NOT NULL CHECK(verified_sequence>0), availability TEXT NOT NULL CHECK(availability IN ('available','offline','missing','changed')), is_primary INTEGER NOT NULL CHECK(is_primary IN (0,1)) );
-- object: table|asset_sidecars|asset_sidecars
CREATE TABLE asset_sidecars( sidecar_id BLOB PRIMARY KEY NOT NULL CHECK(length(sidecar_id)=16), asset_id BLOB NOT NULL REFERENCES assets(asset_id), kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 32), root_id BLOB NOT NULL REFERENCES source_roots(root_id), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), location_key BLOB NOT NULL UNIQUE CHECK(length(location_key)=32), volume_uuid TEXT, verified_size INTEGER NOT NULL CHECK(verified_size>=0), verified_mtime_ns INTEGER, verified_hash BLOB NOT NULL CHECK(length(verified_hash)=32), verified_sequence INTEGER NOT NULL CHECK(verified_sequence>0), availability TEXT NOT NULL CHECK(availability IN ('available','offline','missing','changed')), command_id BLOB NOT NULL REFERENCES commands(command_id) );
-- object: table|assets|assets
CREATE TABLE assets( asset_id BLOB PRIMARY KEY NOT NULL CHECK(length(asset_id)=16), source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>=0), width INTEGER NOT NULL CHECK(width>0), height INTEGER NOT NULL CHECK(height>0), orientation INTEGER NOT NULL CHECK(orientation BETWEEN 1 AND 8), capture_time INTEGER, metadata BLOB NOT NULL );
-- object: table|backup_artifacts|backup_artifacts
CREATE TABLE backup_artifacts( backup_id BLOB NOT NULL REFERENCES backup_manifests(backup_id), artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash), PRIMARY KEY(backup_id, artifact_hash) ) WITHOUT ROWID;
-- object: table|backup_manifests|backup_manifests
CREATE TABLE backup_manifests( backup_id BLOB PRIMARY KEY NOT NULL CHECK(length(backup_id)=16), source_catalog_id BLOB NOT NULL CHECK(length(source_catalog_id)=16), source_sequence INTEGER NOT NULL CHECK(source_sequence>=0), source_schema_version INTEGER NOT NULL CHECK(source_schema_version>=1), reason TEXT NOT NULL CHECK(reason IN ('scheduled','manual','preMigration')), state TEXT NOT NULL CHECK(state IN ('running','complete','failed','cancelled','abandoned')), set_name TEXT NOT NULL CHECK(length(set_name) BETWEEN 1 AND 128), destination_display TEXT NOT NULL CHECK(length(destination_display) BETWEEN 1 AND 255), database_bytes INTEGER CHECK(database_bytes IS NULL OR database_bytes>0), database_sha256 BLOB CHECK(database_sha256 IS NULL OR length(database_sha256)=32), manifest_sha256 BLOB CHECK(manifest_sha256 IS NULL OR length(manifest_sha256)=32), artifact_count INTEGER CHECK(artifact_count IS NULL OR artifact_count>=0), artifact_bytes INTEGER CHECK(artifact_bytes IS NULL OR artifact_bytes>=0), error_code TEXT, started_at_ms INTEGER NOT NULL, finished_at_ms INTEGER, CHECK((state='complete') = (database_sha256 IS NOT NULL AND manifest_sha256 IS NOT NULL AND finished_at_ms IS NOT NULL)), CHECK((state='failed') = (error_code IS NOT NULL)) );
-- object: table|backup_settings|backup_settings
CREATE TABLE backup_settings( singleton INTEGER PRIMARY KEY CHECK(singleton=1), destination_bookmark BLOB CHECK(destination_bookmark IS NULL OR length(destination_bookmark) BETWEEN 1 AND 65536), destination_display TEXT CHECK(destination_display IS NULL OR length(destination_display) BETWEEN 1 AND 255), trigger_mode TEXT NOT NULL DEFAULT 'overdueIdle' CHECK(trigger_mode IN ('overdueIdle','manual')), overdue_after_hours INTEGER NOT NULL DEFAULT 24 CHECK(overdue_after_hours BETWEEN 1 AND 8760), keep_daily INTEGER NOT NULL DEFAULT 7 CHECK(keep_daily BETWEEN 0 AND 366), keep_weekly INTEGER NOT NULL DEFAULT 4 CHECK(keep_weekly BETWEEN 0 AND 520), keep_monthly INTEGER NOT NULL DEFAULT 3 CHECK(keep_monthly BETWEEN 0 AND 1200), CHECK(keep_daily+keep_weekly+keep_monthly >= 1) );
-- object: table|batch_items|batch_items
CREATE TABLE batch_items( batch_id BLOB NOT NULL REFERENCES batches(batch_id), item_index INTEGER NOT NULL CHECK(item_index>=0), variant_id BLOB NOT NULL REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), expected_generation INTEGER NOT NULL CHECK(expected_generation>=0), before_revision BLOB NOT NULL, after_revision BLOB NOT NULL, status TEXT NOT NULL CHECK(status IN ('applied','unchanged','reverted','reapplied','skipped','conflict')), PRIMARY KEY(batch_id, item_index), UNIQUE(batch_id, variant_id), FOREIGN KEY(before_revision, variant_id) REFERENCES revisions(revision_id, variant_id), FOREIGN KEY(after_revision, variant_id) REFERENCES revisions(revision_id, variant_id), CHECK((status IN ('applied','reverted','reapplied')) = (before_revision<>after_revision)) ) WITHOUT ROWID;
-- object: table|batches|batches
CREATE TABLE batches( batch_id BLOB PRIMARY KEY NOT NULL CHECK(length(batch_id)=16), kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64), role TEXT NOT NULL CHECK(role IN ('apply','undo','redo')), field TEXT NOT NULL CHECK(typeof(field)='text' AND length(field) BETWEEN 1 AND 64), value TEXT NOT NULL CHECK(typeof(value)='text' AND length(CAST(value AS BLOB)) BETWEEN 1 AND 1048576), source_batch BLOB REFERENCES batches(batch_id), scope TEXT NOT NULL CHECK(typeof(scope)='text' AND length(scope) BETWEEN 1 AND 64), target_count INTEGER NOT NULL CHECK(target_count BETWEEN 1 AND 1000000), chunk_count INTEGER NOT NULL CHECK(chunk_count BETWEEN 1 AND 1000000), first_sequence INTEGER NOT NULL CHECK(first_sequence>0), label TEXT NOT NULL CHECK(length(label) BETWEEN 1 AND 256), CHECK((role='apply') = (source_batch IS NULL)) );
-- object: table|catalog_events|catalog_events
CREATE TABLE catalog_events( event_id BLOB PRIMARY KEY NOT NULL CHECK(length(event_id)=16), kind TEXT NOT NULL CHECK(kind IN ('migrated','restored')), from_schema INTEGER, to_schema INTEGER, source_catalog_id BLOB CHECK(source_catalog_id IS NULL OR length(source_catalog_id)=16), backup_id BLOB CHECK(backup_id IS NULL OR length(backup_id)=16), source_sequence INTEGER, recorded_at_ms INTEGER NOT NULL );
-- object: table|catalog_folders|catalog_folders
CREATE TABLE catalog_folders( root_id BLOB NOT NULL REFERENCES source_roots(root_id), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), created_sequence INTEGER NOT NULL CHECK(created_sequence>0), PRIMARY KEY(root_id,relative_path) ) WITHOUT ROWID;
-- object: table|catalog_info|catalog_info
CREATE TABLE catalog_info( singleton INTEGER PRIMARY KEY CHECK(singleton=1), catalog_id BLOB NOT NULL CHECK(length(catalog_id)=16), schema_version INTEGER NOT NULL CHECK(schema_version>=1), min_reader INTEGER NOT NULL, min_writer INTEGER NOT NULL, committed_sequence INTEGER NOT NULL CHECK(committed_sequence>=0) );
-- object: table|collection_members|collection_members
CREATE TABLE collection_members( collection_id BLOB NOT NULL REFERENCES collections(collection_id), variant_id BLOB NOT NULL REFERENCES variants(variant_id), position INTEGER NOT NULL CHECK(position>=0), added_sequence INTEGER NOT NULL CHECK(added_sequence>0), PRIMARY KEY(collection_id,variant_id) ) WITHOUT ROWID;
-- object: table|collection_origins|collection_origins
CREATE TABLE collection_origins( collection_id BLOB PRIMARY KEY NOT NULL REFERENCES collections(collection_id), import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id), lr_id_local INTEGER NOT NULL, source TEXT NOT NULL CHECK(length(source) BETWEEN 1 AND 64), lr_creation_id TEXT NOT NULL CHECK(length(lr_creation_id) BETWEEN 1 AND 128), rule_status TEXT CHECK(rule_status IS NULL OR rule_status IN ('converted','unsupported','unreadable')), lr_rule BLOB CHECK(lr_rule IS NULL OR length(lr_rule) BETWEEN 1 AND 65536), UNIQUE(import_id, lr_id_local) ) WITHOUT ROWID;
-- object: table|collections|collections
CREATE TABLE collections( collection_id BLOB PRIMARY KEY NOT NULL CHECK(length(collection_id)=16), kind TEXT NOT NULL CHECK(kind IN ('set','manual','smart','quick')), parent_id BLOB REFERENCES collections(collection_id), name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 256), name_key TEXT NOT NULL, rule BLOB CHECK(rule IS NULL OR length(rule) BETWEEN 2 AND 65536), rule_version INTEGER, rule_hash BLOB CHECK(rule_hash IS NULL OR length(rule_hash)=32), created_sequence INTEGER NOT NULL CHECK(created_sequence>0), deleted_sequence INTEGER, CHECK((kind='smart') = (rule IS NOT NULL AND rule_version IS NOT NULL AND rule_hash IS NOT NULL)), CHECK(kind<>'quick' OR parent_id IS NULL), CHECK(parent_id IS NULL OR parent_id<>collection_id) );
-- object: table|commands|commands
CREATE TABLE commands( command_id BLOB PRIMARY KEY NOT NULL CHECK(length(command_id)=16), sequence INTEGER NOT NULL UNIQUE CHECK(sequence>0), kind TEXT NOT NULL, intent BLOB NOT NULL, result BLOB NOT NULL );
-- object: table|definition_ops|definition_ops
CREATE TABLE definition_ops( batch_id BLOB PRIMARY KEY NOT NULL REFERENCES batches(batch_id), command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), subject_kind TEXT NOT NULL CHECK(typeof(subject_kind)='text' AND length(subject_kind) BETWEEN 1 AND 64), subject_id BLOB NOT NULL CHECK(length(subject_id)=16), photo_targets INTEGER NOT NULL CHECK(photo_targets BETWEEN 0 AND 1000000), status TEXT NOT NULL CHECK(status IN ('applied','reverted','reapplied','skipped','conflict')), payload BLOB NOT NULL CHECK(typeof(payload)='blob' AND length(payload) BETWEEN 2 AND 1048576) ) WITHOUT ROWID;
-- object: table|descriptive_sets|descriptive_sets
CREATE TABLE descriptive_sets( descriptive_hash BLOB PRIMARY KEY NOT NULL CHECK(length(descriptive_hash)=32), body BLOB NOT NULL CHECK(typeof(body)='blob' AND length(body) BETWEEN 2 AND 65536), body_version INTEGER NOT NULL CHECK(body_version>=1) );
-- object: table|folder_ops|folder_ops
CREATE TABLE folder_ops( folder_op_id BLOB PRIMARY KEY NOT NULL CHECK(length(folder_op_id)=16), command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), root_id BLOB NOT NULL REFERENCES source_roots(root_id), from_path TEXT NOT NULL CHECK(length(from_path)<=4096), to_path TEXT NOT NULL CHECK(length(to_path) BETWEEN 1 AND 4096), state TEXT NOT NULL CHECK(state IN ('pending','completed','rolledBack','conflict')), affected_count INTEGER NOT NULL CHECK(affected_count>=0) );
-- object: table|grdb_migrations|grdb_migrations
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
-- object: table|history_events|history_events
CREATE TABLE history_events( event_id BLOB PRIMARY KEY NOT NULL CHECK(length(event_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), before_revision BLOB, after_revision BLOB NOT NULL, action TEXT NOT NULL, label TEXT NOT NULL, UNIQUE(variant_id,command_id), UNIQUE(variant_id,sequence), FOREIGN KEY(before_revision,variant_id) REFERENCES revisions(revision_id,variant_id), FOREIGN KEY(after_revision,variant_id) REFERENCES revisions(revision_id,variant_id) );
-- object: table|import_defaults_steps|import_defaults_steps
CREATE TABLE import_defaults_steps( job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs(job_id), parts TEXT NOT NULL CHECK(parts IN ('lens','camera','lens,camera')), state TEXT NOT NULL CHECK(state IN ('pending','finished','notNeeded')) ) WITHOUT ROWID;
-- object: table|import_items|import_items
CREATE TABLE import_items( job_id BLOB NOT NULL REFERENCES jobs(job_id), ordinal INTEGER NOT NULL CHECK(ordinal>=0), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), discovered_size INTEGER NOT NULL CHECK(discovered_size>=0), discovered_mtime_ns INTEGER, file_class TEXT NOT NULL CHECK(file_class IN ('raw','rendered','sidecar','other','symlink')), state TEXT NOT NULL CHECK(state IN ('pending','imported','alreadyImported','duplicate', 'unsupported','unavailable','transferError','failed','cancelled')), attempt INTEGER NOT NULL CHECK(attempt>=0), command_id BLOB NOT NULL UNIQUE CHECK(length(command_id)=16), source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32), source_location_key BLOB CHECK(source_location_key IS NULL OR length(source_location_key)=32), asset_id BLOB REFERENCES assets(asset_id), matched_asset_id BLOB REFERENCES assets(asset_id), destination_root_id BLOB REFERENCES source_roots(root_id), destination_relpath TEXT, destination_key TEXT, outcome_code TEXT, outcome_detail TEXT, pair_key TEXT, phase INTEGER NOT NULL DEFAULT 0 CHECK(phase IN (0,1)), options_note TEXT CHECK(options_note IS NULL OR length(options_note) BETWEEN 1 AND 256), PRIMARY KEY(job_id,ordinal), UNIQUE(job_id,relative_path), CHECK((state='imported') = (asset_id IS NOT NULL)), CHECK((destination_relpath IS NULL) = (destination_key IS NULL)) );
-- object: table|import_second_copies|import_second_copies
CREATE TABLE import_second_copies( job_id BLOB NOT NULL, ordinal INTEGER NOT NULL, output_root_id BLOB NOT NULL REFERENCES output_roots(root_id), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), path_key TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('pending','verified','failed','cancelled')), verified_hash BLOB CHECK(verified_hash IS NULL OR length(verified_hash)=32), error_code TEXT, PRIMARY KEY(job_id,ordinal), FOREIGN KEY(job_id,ordinal) REFERENCES import_items(job_id,ordinal), CHECK((state='verified') = (verified_hash IS NOT NULL)), CHECK(state<>'failed' OR error_code IS NOT NULL) ) WITHOUT ROWID;
-- object: table|job_items|job_items
CREATE TABLE job_items( job_id BLOB NOT NULL REFERENCES jobs(job_id), item_id INTEGER NOT NULL CHECK(item_id>=0), role TEXT NOT NULL CHECK(role IN ('exportOutput')), item_token BLOB NOT NULL UNIQUE CHECK(length(item_token)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), revision_id BLOB NOT NULL, recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32), source_hash BLOB NOT NULL CHECK(length(source_hash)=32), dependency_hash BLOB NOT NULL CHECK(length(dependency_hash)=32), config_index INTEGER NOT NULL CHECK(config_index>=0), settings_hash BLOB NOT NULL CHECK(length(settings_hash)=32), output_root_id BLOB NOT NULL REFERENCES output_roots(root_id), output_subpath TEXT CHECK(output_subpath IS NULL OR length(output_subpath) BETWEEN 1 AND 4096), output_name TEXT NOT NULL CHECK(length(output_name) BETWEEN 1 AND 255), output_key BLOB NOT NULL CHECK(length(output_key)=32), name_suffix INTEGER CHECK(name_suffix IS NULL OR name_suffix>=2), state TEXT NOT NULL CHECK(state IN ('pending','promoting','succeeded','failed','cancelled','skipped')), attempt INTEGER NOT NULL CHECK(attempt>=0), output_hash BLOB CHECK(output_hash IS NULL OR length(output_hash)=32), output_bytes INTEGER CHECK(output_bytes IS NULL OR output_bytes>0), output_width INTEGER CHECK(output_width IS NULL OR output_width>0), output_height INTEGER CHECK(output_height IS NULL OR output_height>0), output_bit_depth INTEGER CHECK(output_bit_depth IS NULL OR output_bit_depth IN (8,10,16)), provenance BLOB CHECK(provenance IS NULL OR length(provenance) BETWEEN 2 AND 65536), outcome_code TEXT, outcome_detail TEXT, PRIMARY KEY(job_id,item_id), UNIQUE(job_id,variant_id,config_index), FOREIGN KEY(revision_id,variant_id) REFERENCES revisions(revision_id,variant_id), CHECK((state IN ('promoting','succeeded')) = (output_hash IS NOT NULL)), CHECK((state IN ('promoting','succeeded')) = (output_bytes IS NOT NULL AND output_width IS NOT NULL AND output_height IS NOT NULL AND output_bit_depth IS NOT NULL AND provenance IS NOT NULL)), CHECK(output_bytes IS NOT NULL OR (output_width IS NULL AND output_height IS NULL AND output_bit_depth IS NULL AND provenance IS NULL)), CHECK(state<>'failed' OR outcome_code IS NOT NULL) ) WITHOUT ROWID;
-- object: table|jobs|jobs
CREATE TABLE "jobs"( job_id BLOB PRIMARY KEY NOT NULL CHECK(length(job_id)=16), kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64), state TEXT NOT NULL CHECK(state IN ('discovering','queued','running','interrupted','cancelled','completed','failed')), generation INTEGER NOT NULL CHECK(generation>=0), intent BLOB NOT NULL CHECK(length(intent) BETWEEN 2 AND 65536), intent_hash BLOB NOT NULL CHECK(length(intent_hash)=32), priority INTEGER NOT NULL, enqueue_sequence INTEGER NOT NULL UNIQUE CHECK(enqueue_sequence>0), start_command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), error_code TEXT, retry_count INTEGER NOT NULL CHECK(retry_count>=0), discovery_complete INTEGER NOT NULL CHECK(discovery_complete IN (0,1)), CHECK(kind='import' OR (state<>'discovering' AND discovery_complete=1)), CHECK(kind<>'import' OR state<>'queued') );
-- object: table|keywords|keywords
CREATE TABLE keywords( keyword_id BLOB PRIMARY KEY NOT NULL CHECK(length(keyword_id)=16), parent_id BLOB REFERENCES keywords(keyword_id) CHECK(parent_id IS NULL OR parent_id<>keyword_id), name TEXT NOT NULL CHECK(typeof(name)='text' AND length(name) BETWEEN 1 AND 256), lookup TEXT NOT NULL CHECK(typeof(lookup)='text' AND length(lookup) BETWEEN 1 AND 1024), synonyms BLOB CHECK(synonyms IS NULL OR length(synonyms) BETWEEN 2 AND 16384), include_on_export INTEGER NOT NULL DEFAULT 1 CHECK(include_on_export IN (0,1)), export_parents INTEGER NOT NULL DEFAULT 1 CHECK(export_parents IN (0,1)), export_synonyms INTEGER NOT NULL DEFAULT 1 CHECK(export_synonyms IN (0,1)), is_person INTEGER NOT NULL DEFAULT 0 CHECK(is_person IN (0,1)), created_sequence INTEGER NOT NULL CHECK(created_sequence>0), deleted_sequence INTEGER CHECK(deleted_sequence IS NULL OR deleted_sequence>=created_sequence) );
-- object: table|library_op_items|library_op_items
CREATE TABLE library_op_items( op_id BLOB NOT NULL REFERENCES library_ops(op_id), item_index INTEGER NOT NULL CHECK(item_index>=0), variant_id BLOB NOT NULL REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), status TEXT NOT NULL CHECK(status IN ('applied','unchanged','reverted','reapplied','skipped','conflict')), position INTEGER CHECK(position IS NULL OR position>=0), PRIMARY KEY(op_id,item_index), UNIQUE(op_id,variant_id) ) WITHOUT ROWID;
-- object: table|library_ops|library_ops
CREATE TABLE library_ops( op_id BLOB PRIMARY KEY NOT NULL CHECK(length(op_id)=16), command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64), subject_id BLOB CHECK(subject_id IS NULL OR length(subject_id)=16), payload BLOB NOT NULL CHECK(length(payload) BETWEEN 2 AND 65536), target_count INTEGER NOT NULL CHECK(target_count>=0), source_op BLOB REFERENCES library_ops(op_id), label TEXT NOT NULL CHECK(length(label) BETWEEN 1 AND 256), CHECK((kind IN ('undo','redo')) = (source_op IS NOT NULL)) );
-- object: table|library_settings|library_settings
CREATE TABLE library_settings( singleton INTEGER PRIMARY KEY CHECK(singleton=1), target_collection_id BLOB REFERENCES collections(collection_id) );
-- object: table|library_undo_entries|library_undo_entries
CREATE TABLE library_undo_entries( stack TEXT NOT NULL CHECK(stack IN ('undo','redo')), position INTEGER NOT NULL CHECK(position>=0), entry_kind TEXT NOT NULL CHECK(typeof(entry_kind)='text' AND length(entry_kind) BETWEEN 1 AND 64), entry_id BLOB NOT NULL CHECK(length(entry_id)=16), PRIMARY KEY(stack, position), UNIQUE(entry_kind, entry_id) ) WITHOUT ROWID;
-- object: table|lightroom_history|lightroom_history
CREATE TABLE lightroom_history( variant_id BLOB NOT NULL REFERENCES variants(variant_id), position INTEGER NOT NULL CHECK(position>=0), name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 1024), step_date TEXT CHECK(step_date IS NULL OR length(step_date) BETWEEN 1 AND 64), settings_sha256 BLOB CHECK(settings_sha256 IS NULL OR length(settings_sha256)=32), command_id BLOB NOT NULL REFERENCES commands(command_id), PRIMARY KEY(variant_id, position) ) WITHOUT ROWID;
-- object: table|lightroom_import_map|lightroom_import_map
CREATE TABLE lightroom_import_map( lr_catalog_identity TEXT NOT NULL, lr_image_global_id TEXT NOT NULL CHECK(length(lr_image_global_id) BETWEEN 1 AND 64), import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id), variant_id BLOB NOT NULL UNIQUE REFERENCES variants(variant_id), command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), lr_id_local INTEGER NOT NULL, placement TEXT NOT NULL CHECK(placement IN ('newAsset','existingAsset','virtualCopy')), outcome TEXT NOT NULL CHECK(outcome IN ('fully','fullyWithSubstitutions','partial','editsBlocked','organizationOnly')), masks_pending INTEGER NOT NULL CHECK(masks_pending>=0), detail BLOB NOT NULL CHECK(length(detail) BETWEEN 2 AND 65536), PRIMARY KEY(lr_catalog_identity, lr_image_global_id) ) WITHOUT ROWID;
-- object: table|lightroom_import_skips|lightroom_import_skips
CREATE TABLE lightroom_import_skips( import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id), lr_id_local INTEGER NOT NULL, lr_image_global_id TEXT CHECK(lr_image_global_id IS NULL OR length(lr_image_global_id) BETWEEN 1 AND 64), reason TEXT NOT NULL CHECK(reason IN ('alreadyImported','duplicateGlobalID','missingGlobalID','rootSkipped','noFileRecord','notAPhoto', 'dimensionsUnknown','masterNotImported','unreadableRow','pathTooLong')), command_id BLOB NOT NULL REFERENCES commands(command_id), PRIMARY KEY(import_id, lr_id_local) ) WITHOUT ROWID;
-- object: table|lightroom_imports|lightroom_imports
CREATE TABLE lightroom_imports( import_id BLOB PRIMARY KEY NOT NULL CHECK(length(import_id)=16), job_id BLOB NOT NULL UNIQUE REFERENCES jobs(job_id), start_command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id), lr_catalog_identity TEXT NOT NULL CHECK(length(lr_catalog_identity) BETWEEN 1 AND 160), db_version TEXT NOT NULL CHECK(length(db_version) BETWEEN 1 AND 16), crs_version TEXT CHECK(crs_version IS NULL OR length(crs_version) BETWEEN 1 AND 32), catalog_file_name TEXT NOT NULL CHECK(length(catalog_file_name) BETWEEN 1 AND 255), source_sha256 BLOB NOT NULL CHECK(length(source_sha256)=32), open_mode TEXT NOT NULL CHECK(open_mode IN ('immutable','withWriteAheadLog')), options BLOB NOT NULL CHECK(length(options) BETWEEN 2 AND 65536), phase TEXT NOT NULL CHECK(phase IN ('masters','copies','stacks','finished')), last_committed_id_local INTEGER, last_committed_stack_id INTEGER, staged_folder TEXT CHECK(staged_folder IS NULL OR length(staged_folder) BETWEEN 1 AND 64), source_bookmark BLOB CHECK(source_bookmark IS NULL OR length(source_bookmark) BETWEEN 1 AND 65536), discarded INTEGER NOT NULL DEFAULT 0 CHECK(discarded IN (0,1)), notes BLOB NOT NULL CHECK(length(notes) BETWEEN 2 AND 65536), created_sequence INTEGER NOT NULL CHECK(created_sequence>0) );
-- object: table|lightroom_keyword_map|lightroom_keyword_map
CREATE TABLE lightroom_keyword_map( import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id), lr_id_local INTEGER NOT NULL, keyword_id BLOB NOT NULL REFERENCES keywords(keyword_id), created INTEGER NOT NULL CHECK(created IN (0,1)), PRIMARY KEY(import_id, lr_id_local) ) WITHOUT ROWID;
-- object: table|lightroom_merged_variants|lightroom_merged_variants
CREATE TABLE lightroom_merged_variants( old_variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id), new_variant_id BLOB NOT NULL UNIQUE REFERENCES variants(variant_id), asset_id BLOB NOT NULL REFERENCES lightroom_relinks(asset_id), command_id BLOB NOT NULL REFERENCES commands(command_id), CHECK(old_variant_id<>new_variant_id) ) WITHOUT ROWID;
-- object: table|lightroom_previews|lightroom_previews
CREATE TABLE lightroom_previews( variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id), artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash), width INTEGER NOT NULL CHECK(width BETWEEN 1 AND 65535), height INTEGER NOT NULL CHECK(height BETWEEN 1 AND 65535), long_dimension INTEGER NOT NULL CHECK(long_dimension BETWEEN 1 AND 65535), command_id BLOB NOT NULL REFERENCES commands(command_id) ) WITHOUT ROWID;
-- object: table|lightroom_relinks|lightroom_relinks
CREATE TABLE lightroom_relinks( asset_id BLOB PRIMARY KEY NOT NULL REFERENCES offline_originals(asset_id), command_id BLOB NOT NULL REFERENCES commands(command_id), outcome TEXT NOT NULL CHECK(outcome IN ('relinked','merged')), source_hash BLOB NOT NULL CHECK(length(source_hash)=32), byte_length INTEGER NOT NULL CHECK(byte_length>0), location_id BLOB REFERENCES asset_locations(location_id), merged_into BLOB REFERENCES assets(asset_id), confirmed_mismatch INTEGER NOT NULL CHECK(confirmed_mismatch IN (0,1)), CHECK((outcome='relinked') = (location_id IS NOT NULL)), CHECK((outcome='merged') = (merged_into IS NOT NULL)), CHECK(merged_into IS NULL OR merged_into<>asset_id) ) WITHOUT ROWID;
-- object: table|lightroom_roots|lightroom_roots
CREATE TABLE lightroom_roots( lr_root_id BLOB PRIMARY KEY NOT NULL CHECK(length(lr_root_id)=16), import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id), lr_id_local INTEGER NOT NULL, lr_absolute_path TEXT NOT NULL CHECK(length(lr_absolute_path)<=4096), lr_name TEXT NOT NULL CHECK(length(lr_name)<=1024), relative_from_catalog TEXT CHECK(relative_from_catalog IS NULL OR length(relative_from_catalog) BETWEEN 1 AND 4096), decision TEXT NOT NULL CHECK(decision IN ('useFolder','importOffline','skip')), mapped_root_id BLOB REFERENCES source_roots(root_id), UNIQUE(import_id, lr_id_local), CHECK((decision='useFolder') = (mapped_root_id IS NOT NULL)) );
-- object: table|lightroom_smart_previews|lightroom_smart_previews
CREATE TABLE lightroom_smart_previews( asset_id BLOB PRIMARY KEY NOT NULL REFERENCES assets(asset_id), artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash), width INTEGER NOT NULL CHECK(width BETWEEN 1 AND 65535), height INTEGER NOT NULL CHECK(height BETWEEN 1 AND 65535), lr_file_uuid TEXT NOT NULL CHECK(length(lr_file_uuid)=36), command_id BLOB NOT NULL REFERENCES commands(command_id) ) WITHOUT ROWID;
-- object: table|metadata_templates|metadata_templates
CREATE TABLE metadata_templates( template_id BLOB PRIMARY KEY NOT NULL CHECK(length(template_id)=16), name TEXT NOT NULL CHECK(typeof(name)='text' AND length(name) BETWEEN 1 AND 256), name_key TEXT NOT NULL CHECK(typeof(name_key)='text' AND length(name_key) BETWEEN 1 AND 1024), version INTEGER NOT NULL CHECK(version>=1), body BLOB NOT NULL CHECK(typeof(body)='blob' AND length(body) BETWEEN 2 AND 65536), body_hash BLOB NOT NULL CHECK(length(body_hash)=32), updated_sequence INTEGER NOT NULL CHECK(updated_sequence>0), deleted_sequence INTEGER CHECK(deleted_sequence IS NULL OR deleted_sequence>0) );
-- object: table|offline_originals|offline_originals
CREATE TABLE offline_originals( asset_id BLOB PRIMARY KEY NOT NULL REFERENCES assets(asset_id), lr_root_id BLOB NOT NULL REFERENCES lightroom_roots(lr_root_id), relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096), file_name TEXT NOT NULL CHECK(length(file_name) BETWEEN 1 AND 1024), lr_md5 TEXT CHECK(lr_md5 IS NULL OR length(lr_md5) BETWEEN 1 AND 64), state TEXT NOT NULL CHECK(state IN ('offline','relinked','missing')), relinked_sequence INTEGER CHECK(relinked_sequence IS NULL OR relinked_sequence>0), CHECK((state='relinked') = (relinked_sequence IS NOT NULL)) ) WITHOUT ROWID;
-- object: table|output_roots|output_roots
CREATE TABLE output_roots( root_id BLOB PRIMARY KEY NOT NULL CHECK(length(root_id)=16), kind TEXT NOT NULL CHECK(kind IN ('chosenFolder','sourceFolder')), source_root_id BLOB REFERENCES source_roots(root_id), bookmark BLOB NOT NULL CHECK(length(bookmark) BETWEEN 1 AND 65536), volume_uuid TEXT, display_name TEXT NOT NULL CHECK(length(display_name) BETWEEN 1 AND 255), created_sequence INTEGER NOT NULL CHECK(created_sequence>0), CHECK((kind='sourceFolder') = (source_root_id IS NOT NULL)) );
-- object: table|preview_build_jobs|preview_build_jobs
CREATE TABLE preview_build_jobs( job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs(job_id), scope_kind TEXT NOT NULL CHECK(scope_kind IN ('importJob','selection')), import_job_id BLOB UNIQUE REFERENCES jobs(job_id), scope_count INTEGER CHECK(scope_count IS NULL OR scope_count BETWEEN 0 AND 100000), user_paused INTEGER NOT NULL CHECK(user_paused IN (0,1)), CHECK((scope_kind='importJob') = (import_job_id IS NOT NULL)), CHECK((scope_kind='selection') = (scope_count IS NOT NULL)), CHECK(import_job_id IS NULL OR import_job_id<>job_id) ) WITHOUT ROWID;
-- object: table|preview_build_scope|preview_build_scope
CREATE TABLE preview_build_scope( job_id BLOB NOT NULL REFERENCES preview_build_jobs(job_id), ordinal INTEGER NOT NULL CHECK(ordinal>=0), variant_id BLOB NOT NULL REFERENCES variants(variant_id), PRIMARY KEY(job_id,ordinal), UNIQUE(job_id,variant_id) ) WITHOUT ROWID;
-- object: table|recovery_checkpoints|recovery_checkpoints
CREATE TABLE recovery_checkpoints( gesture_id BLOB PRIMARY KEY NOT NULL CHECK(length(gesture_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), base_revision BLOB NOT NULL, base_generation INTEGER NOT NULL CHECK(base_generation>=0), checkpoint_sequence INTEGER NOT NULL CHECK(checkpoint_sequence>0), kind TEXT NOT NULL CHECK(kind IN ('develop.gesture')), recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576), recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32), recorded_at_ms INTEGER NOT NULL, UNIQUE(variant_id), FOREIGN KEY(base_revision, variant_id) REFERENCES revisions(revision_id, variant_id) );
-- object: table|redo_entries|redo_entries
CREATE TABLE redo_entries( variant_id BLOB NOT NULL REFERENCES variants(variant_id), position INTEGER NOT NULL CHECK(position>=0), target_revision BLOB NOT NULL, source_event BLOB NOT NULL, PRIMARY KEY(variant_id, position), UNIQUE(variant_id, target_revision), FOREIGN KEY(target_revision, variant_id) REFERENCES revisions(revision_id, variant_id), FOREIGN KEY(source_event, variant_id) REFERENCES history_events(event_id, variant_id) ) WITHOUT ROWID;
-- object: table|removed_variants|removed_variants
CREATE TABLE removed_variants( variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id), op_id BLOB NOT NULL REFERENCES library_ops(op_id) ) WITHOUT ROWID;
-- object: table|retained_interchange|retained_interchange
CREATE TABLE retained_interchange( owner_id BLOB NOT NULL CHECK(length(owner_id)=16), role TEXT NOT NULL CHECK(role IN ('sidecar','developSettings','metadataPacket','snapshotSettings','historyStepSettings')), position INTEGER NOT NULL DEFAULT 0 CHECK(position>=0), source TEXT NOT NULL CHECK(source IN ('xmpSidecar','lightroomCatalog')), compressed BLOB NOT NULL CHECK(length(compressed) BETWEEN 8 AND 16777216), decoded_sha256 BLOB NOT NULL CHECK(length(decoded_sha256)=32), decoded_length INTEGER NOT NULL CHECK(decoded_length BETWEEN 1 AND 8388608), command_id BLOB NOT NULL REFERENCES commands(command_id), PRIMARY KEY(owner_id, role, position), CHECK((source='xmpSidecar') = (role='sidecar')), CHECK(role='historyStepSettings' OR position=0) ) WITHOUT ROWID;
-- object: table|revision_artifacts|revision_artifacts
CREATE TABLE revision_artifacts( revision_id BLOB NOT NULL REFERENCES revisions(revision_id), artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash), role TEXT NOT NULL, PRIMARY KEY(revision_id,artifact_hash,role) );
-- object: table|revisions|revisions
CREATE TABLE revisions( revision_id BLOB PRIMARY KEY NOT NULL CHECK(length(revision_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id) DEFERRABLE INITIALLY DEFERRED, parent_revision BLOB, command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), graph_version INTEGER NOT NULL, recipe_version INTEGER NOT NULL, recipe BLOB NOT NULL CHECK(length(recipe) BETWEEN 2 AND 1048576), recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32), pick INTEGER NOT NULL DEFAULT 0 CHECK(pick IN (-1,0,1)), rating INTEGER NOT NULL DEFAULT 0 CHECK(rating BETWEEN 0 AND 5), color_label TEXT NOT NULL DEFAULT 'none' CHECK(color_label IN ('none','red','yellow','green','blue','purple')), descriptive_hash BLOB REFERENCES descriptive_sets(descriptive_hash), UNIQUE(revision_id,variant_id), UNIQUE(variant_id,sequence), FOREIGN KEY(parent_revision,variant_id) REFERENCES revisions(revision_id,variant_id) );
-- object: table|sidecar_reads|sidecar_reads
CREATE TABLE sidecar_reads( job_id BLOB NOT NULL, ordinal INTEGER NOT NULL, variant_id BLOB NOT NULL UNIQUE REFERENCES variants(variant_id), command_id BLOB NOT NULL REFERENCES commands(command_id), sidecar_ordinal INTEGER, sidecar_file_name TEXT NOT NULL CHECK(length(sidecar_file_name) BETWEEN 1 AND 255), sidecar_sha256 BLOB CHECK(sidecar_sha256 IS NULL OR length(sidecar_sha256)=32), sidecar_size INTEGER CHECK(sidecar_size IS NULL OR sidecar_size>=0), process_version TEXT CHECK(process_version IS NULL OR length(process_version) BETWEEN 1 AND 16), outcome TEXT NOT NULL CHECK(outcome IN ('fully','fullyWithSubstitutions','partial','notApplied','metadataOnly','unreadable')), reason TEXT CHECK(reason IS NULL OR length(reason) BETWEEN 1 AND 64), error TEXT CHECK(error IS NULL OR length(error) BETWEEN 1 AND 64), applied INTEGER NOT NULL CHECK(applied>=0), substituted INTEGER NOT NULL CHECK(substituted>=0), deferred INTEGER NOT NULL CHECK(deferred>=0), unsupported INTEGER NOT NULL CHECK(unsupported>=0), unknown INTEGER NOT NULL CHECK(unknown>=0), default_assumed INTEGER NOT NULL CHECK(default_assumed>=0), unverified_mapping INTEGER NOT NULL CHECK(unverified_mapping>=0), local_corrections INTEGER NOT NULL CHECK(local_corrections>=0), lens_settings INTEGER NOT NULL CHECK(lens_settings IN (0,1)), rating INTEGER CHECK(rating IS NULL OR rating BETWEEN -1 AND 5), label TEXT CHECK(label IS NULL OR length(label) BETWEEN 1 AND 1024), label_slot TEXT CHECK(label_slot IS NULL OR label_slot IN ('red','yellow','green','blue','purple')), detail BLOB NOT NULL CHECK(length(detail) BETWEEN 2 AND 65536), table_version TEXT NOT NULL CHECK(length(table_version) BETWEEN 1 AND 64), PRIMARY KEY(job_id, ordinal), FOREIGN KEY(job_id, ordinal) REFERENCES import_items(job_id, ordinal), CHECK((outcome='unreadable') = (error IS NOT NULL)), CHECK((outcome='notApplied') = (reason IS NOT NULL)), CHECK(outcome IN ('unreadable','notApplied') OR sidecar_sha256 IS NOT NULL) ) WITHOUT ROWID;
-- object: table|snapshots|snapshots
CREATE TABLE snapshots( snapshot_id BLOB PRIMARY KEY NOT NULL CHECK(length(snapshot_id)=16), variant_id BLOB NOT NULL REFERENCES variants(variant_id), revision_id BLOB NOT NULL, command_id BLOB NOT NULL REFERENCES commands(command_id), sequence INTEGER NOT NULL CHECK(sequence>0), name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 256), UNIQUE(command_id), FOREIGN KEY(revision_id, variant_id) REFERENCES revisions(revision_id, variant_id) );
-- object: table|source_roots|source_roots
CREATE TABLE source_roots( root_id BLOB PRIMARY KEY NOT NULL CHECK(length(root_id)=16), role TEXT NOT NULL CHECK(role IN ('addSource','copySource','copyDestination')), bookmark BLOB NOT NULL CHECK(length(bookmark) BETWEEN 1 AND 65536), read_only INTEGER NOT NULL CHECK(read_only IN (0,1)), volume_uuid TEXT, display_path TEXT NOT NULL CHECK(length(display_path) BETWEEN 1 AND 4096), created_sequence INTEGER NOT NULL CHECK(created_sequence>0) );
-- object: table|stack_members|stack_members
CREATE TABLE stack_members( stack_id BLOB NOT NULL, scope_key BLOB NOT NULL, variant_id BLOB NOT NULL REFERENCES variants(variant_id), position INTEGER NOT NULL CHECK(position>=0), PRIMARY KEY(stack_id, variant_id), UNIQUE(stack_id, position), UNIQUE(scope_key, variant_id), FOREIGN KEY(stack_id, scope_key) REFERENCES stacks(stack_id, scope_key) ) WITHOUT ROWID;
-- object: table|stacks|stacks
CREATE TABLE stacks( stack_id BLOB PRIMARY KEY NOT NULL CHECK(length(stack_id)=16), kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 32), scope_key BLOB NOT NULL CHECK(length(scope_key) IN (0,16)), collapsed INTEGER NOT NULL DEFAULT 1 CHECK(collapsed IN (0,1)), created_sequence INTEGER NOT NULL CHECK(created_sequence>0), UNIQUE(stack_id, scope_key) );
-- object: table|variant_keywords|variant_keywords
CREATE TABLE variant_keywords( variant_id BLOB NOT NULL REFERENCES variants(variant_id), keyword_id BLOB NOT NULL REFERENCES keywords(keyword_id), PRIMARY KEY(variant_id, keyword_id) ) WITHOUT ROWID;
-- object: table|variants|variants
CREATE TABLE variants( variant_id BLOB PRIMARY KEY NOT NULL CHECK(length(variant_id)=16), asset_id BLOB NOT NULL REFERENCES assets(asset_id), head_revision BLOB NOT NULL, generation INTEGER NOT NULL CHECK(generation>=0), label TEXT NOT NULL, created_sequence INTEGER NOT NULL DEFAULT 0 CHECK(created_sequence>=0), copy_of_variant BLOB REFERENCES variants(variant_id), copy_of_revision BLOB REFERENCES revisions(revision_id), baseline_revision BLOB REFERENCES revisions(revision_id), FOREIGN KEY(head_revision,variant_id) REFERENCES revisions(revision_id,variant_id) DEFERRABLE INITIALLY DEFERRED );
-- object: trigger|assets_offline_fill_once|assets
CREATE TRIGGER assets_offline_fill_once BEFORE UPDATE OF byte_length, source_hash ON assets WHEN OLD.source_hash IS NOT NULL OR NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id=OLD.asset_id AND o.state='offline') BEGIN SELECT RAISE(ABORT,'an asset size and hash are filled in only once, for an offline Lightroom original'); END;
-- object: trigger|backup_identity_immutable|backup_manifests
CREATE TRIGGER backup_identity_immutable BEFORE UPDATE OF backup_id, source_catalog_id, source_sequence, source_schema_version, reason, set_name, started_at_ms ON backup_manifests BEGIN SELECT RAISE(ABORT,'immutable backup identity'); END;
-- object: trigger|backup_pin_requires_running|backup_artifacts
CREATE TRIGGER backup_pin_requires_running BEFORE INSERT ON backup_artifacts WHEN (SELECT state FROM backup_manifests WHERE backup_id=NEW.backup_id) IS NOT 'running' BEGIN SELECT RAISE(ABORT,'pins only for a running backup'); END;
-- object: trigger|backup_state_final|backup_manifests
CREATE TRIGGER backup_state_final BEFORE UPDATE OF state ON backup_manifests WHEN OLD.state<>'running' BEGIN SELECT RAISE(ABORT,'backup state is final'); END;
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
-- object: trigger|definition_ops_immutable|definition_ops
CREATE TRIGGER definition_ops_immutable BEFORE UPDATE ON definition_ops BEGIN SELECT RAISE(ABORT,'immutable definition op'); END;
-- object: trigger|definition_ops_permanent|definition_ops
CREATE TRIGGER definition_ops_permanent BEFORE DELETE ON definition_ops BEGIN SELECT RAISE(ABORT,'permanent definition op'); END;
-- object: trigger|descriptive_sets_immutable|descriptive_sets
CREATE TRIGGER descriptive_sets_immutable BEFORE UPDATE ON descriptive_sets BEGIN SELECT RAISE(ABORT,'immutable descriptive set'); END;
-- object: trigger|keywords_acyclic|keywords
CREATE TRIGGER keywords_acyclic BEFORE UPDATE OF parent_id ON keywords WHEN NEW.parent_id IS NOT NULL BEGIN SELECT RAISE(ABORT,'keyword cycle') WHERE EXISTS( WITH RECURSIVE up(id) AS ( SELECT NEW.parent_id UNION SELECT k.parent_id FROM keywords k JOIN up ON k.keyword_id=up.id WHERE k.parent_id IS NOT NULL) SELECT 1 FROM up WHERE id=NEW.keyword_id); END;
-- object: trigger|keywords_identity|keywords
CREATE TRIGGER keywords_identity BEFORE UPDATE OF keyword_id, created_sequence ON keywords BEGIN SELECT RAISE(ABORT,'immutable keyword identity'); END;
-- object: trigger|keywords_permanent|keywords
CREATE TRIGGER keywords_permanent BEFORE DELETE ON keywords BEGIN SELECT RAISE(ABORT,'permanent keyword'); END;
-- object: trigger|library_op_items_immutable|library_op_items
CREATE TRIGGER library_op_items_immutable BEFORE UPDATE ON library_op_items BEGIN SELECT RAISE(ABORT,'immutable op item'); END;
-- object: trigger|library_op_items_permanent|library_op_items
CREATE TRIGGER library_op_items_permanent BEFORE DELETE ON library_op_items BEGIN SELECT RAISE(ABORT,'permanent op item'); END;
-- object: trigger|library_ops_immutable|library_ops
CREATE TRIGGER library_ops_immutable BEFORE UPDATE ON library_ops BEGIN SELECT RAISE(ABORT,'immutable op'); END;
-- object: trigger|library_ops_permanent|library_ops
CREATE TRIGGER library_ops_permanent BEFORE DELETE ON library_ops BEGIN SELECT RAISE(ABORT,'permanent op'); END;
-- object: trigger|library_undo_batch_insert|library_undo_entries
CREATE TRIGGER library_undo_batch_insert BEFORE INSERT ON library_undo_entries WHEN NEW.entry_kind='batch' AND NOT EXISTS(SELECT 1 FROM batches b WHERE b.batch_id=NEW.entry_id AND b.role='apply') BEGIN SELECT RAISE(ABORT,'a batch undo entry names an applied batch'); END;
-- object: trigger|library_undo_batch_update|library_undo_entries
CREATE TRIGGER library_undo_batch_update BEFORE UPDATE ON library_undo_entries WHEN NEW.entry_kind='batch' AND NOT EXISTS(SELECT 1 FROM batches b WHERE b.batch_id=NEW.entry_id AND b.role='apply') BEGIN SELECT RAISE(ABORT,'a batch undo entry names an applied batch'); END;
-- object: trigger|lightroom_history_immutable|lightroom_history
CREATE TRIGGER lightroom_history_immutable BEFORE UPDATE ON lightroom_history BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|lightroom_history_permanent|lightroom_history
CREATE TRIGGER lightroom_history_permanent BEFORE DELETE ON lightroom_history BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|lightroom_merged_variants_immutable|lightroom_merged_variants
CREATE TRIGGER lightroom_merged_variants_immutable BEFORE UPDATE ON lightroom_merged_variants BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|lightroom_merged_variants_permanent|lightroom_merged_variants
CREATE TRIGGER lightroom_merged_variants_permanent BEFORE DELETE ON lightroom_merged_variants BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|lightroom_previews_immutable|lightroom_previews
CREATE TRIGGER lightroom_previews_immutable BEFORE UPDATE ON lightroom_previews BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|lightroom_previews_offline|lightroom_previews
CREATE TRIGGER lightroom_previews_offline BEFORE INSERT ON lightroom_previews WHEN NOT EXISTS(SELECT 1 FROM variants v JOIN offline_originals o ON o.asset_id = v.asset_id WHERE v.variant_id=NEW.variant_id AND o.state='offline') BEGIN SELECT RAISE(ABORT,'a Lightroom preview is kept only for an offline Lightroom original'); END;
-- object: trigger|lightroom_previews_permanent|lightroom_previews
CREATE TRIGGER lightroom_previews_permanent BEFORE DELETE ON lightroom_previews BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|lightroom_relinks_immutable|lightroom_relinks
CREATE TRIGGER lightroom_relinks_immutable BEFORE UPDATE ON lightroom_relinks BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|lightroom_relinks_need_offline|lightroom_relinks
CREATE TRIGGER lightroom_relinks_need_offline BEFORE INSERT ON lightroom_relinks WHEN NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id=NEW.asset_id AND o.state='offline') BEGIN SELECT RAISE(ABORT,'only an offline Lightroom original is relinked'); END;
-- object: trigger|lightroom_relinks_permanent|lightroom_relinks
CREATE TRIGGER lightroom_relinks_permanent BEFORE DELETE ON lightroom_relinks BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|lightroom_smart_previews_immutable|lightroom_smart_previews
CREATE TRIGGER lightroom_smart_previews_immutable BEFORE UPDATE ON lightroom_smart_previews BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|lightroom_smart_previews_offline|lightroom_smart_previews
CREATE TRIGGER lightroom_smart_previews_offline BEFORE INSERT ON lightroom_smart_previews WHEN NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id=NEW.asset_id AND o.state='offline') BEGIN SELECT RAISE(ABORT,'a Smart Preview is kept only for an offline Lightroom original'); END;
-- object: trigger|lightroom_smart_previews_permanent|lightroom_smart_previews
CREATE TRIGGER lightroom_smart_previews_permanent BEFORE DELETE ON lightroom_smart_previews BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|metadata_templates_permanent|metadata_templates
CREATE TRIGGER metadata_templates_permanent BEFORE DELETE ON metadata_templates BEGIN SELECT RAISE(ABORT,'permanent metadata template'); END;
-- object: trigger|offline_originals_need_offline_asset|offline_originals
CREATE TRIGGER offline_originals_need_offline_asset BEFORE INSERT ON offline_originals WHEN NEW.state='offline' AND NOT EXISTS(SELECT 1 FROM assets a WHERE a.asset_id=NEW.asset_id AND a.byte_length=0 AND a.source_hash IS NULL) BEGIN SELECT RAISE(ABORT,'an offline original needs an asset with byte_length 0 and no source hash'); END;
-- object: trigger|offline_originals_permanent|offline_originals
CREATE TRIGGER offline_originals_permanent BEFORE DELETE ON offline_originals BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|offline_originals_relink_once|offline_originals
CREATE TRIGGER offline_originals_relink_once BEFORE UPDATE ON offline_originals WHEN OLD.state<>'offline' OR NEW.state<>'relinked' OR NEW.asset_id<>OLD.asset_id OR NEW.lr_root_id<>OLD.lr_root_id OR NEW.relative_path<>OLD.relative_path OR NEW.file_name<>OLD.file_name OR NEW.lr_md5 IS NOT OLD.lr_md5 OR NOT EXISTS(SELECT 1 FROM lightroom_relinks r WHERE r.asset_id=OLD.asset_id) BEGIN SELECT RAISE(ABORT,'an offline Lightroom original only becomes relinked, once, with its relink record'); END;
-- object: trigger|preview_build_jobs_import_kind|preview_build_jobs
CREATE TRIGGER preview_build_jobs_import_kind BEFORE INSERT ON preview_build_jobs WHEN NEW.import_job_id IS NOT NULL AND (SELECT kind FROM jobs WHERE job_id=NEW.import_job_id) IS NOT 'import' BEGIN SELECT RAISE(ABORT,'preview_build_jobs.import_job_id needs an import job'); END;
-- object: trigger|preview_build_jobs_kind|preview_build_jobs
CREATE TRIGGER preview_build_jobs_kind BEFORE INSERT ON preview_build_jobs WHEN (SELECT kind FROM jobs WHERE job_id=NEW.job_id) IS NOT 'previewBuild' BEGIN SELECT RAISE(ABORT,'preview_build_jobs needs a previewBuild job'); END;
-- object: trigger|retained_interchange_history_step|retained_interchange
CREATE TRIGGER retained_interchange_history_step BEFORE INSERT ON retained_interchange WHEN NEW.role='historyStepSettings' AND NOT EXISTS(SELECT 1 FROM lightroom_history h WHERE h.variant_id=NEW.owner_id AND h.position=NEW.position AND h.settings_sha256=NEW.decoded_sha256) BEGIN SELECT RAISE(ABORT,'kept history settings need their Lightroom history step and its hash'); END;
-- object: trigger|retained_interchange_immutable|retained_interchange
CREATE TRIGGER retained_interchange_immutable BEFORE UPDATE ON retained_interchange BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|retained_interchange_owner|retained_interchange
CREATE TRIGGER retained_interchange_owner BEFORE INSERT ON retained_interchange WHEN (NEW.role='snapshotSettings' AND NOT EXISTS(SELECT 1 FROM snapshots s WHERE s.snapshot_id=NEW.owner_id)) OR (NEW.role<>'snapshotSettings' AND NOT EXISTS(SELECT 1 FROM variants v WHERE v.variant_id=NEW.owner_id)) BEGIN SELECT RAISE(ABORT,'retained interchange bytes need their variant or snapshot'); END;
-- object: trigger|retained_interchange_permanent|retained_interchange
CREATE TRIGGER retained_interchange_permanent BEFORE DELETE ON retained_interchange BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|revision_immutable|revisions
CREATE TRIGGER revision_immutable BEFORE UPDATE ON revisions BEGIN SELECT RAISE(ABORT,'immutable revision'); END;
-- object: trigger|revision_parent_order|revisions
CREATE TRIGGER revision_parent_order BEFORE INSERT ON revisions WHEN NEW.parent_revision IS NOT NULL BEGIN SELECT CASE WHEN NOT EXISTS( SELECT 1 FROM revisions p WHERE p.revision_id=NEW.parent_revision AND p.variant_id=NEW.variant_id AND p.sequence<NEW.sequence) THEN RAISE(ABORT,'invalid revision parent') END; END;
-- object: trigger|sidecar_reads_immutable|sidecar_reads
CREATE TRIGGER sidecar_reads_immutable BEFORE UPDATE ON sidecar_reads BEGIN SELECT RAISE(ABORT,'immutable'); END;
-- object: trigger|sidecar_reads_permanent|sidecar_reads
CREATE TRIGGER sidecar_reads_permanent BEFORE DELETE ON sidecar_reads BEGIN SELECT RAISE(ABORT,'permanent'); END;
-- object: trigger|snapshot_immutable|snapshots
CREATE TRIGGER snapshot_immutable BEFORE UPDATE OF variant_id, revision_id, command_id, sequence ON snapshots BEGIN SELECT RAISE(ABORT,'immutable snapshot'); END;
