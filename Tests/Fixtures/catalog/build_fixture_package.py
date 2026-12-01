#!/usr/bin/env python3
"""Builds synthetic catalog packages for refusal tests (S02/S03 real use and package tests).

  build_fixture_package.py --kind future|v1-populated|v2-populated|v3-populated|v4-populated|v5-populated|v6-populated|v7-populated|v8-populated|v9-populated|v10-populated|v11-populated|v12-populated|v13-populated|v14-populated|export-blocked-heads|corrupt|foreign --output <dir>/<Name>.trcat

Kinds:
  future        database from future-schema.sql (schema 999, min_reader 1, min_writer 999)
  v1-populated  database from v1-populated.sql (an S02-era schema 1 catalog with one photo)
  v2-populated  database from v2-populated.sql (an S03/S04-era schema 2 catalog with three photos)
  v3-populated  database from v3-populated.sql (an S05-era schema 3 catalog: edits, undo, a snapshot)
  v4-populated  database from v4-populated.sql (an S05a-era schema 4 catalog: plus a rating batch; S05b)
  v5-populated  database from v5-populated.sql (an S05b-era schema 5 catalog: plus an interrupted import and a backup run; S06)
  v6-populated  database from v6-populated.sql (an S06-era schema 6 catalog: plus an output root and a completed export job; S07)
  v7-populated  database from v7-populated.sql (an S07-era schema 7 catalog: plus an undone label batch, so both Library lists hold an entry; S19b, S19c)
  v8-populated  database from v8-populated.sql (an S19b-era schema 8 catalog: collections, Library ops, a tombstone, the folder journal)
  v9-populated  database from v9-populated.sql (schema 9: v8-populated after the S19c migration alone; no keyword or descriptive row)
  v10-populated database from v10-populated.sql (an S20c-era schema 10 catalog: a virtual copy, a stack, their ops)
  v11-populated database from v11-populated.sql (schema 11: v10-populated after the S19d migration alone)
  v12-populated database from v12-populated.sql (schema 12: v11-populated after the S22b migration alone)
  v13-populated database from v13-populated.sql (schema 13: v12-populated after the S23b migration alone)
  v14-populated database from v14-populated.sql (schema 14: v13-populated after the S23c migration alone)
  export-blocked-heads
                database from export-blocked-heads.sql (current schema: an unknown-operation head and an accepted-artifact head; S06)
  corrupt    catalog.sqlite is 4096 deterministic non-SQLite bytes
  foreign    a valid SQLite database that is not a TruongRoom catalog (application_id 0)

Every package gets the document 26 layout (catalog.lock, manifest, artifacts/, staging/,
recovery/). Output must be inside the repository's TestWork/ folder and must not exist.
Prints the SHA-256 of every file it wrote so a test can prove the app changed nothing.
"""

import argparse
import hashlib
import json
import os
import sqlite3
import uuid
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
FIXTURE_CATALOG_ID = "00112233-4455-6677-8899-aabbccddeeff"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--kind", required=True, choices=["future", "v1-populated", "v2-populated", "v3-populated", "v4-populated", "v5-populated", "v6-populated",
                                                        "v7-populated", "v8-populated", "v9-populated", "v10-populated", "v11-populated", "v12-populated",
                                                        "v13-populated", "v14-populated",
                                                        "export-blocked-heads",
                                                        "corrupt", "foreign"])
    parser.add_argument("--output", required=True)
    args = parser.parse_args()

    package = os.path.abspath(args.output)
    # TR_DATA_ROOT: a git worktree's runs write into the main project folder's TestWork (S05a).
    testwork = os.path.join(os.path.abspath(os.environ.get("TR_DATA_ROOT", REPO_ROOT)), "TestWork") + os.sep
    if not package.startswith(testwork):
        parser.error("output must be inside the repository's TestWork/ folder")
    if not package.endswith(".trcat"):
        parser.error("output must end in .trcat")
    if os.path.lexists(package):
        parser.error("output already exists; refusing to replace it")

    catalog_id = FIXTURE_CATALOG_ID
    os.makedirs(package)
    for name in ("artifacts", "staging", "recovery"):
        os.mkdir(os.path.join(package, name))
    open(os.path.join(package, "catalog.lock"), "wb").close()
    database = os.path.join(package, "catalog.sqlite")

    if args.kind in ("future", "v1-populated", "v2-populated", "v3-populated", "v4-populated", "v5-populated", "v6-populated", "v7-populated", "v8-populated",
                     "v9-populated", "v10-populated", "v11-populated", "v12-populated", "v13-populated", "v14-populated",
                     "export-blocked-heads"):
        script_name = {"future": "future-schema.sql", "v1-populated": "v1-populated.sql", "v2-populated": "v2-populated.sql",
                       "v3-populated": "v3-populated.sql", "v4-populated": "v4-populated.sql", "v5-populated": "v5-populated.sql", "v6-populated": "v6-populated.sql",
                       "v7-populated": "v7-populated.sql", "v8-populated": "v8-populated.sql", "v9-populated": "v9-populated.sql",
                       "v10-populated": "v10-populated.sql", "v11-populated": "v11-populated.sql", "v12-populated": "v12-populated.sql",
                       "v13-populated": "v13-populated.sql", "v14-populated": "v14-populated.sql",
                       "export-blocked-heads": "export-blocked-heads.sql"}[args.kind]
        with open(os.path.join(HERE, script_name), "r", encoding="utf-8") as handle:
            script = handle.read()
        connection = sqlite3.connect(database, isolation_level=None)
        connection.executescript(script)
        # The manifest names the database's own catalog ID (v1-populated.sql has its own).
        row = connection.execute("SELECT catalog_id FROM catalog_info").fetchone()
        connection.close()
        if row and isinstance(row[0], bytes) and len(row[0]) == 16:
            catalog_id = str(uuid.UUID(bytes=row[0]))
    elif args.kind == "corrupt":
        with open(database, "wb") as handle:
            handle.write(bytes((i * 37 + 11) % 256 for i in range(4096)))
    else:
        connection = sqlite3.connect(database, isolation_level=None)
        connection.executescript("PRAGMA journal_mode = WAL; CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT);")
        connection.close()

    manifest = {"catalogID": catalog_id, "format": "app.truongroom.catalog", "layoutVersion": 1}
    with open(os.path.join(package, "catalog-manifest.json"), "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=2, sort_keys=True)

    hashes = {}
    for root, _, files in os.walk(package):
        for name in sorted(files):
            path = os.path.join(root, name)
            with open(path, "rb") as handle:
                hashes[os.path.relpath(path, package)] = hashlib.sha256(handle.read()).hexdigest()
    print(json.dumps({"package": os.path.relpath(package, REPO_ROOT), "kind": args.kind, "sha256": hashes}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
