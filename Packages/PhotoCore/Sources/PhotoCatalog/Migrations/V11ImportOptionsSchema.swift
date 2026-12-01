/// Migration v11 (S19d; S19 brief section 2.5 "vD", accepted with C19-1…20; ADR-037, ADR-048).
/// The next number after the rehearsal's v10 (S20c); the orchestrator renumbers at integration if
/// another slice takes it first (everything else reads ``version``).
///
/// - `asset_sidecars`: files that belong to an asset without being its original: the JPEG/HEIF of
///   a RAW+JPEG/HEIF pair (`rendered`) and XMP/THM files (`xmp`, `thm`; tracked and copied, never
///   read here). The location key follows `asset_locations` (SHA-256 of volume UUID ‖ 0x00 ‖ NFC
///   on-disk path) and is unique across both tables' keys by the application and V88. A sidecar is
///   never also an asset location. `kind` is free text validated by the application and the
///   verifier (no enumerated CHECK on a growing list, S19 brief 2.2). Additions to the brief:
///   `volume_uuid` and `verified_mtime_ns` (Synchronize Folder's "changed" needs the time, like
///   `asset_locations`), `command_id` (the `import.attachSidecar` command that recorded it).
/// - `import_second_copies`: one row per file of a Copy job that is also written to the second
///   copy's folder (S06's `output_roots`, C19-8); reserved (`pending`) before any byte is written,
///   `verified` with the independently re-read hash, or `failed`. Never an asset location.
/// - `import_items.pair_key` / `phase`: the RAW + companion pairing key (folder + stem, NFC +
///   case folded) and the processing phase (1 = companion candidate, after every RAW).
/// - `import_items.options_note` (addition): a per-item note of the import options (an
///   ambiguous pair imported as its own photo, a preset that could not be applied).
///
/// - `import_defaults_steps` (batch B1-H; orchestrator rule 2026-10-11, added to v11 before it
///   shipped): the durable fact "import defaults are pending for import job J", one row per
///   import job that asked for the step. Written in the transaction that completes the job
///   (`pending`, or `notNeeded` when it added no photo), settled (`finished` / `notNeeded`) when
///   the step has nothing left to do; a job that completes again is pending again. `parts` names
///   the step's parts (the lens part; S18b adds the camera part). A `jobs` row of another kind
///   was not used: `jobs.start_command_id` is NOT NULL UNIQUE and references `commands`, so it
///   would put a command into the import's completion, which writes none.
///
/// Non-photo files copied alongside reuse the `import_items` destination columns and their
/// reservation index with `state='unsupported'`, `outcome_detail='copiedAlongside'` (C19-7); a
/// companion is `state='imported'` with its RAW's `asset_id` and `outcome_detail='attachedSidecar'`.
/// Synchronize Folder is an ordinary `kind='import'` job (`intent.origin='folderSync'`).
///
/// `minimumReader: 1`, `minimumWriter: 11`: an older writer would neither pair companions nor
/// maintain sidecar rows during folder renames; an older reader simply does not show sidecars.
/// FROZEN once shipped: `Tests/Fixtures/catalog/schema-v11.sql` must keep matching.
enum V11ImportOptionsSchema {
    static let identifier = "v11"
    static let version: UInt32 = 11

    // BEGIN V11 DDL
    static let ddl = """
        CREATE TABLE asset_sidecars(
         sidecar_id BLOB PRIMARY KEY NOT NULL CHECK(length(sidecar_id)=16),
         asset_id BLOB NOT NULL REFERENCES assets(asset_id),
         kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 32),
         root_id BLOB NOT NULL REFERENCES source_roots(root_id),
         relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096),
         location_key BLOB NOT NULL UNIQUE CHECK(length(location_key)=32),
         volume_uuid TEXT,
         verified_size INTEGER NOT NULL CHECK(verified_size>=0),
         verified_mtime_ns INTEGER,
         verified_hash BLOB NOT NULL CHECK(length(verified_hash)=32),
         verified_sequence INTEGER NOT NULL CHECK(verified_sequence>0),
         availability TEXT NOT NULL CHECK(availability IN ('available','offline','missing','changed')),
         command_id BLOB NOT NULL REFERENCES commands(command_id)
        );
        CREATE INDEX asset_sidecars_asset ON asset_sidecars(asset_id);
        CREATE INDEX asset_sidecars_folder ON asset_sidecars(root_id,relative_path);
        CREATE TABLE import_second_copies(
         job_id BLOB NOT NULL,
         ordinal INTEGER NOT NULL,
         output_root_id BLOB NOT NULL REFERENCES output_roots(root_id),
         relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096),
         path_key TEXT NOT NULL,
         state TEXT NOT NULL CHECK(state IN ('pending','verified','failed','cancelled')),
         verified_hash BLOB CHECK(verified_hash IS NULL OR length(verified_hash)=32),
         error_code TEXT,
         PRIMARY KEY(job_id,ordinal),
         FOREIGN KEY(job_id,ordinal) REFERENCES import_items(job_id,ordinal),
         CHECK((state='verified') = (verified_hash IS NOT NULL)),
         CHECK(state<>'failed' OR error_code IS NOT NULL)
        ) WITHOUT ROWID;
        CREATE UNIQUE INDEX import_second_copies_reservation ON import_second_copies(output_root_id,path_key);
        ALTER TABLE import_items ADD COLUMN pair_key TEXT;
        ALTER TABLE import_items ADD COLUMN phase INTEGER NOT NULL DEFAULT 0 CHECK(phase IN (0,1));
        ALTER TABLE import_items ADD COLUMN options_note TEXT CHECK(options_note IS NULL OR length(options_note) BETWEEN 1 AND 256);
        CREATE INDEX import_items_pair ON import_items(job_id,pair_key) WHERE pair_key IS NOT NULL;
        CREATE INDEX import_items_phase ON import_items(job_id,state,phase,ordinal);
        CREATE TABLE import_defaults_steps(
         job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs(job_id),
         parts TEXT NOT NULL CHECK(parts IN ('lens','camera','lens,camera')),
         state TEXT NOT NULL CHECK(state IN ('pending','finished','notNeeded'))
        ) WITHOUT ROWID;
        """
    // END V11 DDL
}
