/// Migration v5 (S05b): backup settings, backup runs with their live artifact pins, and the
/// migration/restore lineage (S05b brief section 6, accepted by the orchestrator with C-1…C-19;
/// ADR-043; document 30 R1 extension row `backup_manifests/backup_artifacts`):
/// - `backup_settings`: one row per catalog (destination bookmark and folder name, trigger mode,
///   overdue threshold, retention 7/4/3 by default; C-4);
/// - `backup_manifests`: one row per run; at most one `running` row per catalog
///   (`backup_one_running`); final states never change (`backup_state_final`); identity never
///   changes (`backup_identity_immutable`); `complete` ⇔ hashes and finish time present;
///   `failed` ⇔ an error code;
/// - `backup_artifacts`: live pins, only while their run is `running` (C-1): the GC mark keeps
///   every pinned hash;
/// - `catalog_events`: `migrated`/`restored` lineage, informational (no FK to the set, which may
///   live only at the destination).
///
/// Left to the application and the verifier (V52), not SQL: final rows have no pins; only the
/// running backup is resumed; settings change through `CommandLedger` (`backup.configure`) with
/// no history event and no generation change.
///
/// `minimumReader: 1`, `minimumWriter: 5`: a v4 writer ignores pins and would race the GC; a v4
/// reader stays safe. FROZEN once shipped: `Tests/Fixtures/catalog/schema-v5.sql` must keep matching.
enum V5BackupSchema {
    static let identifier = "v5"

    // BEGIN V5 DDL
    static let ddl = """
        CREATE TABLE backup_settings(
         singleton INTEGER PRIMARY KEY CHECK(singleton=1),
         destination_bookmark BLOB CHECK(destination_bookmark IS NULL OR length(destination_bookmark) BETWEEN 1 AND 65536),
         destination_display TEXT CHECK(destination_display IS NULL OR length(destination_display) BETWEEN 1 AND 255),
         trigger_mode TEXT NOT NULL DEFAULT 'overdueIdle' CHECK(trigger_mode IN ('overdueIdle','manual')),
         overdue_after_hours INTEGER NOT NULL DEFAULT 24 CHECK(overdue_after_hours BETWEEN 1 AND 8760),
         keep_daily INTEGER NOT NULL DEFAULT 7 CHECK(keep_daily BETWEEN 0 AND 366),
         keep_weekly INTEGER NOT NULL DEFAULT 4 CHECK(keep_weekly BETWEEN 0 AND 520),
         keep_monthly INTEGER NOT NULL DEFAULT 3 CHECK(keep_monthly BETWEEN 0 AND 1200),
         CHECK(keep_daily+keep_weekly+keep_monthly >= 1)
        );
        INSERT INTO backup_settings(singleton) VALUES(1);
        CREATE TABLE backup_manifests(
         backup_id BLOB PRIMARY KEY NOT NULL CHECK(length(backup_id)=16),
         source_catalog_id BLOB NOT NULL CHECK(length(source_catalog_id)=16),
         source_sequence INTEGER NOT NULL CHECK(source_sequence>=0),
         source_schema_version INTEGER NOT NULL CHECK(source_schema_version>=1),
         reason TEXT NOT NULL CHECK(reason IN ('scheduled','manual','preMigration')),
         state TEXT NOT NULL CHECK(state IN ('running','complete','failed','cancelled','abandoned')),
         set_name TEXT NOT NULL CHECK(length(set_name) BETWEEN 1 AND 128),
         destination_display TEXT NOT NULL CHECK(length(destination_display) BETWEEN 1 AND 255),
         database_bytes INTEGER CHECK(database_bytes IS NULL OR database_bytes>0),
         database_sha256 BLOB CHECK(database_sha256 IS NULL OR length(database_sha256)=32),
         manifest_sha256 BLOB CHECK(manifest_sha256 IS NULL OR length(manifest_sha256)=32),
         artifact_count INTEGER CHECK(artifact_count IS NULL OR artifact_count>=0),
         artifact_bytes INTEGER CHECK(artifact_bytes IS NULL OR artifact_bytes>=0),
         error_code TEXT,
         started_at_ms INTEGER NOT NULL, finished_at_ms INTEGER,
         CHECK((state='complete') = (database_sha256 IS NOT NULL AND manifest_sha256 IS NOT NULL AND finished_at_ms IS NOT NULL)),
         CHECK((state='failed') = (error_code IS NOT NULL))
        );
        CREATE UNIQUE INDEX backup_one_running ON backup_manifests(source_catalog_id) WHERE state='running';
        CREATE INDEX backup_manifests_chain ON backup_manifests(source_catalog_id, state, started_at_ms);
        CREATE TABLE backup_artifacts(
         backup_id BLOB NOT NULL REFERENCES backup_manifests(backup_id),
         artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash),
         PRIMARY KEY(backup_id, artifact_hash)
        ) WITHOUT ROWID;
        CREATE INDEX backup_artifacts_reverse ON backup_artifacts(artifact_hash, backup_id);
        CREATE TRIGGER backup_pin_requires_running BEFORE INSERT ON backup_artifacts
        WHEN (SELECT state FROM backup_manifests WHERE backup_id=NEW.backup_id) IS NOT 'running'
        BEGIN SELECT RAISE(ABORT,'pins only for a running backup'); END;
        CREATE TRIGGER backup_state_final BEFORE UPDATE OF state ON backup_manifests
        WHEN OLD.state<>'running' BEGIN SELECT RAISE(ABORT,'backup state is final'); END;
        CREATE TRIGGER backup_identity_immutable
        BEFORE UPDATE OF backup_id, source_catalog_id, source_sequence, source_schema_version, reason, set_name, started_at_ms ON backup_manifests
        BEGIN SELECT RAISE(ABORT,'immutable backup identity'); END;
        CREATE TABLE catalog_events(
         event_id BLOB PRIMARY KEY NOT NULL CHECK(length(event_id)=16),
         kind TEXT NOT NULL CHECK(kind IN ('migrated','restored')),
         from_schema INTEGER, to_schema INTEGER,
         source_catalog_id BLOB CHECK(source_catalog_id IS NULL OR length(source_catalog_id)=16),
         backup_id BLOB CHECK(backup_id IS NULL OR length(backup_id)=16),
         source_sequence INTEGER, recorded_at_ms INTEGER NOT NULL
        );
        """
    // END V5 DDL
}
