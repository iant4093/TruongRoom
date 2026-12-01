#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v8-populated.sql (S19 brief section 2.1): a synthetic catalog as
an S19b build (schema 8; dispatched as 9) leaves it, for the next slice's migration test (v8 → vNext) and for the
independent verifier's own regression (V80–V82, V87, V92, V93 must pass on it).

It is v7-populated.sql migrated exactly as the v8 migration does (the DDL from the Swift markers),
plus the rows the S19b commands write, in sequence order:

  14  collection.create   the set "Trips"
  15  collection.create   the collection "Best" inside it, with photos 1 and 2
  16  collection.add      photo 3 to the quick collection (its row is created by this op)
  17  collection.remove   photo 2 from "Best"
  18  library.undo        of that removal (photo 2 is back at its position)
  19  catalog.remove      photo 3 (a tombstone; its quick-collection membership stays, dormant)
  20  collection.setTarget "Best"
  21  folder.rename       begin: synthetic → renamed (journal row `pending`)
  22  folder.finish       completed: three locations rewritten
  23  folder.create       begin: renamed/new (an empty in-app folder)
  24  folder.finish       completed

The Library lists end as undo = [rating batch, Trips, Best, quick add, remove from catalog] and an
empty redo list (an applied op clears it: the redo entry of the v7 fixture's label batch and the
undone removal are gone). Synthetic IDs, hashes and paths only; nothing private.

  make_v8_populated.py [--check]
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

SOURCE = os.path.join(HERE, "v7-populated.sql")
OUT = os.path.join(HERE, "v8-populated.sql")
ROOT = "10000000-0000-4000-8000-000000000001"
VARIANTS = ["50000000-0000-4000-8000-00000000000%d" % n for n in (1, 2, 3)]
LOCATIONS = ["80000000-0000-4000-8000-00000000000%d" % n for n in (1, 2, 3)]
TRIPS = "c0000000-0000-4000-8000-000000000001"
BEST = "c0000000-0000-4000-8000-000000000002"
QUICK = "c0000000-0000-4000-8000-000000000003"


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def text(value):
    return "'" + value.replace("'", "''") + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def command(sequence):
    return "33000000-0000-4000-8000-0000000000%02d" % sequence


def op_id(sequence):
    return "d0000000-0000-4000-8000-0000000000%02d" % sequence


def library_op(sequence, kind, payload, label, items=(), source=None, outcome=None, target_count=None):
    """The command, `library_ops` row and item rows of a one-chunk op, as the app writes them."""
    op = op_id(sequence)
    command_kind = {"undo": "library.undo", "redo": "library.redo"}.get(kind, kind)
    payload = dict(payload, v=1, chunks=1)
    result = {"opID": op, "chunkIndex": 0, "sequence": sequence,
              "items": [{"itemIndex": index, "variantID": variant, "status": status} for index, (variant, status, _) in enumerate(items)]}
    if outcome is not None:
        result["outcome"] = outcome
    intent = {"action": command_kind, "chunk": {"count": 1, "index": 0}, "items": [{"index": i, "variant": v} for i, (v, _, _) in enumerate(items)],
              "label": label, "op": op, "payload": payload, "targetCount": len(items) if target_count is None else target_count}
    if source is not None:
        intent["source"] = source
    subject = payload.get("collection")
    lines = [
        f"INSERT INTO commands VALUES({hx(u(command(sequence)))}, {sequence}, {text(command_kind)}, {hx(canonical(intent))}, {hx(canonical(result))});",
        f"INSERT INTO library_ops VALUES({hx(u(op))}, {hx(u(command(sequence)))}, {text(kind)}, {hx(u(subject)) if subject else 'NULL'}, "
        f"{hx(canonical(payload))}, {len(items) if target_count is None else target_count}, {hx(u(source)) if source else 'NULL'}, {text(label)});",
    ]
    for index, (variant, status, position) in enumerate(items):
        lines.append(f"INSERT INTO library_op_items VALUES({hx(u(op))}, {index}, {hx(u(variant))}, {hx(u(command(sequence)))}, {text(status)}, "
                     f"{'NULL' if position is None else position});")
    return lines


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v7 = handle.read()
    body = [line for line in v7.splitlines() if not line.startswith("--")]
    assert body[-2:] == ["COMMIT;", "PRAGMA foreign_keys = ON;"], "v7-populated.sql must end with COMMIT and the pragma"
    body = body[:-2]
    lines = [
        "-- Synthetic populated v8 catalog (S19 brief section 2.1). Written by",
        "-- Tests/Fixtures/catalog/make_v8_populated.py from v7-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. An S19b (v8) build opens it writable;",
        "-- a later build's migration must keep every row (collections, members, Library ops and items,",
        "-- the generic Library lists, the tombstone, the folder journal and the in-app folder).",
    ] + body
    lines.append(extract_ddl(8).strip())
    lines += ["INSERT INTO grdb_migrations VALUES('v8');"]
    one, two, three = VARIANTS
    # 14: the set "Trips". An applied op clears the redo list and joins the undo list.
    lines += library_op(14, "collection.create", {"collection": TRIPS, "kind": "set", "name": "Trips"}, "Create Collection Set “Trips”",
                        outcome="applied")
    lines += [
        f"INSERT INTO collections VALUES({hx(u(TRIPS))}, 'set', NULL, 'Trips', 'trips', NULL, NULL, NULL, 14, NULL);",
        "DELETE FROM library_undo_entries WHERE stack = 'redo';",
        f"INSERT INTO library_undo_entries VALUES('undo', 1, 'op', {hx(u(op_id(14)))});",
    ]
    # 15: "Best" inside it, with photos 1 and 2.
    lines += library_op(15, "collection.create", {"collection": BEST, "kind": "manual", "name": "Best", "parent": TRIPS},
                        "Create Collection “Best” (2 Photos)", items=[(one, "applied", 0), (two, "applied", 1)], outcome="applied")
    lines += [
        f"INSERT INTO collections VALUES({hx(u(BEST))}, 'manual', {hx(u(TRIPS))}, 'Best', 'best', NULL, NULL, NULL, 15, NULL);",
        f"INSERT INTO collection_members VALUES({hx(u(BEST))}, {hx(u(one))}, 0, 15);",
        f"INSERT INTO collection_members VALUES({hx(u(BEST))}, {hx(u(two))}, 1, 15);",
        f"INSERT INTO library_undo_entries VALUES('undo', 2, 'op', {hx(u(op_id(15)))});",
    ]
    # 16: photo 3 to the quick collection, whose row this op creates.
    lines += library_op(16, "collection.add", {"collection": QUICK, "kind": "quick"}, "Add to Quick Collection (1 Photo)",
                        items=[(three, "applied", 0)])
    lines += [
        f"INSERT INTO collections VALUES({hx(u(QUICK))}, 'quick', NULL, 'Quick Collection', 'quick collection', NULL, NULL, NULL, 16, NULL);",
        f"INSERT INTO collection_members VALUES({hx(u(QUICK))}, {hx(u(three))}, 0, 16);",
        f"INSERT INTO library_undo_entries VALUES('undo', 3, 'op', {hx(u(op_id(16)))});",
    ]
    # 17: photo 2 leaves "Best"; 18: the Library undo of that (it returns at position 1).
    lines += library_op(17, "collection.remove", {"collection": BEST}, "Remove from Collection “Best” (1 Photo)", items=[(two, "applied", 1)])
    lines += [
        f"DELETE FROM collection_members WHERE collection_id = {hx(u(BEST))} AND variant_id = {hx(u(two))};",
        f"INSERT INTO library_undo_entries VALUES('undo', 4, 'op', {hx(u(op_id(17)))});",
    ]
    lines += library_op(18, "undo", {"collection": BEST}, "Undo Remove from Collection “Best” (1 Photo)", items=[(two, "reverted", 1)],
                        source=op_id(17))
    lines += [
        f"INSERT INTO collection_members VALUES({hx(u(BEST))}, {hx(u(two))}, 1, 18);",
        f"DELETE FROM library_undo_entries WHERE stack = 'undo' AND entry_id = {hx(u(op_id(17)))};",
        f"INSERT INTO library_undo_entries VALUES('redo', 0, 'op', {hx(u(op_id(17)))});",
    ]
    # 19: Remove from Catalog of photo 3 (clears the redo list again).
    lines += library_op(19, "catalog.remove", {}, "Remove from Catalog (1 Photo)", items=[(three, "applied", None)])
    lines += [
        f"INSERT INTO removed_variants VALUES({hx(u(three))}, {hx(u(op_id(19)))});",
        "DELETE FROM library_undo_entries WHERE stack = 'redo';",
        f"INSERT INTO library_undo_entries VALUES('undo', 4, 'op', {hx(u(op_id(19)))});",
    ]
    # 20: "Best" becomes the target collection (a setting, not an undo step).
    lines += library_op(20, "collection.setTarget", {"collection": BEST, "target": BEST}, "Set Target Collection “Best”", outcome="applied")
    lines += [f"INSERT INTO library_settings VALUES(1, {hx(u(BEST))});"]
    # 21–22: the folder `synthetic` renamed to `renamed` (journal, then the catalog step).
    rename = "f0000000-0000-4000-8000-000000000021"
    begin = canonical({"action": "folder.rename", "folderOp": rename, "from": "synthetic", "root": ROOT, "to": "renamed"})
    finish = canonical({"action": "folder.finish", "folderOp": rename, "rewrites": 3, "rewritesDigest": hashlib.sha256(b"rewrites").hexdigest(),
                        "state": "completed"})
    lines += [
        f"INSERT INTO commands VALUES({hx(u(command(21)))}, 21, 'folder.rename', {hx(begin)}, "
        f"{hx(canonical({'folderOp': rename, 'rewritten': 0, 'sequence': 21, 'state': 'pending'}))});",
        f"INSERT INTO folder_ops VALUES({hx(u(rename))}, {hx(u(command(21)))}, {hx(u(ROOT))}, 'synthetic', 'renamed', 'pending', 3);",
        f"INSERT INTO commands VALUES({hx(u(command(22)))}, 22, 'folder.finish', {hx(finish)}, "
        f"{hx(canonical({'folderOp': rename, 'rewritten': 3, 'sequence': 22, 'state': 'completed'}))});",
    ]
    for index, location in enumerate(LOCATIONS):
        path = "renamed/IMG_000%d.CR3" % (index + 1)
        key = hashlib.sha256(b"TEST-VOLUME\0/synthetic-source/" + path.encode()).digest()
        lines.append(f"UPDATE asset_locations SET relative_path = {text(path)}, location_key = {hx(key)} WHERE location_id = {hx(u(location))};")
    lines.append(f"UPDATE folder_ops SET state = 'completed' WHERE folder_op_id = {hx(u(rename))};")
    # 23–24: a new, empty subfolder.
    create = "f0000000-0000-4000-8000-000000000023"
    begin = canonical({"action": "folder.create", "folderOp": create, "from": "", "root": ROOT, "to": "renamed/new"})
    finish = canonical({"action": "folder.finish", "folderOp": create, "rewrites": 0, "rewritesDigest": hashlib.sha256(b"").hexdigest(),
                        "state": "completed"})
    lines += [
        f"INSERT INTO commands VALUES({hx(u(command(23)))}, 23, 'folder.create', {hx(begin)}, "
        f"{hx(canonical({'folderOp': create, 'rewritten': 0, 'sequence': 23, 'state': 'pending'}))});",
        f"INSERT INTO folder_ops VALUES({hx(u(create))}, {hx(u(command(23)))}, {hx(u(ROOT))}, '', 'renamed/new', 'pending', 0);",
        f"INSERT INTO commands VALUES({hx(u(command(24)))}, 24, 'folder.finish', {hx(finish)}, "
        f"{hx(canonical({'folderOp': create, 'rewritten': 0, 'sequence': 24, 'state': 'completed'}))});",
        f"INSERT INTO catalog_folders VALUES({hx(u(ROOT))}, 'renamed/new', 24);",
        f"UPDATE folder_ops SET state = 'completed' WHERE folder_op_id = {hx(u(create))};",
        "UPDATE catalog_info SET schema_version = 8, min_reader = 1, min_writer = 8, committed_sequence = 24 WHERE singleton = 1;",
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
              for table in ("collections", "collection_members", "library_ops", "library_op_items", "removed_variants", "folder_ops",
                            "catalog_folders", "library_undo_entries", "commands")]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    lists = connection.execute("SELECT stack, position, entry_kind FROM library_undo_entries ORDER BY stack, position").fetchall()
    connection.close()
    expected_lists = [("undo", 0, "batch"), ("undo", 1, "op"), ("undo", 2, "op"), ("undo", 3, "op"), ("undo", 4, "op")]
    if problems or integrity != "ok" or counts != [3, 3, 7, 6, 1, 2, 1, 5, 24] or version != (8, 1, 8, 24) or lists != expected_lists:
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts} version={version} lists={lists}")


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
