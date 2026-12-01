#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/export-blocked-heads.sql (S06 brief sections 2.3 and 3.6; T8, RU-8):
a current-schema catalog whose Saved heads S06 must refuse to export, never rendering the baseline instead.

It is v5-populated.sql migrated to the current schema exactly as every later registered migration
does (the DDL from the Swift markers: v6, v7, v8, v9 and v10), so the fixture opens writable
without a migration prompt, plus
two edits made "by a newer build":
- photo 1's head has an operation this build does not know (`dehaze` version 1): the strict
  decoder rejects it as unsupported → "Unsupported edit" (`unsupportedOperation`);
- photo 2's head carries an `acceptedArtifacts` entry (a mask artifact row, no S06 operator applies
  it; C6-12) → "Unsupported edit" (`unsupportedOperation`).
Photo 3 stays exportable (a plain head). Each synthetic edit keeps its base's provider configuration
(a pinned decoder stays pinned: no command but a decoder upgrade changes a pin, V146).
Synthetic IDs, hashes and paths only; nothing private.

  make_export_blocked_heads.py [--check]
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
from build_golden_schema import extract_ddl, registered_versions  # noqa: E402

# Every registered migration after v5, in order (the fixture is always a current-schema catalog).
LATER = [version for version in registered_versions() if version > 5]
CURRENT = LATER[-1]

SOURCE = os.path.join(HERE, "v5-populated.sql")
OUT = os.path.join(HERE, "export-blocked-heads.sql")


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def heads(text):
    connection = sqlite3.connect(":memory:")
    connection.executescript(text)
    rows = {str(uuid.UUID(bytes=v)): (r, g) for v, r, g in connection.execute("SELECT variant_id, head_revision, generation FROM variants")}
    sequence = connection.execute("SELECT committed_sequence FROM catalog_info").fetchone()[0]
    # The provider configuration of each head: an edit keeps its base's decoder pin (S04b, V146).
    providers = {str(uuid.UUID(bytes=v)): json.loads(recipe)["providerConfig"] for v, recipe in connection.execute(
        "SELECT v.variant_id, r.recipe FROM variants v JOIN revisions r ON r.revision_id = v.head_revision")}
    connection.close()
    return rows, sequence, providers


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v5 = handle.read()
    current, sequence, providers = heads(v5)
    body = [line for line in v5.splitlines() if not line.startswith("--")]
    assert body[-1] == "COMMIT;", "v5-populated.sql must end with COMMIT"
    body = body[:-1]
    lines = [
        f"-- Synthetic schema-{CURRENT} catalog with export-blocked heads (S06 brief 3.6; T8, RU-8). Written by",
        "-- Tests/Fixtures/catalog/make_export_blocked_heads.py from v5-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes and paths only; nothing private. Photo 1: unknown operation; photo 2:",
        "-- an accepted artifact; photo 3: exportable.",
    ] + body
    for version in LATER:
        lines.append(extract_ddl(version).strip())
    edits = []
    artifact_hash = hashlib.sha256(b"synthetic mask artifact").digest()
    for index, variant, asset, recipe_extra in (
        (1, "50000000-0000-4000-8000-000000000001", "40000000-0000-4000-8000-000000000001",
         {"operations": [{"id": "dehaze", "params": {"amount": 0.25}, "version": 1}], "acceptedArtifacts": []}),
        (2, "50000000-0000-4000-8000-000000000002", "40000000-0000-4000-8000-000000000002",
         {"operations": [], "acceptedArtifacts": [{"formatID": "pealpha", "formatVersion": 1, "hash": artifact_hash.hex(), "role": "mask"}]}),
    ):
        sequence += 1
        head, generation = current[variant]
        command = f"34000000-0000-4000-8000-0000000000{index:02d}"
        revision = f"64000000-0000-4000-8000-0000000000{index:02d}"
        event = f"74000000-0000-4000-8000-0000000000{index:02d}"
        recipe = canonical({**recipe_extra, "graphVersion": 1, "maskRoots": [], "profileDependencies": [],
                            "providerConfig": providers[variant], "schemaVersion": 1,
                            "sourceAssetID": asset})
        digest = hashlib.sha256(recipe).digest()
        intent = canonical({"base": str(uuid.UUID(bytes=head)), "command": command, "newRevision": revision, "variant": variant,
                            "note": "synthetic edit from a newer build"})
        result = canonical({"generation": generation + 1, "recipeHash": digest.hex(), "revisionID": revision, "sequence": sequence})
        edits += [
            f"INSERT INTO commands VALUES({hx(u(command))}, {sequence}, 'edit.exposure', {hx(intent)}, {hx(result)});",
            f"INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, "
            f"recipe_hash, pick, rating, color_label) VALUES({hx(u(revision))}, {hx(u(variant))}, {hx(head)}, {hx(u(command))}, {sequence}, "
            f"1, 1, {hx(recipe)}, {hx(digest)}, 0, 0, 'none');",
            f"INSERT INTO history_events VALUES({hx(u(event))}, {hx(u(variant))}, {hx(u(command))}, {sequence}, {hx(head)}, {hx(u(revision))}, "
            f"'edit', 'Newer Edit');",
            f"UPDATE variants SET head_revision = {hx(u(revision))}, generation = {generation + 1} WHERE variant_id = {hx(u(variant))};",
            # A new edit clears the variant's redo stack, as the app's commit does (V36).
            f"DELETE FROM redo_entries WHERE variant_id = {hx(u(variant))};",
        ]
        if index == 2:
            edits += [
                f"INSERT INTO artifacts VALUES({hx(artifact_hash)}, 100, 'pealpha', 1, 1759309200);",
                f"INSERT INTO revision_artifacts VALUES({hx(u(revision))}, {hx(artifact_hash)}, 'mask');",
            ]
    lines += edits
    lines.append(f"UPDATE catalog_info SET schema_version = {CURRENT}, min_reader = 1, min_writer = {CURRENT}, "
                 f"committed_sequence = {sequence} WHERE singleton = 1;")
    for version in LATER:
        lines.append(f"INSERT INTO grdb_migrations VALUES('v{version}');")
    lines.append("COMMIT;")
    return "\n".join(lines) + "\n"


def validate(text):
    # The v6 step rebuilds `jobs` with foreign keys off (as GRDB's deferred checks run it); the
    # check afterwards is the same `foreign_key_check` the migration runs before COMMIT.
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = OFF")
    connection.executescript(text)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    version = connection.execute("SELECT schema_version, min_reader, min_writer FROM catalog_info").fetchone()
    kinds = connection.execute("SELECT kind, count(*) FROM jobs GROUP BY kind").fetchall()
    connection.close()
    if problems or integrity != "ok" or version != (CURRENT, 1, CURRENT) or kinds != [("import", 2)]:
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} version={version} kinds={kinds}")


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
