/// Migration v6 (S06): export jobs, output roots and output items (S06 brief section 2.3,
/// accepted by the orchestrator with C6-1…C6-18; ADR-045), plus the binding amendments:
///
/// - **`jobs` is rebuilt** (C6-1): SQLite cannot alter a CHECK, and v2 allowed only
///   `kind IN ('import')` and no `queued` state. The rebuild follows SQLite's documented
///   12-step procedure inside one transaction with foreign keys off (GRDB `.deferred`:
///   `PRAGMA foreign_keys=OFF` before the transaction, `foreign_key_check` before commit).
///   `import_items` keeps its textual `REFERENCES jobs(job_id)`, which names the new table after
///   the rename. Import rows are copied column by column, unchanged.
/// - **S19 amendment and orchestrator note (2026-10-02):** `kind` is extensible without a rebuild.
///   The DDL bounds only the text (`typeof(kind)='text'`, 1…64 characters), as `batches.kind` does
///   since v4; PhotoCatalog validates each kind it writes (`JobKindName`). S07, S19 and the Beta 2/3
///   job kinds need no second rebuild. Only import jobs can never be `queued`.
/// - **S21 amendment:** `output_bit_depth` admits 10; `output_subpath` (a relative folder under
///   the root, NULL in S06) is part of the reservation key; `output_roots.kind` /
///   `source_root_id` link a root to a source root for "same folder as original".
/// - **Deviation from the brief's DDL (recorded):** the accept point records every verified fact
///   (hash, bytes, size, depth, provenance) on the `promoting` row, so crash reconciliation needs
///   only a stat and a hash (C6-10). The facts CHECKs therefore say "present ⇔ promoting or
///   succeeded" rather than "present ⇔ succeeded".
///
/// Left to the application and the verifier (V61/V71): `item_id` contiguous from 0; the count
/// identity; export creates no revisions, history events or artifacts; `jobs.generation` only
/// increases; at most one `promoting` item per job.
///
/// `minimumReader: 1`, `minimumWriter: 6`: a v5 writer's import reconciliation would act on
/// export jobs (C6-2), so it must not write a v6 catalog. FROZEN once shipped:
/// `Tests/Fixtures/catalog/schema-v6.sql` must keep matching.
enum V6ExportSchema {
    static let identifier = "v6"

    // BEGIN V6 DDL
    static let ddl = """
        CREATE TABLE jobs_v6(
         job_id BLOB PRIMARY KEY NOT NULL CHECK(length(job_id)=16),
         kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 64),
         state TEXT NOT NULL CHECK(state IN ('discovering','queued','running','interrupted','cancelled','completed','failed')),
         generation INTEGER NOT NULL CHECK(generation>=0),
         intent BLOB NOT NULL CHECK(length(intent) BETWEEN 2 AND 65536),
         intent_hash BLOB NOT NULL CHECK(length(intent_hash)=32),
         priority INTEGER NOT NULL,
         enqueue_sequence INTEGER NOT NULL UNIQUE CHECK(enqueue_sequence>0),
         start_command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         error_code TEXT,
         retry_count INTEGER NOT NULL CHECK(retry_count>=0),
         discovery_complete INTEGER NOT NULL CHECK(discovery_complete IN (0,1)),
         CHECK(kind='import' OR (state<>'discovering' AND discovery_complete=1)),
         CHECK(kind<>'import' OR state<>'queued')
        );
        INSERT INTO jobs_v6(job_id,kind,state,generation,intent,intent_hash,priority,enqueue_sequence,start_command_id,error_code,
                            retry_count,discovery_complete)
         SELECT job_id,kind,state,generation,intent,intent_hash,priority,enqueue_sequence,start_command_id,error_code,
                retry_count,discovery_complete FROM jobs;
        DROP TABLE jobs;
        ALTER TABLE jobs_v6 RENAME TO jobs;
        CREATE INDEX jobs_admission ON jobs(state,priority,enqueue_sequence);
        CREATE INDEX jobs_kind ON jobs(kind,state,enqueue_sequence);
        CREATE TABLE output_roots(
         root_id BLOB PRIMARY KEY NOT NULL CHECK(length(root_id)=16),
         kind TEXT NOT NULL CHECK(kind IN ('chosenFolder','sourceFolder')),
         source_root_id BLOB REFERENCES source_roots(root_id),
         bookmark BLOB NOT NULL CHECK(length(bookmark) BETWEEN 1 AND 65536),
         volume_uuid TEXT,
         display_name TEXT NOT NULL CHECK(length(display_name) BETWEEN 1 AND 255),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0),
         CHECK((kind='sourceFolder') = (source_root_id IS NOT NULL))
        );
        CREATE TABLE job_items(
         job_id BLOB NOT NULL REFERENCES jobs(job_id),
         item_id INTEGER NOT NULL CHECK(item_id>=0),
         role TEXT NOT NULL CHECK(role IN ('exportOutput')),
         item_token BLOB NOT NULL UNIQUE CHECK(length(item_token)=16),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         revision_id BLOB NOT NULL,
         recipe_hash BLOB NOT NULL CHECK(length(recipe_hash)=32),
         source_hash BLOB NOT NULL CHECK(length(source_hash)=32),
         dependency_hash BLOB NOT NULL CHECK(length(dependency_hash)=32),
         config_index INTEGER NOT NULL CHECK(config_index>=0),
         settings_hash BLOB NOT NULL CHECK(length(settings_hash)=32),
         output_root_id BLOB NOT NULL REFERENCES output_roots(root_id),
         output_subpath TEXT CHECK(output_subpath IS NULL OR length(output_subpath) BETWEEN 1 AND 4096),
         output_name TEXT NOT NULL CHECK(length(output_name) BETWEEN 1 AND 255),
         output_key BLOB NOT NULL CHECK(length(output_key)=32),
         name_suffix INTEGER CHECK(name_suffix IS NULL OR name_suffix>=2),
         state TEXT NOT NULL CHECK(state IN ('pending','promoting','succeeded','failed','cancelled','skipped')),
         attempt INTEGER NOT NULL CHECK(attempt>=0),
         output_hash BLOB CHECK(output_hash IS NULL OR length(output_hash)=32),
         output_bytes INTEGER CHECK(output_bytes IS NULL OR output_bytes>0),
         output_width INTEGER CHECK(output_width IS NULL OR output_width>0),
         output_height INTEGER CHECK(output_height IS NULL OR output_height>0),
         output_bit_depth INTEGER CHECK(output_bit_depth IS NULL OR output_bit_depth IN (8,10,16)),
         provenance BLOB CHECK(provenance IS NULL OR length(provenance) BETWEEN 2 AND 65536),
         outcome_code TEXT,
         outcome_detail TEXT,
         PRIMARY KEY(job_id,item_id),
         UNIQUE(job_id,variant_id,config_index),
         FOREIGN KEY(revision_id,variant_id) REFERENCES revisions(revision_id,variant_id),
         CHECK((state IN ('promoting','succeeded')) = (output_hash IS NOT NULL)),
         CHECK((state IN ('promoting','succeeded')) = (output_bytes IS NOT NULL AND output_width IS NOT NULL
               AND output_height IS NOT NULL AND output_bit_depth IS NOT NULL AND provenance IS NOT NULL)),
         CHECK(output_bytes IS NOT NULL OR (output_width IS NULL AND output_height IS NULL AND output_bit_depth IS NULL
               AND provenance IS NULL)),
         CHECK(state<>'failed' OR outcome_code IS NOT NULL)
        ) WITHOUT ROWID;
        CREATE UNIQUE INDEX job_items_name_reservation ON job_items(output_root_id,output_key)
         WHERE state IN ('pending','promoting','failed');
        CREATE INDEX job_items_pending ON job_items(job_id,state,item_id);
        CREATE INDEX job_items_variant ON job_items(variant_id);
        CREATE INDEX job_items_promoting ON job_items(state) WHERE state='promoting';
        """
    // END V6 DDL
}
