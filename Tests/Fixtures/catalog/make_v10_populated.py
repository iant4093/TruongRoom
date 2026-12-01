#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v10-populated.sql (S20 brief section 4.1): a synthetic catalog as an
S20c build (schema 10; dispatched as 11) leaves it, for the next slice's migration test (v10 → vNext)
and for the independent verifier's own regression (V104–V107 must pass on it).

Rehearsal: it is v8-populated.sql (S19b's, dispatched as v9) migrated exactly as S19c's v9 and S20c's
v10 migrations do (the DDL from the Swift markers; S20c's v10
which backfills `created_sequence` and `baseline_revision`), plus the rows the S20c commands write,
in sequence order:

  25  variant.createCopy  a virtual copy "Copy 1" of photo 1 (its Saved head copied, flag unflagged,
                          its rating and label kept); photo 1 was not stacked, so a new expanded
                          stack holds photo 1 and the copy
  26  stack.group         photos 1 and 2 grouped (top photo 1); the copy's stack is absorbed:
                          the new collapsed stack is [photo 1, photo 2, Copy 1]
  27  stack.setCollapsed  that stack expanded (a setting, not an undo step)
  28  variant.rename      "Copy 1" renamed "B&W"
  29  library.undo        of the rename (the copy is "Copy 1" again; the rename is on the redo list)

The Library lists end as undo = [rating batch, Trips, Best, quick add, remove from catalog, create
copy, group] and redo = [rename]. Synthetic IDs, hashes and paths only; nothing private.

  make_v10_populated.py [--check]
"""
import argparse
import json
import os
import sqlite3
import sys
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
from build_golden_schema import REGISTERED, extract_ddl  # noqa: E402

SOURCE = os.path.join(HERE, "v8-populated.sql")
OUT = os.path.join(HERE, "v10-populated.sql")
# This fixture stays at schema 10 when later migrations are registered (a vN-populated fixture is
# the catalog an N build leaves): the steps after its v8 source are S19c's v9 and S20c's v10.
STEPS = (9, 10)
CURRENT = STEPS[-1]
assert all(step in REGISTERED for step in STEPS)
ONE = "50000000-0000-4000-8000-000000000001"
TWO = "50000000-0000-4000-8000-000000000002"
COPY = "51000000-0000-4000-8000-000000000025"
COPY_REVISION = "64000000-0000-4000-8000-000000000025"
COPY_EVENT = "65000000-0000-4000-8000-000000000025"
FIRST_STACK = "5a000000-0000-4000-8000-000000000025"
GROUP_STACK = "5a000000-0000-4000-8000-000000000026"
ASSET_ONE = "40000000-0000-4000-8000-000000000001"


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


def library_op(sequence, kind, payload, label, items=(), source=None, outcome=None, subject=None, created=None, copies=None):
    """The command, `library_ops` row and item rows of a one-chunk op, as the app writes them."""
    op = op_id(sequence)
    command_kind = {"undo": "library.undo", "redo": "library.redo", "variant.create": "variant.createCopy"}.get(kind, kind)
    payload = dict(payload, v=1, chunks=1)
    result = {"opID": op, "chunkIndex": 0, "sequence": sequence,
              "items": [{"itemIndex": index, "variantID": variant, "status": status} for index, (variant, status, _) in enumerate(items)]}
    if outcome is not None:
        result["outcome"] = outcome
    if created is not None:
        result["created"] = created
    intent_items = []
    for index, (variant, _, _) in enumerate(items):
        item = {"index": index, "variant": variant}
        if copies:
            item["copy"] = copies[index]
        intent_items.append(item)
    intent = {"action": command_kind, "chunk": {"count": 1, "index": 0}, "items": intent_items, "label": label, "op": op, "payload": payload,
              "targetCount": len(items)}
    if source is not None:
        intent["source"] = source
    lines = [
        f"INSERT INTO commands VALUES({hx(u(command(sequence)))}, {sequence}, {text(command_kind)}, {hx(canonical(intent))}, {hx(canonical(result))});",
        f"INSERT INTO library_ops VALUES({hx(u(op))}, {hx(u(command(sequence)))}, {text(kind)}, {hx(u(subject)) if subject else 'NULL'}, "
        f"{hx(canonical(payload))}, {len(items)}, {hx(u(source)) if source else 'NULL'}, {text(label)});",
    ]
    for index, (variant, status, position) in enumerate(items):
        lines.append(f"INSERT INTO library_op_items VALUES({hx(u(op))}, {index}, {hx(u(variant))}, {hx(u(command(sequence)))}, {text(status)}, "
                     f"{'NULL' if position is None else position});")
    return lines


def stack_rows(stack, members, collapsed, created):
    lines = [f"INSERT INTO stacks VALUES({hx(u(stack))}, 'folder', X'', {1 if collapsed else 0}, {created});"]
    for position, member in enumerate(members):
        lines.append(f"INSERT INTO stack_members VALUES({hx(u(stack))}, X'', {hx(u(member))}, {position});")
    return lines


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v9 = handle.read()
    body = [line for line in v9.splitlines() if not line.startswith("--")]
    assert body[-2:] == ["COMMIT;", "PRAGMA foreign_keys = ON;"], "v8-populated.sql must end with COMMIT and the pragma"
    # The source head of photo 1, read from the v9 fixture itself (its recipe bytes are copied verbatim).
    base = sqlite3.connect(":memory:")
    base.executescript(v9)
    head, graph, recipe_version, recipe, recipe_hash, rating, label = base.execute(
        "SELECT r.revision_id, r.graph_version, r.recipe_version, r.recipe, r.recipe_hash, r.rating, r.color_label FROM variants v "
        "JOIN revisions r ON r.revision_id = v.head_revision WHERE v.variant_id = ?", (u(ONE),)).fetchone()
    base.close()
    head_text = str(uuid.UUID(bytes=head))
    body = body[:-2]
    lines = [
        "-- Synthetic populated v10 catalog (S20 brief section 4.1). Written by",
        "-- Tests/Fixtures/catalog/make_v10_populated.py from v8-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. An S20c (v10) build opens it writable;",
        "-- a later build's migration must keep every row (the virtual copy, its revision, history and",
        "-- stack rows, the stack ops and the Library lists).",
    ] + body
    # S19c's v9, then S20c's v10 (dispatched as v10 and v11).
    for version in STEPS:
        lines.append(extract_ddl(version).strip())
        lines += [f"INSERT INTO grdb_migrations VALUES('v{version}');"]
    # 25: the virtual copy of photo 1.
    request = {"event": COPY_EVENT, "revision": COPY_REVISION, "source": ONE, "stack": FIRST_STACK}
    # Rehearsal: S19c's descriptive column exists below S20c's migration now, so the copy inherits it.
    created = [{"descriptiveCopied": True, "itemIndex": 0, "joinedCollection": False, "label": "Copy 1", "revision": COPY_REVISION,
                "source": ONE, "sourceRevision": head_text, "stack": FIRST_STACK, "stackPosition": 1, "variant": COPY}]
    lines += library_op(25, "variant.create", {"variant": COPY}, "Create Virtual Copy", items=[(COPY, "applied", None)], subject=COPY,
                        created=created, copies=[request])
    lines += [
        f"INSERT INTO variants(variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant, copy_of_revision, "
        f"baseline_revision) SELECT {hx(u(COPY))}, asset_id, {hx(u(COPY_REVISION))}, 0, 'Copy 1', 25, variant_id, head_revision, baseline_revision "
        f"FROM variants WHERE variant_id = {hx(u(ONE))};",
        f"INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, recipe_hash, "
        f"pick, rating, color_label) VALUES({hx(u(COPY_REVISION))}, {hx(u(COPY))}, NULL, {hx(u(command(25)))}, 25, {graph}, {recipe_version}, "
        f"{hx(recipe)}, {hx(recipe_hash)}, 0, {rating}, {text(label)});",
        f"INSERT INTO revision_artifacts(revision_id, artifact_hash, role) SELECT {hx(u(COPY_REVISION))}, artifact_hash, role FROM revision_artifacts "
        f"WHERE revision_id = {hx(head)};",
        f"INSERT INTO history_events VALUES({hx(u(COPY_EVENT))}, {hx(u(COPY))}, {hx(u(command(25)))}, 25, NULL, {hx(u(COPY_REVISION))}, "
        "'variant.create', 'Virtual Copy of IMG_0001.CR3');",
    ]
    lines += stack_rows(FIRST_STACK, [ONE, COPY], collapsed=False, created=25)
    lines += ["DELETE FROM library_undo_entries WHERE stack = 'redo';",
              f"INSERT INTO library_undo_entries VALUES('undo', 5, 'op', {hx(u(op_id(25)))});"]
    # 26: photos 1 and 2 grouped (top 1); the copy's stack is absorbed.
    first = {"collapsed": False, "kind": "folder", "members": [ONE, COPY], "stack": FIRST_STACK}
    group = {"collapsed": True, "kind": "folder", "members": [ONE, TWO, COPY], "stack": GROUP_STACK}
    lines += library_op(26, "stack.group", {"beforeStacks": [first], "stacks": [group]}, "Group into Stack (3 Photos)", outcome="applied")
    lines += [f"DELETE FROM stack_members WHERE stack_id = {hx(u(FIRST_STACK))};", f"DELETE FROM stacks WHERE stack_id = {hx(u(FIRST_STACK))};"]
    lines += stack_rows(GROUP_STACK, [ONE, TWO, COPY], collapsed=True, created=26)
    lines += [f"INSERT INTO library_undo_entries VALUES('undo', 6, 'op', {hx(u(op_id(26)))});"]
    # 27: expanded (a durable view state; no list entry).
    lines += library_op(27, "stack.setCollapsed", {"stack": GROUP_STACK, "collapsed": False}, "Expand Stack", outcome="applied", subject=GROUP_STACK)
    lines += [f"UPDATE stacks SET collapsed = 0 WHERE stack_id = {hx(u(GROUP_STACK))};"]
    # 28: the copy renamed "B&W"; 29: its Library undo.
    lines += library_op(28, "variant.rename", {"variant": COPY, "name": "B&W", "beforeName": "Copy 1"}, "Rename Virtual Copy “Copy 1” to “B&W”",
                        outcome="applied", subject=COPY)
    lines += [f"UPDATE variants SET label = 'B&W' WHERE variant_id = {hx(u(COPY))};",
              f"INSERT INTO library_undo_entries VALUES('undo', 7, 'op', {hx(u(op_id(28)))});"]
    lines += library_op(29, "undo", {"variant": COPY, "outcome": "reverted"}, "Undo Rename Virtual Copy “Copy 1” to “B&W”", outcome="reverted",
                        source=op_id(28), subject=COPY)
    lines += [
        f"UPDATE variants SET label = 'Copy 1' WHERE variant_id = {hx(u(COPY))};",
        f"DELETE FROM library_undo_entries WHERE stack = 'undo' AND entry_id = {hx(u(op_id(28)))};",
        f"INSERT INTO library_undo_entries VALUES('redo', 0, 'op', {hx(u(op_id(28)))});",
        f"UPDATE catalog_info SET schema_version = {CURRENT}, min_reader = 1, min_writer = {CURRENT}, committed_sequence = 29 WHERE singleton = 1;",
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
              for table in ("variants", "stacks", "stack_members", "library_ops", "library_op_items", "commands")]
    unset = connection.execute("SELECT count(*) FROM variants WHERE baseline_revision IS NULL OR created_sequence = 0").fetchone()[0]
    order = [str(uuid.UUID(bytes=v)) for (v,) in connection.execute(
        "SELECT v.variant_id FROM variants v WHERE v.asset_id = ? ORDER BY v.created_sequence, v.variant_id", (u(ASSET_ONE),))]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    lists = connection.execute("SELECT stack, position, entry_kind FROM library_undo_entries ORDER BY stack, position").fetchall()
    connection.close()
    expected_lists = [("redo", 0, "op")] + [("undo", n, "batch" if n == 0 else "op") for n in range(7)]
    if problems or integrity != "ok" or counts != [4, 1, 3, 12, 7, 29] or unset or order != [ONE, COPY] or version != (CURRENT, 1, CURRENT, 29) \
            or lists != expected_lists:
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} counts={counts} unset={unset} order={order} "
                         f"version={version} lists={lists}")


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
