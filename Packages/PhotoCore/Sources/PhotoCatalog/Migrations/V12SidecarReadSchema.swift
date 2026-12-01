/// Migration v12 (S22b): XMP sidecars read at import (S22 brief section 9; WF-21; ADR-049.3).
/// Dispatched as v13 and renumbered v12 in batch B1-H (migrations are contiguous in merge order:
/// S19d v11, S22b v12; S23b and S23c follow as v13 and v14).
///
/// - `sidecar_reads`: one immutable row per imported RAW that had a sidecar candidate: the sidecar's
///   file name (never a path), the SHA-256 and size of the bytes read once, the process version as
///   written, the outcome (`fully`, `fullyWithSubstitutions`, `partial`, `notApplied`,
///   `metadataOnly`, `unreadable`), the not-applied reason or the typed error, the per-field
///   counts (taken before the lists are bounded), local corrections kept, whether the sidecar
///   states a lens setting (ADR-073), the rating and label as read with the slot the label matched,
///   the bounded per-field report (sorted-key JSON) and the field table/map version. It is written
///   in the registration's transaction (the same `command_id`), so a kill leaves the photo with its
///   sidecar result or no photo at all. It is the persisted report: the one summary per import
///   and the one CSV per import are derived from these rows (ADR-049.3).
/// - `retained_sidecars`: the exact bytes of a sidecar that is the photo's own, zlib-compressed
///   with their decoded length and SHA-256, so a later build can apply what this one defers
///   (lab OQ-12; docs/26:18). Not `revision_artifacts` (the brief's wording): a recipe's
///   `acceptedArtifacts` must equal its artifact rows, an accepted artifact blocks export, and a
///   develop batch copies a base's artifact rows into every later revision, so retained interchange
///   bytes are not recipe artifacts (S23b's `lightroom_retained` made the same choice).
///
/// Both tables are append-only (update and delete triggers). `minimumReader: 1`,
/// `minimumWriter: 12`: an older writer would import RAWs without reading their sidecars, which
/// changes what an import means. FROZEN once shipped: `Tests/Fixtures/catalog/schema-v12.sql`.
enum V12SidecarReadSchema {
    static let identifier = "v12"
    static let version: UInt32 = 12

    // BEGIN V12 DDL
    static let ddl = """
        CREATE TABLE sidecar_reads(
         job_id BLOB NOT NULL,
         ordinal INTEGER NOT NULL,
         variant_id BLOB NOT NULL UNIQUE REFERENCES variants(variant_id),
         command_id BLOB NOT NULL REFERENCES commands(command_id),
         sidecar_ordinal INTEGER,
         sidecar_file_name TEXT NOT NULL CHECK(length(sidecar_file_name) BETWEEN 1 AND 255),
         sidecar_sha256 BLOB CHECK(sidecar_sha256 IS NULL OR length(sidecar_sha256)=32),
         sidecar_size INTEGER CHECK(sidecar_size IS NULL OR sidecar_size>=0),
         process_version TEXT CHECK(process_version IS NULL OR length(process_version) BETWEEN 1 AND 16),
         outcome TEXT NOT NULL CHECK(outcome IN ('fully','fullyWithSubstitutions','partial','notApplied','metadataOnly','unreadable')),
         reason TEXT CHECK(reason IS NULL OR length(reason) BETWEEN 1 AND 64),
         error TEXT CHECK(error IS NULL OR length(error) BETWEEN 1 AND 64),
         applied INTEGER NOT NULL CHECK(applied>=0),
         substituted INTEGER NOT NULL CHECK(substituted>=0),
         deferred INTEGER NOT NULL CHECK(deferred>=0),
         unsupported INTEGER NOT NULL CHECK(unsupported>=0),
         unknown INTEGER NOT NULL CHECK(unknown>=0),
         default_assumed INTEGER NOT NULL CHECK(default_assumed>=0),
         unverified_mapping INTEGER NOT NULL CHECK(unverified_mapping>=0),
         local_corrections INTEGER NOT NULL CHECK(local_corrections>=0),
         lens_settings INTEGER NOT NULL CHECK(lens_settings IN (0,1)),
         rating INTEGER CHECK(rating IS NULL OR rating BETWEEN -1 AND 5),
         label TEXT CHECK(label IS NULL OR length(label) BETWEEN 1 AND 1024),
         label_slot TEXT CHECK(label_slot IS NULL OR label_slot IN ('red','yellow','green','blue','purple')),
         detail BLOB NOT NULL CHECK(length(detail) BETWEEN 2 AND 65536),
         table_version TEXT NOT NULL CHECK(length(table_version) BETWEEN 1 AND 64),
         PRIMARY KEY(job_id, ordinal),
         FOREIGN KEY(job_id, ordinal) REFERENCES import_items(job_id, ordinal),
         CHECK((outcome='unreadable') = (error IS NOT NULL)),
         CHECK((outcome='notApplied') = (reason IS NOT NULL)),
         CHECK(outcome IN ('unreadable','notApplied') OR sidecar_sha256 IS NOT NULL)
        ) WITHOUT ROWID;
        CREATE TRIGGER sidecar_reads_immutable BEFORE UPDATE ON sidecar_reads BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER sidecar_reads_permanent BEFORE DELETE ON sidecar_reads BEGIN SELECT RAISE(ABORT,'permanent'); END;
        CREATE TABLE retained_sidecars(
         variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id),
         sidecar_sha256 BLOB NOT NULL CHECK(length(sidecar_sha256)=32),
         decoded_length INTEGER NOT NULL CHECK(decoded_length BETWEEN 1 AND 8388608),
         compressed BLOB NOT NULL CHECK(length(compressed) BETWEEN 8 AND 16777216),
         command_id BLOB NOT NULL REFERENCES commands(command_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER retained_sidecars_immutable BEFORE UPDATE ON retained_sidecars BEGIN SELECT RAISE(ABORT,'immutable'); END;
        CREATE TRIGGER retained_sidecars_permanent BEFORE DELETE ON retained_sidecars BEGIN SELECT RAISE(ABORT,'permanent'); END;
        """
    // END V12 DDL
}
