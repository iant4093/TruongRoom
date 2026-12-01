/// Migration v2 (S03): import jobs and asset locations. The S03 brief section 3.1 DDL, as
/// accepted by the orchestrator (C-1/C-2/C-3), with two additive columns found necessary
/// while implementing it (proposed for document 30):
/// - `jobs.discovery_complete`: whether discovery finished, so Resume after a crash knows
///   whether to re-run (idempotent) discovery before processing.
/// - `import_items.source_location_key` (+ index): the location key of the original the
///   user chose. For Copy imports the asset's location is the copy, so recognising "the
///   same original seen again" (`alreadyImported`) needs the source's key (brief RU-2:
///   re-running a cancelled Copy import yields `alreadyImported`, never `duplicate`).
///
/// - `variants_asset(asset_id, variant_id)` index: the grid's ordered ID query joins variants
///   by asset in variant order; v1 has no index on `variants(asset_id)`.
///
/// `minimumReader: 1` (a v1 reader can still read the v1 tables), `minimumWriter: 2`.
/// FROZEN once shipped: the golden file `Tests/Fixtures/catalog/schema-v2.sql` must keep
/// matching. Later changes are new migrations.
enum V2ImportSchema {
    static let identifier = "v2"

    // BEGIN V2 DDL
    static let ddl = """
        CREATE TABLE source_roots(
         root_id BLOB PRIMARY KEY NOT NULL CHECK(length(root_id)=16),
         role TEXT NOT NULL CHECK(role IN ('addSource','copySource','copyDestination')),
         bookmark BLOB NOT NULL CHECK(length(bookmark) BETWEEN 1 AND 65536),
         read_only INTEGER NOT NULL CHECK(read_only IN (0,1)),
         volume_uuid TEXT,
         display_path TEXT NOT NULL CHECK(length(display_path) BETWEEN 1 AND 4096),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0)
        );
        CREATE TABLE asset_locations(
         location_id BLOB PRIMARY KEY NOT NULL CHECK(length(location_id)=16),
         asset_id BLOB NOT NULL REFERENCES assets(asset_id),
         root_id BLOB NOT NULL REFERENCES source_roots(root_id),
         relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096),
         location_key BLOB NOT NULL UNIQUE CHECK(length(location_key)=32),
         volume_uuid TEXT,
         verified_size INTEGER NOT NULL CHECK(verified_size>=0),
         verified_mtime_ns INTEGER,
         verified_hash BLOB NOT NULL CHECK(length(verified_hash)=32),
         verified_sequence INTEGER NOT NULL CHECK(verified_sequence>0),
         availability TEXT NOT NULL CHECK(availability IN ('available','offline','missing','changed')),
         is_primary INTEGER NOT NULL CHECK(is_primary IN (0,1))
        );
        CREATE UNIQUE INDEX asset_locations_primary ON asset_locations(asset_id) WHERE is_primary=1;
        CREATE INDEX asset_locations_asset ON asset_locations(asset_id);
        CREATE INDEX assets_source_hash ON assets(source_hash);
        CREATE INDEX assets_fingerprint ON assets(byte_length,capture_time);
        CREATE INDEX variants_asset ON variants(asset_id,variant_id);
        CREATE TABLE jobs(
         job_id BLOB PRIMARY KEY NOT NULL CHECK(length(job_id)=16),
         kind TEXT NOT NULL CHECK(kind IN ('import')),
         state TEXT NOT NULL CHECK(state IN ('discovering','running','interrupted','cancelled','completed','failed')),
         generation INTEGER NOT NULL CHECK(generation>=0),
         intent BLOB NOT NULL CHECK(length(intent) BETWEEN 2 AND 65536),
         intent_hash BLOB NOT NULL CHECK(length(intent_hash)=32),
         priority INTEGER NOT NULL,
         enqueue_sequence INTEGER NOT NULL UNIQUE CHECK(enqueue_sequence>0),
         start_command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         error_code TEXT,
         retry_count INTEGER NOT NULL CHECK(retry_count>=0),
         discovery_complete INTEGER NOT NULL CHECK(discovery_complete IN (0,1))
        );
        CREATE INDEX jobs_admission ON jobs(state,priority,enqueue_sequence);
        CREATE TABLE import_items(
         job_id BLOB NOT NULL REFERENCES jobs(job_id),
         ordinal INTEGER NOT NULL CHECK(ordinal>=0),
         relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096),
         discovered_size INTEGER NOT NULL CHECK(discovered_size>=0),
         discovered_mtime_ns INTEGER,
         file_class TEXT NOT NULL CHECK(file_class IN ('raw','rendered','sidecar','other','symlink')),
         state TEXT NOT NULL CHECK(state IN ('pending','imported','alreadyImported','duplicate',
           'unsupported','unavailable','transferError','failed','cancelled')),
         attempt INTEGER NOT NULL CHECK(attempt>=0),
         command_id BLOB NOT NULL UNIQUE CHECK(length(command_id)=16),
         source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32),
         source_location_key BLOB CHECK(source_location_key IS NULL OR length(source_location_key)=32),
         asset_id BLOB REFERENCES assets(asset_id),
         matched_asset_id BLOB REFERENCES assets(asset_id),
         destination_root_id BLOB REFERENCES source_roots(root_id),
         destination_relpath TEXT,
         destination_key TEXT,
         outcome_code TEXT, outcome_detail TEXT,
         PRIMARY KEY(job_id,ordinal), UNIQUE(job_id,relative_path),
         CHECK((state='imported') = (asset_id IS NOT NULL)),
         CHECK((destination_relpath IS NULL) = (destination_key IS NULL))
        );
        CREATE UNIQUE INDEX import_items_reservation
         ON import_items(destination_root_id,destination_key) WHERE destination_key IS NOT NULL;
        CREATE INDEX import_items_pending ON import_items(job_id,state,ordinal);
        CREATE INDEX import_items_source_location ON import_items(source_location_key) WHERE source_location_key IS NOT NULL;
        """
    // END V2 DDL
}
