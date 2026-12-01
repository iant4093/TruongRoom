/// Migration v13 (S23b): Lightroom catalog import (S23 brief section 6, C-4…C-10 remainder;
/// ADR-050, ADR-054.2, ADR-057). Dispatched as v12 and renumbered v13 in batch B1-I (migrations
/// are contiguous in merge order: S19d v11, S22b v12, S23b v13, S23c v14).
///
/// - `lightroom_imports`: one row per import (one `jobs` row of kind `lightroomImport`): the
///   catalog identity, format, the source catalog's SHA-256 (and its write-ahead log's), the
///   frozen options (sorted-key JSON, no path), the phase (masters → copies → stacks →
///   finished) and the resume keys of the current phase, the staged copy's folder name inside
///   `staging/`, and a read-only bookmark of the Lightroom catalog's folder (to stage again on a
///   resume after a restart). Notes decided at Start (cycles broken, names changed) are JSON.
/// - `lightroom_import_map`: idempotency, one row per imported `Adobe_images` row, keyed by
///   `(catalog identity, id_global)` (C23-16); its outcome and the per-photo report JSON
///   (field names and fixed phrases only). `placement` says whether the photo made a new asset,
///   became a variant of an existing one (ADR-050.3), or is a Lightroom virtual copy.
/// - `lightroom_import_skips`: rows of the source that were not imported, with the reason
///   (already imported, duplicate `id_global`, skipped root, not a photo, a path longer than is stored
///   (`pathTooLong`, batch B1-I follow-up round 2: a path is never stored cut), …).
/// - `lightroom_roots`: every Lightroom root, with the other machine's absolute path (C23-7: it is
///   stored here only, never in logs, evidence or the CSV) and the `source_roots` row it was
///   mapped to (NULL while offline).
/// - `offline_originals` (C-4, C23-5): an asset whose original has never been seen. Such an
///   asset has `byte_length = 0` and `source_hash IS NULL`; triggers keep both rules (an
///   offline asset needs this row; a row needs an offline asset). Relink (S23c) moves it to
///   `relinked`.
/// - `lightroom_history` (ADR-050.5): step names and dates, read-only (an update trigger
///   refuses), never undo targets. The optional full step bytes are S23c's.
/// - `retained_interchange` (ADR-075 item 1; batch B1-I): **the one retained-interchange store.**
///   The exact text another application wrote about a photo, kept so a later build can read again
///   what this one defers (local adjustments in Beta 2, AI masks and adaptive presets in Beta 3),
///   without the source file or catalog (C23-11; lab OQ-12). One row is one text:
///   - `source` `xmpSidecar`, `role` `sidecar`: a photo's own XMP sidecar as read at import
///     (S22b; the rows of v12's `retained_sidecars`, which this migration moves here and drops);
///   - `source` `lightroomCatalog`, `role` `developSettings` / `metadataPacket`: a Lightroom
///     photo's current develop settings (a Lua table) and its metadata packet (XMP);
///     `snapshotSettings`: a Lightroom snapshot's settings; `historyStepSettings`: one history
///     step's settings at `position`, only with *Keep full Lightroom history* (S23c, migration v14).
///   `owner_id` is the variant, or the snapshot for `snapshotSettings` (insert triggers require the
///   owner to exist). `compressed` is one zlib stream (RFC 1950) of at most 16 MiB that inflates to
///   exactly `decoded_length` bytes (1 … 8 MiB) whose SHA-256 is `decoded_sha256`; Lightroom's own
///   4-byte length prefix is not stored (it equals `decoded_length`, checked before the insert).
///   Append-only (update and delete triggers). The text is data: it is parsed by the bounded
///   readers (XMP, Lua table), never executed, never written back to any Lightroom or sidecar file.
///   Not `revision_artifacts`: a recipe's `acceptedArtifacts` must equal its artifact rows, and an
///   accepted artifact blocks export, so retained interchange bytes are not recipe artifacts.
/// - `collection_origins` (ADR-050.1, C23-18): the collections an import created, with their
///   origin label, Lightroom `creationId` and `id_local`, and for smart collections the rule's
///   status and the Lightroom rule text (an unsupported rule is stored as a rule that matches
///   nothing, never a broader one).
/// - `lightroom_keyword_map`: the keyword each Lightroom keyword became (created, or an existing
///   live one with the same parent and name).
///
/// `minimumReader: 1`, `minimumWriter: 13`: an older writer could create offline-looking assets
/// without their rows, and would write a sidecar's retained bytes to a table that no longer exists. FROZEN once shipped: `Tests/Fixtures/catalog/schema-v13.sql`.
enum V13LightroomImportSchema {
    static let identifier = "v13"
    static let version: UInt32 = 13

    // BEGIN V13 DDL
    static let ddl = """
        CREATE TABLE lightroom_imports(
         import_id BLOB PRIMARY KEY NOT NULL CHECK(length(import_id)=16),
         job_id BLOB NOT NULL UNIQUE REFERENCES jobs(job_id),
         start_command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         lr_catalog_identity TEXT NOT NULL CHECK(length(lr_catalog_identity) BETWEEN 1 AND 160),
         db_version TEXT NOT NULL CHECK(length(db_version) BETWEEN 1 AND 16),
         crs_version TEXT CHECK(crs_version IS NULL OR length(crs_version) BETWEEN 1 AND 32),
         catalog_file_name TEXT NOT NULL CHECK(length(catalog_file_name) BETWEEN 1 AND 255),
         source_sha256 BLOB NOT NULL CHECK(length(source_sha256)=32),
         open_mode TEXT NOT NULL CHECK(open_mode IN ('immutable','withWriteAheadLog')),
         options BLOB NOT NULL CHECK(length(options) BETWEEN 2 AND 65536),
         phase TEXT NOT NULL CHECK(phase IN ('masters','copies','stacks','finished')),
         last_committed_id_local INTEGER,
         last_committed_stack_id INTEGER,
         staged_folder TEXT CHECK(staged_folder IS NULL OR length(staged_folder) BETWEEN 1 AND 64),
         source_bookmark BLOB CHECK(source_bookmark IS NULL OR length(source_bookmark) BETWEEN 1 AND 65536),
         discarded INTEGER NOT NULL DEFAULT 0 CHECK(discarded IN (0,1)),
         notes BLOB NOT NULL CHECK(length(notes) BETWEEN 2 AND 65536),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0)
        );
        CREATE TABLE lightroom_import_map(
         lr_catalog_identity TEXT NOT NULL,
         lr_image_global_id TEXT NOT NULL CHECK(length(lr_image_global_id) BETWEEN 1 AND 64),
         import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id),
         variant_id BLOB NOT NULL UNIQUE REFERENCES variants(variant_id),
         command_id BLOB NOT NULL UNIQUE REFERENCES commands(command_id),
         lr_id_local INTEGER NOT NULL,
         placement TEXT NOT NULL CHECK(placement IN ('newAsset','existingAsset','virtualCopy')),
         outcome TEXT NOT NULL CHECK(outcome IN ('fully','fullyWithSubstitutions','partial','editsBlocked','organizationOnly')),
         masks_pending INTEGER NOT NULL CHECK(masks_pending>=0),
         detail BLOB NOT NULL CHECK(length(detail) BETWEEN 2 AND 65536),
         PRIMARY KEY(lr_catalog_identity, lr_image_global_id)
        ) WITHOUT ROWID;
        CREATE INDEX lightroom_import_map_import ON lightroom_import_map(import_id, lr_id_local);
        CREATE TABLE lightroom_import_skips(
         import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id),
         lr_id_local INTEGER NOT NULL,
         lr_image_global_id TEXT CHECK(lr_image_global_id IS NULL OR length(lr_image_global_id) BETWEEN 1 AND 64),
         reason TEXT NOT NULL CHECK(reason IN ('alreadyImported','duplicateGlobalID','missingGlobalID','rootSkipped','noFileRecord','notAPhoto',
          'dimensionsUnknown','masterNotImported','unreadableRow','pathTooLong')),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         PRIMARY KEY(import_id, lr_id_local)
        ) WITHOUT ROWID;
        CREATE TABLE lightroom_roots(
         lr_root_id BLOB PRIMARY KEY NOT NULL CHECK(length(lr_root_id)=16),
         import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id),
         lr_id_local INTEGER NOT NULL,
         lr_absolute_path TEXT NOT NULL CHECK(length(lr_absolute_path)<=4096),
         lr_name TEXT NOT NULL CHECK(length(lr_name)<=1024),
         relative_from_catalog TEXT CHECK(relative_from_catalog IS NULL OR length(relative_from_catalog) BETWEEN 1 AND 4096),
         decision TEXT NOT NULL CHECK(decision IN ('useFolder','importOffline','skip')),
         mapped_root_id BLOB REFERENCES source_roots(root_id),
         UNIQUE(import_id, lr_id_local),
         CHECK((decision='useFolder') = (mapped_root_id IS NOT NULL))
        );
        CREATE TABLE offline_originals(
         asset_id BLOB PRIMARY KEY NOT NULL REFERENCES assets(asset_id),
         lr_root_id BLOB NOT NULL REFERENCES lightroom_roots(lr_root_id),
         relative_path TEXT NOT NULL CHECK(length(relative_path) BETWEEN 1 AND 4096),
         file_name TEXT NOT NULL CHECK(length(file_name) BETWEEN 1 AND 1024),
         lr_md5 TEXT CHECK(lr_md5 IS NULL OR length(lr_md5) BETWEEN 1 AND 64),
         state TEXT NOT NULL CHECK(state IN ('offline','relinked','missing')),
         relinked_sequence INTEGER CHECK(relinked_sequence IS NULL OR relinked_sequence>0),
         CHECK((state='relinked') = (relinked_sequence IS NOT NULL))
        ) WITHOUT ROWID;
        CREATE TRIGGER offline_originals_need_offline_asset BEFORE INSERT ON offline_originals
         WHEN NEW.state='offline' AND NOT EXISTS(SELECT 1 FROM assets a WHERE a.asset_id=NEW.asset_id AND a.byte_length=0 AND a.source_hash IS NULL)
         BEGIN SELECT RAISE(ABORT,'an offline original needs an asset with byte_length 0 and no source hash'); END;
        CREATE TRIGGER assets_offline_fill_once BEFORE UPDATE OF byte_length, source_hash ON assets
         WHEN OLD.source_hash IS NOT NULL OR NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id=OLD.asset_id AND o.state='offline')
         BEGIN SELECT RAISE(ABORT,'an asset size and hash are filled in only once, for an offline Lightroom original'); END;
        CREATE TABLE lightroom_history(
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         position INTEGER NOT NULL CHECK(position>=0),
         name TEXT NOT NULL CHECK(length(name) BETWEEN 1 AND 1024),
         step_date TEXT CHECK(step_date IS NULL OR length(step_date) BETWEEN 1 AND 64),
         settings_sha256 BLOB CHECK(settings_sha256 IS NULL OR length(settings_sha256)=32),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         PRIMARY KEY(variant_id, position)
        ) WITHOUT ROWID;
        CREATE TRIGGER lightroom_history_immutable BEFORE UPDATE ON lightroom_history BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER lightroom_history_permanent BEFORE DELETE ON lightroom_history BEGIN SELECT RAISE(ABORT,'permanent'); END;
        CREATE TABLE retained_interchange(
         owner_id BLOB NOT NULL CHECK(length(owner_id)=16),
         role TEXT NOT NULL CHECK(role IN ('sidecar','developSettings','metadataPacket','snapshotSettings','historyStepSettings')),
         position INTEGER NOT NULL DEFAULT 0 CHECK(position>=0),
         source TEXT NOT NULL CHECK(source IN ('xmpSidecar','lightroomCatalog')),
         compressed BLOB NOT NULL CHECK(length(compressed) BETWEEN 8 AND 16777216),
         decoded_sha256 BLOB NOT NULL CHECK(length(decoded_sha256)=32),
         decoded_length INTEGER NOT NULL CHECK(decoded_length BETWEEN 1 AND 8388608),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         PRIMARY KEY(owner_id, role, position),
         CHECK((source='xmpSidecar') = (role='sidecar')),
         CHECK(role='historyStepSettings' OR position=0)
        ) WITHOUT ROWID;
        CREATE TRIGGER retained_interchange_owner BEFORE INSERT ON retained_interchange
         WHEN (NEW.role='snapshotSettings' AND NOT EXISTS(SELECT 1 FROM snapshots s WHERE s.snapshot_id=NEW.owner_id))
           OR (NEW.role<>'snapshotSettings' AND NOT EXISTS(SELECT 1 FROM variants v WHERE v.variant_id=NEW.owner_id))
         BEGIN SELECT RAISE(ABORT,'retained interchange bytes need their variant or snapshot'); END;
        CREATE TRIGGER retained_interchange_immutable BEFORE UPDATE ON retained_interchange BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER retained_interchange_permanent BEFORE DELETE ON retained_interchange BEGIN SELECT RAISE(ABORT,'permanent'); END;
        INSERT INTO retained_interchange(owner_id, role, position, source, compressed, decoded_sha256, decoded_length, command_id)
         SELECT variant_id, 'sidecar', 0, 'xmpSidecar', compressed, sidecar_sha256, decoded_length, command_id FROM retained_sidecars;
        DROP TABLE retained_sidecars;
        CREATE TABLE collection_origins(
         collection_id BLOB PRIMARY KEY NOT NULL REFERENCES collections(collection_id),
         import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id),
         lr_id_local INTEGER NOT NULL,
         source TEXT NOT NULL CHECK(length(source) BETWEEN 1 AND 64),
         lr_creation_id TEXT NOT NULL CHECK(length(lr_creation_id) BETWEEN 1 AND 128),
         rule_status TEXT CHECK(rule_status IS NULL OR rule_status IN ('converted','unsupported','unreadable')),
         lr_rule BLOB CHECK(lr_rule IS NULL OR length(lr_rule) BETWEEN 1 AND 65536),
         UNIQUE(import_id, lr_id_local)
        ) WITHOUT ROWID;
        CREATE TABLE lightroom_keyword_map(
         import_id BLOB NOT NULL REFERENCES lightroom_imports(import_id),
         lr_id_local INTEGER NOT NULL,
         keyword_id BLOB NOT NULL REFERENCES keywords(keyword_id),
         created INTEGER NOT NULL CHECK(created IN (0,1)),
         PRIMARY KEY(import_id, lr_id_local)
        ) WITHOUT ROWID;
        """
    // END V13 DDL
}
