#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v3-populated.sql (S05a brief section 2.4, T4): a synthetic catalog
as an S05 build (schema 3) leaves it: the three assets, locations, variants and import baselines
of v2-populated.sql, plus S05 history: an Exposure edit (photo 1), an edit undone with its redo
entry (photo 2), an untouched photo 3 and a snapshot. Synthetic IDs, hashes and paths only;
nothing private.

  make_v3_populated.py [--check]

The DDL is copied from the v1–v3 migration markers of the Swift sources at generation time (the
same extraction as build_golden_schema.py), then frozen in the fixture. Expected behavior of an
S05a (v4) build: writable open refused (unsupportedOperation / migrationRequiresBackup) with the
bytes unchanged (C5a-10); read-only open allowed (grid, Develop and history reads show unmarked
photos); the migrator run on a copy reaches schema 4 with every row intact and every existing
revision unmarked (pick 0, rating 0, label none).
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

OUT = os.path.join(HERE, "v3-populated.sql")
CATALOG_ID = "00112233-4455-6677-8899-aabbccddeeff"
PIN = {"decoderSelection": "pinned", "decoderVersion": "8", "kind": "cameraRaw", "providerID": "apple.cirawfilter"}


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def recipe(asset, ev=None):
    operations = [] if ev is None else [{"id": "exposure", "params": {"ev": ev}, "version": 1}]
    provider = {"decoderSelection": "providerDefault", "kind": "cameraRaw"} if ev is None else PIN
    return canonical({"acceptedArtifacts": [], "graphVersion": 1, "maskRoots": [], "operations": operations, "profileDependencies": [],
                      "providerConfig": provider, "schemaVersion": 1, "sourceAssetID": asset})


def build():
    lines = [
        "-- Synthetic populated v3 catalog (S05a brief section 2.4, T4). Written by",
        "-- Tests/Fixtures/catalog/make_v3_populated.py; do not edit by hand. Synthetic IDs, hashes",
        "-- and paths only; nothing private. Expected behavior of an S05a (v4) build: writable open",
        "-- refused (unsupportedOperation / migrationRequiresBackup) with the file bytes unchanged;",
        "-- read-only open allowed; the migrator on a copy reaches schema 4 with every row intact.",
        "PRAGMA application_id = 1414677332; -- 0x54524354 \"TRCT\"",
        "PRAGMA journal_mode = WAL;",
        "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);",
        "BEGIN;",
        extract_ddl(1).strip(),
        extract_ddl(2).strip(),
        extract_ddl(3).strip(),
        f"INSERT INTO catalog_info VALUES(1, {hx(u(CATALOG_ID))}, 3, 1, 3, 8);",
        "INSERT INTO grdb_migrations VALUES('v1');",
        "INSERT INTO grdb_migrations VALUES('v2');",
        "INSERT INTO grdb_migrations VALUES('v3');",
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
    assets, variants, baselines = [], [], []
    for index in range(3):
        asset = f"40000000-0000-4000-8000-00000000000{index + 1}"
        variant = f"50000000-0000-4000-8000-00000000000{index + 1}"
        revision = f"60000000-0000-4000-8000-00000000000{index + 1}"
        command = f"30000000-0000-4000-8000-00000000000{index + 1}"
        event = f"70000000-0000-4000-8000-00000000000{index + 1}"
        location = f"80000000-0000-4000-8000-00000000000{index + 1}"
        assets.append(asset)
        variants.append(variant)
        baselines.append(revision)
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

    def edit(sequence, photo, ev, command, revision, event, base):
        body = recipe(assets[photo], ev)
        digest = hashlib.sha256(body).digest()
        edit_intent = canonical({"action": "edit", "base": base, "newRevision": revision, "variant": variants[photo]})
        edit_result = canonical({"generation": 1, "osRawIdentity": "26A434", "recipeHash": digest.hex(), "revisionID": revision,
                                 "sequence": sequence})
        return [
            f"INSERT INTO commands VALUES({hx(u(command))}, {sequence}, 'edit.exposure', {hx(edit_intent)}, {hx(edit_result)});",
            f"INSERT INTO revisions VALUES({hx(u(revision))}, {hx(u(variants[photo]))}, {hx(u(base))}, {hx(u(command))}, {sequence}, 1, 1, "
            f"{hx(body)}, {hx(digest)});",
            f"INSERT INTO history_events VALUES({hx(u(event))}, {hx(u(variants[photo]))}, {hx(u(command))}, {sequence}, {hx(u(base))}, "
            f"{hx(u(revision))}, 'edit', 'Exposure');",
        ]

    # Photo 1: one Exposure edit (+0.37 EV), head generation 1; a snapshot of it.
    edited = "61000000-0000-4000-8000-000000000001"
    lines += edit(5, 0, 0.37, "31000000-0000-4000-8000-000000000005", edited, "71000000-0000-4000-8000-000000000005", baselines[0])
    lines.append(f"UPDATE variants SET head_revision = {hx(u(edited))}, generation = 1 WHERE variant_id = {hx(u(variants[0]))};")
    # Photo 2: an edit (−0.50 EV) undone: head back at the baseline, generation 2, one redo entry.
    undone = "61000000-0000-4000-8000-000000000002"
    lines += edit(6, 1, -0.5, "31000000-0000-4000-8000-000000000006", undone, "71000000-0000-4000-8000-000000000006", baselines[1])
    undo_command = "31000000-0000-4000-8000-000000000007"
    undo_event = "71000000-0000-4000-8000-000000000007"
    undo_hash = hashlib.sha256(recipe(assets[1])).digest()
    undo_intent = canonical({"action": "undo", "from": undone, "to": baselines[1], "variant": variants[1]})
    undo_result = canonical({"generation": 2, "osRawIdentity": None, "recipeHash": undo_hash.hex(), "revisionID": baselines[1], "sequence": 7})
    lines += [
        f"INSERT INTO commands VALUES({hx(u(undo_command))}, 7, 'edit.undo', {hx(undo_intent)}, {hx(undo_result)});",
        f"INSERT INTO history_events VALUES({hx(u(undo_event))}, {hx(u(variants[1]))}, {hx(u(undo_command))}, 7, {hx(u(undone))}, "
        f"{hx(u(baselines[1]))}, 'undo', 'Undo Exposure');",
        f"INSERT INTO redo_entries VALUES({hx(u(variants[1]))}, 0, {hx(u(undone))}, {hx(u(undo_event))});",
        f"UPDATE variants SET head_revision = {hx(u(baselines[1]))}, generation = 2 WHERE variant_id = {hx(u(variants[1]))};",
    ]
    snapshot_command = "31000000-0000-4000-8000-000000000008"
    snapshot = "90000000-0000-4000-8000-000000000001"
    lines.append(
        f"INSERT INTO commands VALUES({hx(u(snapshot_command))}, 8, 'snapshot.create', {hx(canonical({'name': 'Before rating'}))}, "
        f"{hx(canonical({'revisionID': edited, 'sequence': 8, 'snapshotID': snapshot}))});")
    lines.append(f"INSERT INTO snapshots VALUES({hx(u(snapshot))}, {hx(u(variants[0]))}, {hx(u(edited))}, {hx(u(snapshot_command))}, 8, "
                 f"'Before rating');")
    lines.append("COMMIT;")
    return "\n".join(lines) + "\n"


def validate(text):
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = ON")
    connection.executescript(text)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    counts = [connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
              for table in ("assets", "variants", "revisions", "history_events", "redo_entries", "snapshots")]
    connection.close()
    if problems or integrity != "ok" or counts != [3, 3, 5, 6, 1, 1]:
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
