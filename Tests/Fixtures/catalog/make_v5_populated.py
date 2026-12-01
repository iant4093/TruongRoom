#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v5-populated.sql (S06 brief section 2.3, T3/A4): a synthetic catalog
as an S05b build (schema 5) leaves it. It is v4-populated.sql migrated exactly as the app's v5
migration does (the v5 DDL from the Swift markers, in the same transaction), plus content that the
v6 rebuild of `jobs` must carry over byte for byte: a second import job left `interrupted` (with a
pending and a failed item, its start command and a reconcile command) and a complete manual backup
run. Synthetic IDs, hashes and paths only; nothing private.

  make_v5_populated.py [--check]

Expected behavior of an S06 (v6) build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged until the verified-backup migration; read-only
open allowed; the migrator on a copy reaches schema 6 with every row intact (both import jobs and
their items identical, column for column).
"""
import argparse
import hashlib
import json
import os
import sqlite3
import sys
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
from build_golden_schema import extract_ddl  # noqa: E402

SOURCE = os.path.join(HERE, "v4-populated.sql")
OUT = os.path.join(HERE, "v5-populated.sql")


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v4 = handle.read()
    body = [line for line in v4.splitlines() if not line.startswith("--")]
    assert body[-1] == "COMMIT;", "v4-populated.sql must end with COMMIT"
    body = body[:-1]
    lines = [
        "-- Synthetic populated v5 catalog (S06 brief section 2.3, T3). Written by",
        "-- Tests/Fixtures/catalog/make_v5_populated.py from v4-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. Expected behavior of an S06 (v6)",
        "-- build: writable open refused (migrationRequiresBackup) with the bytes unchanged; read-only",
        "-- open allowed; the verified-backup migration reaches schema 6 with every row intact.",
    ] + body
    lines.append(extract_ddl(5).strip())
    lines.append("UPDATE catalog_info SET schema_version = 5, min_reader = 1, min_writer = 5, committed_sequence = 11 WHERE singleton = 1;")
    lines.append("INSERT INTO grdb_migrations VALUES('v5');")
    # A second import job (sequence 10), interrupted by a crash and reconciled at open (sequence 11).
    job = "20000000-0000-4000-8000-000000000002"
    start = "30000000-0000-4000-8000-000000000010"
    reconcile = "30000000-0000-4000-8000-000000000011"
    item_commands = ["31000000-0000-4000-8000-000000000020", "31000000-0000-4000-8000-000000000021"]
    intent = canonical({"destinationRootID": None, "duplicatePolicy": "skipSuspectedDuplicates", "layout": None, "mode": "add",
                        "sourceName": "synthetic-source", "sourceRootID": "10000000-0000-4000-8000-000000000001", "v": 1})
    start_intent = canonical({"job": job})
    reconcile_intent = canonical({"jobIDs": [job]})
    lines += [
        f"INSERT INTO commands VALUES({hx(u(start))}, 10, 'import.start', {hx(start_intent)}, {hx(b'{}')});",
        f"INSERT INTO jobs VALUES({hx(u(job))}, 'import', 'interrupted', 1, {hx(intent)}, {hx(hashlib.sha256(intent).digest())}, 0, 10, "
        f"{hx(u(start))}, NULL, 0, 1);",
        f"INSERT INTO import_items VALUES({hx(u(job))}, 0, 'later/IMG_9001.CR3', 2000, 1759000000000000000, 'raw', 'pending', 0, "
        f"{hx(u(item_commands[0]))}, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);",
        f"INSERT INTO import_items VALUES({hx(u(job))}, 1, 'later/IMG_9002.CR3', 2001, NULL, 'raw', 'unavailable', 1, "
        f"{hx(u(item_commands[1]))}, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'sourceUnavailable', 'offline');",
        f"INSERT INTO commands VALUES({hx(u(reconcile))}, 11, 'import.reconcile', {hx(reconcile_intent)}, {hx(b'{}')});",
    ]
    # A complete manual backup run (no live pins: final rows have none).
    backup = "b0000000-0000-4000-8000-000000000001"
    catalog = "00112233-4455-6677-8899-aabbccddeeff"
    lines += [
        f"INSERT INTO backup_manifests VALUES({hx(u(backup))}, {hx(u(catalog))}, 9, 4, 'manual', 'complete', "
        f"'20261001-090000Z-b0000000-0000-4000-8000-000000000001', 'Backup Disk', 4096, {hx(hashlib.sha256(b'db').digest())}, "
        f"{hx(hashlib.sha256(b'manifest').digest())}, 0, 0, NULL, 1759309200000, 1759309210000);",
        "COMMIT;",
    ]
    return "\n".join(lines) + "\n"


def validate(text):
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = ON")
    connection.executescript(text)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    counts = [connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
              for table in ("assets", "variants", "revisions", "jobs", "import_items", "commands", "backup_manifests", "backup_settings")]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    connection.close()
    if problems or integrity != "ok" or counts != [3, 3, 6, 2, 5, 11, 1, 1] or version != (5, 1, 5, 11):
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts} version={version}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    text = build()
    validate(text)
    if args.check:
        with open(OUT, encoding="utf-8") as handle:
            same = handle.read() == text
        print("identical" if same else "DIFFERENT")
        return 0 if same else 1
    with open(OUT, "w", encoding="utf-8") as handle:
        handle.write(text)
    print(f"wrote {os.path.relpath(OUT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
