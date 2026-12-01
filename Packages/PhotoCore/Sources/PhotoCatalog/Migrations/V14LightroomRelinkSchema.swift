/// Migration v14 (S23c): relink of offline Lightroom originals, duplicates as new variants, the
/// optional full Lightroom history, and the Lightroom previews / Smart Previews kept for offline
/// originals (S23 brief sections 10 and 11; ADR-050.3, ADR-050.5, ADR-054.2; C23-12, C23-13).
/// It follows S23b's v13 (S22b is v12): migrations are contiguous in merge order (batch B1-I).
///
/// - *Keep full Lightroom history*: a readable step's settings text is a row of v13's
///   `retained_interchange` (`role` `historyStepSettings`, `position` = the step's; batch B1-I: the
///   one retained-interchange store, ADR-075 item 1; coded as a table `lightroom_history_settings`).
///   This migration adds the trigger that ties such a row to its `lightroom_history` step and to
///   that step's `settings_sha256`. Read-only: never an undo target (C23-3).
/// - `lightroom_previews`: an offline variant's Lightroom preview (one pyramid level, a plain JPEG,
///   already edited by Lightroom) as an artifact `lr-preview-jpeg` v1: the grid thumbnail marked
///   "Lightroom preview" (ADR-054.2, U23-4), never an editing source.
/// - `lightroom_smart_previews`: an offline asset's Smart Preview (a lossy DNG) as an artifact
///   `lr-smart-preview-dng` v1: authoritative while the original is offline (it cannot be rebuilt,
///   U23-3), the labelled proxy Develop edits (docs/20 PROXY-1). Kept only for offline originals.
/// - `lightroom_relinks`: one row per offline original that was relinked: `relinked` (the asset
///   got its size, hash and a primary location) or `merged` (the file was byte-identical to a
///   catalogued asset: its variants were re-created there and its own were tombstoned; it keeps
///   no size, hash or location). Written once.
/// - `lightroom_merged_variants`: each tombstoned offline variant and the variant re-created for
///   it on the existing asset (C23-13: re-encoded recipes, nothing overwritten).
///
/// Triggers: media rows only for offline originals; a relink row only for a still-offline
/// original; `offline_originals` moves only from `offline` to `relinked`, only with its relink row
/// and with its other columns unchanged; every new row is immutable and permanent.
///
/// `minimumReader: 1`, `minimumWriter: 14`. FROZEN once shipped: `Tests/Fixtures/catalog/schema-v14.sql`.
enum V14LightroomRelinkSchema {
    static let identifier = "v14"
    static let version: UInt32 = 14

    // BEGIN V14 DDL
    static let ddl = """
        CREATE TRIGGER retained_interchange_history_step BEFORE INSERT ON retained_interchange
         WHEN NEW.role='historyStepSettings' AND NOT EXISTS(SELECT 1 FROM lightroom_history h
           WHERE h.variant_id=NEW.owner_id AND h.position=NEW.position AND h.settings_sha256=NEW.decoded_sha256)
         BEGIN SELECT RAISE(ABORT,'kept history settings need their Lightroom history step and its hash'); END;
        CREATE TABLE lightroom_previews(
         variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id),
         artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash),
         width INTEGER NOT NULL CHECK(width BETWEEN 1 AND 65535),
         height INTEGER NOT NULL CHECK(height BETWEEN 1 AND 65535),
         long_dimension INTEGER NOT NULL CHECK(long_dimension BETWEEN 1 AND 65535),
         command_id BLOB NOT NULL REFERENCES commands(command_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER lightroom_previews_offline BEFORE INSERT ON lightroom_previews
         WHEN NOT EXISTS(SELECT 1 FROM variants v JOIN offline_originals o ON o.asset_id = v.asset_id WHERE v.variant_id=NEW.variant_id AND o.state='offline')
         BEGIN SELECT RAISE(ABORT,'a Lightroom preview is kept only for an offline Lightroom original'); END;
        CREATE TRIGGER lightroom_previews_immutable BEFORE UPDATE ON lightroom_previews BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER lightroom_previews_permanent BEFORE DELETE ON lightroom_previews BEGIN SELECT RAISE(ABORT,'permanent'); END;
        CREATE TABLE lightroom_smart_previews(
         asset_id BLOB PRIMARY KEY NOT NULL REFERENCES assets(asset_id),
         artifact_hash BLOB NOT NULL REFERENCES artifacts(artifact_hash),
         width INTEGER NOT NULL CHECK(width BETWEEN 1 AND 65535),
         height INTEGER NOT NULL CHECK(height BETWEEN 1 AND 65535),
         lr_file_uuid TEXT NOT NULL CHECK(length(lr_file_uuid)=36),
         command_id BLOB NOT NULL REFERENCES commands(command_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER lightroom_smart_previews_offline BEFORE INSERT ON lightroom_smart_previews
         WHEN NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id=NEW.asset_id AND o.state='offline')
         BEGIN SELECT RAISE(ABORT,'a Smart Preview is kept only for an offline Lightroom original'); END;
        CREATE TRIGGER lightroom_smart_previews_immutable BEFORE UPDATE ON lightroom_smart_previews BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER lightroom_smart_previews_permanent BEFORE DELETE ON lightroom_smart_previews BEGIN SELECT RAISE(ABORT,'permanent'); END;
        CREATE TABLE lightroom_relinks(
         asset_id BLOB PRIMARY KEY NOT NULL REFERENCES offline_originals(asset_id),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         outcome TEXT NOT NULL CHECK(outcome IN ('relinked','merged')),
         source_hash BLOB NOT NULL CHECK(length(source_hash)=32),
         byte_length INTEGER NOT NULL CHECK(byte_length>0),
         location_id BLOB REFERENCES asset_locations(location_id),
         merged_into BLOB REFERENCES assets(asset_id),
         confirmed_mismatch INTEGER NOT NULL CHECK(confirmed_mismatch IN (0,1)),
         CHECK((outcome='relinked') = (location_id IS NOT NULL)),
         CHECK((outcome='merged') = (merged_into IS NOT NULL)),
         CHECK(merged_into IS NULL OR merged_into<>asset_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER lightroom_relinks_need_offline BEFORE INSERT ON lightroom_relinks
         WHEN NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id=NEW.asset_id AND o.state='offline')
         BEGIN SELECT RAISE(ABORT,'only an offline Lightroom original is relinked'); END;
        CREATE TRIGGER lightroom_relinks_immutable BEFORE UPDATE ON lightroom_relinks BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER lightroom_relinks_permanent BEFORE DELETE ON lightroom_relinks BEGIN SELECT RAISE(ABORT,'permanent'); END;
        CREATE TABLE lightroom_merged_variants(
         old_variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id),
         new_variant_id BLOB NOT NULL UNIQUE REFERENCES variants(variant_id),
         asset_id BLOB NOT NULL REFERENCES lightroom_relinks(asset_id),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         CHECK(old_variant_id<>new_variant_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER lightroom_merged_variants_immutable BEFORE UPDATE ON lightroom_merged_variants BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER lightroom_merged_variants_permanent BEFORE DELETE ON lightroom_merged_variants BEGIN SELECT RAISE(ABORT,'permanent'); END;
        CREATE TRIGGER offline_originals_relink_once BEFORE UPDATE ON offline_originals
         WHEN OLD.state<>'offline' OR NEW.state<>'relinked' OR NEW.asset_id<>OLD.asset_id OR NEW.lr_root_id<>OLD.lr_root_id
           OR NEW.relative_path<>OLD.relative_path OR NEW.file_name<>OLD.file_name OR NEW.lr_md5 IS NOT OLD.lr_md5
           OR NOT EXISTS(SELECT 1 FROM lightroom_relinks r WHERE r.asset_id=OLD.asset_id)
         BEGIN SELECT RAISE(ABORT,'an offline Lightroom original only becomes relinked, once, with its relink record'); END;
        CREATE TRIGGER offline_originals_permanent BEFORE DELETE ON offline_originals BEGIN SELECT RAISE(ABORT,'permanent'); END;
        """
    // END V14 DDL
}
