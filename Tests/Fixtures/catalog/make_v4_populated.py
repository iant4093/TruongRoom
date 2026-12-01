#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v4-populated.sql (S05b brief section 6, T1/A4): a synthetic catalog
as an S05a build (schema 4) leaves it. It is v3-populated.sql migrated exactly as the app's v4
migration does (the v4 DDL from the Swift markers, ALTER TABLE included, in the same
transaction), plus S05a content: one applied `metadata.set` batch (photo 3 rated 3 stars) with its
command, metadata revision, history event, batch item and Library undo entry. Synthetic IDs,
hashes and paths only; nothing private.

  make_v4_populated.py [--check]

Expected behavior of an S05b (v5) build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged until the verified-backup migration; read-only
open allowed; the migrator on a copy reaches schema 5 with every row intact.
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

SOURCE = os.path.join(HERE, "v3-populated.sql")
OUT = os.path.join(HERE, "v4-populated.sql")


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v3 = handle.read()
    body = [line for line in v3.splitlines() if not line.startswith("--")]
    assert body[-1] == "COMMIT;", "v3-populated.sql must end with COMMIT"
    body = body[:-1]
    lines = [
        "-- Synthetic populated v4 catalog (S05b brief section 6, T1). Written by",
        "-- Tests/Fixtures/catalog/make_v4_populated.py from v3-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. Expected behavior of an S05b (v5)",
        "-- build: writable open refused (migrationRequiresBackup) with the bytes unchanged; read-only",
        "-- open allowed; the verified-backup migration reaches schema 5 with every row intact.",
    ] + body
    # The v4 migration, as the app runs it (DDL, then the version record).
    lines.append(extract_ddl(4).strip())
    lines.append("UPDATE catalog_info SET schema_version = 4, min_reader = 1, min_writer = 4, committed_sequence = 9 WHERE singleton = 1;")
    lines.append("INSERT INTO grdb_migrations VALUES('v4');")
    # S05a: photo 3 rated 3 stars by a one-photo metadata.set batch (sequence 9).
    variant = "50000000-0000-4000-8000-000000000003"
    asset = "40000000-0000-4000-8000-000000000003"
    base = "60000000-0000-4000-8000-000000000003"
    after = "62000000-0000-4000-8000-000000000003"
    command = "32000000-0000-4000-8000-000000000009"
    event = "72000000-0000-4000-8000-000000000009"
    batch = "a0000000-0000-4000-8000-000000000001"
    recipe = canonical({"acceptedArtifacts": [], "graphVersion": 1, "maskRoots": [], "operations": [], "profileDependencies": [],
                        "providerConfig": {"decoderSelection": "providerDefault", "kind": "cameraRaw"}, "schemaVersion": 1,
                        "sourceAssetID": asset})
    digest = hashlib.sha256(recipe).digest()
    intent = canonical({"batch": batch, "chunk": 0, "command": "metadata.set",
                        "items": [f"0:{variant}:{base}:0:{after}"]})
    result = canonical({"batchID": batch, "chunkIndex": 0, "items": [
        {"afterRevision": after, "beforeRevision": base, "generation": 1, "itemIndex": 0, "status": "applied", "variantID": variant}],
        "sequence": 9})
    lines += [
        f"INSERT INTO commands VALUES({hx(u(command))}, 9, 'metadata.set', {hx(intent)}, {hx(result)});",
        f"INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, "
        f"recipe_hash, pick, rating, color_label) VALUES({hx(u(after))}, {hx(u(variant))}, {hx(u(base))}, {hx(u(command))}, 9, 1, 1, "
        f"{hx(recipe)}, {hx(digest)}, 0, 3, 'none');",
        f"INSERT INTO history_events VALUES({hx(u(event))}, {hx(u(variant))}, {hx(u(command))}, 9, {hx(u(base))}, {hx(u(after))}, "
        f"'metadata', 'Rating 3 Stars');",
        f"UPDATE variants SET head_revision = {hx(u(after))}, generation = 1 WHERE variant_id = {hx(u(variant))};",
        f"INSERT INTO batches VALUES({hx(u(batch))}, 'metadata.set', 'apply', 'rating', '3', NULL, 'selection', 1, 1, 9, "
        f"'Rating 3 Stars (1 Photo)');",
        f"INSERT INTO batch_items VALUES({hx(u(batch))}, 0, {hx(u(variant))}, {hx(u(command))}, 0, {hx(u(base))}, {hx(u(after))}, 'applied');",
        f"INSERT INTO library_undo_entries VALUES('undo', 0, 'batch', {hx(u(batch))});",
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
              for table in ("assets", "variants", "revisions", "history_events", "redo_entries", "snapshots", "batches", "batch_items")]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    connection.close()
    if problems or integrity != "ok" or counts != [3, 3, 6, 7, 1, 1, 1, 1] or version != (4, 1, 4, 9):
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
