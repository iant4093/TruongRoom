#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v7-populated.sql (S19 brief section 2.1; S19b migration v8): a
synthetic catalog as an S07 build (schema 7) leaves it. It is v5-populated.sql migrated exactly as
the v6 and v7 migrations do (the DDL from the Swift markers), plus content the v8 migration must
carry over: a second flag/rating/label batch (photo 1 labeled red, sequence 12) and its Library
undo (sequence 13), so the generic `library_undo_entries` (since v4) holds one batch entry on each list. The v8
migration rebuilds that table as the generic list and must copy both entries with their stack and
position (`entry_kind = 'batch'`). Synthetic IDs, hashes and paths only; nothing private.

  make_v7_populated.py [--check]

Expected behavior of an S19b (v8) build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged until the verified-backup migration; read-only
open allowed (its grid, flags and ratings show; no collections); the migrator on a copy reaches
schema 8 with every row intact, both Library list entries kept in order, and no collection,
Library op, tombstone or folder journal row.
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

SOURCE = os.path.join(HERE, "v5-populated.sql")
OUT = os.path.join(HERE, "v7-populated.sql")


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v5 = handle.read()
    body = [line for line in v5.splitlines() if not line.startswith("--")]
    assert body[-1] == "COMMIT;", "v5-populated.sql must end with COMMIT"
    body = body[:-1]
    # The backup run inherited from v5-populated.sql carries a set name of the documented form
    # (<yyyyMMdd-HHmmss>Z-<its own backup id>; fixed at the source in S06 phase 2), so the
    # independent verifier's V52 accepts this fixture and the catalog migrated from it.
    set_name = "'20261001-090000Z-b0000000-0000-4000-8000-000000000001'"
    assert sum(set_name in line for line in body) == 1, "v5-populated.sql no longer holds the V52-valid backup set name"
    lines = [
        "-- Synthetic populated v7 catalog (S19 brief section 2.1; S19b migration v8). Written by",
        "-- Tests/Fixtures/catalog/make_v7_populated.py from v5-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. Expected behavior of an S19b (v8)",
        "-- build: writable open refused (migrationRequiresBackup) with the bytes unchanged; read-only",
        "-- open allowed; the verified-backup migration reaches schema 8 with every row intact and both",
        "-- Library undo/redo list entries copied in order into the generic list.",
        "-- The v6 step rebuilds `jobs` (a CHECK cannot be altered), which GRDB runs with foreign keys off",
        "-- and a foreign_key_check before COMMIT; this script does the same so any loader can run it.",
        "PRAGMA foreign_keys = OFF;",
    ] + body
    lines.append(extract_ddl(6).strip())
    lines.append(extract_ddl(7).strip())
    # Photo 1 (head: its Exposure edit, generation 1) is labeled red by a one-photo batch (sequence
    # 12), and the batch is undone from the Library list (sequence 13).
    variant = "50000000-0000-4000-8000-000000000001"
    base = "61000000-0000-4000-8000-000000000001"
    after = "63000000-0000-4000-8000-000000000001"
    set_command = "32000000-0000-4000-8000-000000000012"
    undo_command = "32000000-0000-4000-8000-000000000013"
    set_event = "72000000-0000-4000-8000-000000000012"
    undo_event = "72000000-0000-4000-8000-000000000013"
    batch = "a0000000-0000-4000-8000-000000000002"
    undo_batch = "a0000000-0000-4000-8000-000000000003"
    connection = sqlite3.connect(":memory:")
    connection.executescript("\n".join(body) + "\nCOMMIT;")
    recipe, digest = connection.execute("SELECT recipe, recipe_hash FROM revisions WHERE revision_id = ?", (u(base),)).fetchone()
    connection.close()
    set_intent = canonical({"batch": batch, "chunk": 0, "command": "metadata.set", "items": [f"0:{variant}:{base}:1:{after}"]})
    set_result = canonical({"batchID": batch, "chunkIndex": 0, "items": [
        {"afterRevision": after, "beforeRevision": base, "generation": 2, "itemIndex": 0, "status": "applied", "variantID": variant}],
        "sequence": 12})
    undo_intent = canonical({"batch": undo_batch, "chunk": 0, "command": "batch.undo", "items": [f"0:revert:{after}:{base}"]})
    undo_result = canonical({"batchID": undo_batch, "chunkIndex": 0, "items": [
        {"afterRevision": base, "beforeRevision": after, "generation": 3, "itemIndex": 0, "status": "reverted", "variantID": variant}],
        "sequence": 13})
    lines += [
        f"INSERT INTO commands VALUES({hx(u(set_command))}, 12, 'metadata.set', {hx(set_intent)}, {hx(set_result)});",
        f"INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, "
        f"recipe_hash, pick, rating, color_label) VALUES({hx(u(after))}, {hx(u(variant))}, {hx(u(base))}, {hx(u(set_command))}, 12, 1, 1, "
        f"{hx(recipe)}, {hx(digest)}, 0, 0, 'red');",
        f"INSERT INTO history_events VALUES({hx(u(set_event))}, {hx(u(variant))}, {hx(u(set_command))}, 12, {hx(u(base))}, {hx(u(after))}, "
        f"'metadata', 'Label Red');",
        f"INSERT INTO batches VALUES({hx(u(batch))}, 'metadata.set', 'apply', 'colorLabel', 'red', NULL, 'selection', 1, 1, 12, "
        f"'Label Red (1 Photo)');",
        f"INSERT INTO batch_items VALUES({hx(u(batch))}, 0, {hx(u(variant))}, {hx(u(set_command))}, 1, {hx(u(base))}, {hx(u(after))}, 'applied');",
        f"INSERT INTO library_undo_entries VALUES('undo', 1, 'batch', {hx(u(batch))});",
        f"INSERT INTO commands VALUES({hx(u(undo_command))}, 13, 'batch.undo', {hx(undo_intent)}, {hx(undo_result)});",
        f"INSERT INTO history_events VALUES({hx(u(undo_event))}, {hx(u(variant))}, {hx(u(undo_command))}, 13, {hx(u(after))}, {hx(u(base))}, "
        f"'undo', 'Undo Label Red (1 Photo)');",
        f"INSERT INTO redo_entries VALUES({hx(u(variant))}, 0, {hx(u(after))}, {hx(u(undo_event))});",
        f"UPDATE variants SET head_revision = {hx(u(base))}, generation = 3 WHERE variant_id = {hx(u(variant))};",
        f"INSERT INTO batches VALUES({hx(u(undo_batch))}, 'metadata.set', 'undo', 'colorLabel', 'red', {hx(u(batch))}, 'selection', 1, 1, 13, "
        f"'Undo Label Red (1 Photo)');",
        f"INSERT INTO batch_items VALUES({hx(u(undo_batch))}, 0, {hx(u(variant))}, {hx(u(undo_command))}, 2, {hx(u(after))}, {hx(u(base))}, 'reverted');",
        f"DELETE FROM library_undo_entries WHERE entry_kind = 'batch' AND entry_id = {hx(u(batch))};",
        f"INSERT INTO library_undo_entries VALUES('redo', 0, 'batch', {hx(u(batch))});",
        "UPDATE catalog_info SET schema_version = 7, min_reader = 1, min_writer = 7, committed_sequence = 13 WHERE singleton = 1;",
        "INSERT INTO grdb_migrations VALUES('v6');",
        "INSERT INTO grdb_migrations VALUES('v7');",
        "COMMIT;",
        "PRAGMA foreign_keys = ON;",
    ]
    return "\n".join(lines) + "\n"


def validate(text):
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = ON")
    connection.executescript(text)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    counts = [connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
              for table in ("assets", "variants", "revisions", "batches", "batch_items", "library_undo_entries", "commands")]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    lists = connection.execute("SELECT stack, position, hex(entry_id) FROM library_undo_entries ORDER BY stack, position").fetchall()
    # The v8 migration (S19b; dispatched as v9) on this fixture: the generic list is kept as it is.
    connection.executescript("BEGIN;" + extract_ddl(8) + "COMMIT;")
    migrated = connection.execute("SELECT stack, position, entry_kind, hex(entry_id) FROM library_undo_entries ORDER BY stack, position").fetchall()
    after_problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    connection.close()
    expected = [(stack, position, "batch", batch) for stack, position, batch in lists]
    if problems or integrity != "ok" or counts != [3, 3, 7, 3, 3, 2, 13] or version != (7, 1, 7, 13) or migrated != expected or after_problems \
            or [entry[0] for entry in lists] != ["redo", "undo"]:
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts} version={version} lists={lists} "
                         f"migrated={migrated} afterFK={after_problems}")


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
