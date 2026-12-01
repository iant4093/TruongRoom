#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v13-populated.sql (batch B1-I; restore allow-list per version): a
synthetic catalog at schema 13 (S23b: Lightroom catalog import, and the one retained-interchange table; dispatched as v12), for the per-version restore test
(`BackupSchemaGuard.restorableVersions[13]`: a backup database of every version below the current
one must pass the guard and restore as itself), for the next slice's migration test (v13 → vNext)
and for the independent verifier's own regression.

It is v12-populated.sql migrated exactly as the v13 migration does (the DDL from the Swift markers)
and nothing else: it holds no Lightroom import and no retained interchange text, as a catalog is right after the
migration. It is not a record of what a Lightroom import writes (Tests/IndependentVerifier/lr_import_oracle.py
and test_lightroom_relink_checks.py build their own rows); the move of v12's retained sidecars into
`retained_interchange` is exercised by Tests/IndependentVerifier/test_retained_interchange_migration.py.
Synthetic IDs, hashes and paths only; nothing private.

  make_v13_populated.py [--check]

Expected behavior of a later build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged until the verified-backup migration; read-only
open allowed; the migrator on a copy reaches the current schema with every row intact.
"""
import argparse
import os
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
from build_golden_schema import extract_ddl  # noqa: E402

SOURCE = os.path.join(HERE, "v12-populated.sql")
OUT = os.path.join(HERE, "v13-populated.sql")
SEQUENCE = 29  # the committed sequence of v10-populated.sql: a migration commits no command
EMPTY_TABLES = ('lightroom_imports', 'lightroom_import_map', 'lightroom_import_skips', 'lightroom_roots', 'offline_originals', 'lightroom_history', 'retained_interchange', 'collection_origins', 'lightroom_keyword_map')


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        source = handle.read()
    body = [line for line in source.splitlines() if not line.startswith("--")]
    assert body[-2:] == ["COMMIT;", "PRAGMA foreign_keys = ON;"], "v12-populated.sql must end with COMMIT and the pragma"
    update = f"UPDATE catalog_info SET schema_version = 12, min_reader = 1, min_writer = 12, committed_sequence = {SEQUENCE} WHERE singleton = 1;"
    assert body[-3] == update, "v12-populated.sql no longer ends with the schema 12 record this script replaces"
    lines = [
        "-- Synthetic populated v13 catalog (batch B1-I; restore allow-list per version). Written by",
        "-- Tests/Fixtures/catalog/make_v13_populated.py from v12-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. The v13 migration only:",
        "-- no Lightroom import and no retained interchange text.",
    ] + body[:-3]
    lines.append(extract_ddl(13).strip())
    lines += [
        "INSERT INTO grdb_migrations VALUES('v13');",
        f"UPDATE catalog_info SET schema_version = 13, min_reader = 1, min_writer = 13, committed_sequence = {SEQUENCE} WHERE singleton = 1;",
        "COMMIT;",
        "PRAGMA foreign_keys = ON;",
    ]
    return "\n".join(lines) + "\n"


def validate(script):
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = ON")
    connection.executescript(script)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    counts = [connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0] for table in EMPTY_TABLES]
    commands = connection.execute("SELECT count(*) FROM commands").fetchone()[0]
    extra = 0
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    migrations = [name for (name,) in connection.execute("SELECT identifier FROM grdb_migrations ORDER BY identifier")]
    connection.close()
    if problems or integrity != "ok" or any(counts) or commands != SEQUENCE or extra or version != (13, 1, 13, SEQUENCE) \
            or migrations != sorted(f"v{n}" for n in range(1, 13 + 1)):
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts} commands={commands} extra={extra} "
                         f"version={version} migrations={migrations}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    script = build()
    validate(script)
    if args.check:
        with open(OUT, encoding="utf-8") as handle:
            same = handle.read() == script
        print("identical" if same else "DIFFERENT")
        return 0 if same else 1
    with open(OUT, "w", encoding="utf-8") as handle:
        handle.write(script)
    print(f"wrote {os.path.relpath(OUT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
