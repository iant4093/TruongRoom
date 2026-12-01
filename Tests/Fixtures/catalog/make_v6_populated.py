#!/usr/bin/env python3
"""Writes Tests/Fixtures/catalog/v6-populated.sql (S07 brief section 3, C7-17; restore allow-list per
version): a synthetic catalog as an S06 build (schema 6) leaves it. It is v5-populated.sql migrated
exactly as the app's v6 migration does (the v6 DDL from the Swift markers, in the same transaction:
`jobs` rebuilt with the open, bounded `kind`), plus content the v7 step must leave untouched: one
output root and one completed export job with two items (one succeeded with its facts, one failed
with an outcome code) and its `export.enqueue` command. Synthetic IDs, hashes, bookmark bytes and
names only; nothing private.

  make_v6_populated.py [--check]

Expected behavior of an S07 (v7) build: writable open refused (unsupportedOperation /
migrationRequiresBackup) with the bytes unchanged until the verified-backup migration; read-only
open allowed; the migrator on a copy reaches schema 7 with every row intact (v7 only adds the
preview-build tables and their triggers); a backup database of this version passes the restore
allow-list (`BackupSchemaGuard.restorableVersions[6]`).
"""
import argparse
import hashlib
import json
import os
import sqlite3
import sys
import unicodedata
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
from build_golden_schema import extract_ddl  # noqa: E402

SOURCE = os.path.join(HERE, "v5-populated.sql")
OUT = os.path.join(HERE, "v6-populated.sql")


def u(text):
    return uuid.UUID(text).bytes


def hx(data):
    return "X'" + data.hex().upper() + "'"


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def sql_text(value):
    return "'" + value.replace("'", "''") + "'"


def facts(text):
    """Head revision, head recipe hash and source hash of every variant, plus the committed sequence."""
    connection = sqlite3.connect(":memory:")
    connection.executescript(text)
    rows = connection.execute(
        """SELECT v.variant_id, v.head_revision, r.recipe_hash, a.source_hash FROM variants v
           JOIN revisions r ON r.revision_id = v.head_revision JOIN assets a ON a.asset_id = v.asset_id
           ORDER BY v.variant_id"""
    ).fetchall()
    sequence = connection.execute("SELECT committed_sequence FROM catalog_info").fetchone()[0]
    connection.close()
    return rows, sequence


def build():
    with open(SOURCE, encoding="utf-8") as handle:
        v5 = handle.read()
    variants, sequence = facts(v5)
    body = [line for line in v5.splitlines() if not line.startswith("--")]
    assert body[-1] == "COMMIT;", "v5-populated.sql must end with COMMIT"
    body = body[:-1]
    # The v6 step rebuilds `jobs` (other tables reference it), which GRDB runs with foreign keys off
    # outside the transaction and `foreign_key_check` before COMMIT. A loader whose connection has
    # foreign keys on (GRDB's default, the package tests) needs the same; the setting is per
    # connection and nothing of it is stored in the file.
    begin = body.index("BEGIN;")
    body = body[:begin] + ["PRAGMA foreign_keys = OFF;"] + body[begin:]
    lines = [
        "-- Synthetic populated v6 catalog (S07: v6 → v7 migration, restore allow-list per version). Written by",
        "-- Tests/Fixtures/catalog/make_v6_populated.py from v5-populated.sql; do not edit by hand.",
        "-- Synthetic IDs, hashes, bookmark bytes and names only; nothing private. Expected behavior of an S07",
        "-- (v7) build: writable open refused (migrationRequiresBackup) with the bytes unchanged; read-only",
        "-- open allowed; the verified-backup migration reaches schema 7 with every row intact.",
    ] + body
    lines.append(extract_ddl(6).strip())
    sequence += 1
    job = "21000000-0000-4000-8000-000000000001"
    enqueue = "35000000-0000-4000-8000-000000000001"
    root = "80000000-0000-4000-8000-000000000001"
    settings = {"bitDepth": 8, "collision": "createUnique", "colorProfile": "srgb-iec61966-2.1", "compression": "none",
                "metadataPolicy": "copyrightAndCapture", "naming": "{originalStem}", "quality": 90, "resize": "original",
                "sharpening": "none"}
    items = variants[:2]
    manifest = canonical([{"recipeHash": recipe.hex(), "variantID": str(uuid.UUID(bytes=variant))} for variant, _, recipe, _ in items])
    intent = canonical({
        "destinationName": "Synthetic Exports", "destinationRootID": root, "format": "jpeg", "jobID": job, "outputCount": 2,
        "recipeChoice": "currentSaved", "schema": 1, "settings": settings, "targetCount": 2,
        "targetManifestHash": hashlib.sha256(manifest).hexdigest(),
    })
    settings_hash = hashlib.sha256(canonical(settings)).digest()
    lines += [
        f"INSERT INTO commands VALUES({hx(u(enqueue))}, {sequence}, 'export.enqueue', {hx(intent)}, {hx(canonical({'jobID': job}))});",
        f"INSERT INTO output_roots VALUES({hx(u(root))}, 'chosenFolder', NULL, {hx(b'synthetic-bookmark')}, NULL, 'Synthetic Exports', {sequence});",
        f"INSERT INTO jobs VALUES({hx(u(job))}, 'export', 'completed', 0, {hx(intent)}, {hx(hashlib.sha256(intent).digest())}, 0, {sequence}, "
        f"{hx(u(enqueue))}, NULL, 0, 1);",
    ]
    provenance = canonical({"decoderVersion": "8", "encoder": "imageio.jpeg", "graphVersion": 1, "providerID": "apple.cirawfilter"})
    for index, (variant, revision, recipe, source) in enumerate(items):
        name = f"IMG_000{index + 1}.jpg"
        key = hashlib.sha256(unicodedata.normalize("NFC", name).casefold().encode()).digest()
        token = u(f"81000000-0000-4000-8000-00000000000{index + 1}")
        source = source or hashlib.sha256(f"synthetic source {index}".encode()).digest()
        dependency = hashlib.sha256(canonical({"artifactHashes": [], "graphVersion": 1, "providerID": "apple.cirawfilter",
                                               "recipeHash": recipe.hex(), "sourceHash": source.hex()})).digest()
        common = (f"INSERT INTO job_items VALUES({hx(u(job))}, {index}, 'exportOutput', {hx(token)}, {hx(variant)}, {hx(revision)}, "
                  f"{hx(recipe)}, {hx(source)}, {hx(dependency)}, 0, {hx(settings_hash)}, {hx(u(root))}, NULL, {sql_text(name)}, {hx(key)}, NULL, ")
        if index == 0:
            output = hashlib.sha256(b"synthetic output 0").digest()
            lines.append(common + f"'succeeded', 0, {hx(output)}, 4096, 64, 48, 8, {hx(provenance)}, NULL, NULL);")
        else:
            lines.append(common + "'failed', 0, NULL, NULL, NULL, NULL, NULL, NULL, 'sourceUnavailable', 'offline');")
    lines.append(f"UPDATE catalog_info SET schema_version = 6, min_reader = 1, min_writer = 6, committed_sequence = {sequence} WHERE singleton = 1;")
    lines.append("INSERT INTO grdb_migrations VALUES('v6');")
    lines.append("COMMIT;")
    return "\n".join(lines) + "\n"


def validate(text):
    # The v6 step rebuilds `jobs` with foreign keys off (as GRDB's deferred checks run it); the
    # check afterwards is the same `foreign_key_check` the migration runs before COMMIT.
    connection = sqlite3.connect(":memory:")
    connection.execute("PRAGMA foreign_keys = ON")   # as GRDB opens it; the script turns them off itself
    connection.executescript(text)
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    version = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    kinds = connection.execute("SELECT kind, count(*) FROM jobs GROUP BY kind ORDER BY kind").fetchall()
    items = connection.execute("SELECT state, count(*) FROM job_items GROUP BY state ORDER BY state").fetchall()
    connection.close()
    if problems or integrity != "ok" or version != (6, 1, 6, 12) or kinds != [("export", 1), ("import", 2)] \
            or items != [("failed", 1), ("succeeded", 1)]:
        raise SystemExit(f"fixture invalid: fk={problems} integrity={integrity} version={version} kinds={kinds} items={items}")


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
