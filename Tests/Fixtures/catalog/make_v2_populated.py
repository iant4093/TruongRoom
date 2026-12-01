#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v2-populated.sql (S05 brief section 3.3): a synthetic catalog
as an S03/S04 build (schema 2) leaves it: three assets with their primary locations, Master
variants, S03 baseline revisions, import commands and history events, one completed import
job with its items, one source root. Synthetic IDs, hashes and paths only; nothing private.

  make_v2_populated.py [--check]

The DDL is copied from the v1/v2 migration markers of the Swift sources at generation time
(the same extraction as build_golden_schema.py), then frozen in the fixture. Expected
behavior of an S05 (v3) build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged; read-only open allowed; the migrator run
on a copy produces schema 3 with every row intact.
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

OUT = os.path.join(HERE, "v2-populated.sql")
CATALOG_ID = "00112233-4455-6677-8899-aabbccddeeff"


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def recipe(asset):
    document = {"acceptedArtifacts": [], "graphVersion": 1, "maskRoots": [], "operations": [], "profileDependencies": [],
                "providerConfig": {"decoderSelection": "providerDefault", "kind": "cameraRaw"}, "schemaVersion": 1,
                "sourceAssetID": asset}
    return json.dumps(document, sort_keys=True, separators=(",", ":")).encode()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def build():
    lines = [
        "-- Synthetic populated v2 catalog (S05 brief section 3.3). Written by",
        "-- Tests/Fixtures/catalog/make_v2_populated.py; do not edit by hand. Synthetic IDs, hashes",
        "-- and paths only; nothing private. Expected behavior of an S05 (v3) build: writable open",
        "-- refused (unsupportedOperation / migrationRequiresBackup) with the file bytes unchanged;",
        "-- read-only open allowed; the migrator on a copy reaches schema 3 with every row intact.",
        "PRAGMA application_id = 1414677332; -- 0x54524354 \"TRCT\"",
        "PRAGMA journal_mode = WAL;",
        "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);",
        "BEGIN;",
        extract_ddl(1).strip(),
        extract_ddl(2).strip(),
        f"INSERT INTO catalog_info VALUES(1, {hx(u(CATALOG_ID))}, 2, 1, 2, 4);",
        "INSERT INTO grdb_migrations VALUES('v1');",
        "INSERT INTO grdb_migrations VALUES('v2');",
    ]
    root = "10000000-0000-4000-8000-000000000001"
    job = "20000000-0000-4000-8000-000000000001"
    start_command = "30000000-0000-4000-8000-000000000000"
    lines.append(f"INSERT INTO commands VALUES({hx(u(start_command))}, 1, 'import.start', {hx(canonical({'job': job}))}, {hx(canonical({}))});")
    lines.append(
        f"INSERT INTO source_roots VALUES({hx(u(root))}, 'addSource', X'010203', 1, 'TEST-VOLUME', 'synthetic-source', 1);")
    intent = canonical({"destinationRootID": None, "duplicatePolicy": "skipSuspectedDuplicates", "layout": None,
                        "mode": "add", "sourceName": "synthetic-source", "sourceRootID": root})
    lines.append(
        f"INSERT INTO jobs VALUES({hx(u(job))}, 'import', 'completed', 0, {hx(intent)}, {hx(hashlib.sha256(intent).digest())}, 0, 1, "
        f"{hx(u(start_command))}, NULL, 0, 1);")
    for index in range(3):
        asset = f"40000000-0000-4000-8000-00000000000{index + 1}"
        variant = f"50000000-0000-4000-8000-00000000000{index + 1}"
        revision = f"60000000-0000-4000-8000-00000000000{index + 1}"
        command = f"30000000-0000-4000-8000-00000000000{index + 1}"
        event = f"70000000-0000-4000-8000-00000000000{index + 1}"
        location = f"80000000-0000-4000-8000-00000000000{index + 1}"
        sequence = index + 2
        source_hash = hashlib.sha256(f"synthetic-source-{index}".encode()).digest()
        location_key = hashlib.sha256(f"synthetic-location-{index}".encode()).digest()
        relative = f"synthetic/IMG_{index + 1:04d}.CR3"
        metadata = canonical({"height": 4640, "make": "Canon", "model": "Canon EOS R7", "orientation": 1, "v": 1, "width": 6960})
        body = recipe(asset)
        register_intent = canonical({"jobID": job, "locationKey": location_key.hex(), "mode": "add", "ordinal": index,
                                     "sourceHash": source_hash.hex()})
        result = canonical({"assetID": asset, "revisionID": revision, "variantID": variant})
        lines += [
            f"INSERT INTO commands VALUES({hx(u(command))}, {sequence}, 'import.registerAsset', {hx(register_intent)}, {hx(result)});",
            f"INSERT INTO assets VALUES({hx(u(asset))}, {hx(source_hash)}, {1000 + index}, 6960, 4640, 1, {1750000000000 + index}, {hx(metadata)});",
            f"INSERT INTO asset_locations VALUES({hx(u(location))}, {hx(u(asset))}, {hx(u(root))}, '{relative}', {hx(location_key)}, "
            f"'TEST-VOLUME', {1000 + index}, 1, {hx(source_hash)}, {sequence}, 'available', 1);",
            f"INSERT INTO variants VALUES({hx(u(variant))}, {hx(u(asset))}, {hx(u(revision))}, 0, '');",
            f"INSERT INTO revisions VALUES({hx(u(revision))}, {hx(u(variant))}, NULL, {hx(u(command))}, {sequence}, 1, 1, {hx(body)}, "
            f"{hx(hashlib.sha256(body).digest())});",
            f"INSERT INTO history_events VALUES({hx(u(event))}, {hx(u(variant))}, {hx(u(command))}, {sequence}, NULL, {hx(u(revision))}, "
            f"'import', 'Import');",
            f"INSERT INTO import_items VALUES({hx(u(job))}, {index}, '{relative}', {1000 + index}, 1, 'raw', 'imported', 1, {hx(u(command))}, "
            f"{hx(source_hash)}, {hx(location_key)}, {hx(u(asset))}, NULL, NULL, NULL, NULL, NULL, 'referenced');",
        ]
    lines.append("COMMIT;")
    return "\n".join(lines) + "\n"


def validate(text):
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = ON")
    connection.executescript(text)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    counts = [connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0] for table in ("assets", "variants", "revisions", "history_events")]
    connection.close()
    if problems or integrity != "ok" or counts != [3, 3, 3, 3]:
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts}")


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
