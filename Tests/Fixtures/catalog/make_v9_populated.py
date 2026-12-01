#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v9-populated.sql (batch B1-E; restore allow-list per version): a
synthetic catalog at schema 9 (S19c; dispatched as 10), for the per-version restore test
(`BackupSchemaGuard.restorableVersions[9]`: a backup database of every version below the current
one must pass the guard and restore as itself) and for the independent verifier's own regression.

It is v8-populated.sql migrated exactly as the v9 migration does (the DDL from the Swift markers)
and nothing else: it holds no keyword, descriptive set, template or definition row, so every
revision's `descriptive_hash` is NULL (the empty set) and the keyword mirror is empty, as a
catalog is right after the migration. It is not a record of what the S19c commands write (the
descriptive checks build their own catalog: Tests/IndependentVerifier/test_descriptive_checks.py).
Synthetic IDs, hashes and paths only; nothing private.

  make_v9_populated.py [--check]

Expected behavior of an S20c (v10) build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged until the verified-backup migration; read-only
open allowed; the migrator on a copy reaches schema 10 with every row intact.
"""
import argparse
import os
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
from build_golden_schema import extract_ddl  # noqa: E402

SOURCE = os.path.join(HERE, "v8-populated.sql")
OUT = os.path.join(HERE, "v9-populated.sql")


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v8 = handle.read()
    body = [line for line in v8.splitlines() if not line.startswith("--")]
    assert body[-2:] == ["COMMIT;", "PRAGMA foreign_keys = ON;"], "v8-populated.sql must end with COMMIT and the pragma"
    update = "UPDATE catalog_info SET schema_version = 8, min_reader = 1, min_writer = 8, committed_sequence = 24 WHERE singleton = 1;"
    assert body[-3] == update, "v8-populated.sql no longer ends with the schema 8 record this script replaces"
    lines = [
        "-- Synthetic populated v9 catalog (batch B1-E; restore allow-list per version). Written by",
        "-- Tests/Fixtures/catalog/make_v9_populated.py from v8-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. The v9 migration only: no keyword,",
        "-- descriptive set, template or definition row.",
    ] + body[:-3]
    lines.append(extract_ddl(9).strip())
    lines += [
        "INSERT INTO grdb_migrations VALUES('v9');",
        "UPDATE catalog_info SET schema_version = 9, min_reader = 1, min_writer = 9, committed_sequence = 24 WHERE singleton = 1;",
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
    counts = [connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
              for table in ("keywords", "descriptive_sets", "variant_keywords", "metadata_templates", "definition_ops", "commands")]
    described = connection.execute("SELECT count(*) FROM revisions WHERE descriptive_hash IS NOT NULL").fetchone()[0]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    migrations = [name for (name,) in connection.execute("SELECT identifier FROM grdb_migrations ORDER BY identifier")]
    connection.close()
    if problems or integrity != "ok" or counts != [0, 0, 0, 0, 0, 24] or described or version != (9, 1, 9, 24) \
            or migrations != sorted(f"v{n}" for n in range(1, 10)):
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts} described={described} version={version} "
                         f"migrations={migrations}")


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
