-- Synthetic "newer catalog" fixture (S02; brief section 2.3, orchestrator decision C-5).
-- Renumbered from v2-future.sql (S03) and v3-future.sql (S05): S05 named it
-- future-schema.sql with schema and min_writer 999 (S05a amendment), so no later real
-- migration collides with it again.
-- It stands for a catalog written by a future TruongRoom with schema version 999 that still
-- allows version-1 readers (min_reader=1) but requires a version-999 writer (min_writer=999).
-- Synthetic IDs only; nothing private. Build a package from it with
-- Tests/Fixtures/catalog/build_fixture_package.py. Expected behavior of this build:
-- writable open refused (unsupportedFormat / newerCatalog(readOnlyAvailable: true)) with the
-- file bytes unchanged; read-only open allowed.
PRAGMA application_id = 1414677332; -- 0x54524354 "TRCT"
PRAGMA journal_mode = WAL;
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
BEGIN;
CREATE TABLE catalog_info(
 singleton INTEGER PRIMARY KEY CHECK(singleton=1),
 catalog_id BLOB NOT NULL CHECK(length(catalog_id)=16),
 schema_version INTEGER NOT NULL CHECK(schema_version>=1),
 min_reader INTEGER NOT NULL, min_writer INTEGER NOT NULL,
 committed_sequence INTEGER NOT NULL CHECK(committed_sequence>=0)
);
CREATE TABLE assets(
 asset_id BLOB PRIMARY KEY NOT NULL CHECK(length(asset_id)=16),
 source_hash BLOB CHECK(source_hash IS NULL OR length(source_hash)=32),
 byte_length INTEGER NOT NULL CHECK(byte_length>=0),
 width INTEGER NOT NULL CHECK(width>0), height INTEGER NOT NULL CHECK(height>0),
 orientation INTEGER NOT NULL CHECK(orientation BETWEEN 1 AND 8),
 capture_time INTEGER, metadata BLOB NOT NULL
);
CREATE TABLE commands(
 command_id BLOB PRIMARY KEY NOT NULL CHECK(length(command_id)=16),
 sequence INTEGER NOT NULL UNIQUE CHECK(sequence>0),
 kind TEXT NOT NULL, intent BLOB NOT NULL, result BLOB NOT NULL
);
-- A table that only the hypothetical version 999 knows about.
CREATE TABLE future_feature(
 feature_id BLOB PRIMARY KEY NOT NULL CHECK(length(feature_id)=16),
 payload BLOB NOT NULL
);
INSERT INTO catalog_info VALUES(1, X'00112233445566778899AABBCCDDEEFF', 999, 1, 999, 0);
INSERT INTO grdb_migrations VALUES('v1');
INSERT INTO grdb_migrations VALUES('v2');
INSERT INTO grdb_migrations VALUES('v3');
INSERT INTO grdb_migrations VALUES('v999');
COMMIT;
