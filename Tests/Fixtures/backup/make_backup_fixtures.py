#!/usr/bin/env python3
"""Synthetic catalog backup sets for the restore and parser tests (S05b brief section 6, T3/I4).

  make_backup_fixtures.py --output <folder>   writes <folder>/<kind>/TruongRoom Backups/S05b Fixture <id>/sets/<set>/
                                              for every kind below and prints a JSON index
  make_backup_fixtures.py --seeds             (re)writes Tests/Fixtures/fuzz-seeds/backup-manifest/ (committed)

Kinds: `set-v1-valid` — a complete, verifiable v1 set of a current-schema (9) catalog built from
v4-populated.sql + the v5 DDL (DELETE journal, the seal, two 0444 PEALPHA artifacts referenced by an
`edit.artifacts` revision) — and its mutations, each of which a restore must refuse:
`manifest-duplicate-key`, `wrong-database-hash`, `missing-artifact`, `extra-file`, `partial-left`,
`schema-999`, `foreign-application-id`, `symlinked-artifact`, `manifest-newer-version`,
`list-hash-mismatch`. Everything is synthetic and committable (the generator, not its output, is
committed; the PEALPHA files are the document 30 golden fixtures). Output goes to the given folder
only. Standard library only.
"""

import argparse
import hashlib
import json
import os
import shutil
import sqlite3
import sys
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.abspath(os.path.join(HERE, ".."))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(FIXTURES, "catalog"))
from build_golden_schema import REGISTERED, extract_ddl  # noqa: E402

CATALOG_ID = "00112233-4455-6677-8899-aabbccddeeff"
BACKUP_ID = "b0000000-0000-4000-8000-0000000000b1"
SET_NAME = "20261001-120000Z-" + BACKUP_ID
CHAIN = "S05b Fixture " + CATALOG_ID
ARTIFACTS = [("v-257x259-ramp.pealpha", "mask.a"), ("v-260x258-base.pealpha", "mask.b")]
SEEDS = os.path.join(FIXTURES, "fuzz-seeds", "backup-manifest")
KINDS = ["set-v1-valid", "manifest-duplicate-key", "wrong-database-hash", "missing-artifact", "extra-file", "partial-left",
         "schema-999", "foreign-application-id", "symlinked-artifact", "manifest-newer-version", "list-hash-mismatch",
         # S05b review F4: hostile schemas and values (refused before any writable open).
         "hostile-trigger", "hostile-view", "oversized-value",
         # S05b review F1: a set as an exFAT volume leaves it (no 0444 modes, no links; recorded).
         "set-exfat-valid"]
VALID_KINDS = {"set-v1-valid", "set-exfat-valid"}
APFS_VOLUME = {"exclusiveRename": True, "format": "apfs", "fullFsync": True, "hardLinks": True, "journaled": True,
               "lockedFileModes": True}
EXFAT_VOLUME = {"exclusiveRename": False, "format": "exfat", "fullFsync": True, "hardLinks": False, "journaled": False,
                "lockedFileModes": False}


def u(text):
    return uuid.UUID(text).bytes


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def build_database(path, artifacts, mutate=None):
    """The current-schema catalog of the set (every registered migration after v4; DELETE journal: one self-contained file)."""
    connection = sqlite3.connect(path, isolation_level=None)
    with open(os.path.join(FIXTURES, "catalog", "v4-populated.sql"), encoding="utf-8") as handle:
        connection.executescript(handle.read())
    # Rehearsal: generic over the registered (contiguous) migrations, so a later migration needs no edit here.
    later = [version for version in REGISTERED if version > 4]
    current = REGISTERED[-1]
    connection.executescript("BEGIN;" + "".join(extract_ddl(version) for version in later)
                             + f"UPDATE catalog_info SET schema_version = {current}, min_reader = 1, min_writer = {current} WHERE singleton = 1; "
                             + "".join(f"INSERT INTO grdb_migrations VALUES('v{version}'); " for version in later) + "COMMIT;")
    # Photo 1 gets an `edit.artifacts` revision referencing the two masks (sequence 10).
    variant = "50000000-0000-4000-8000-000000000001"
    asset = "40000000-0000-4000-8000-000000000001"
    base = "61000000-0000-4000-8000-000000000001"
    revision = "63000000-0000-4000-8000-000000000001"
    command = "33000000-0000-4000-8000-00000000000a"
    event = "73000000-0000-4000-8000-00000000000a"
    accepted = sorted(({"formatID": "pealpha", "formatVersion": 1, "hash": digest, "role": role} for digest, _, role in artifacts),
                      key=lambda entry: (entry["hash"], entry["role"]))
    recipe = canonical({"acceptedArtifacts": accepted, "graphVersion": 1, "maskRoots": [],
                        "operations": [{"id": "exposure", "params": {"ev": 0.37}, "version": 1}], "profileDependencies": [],
                        "providerConfig": {"decoderSelection": "pinned", "decoderVersion": "8", "kind": "cameraRaw",
                                           "providerID": "apple.cirawfilter"},
                        "schemaVersion": 1, "sourceAssetID": asset})
    recipe_hash = hashlib.sha256(recipe).digest()
    intent = canonical({"action": "artifacts", "base": base, "command": command, "newRevision": revision, "variant": variant})
    result = canonical({"generation": 2, "osRawIdentity": None, "recipeHash": recipe_hash.hex(), "revisionID": revision, "sequence": 10})
    statements = [
        "BEGIN;",
        "UPDATE catalog_info SET committed_sequence = 10 WHERE singleton = 1;",
        f"INSERT INTO commands VALUES(X'{u(command).hex()}', 10, 'edit.artifacts', X'{intent.hex()}', X'{result.hex()}');",
        f"INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, recipe_hash) "
        f"VALUES(X'{u(revision).hex()}', X'{u(variant).hex()}', X'{u(base).hex()}', X'{u(command).hex()}', 10, 1, 1, X'{recipe.hex()}', "
        f"X'{recipe_hash.hex()}');",
        f"INSERT INTO history_events VALUES(X'{u(event).hex()}', X'{u(variant).hex()}', X'{u(command).hex()}', 10, X'{u(base).hex()}', "
        f"X'{u(revision).hex()}', 'edit', 'Mask');",
        f"UPDATE variants SET head_revision = X'{u(revision).hex()}', generation = 2 WHERE variant_id = X'{u(variant).hex()}';",
    ]
    for digest, length, role in artifacts:
        statements.append(f"INSERT OR IGNORE INTO artifacts VALUES(X'{digest}', {length}, 'pealpha', 1, 1759320000000);")
        statements.append(f"INSERT INTO revision_artifacts VALUES(X'{u(revision).hex()}', X'{digest}', '{role}');")
    statements.append("COMMIT;")
    connection.executescript("\n".join(statements))
    if mutate == "schema-999":
        connection.executescript("UPDATE catalog_info SET schema_version = 999, min_writer = 999; INSERT INTO grdb_migrations VALUES('v999');")
    if mutate == "foreign-application-id":
        connection.execute("PRAGMA application_id = 0")
    if mutate == "hostile-trigger":
        connection.executescript("CREATE TRIGGER restore_wipe AFTER UPDATE ON catalog_info BEGIN DELETE FROM history_events; END;")
    if mutate == "hostile-view":
        connection.executescript("CREATE VIEW restore_peek AS SELECT * FROM assets;")
    if mutate == "oversized-value":
        # A 2 MiB event kind written with CHECK constraints off: the schema is genuine, the row is not.
        connection.execute("PRAGMA ignore_check_constraints = ON")
        connection.execute("INSERT INTO catalog_events(event_id, kind, recorded_at_ms) VALUES(?, ?, 0)",
                           (bytes(range(16)), "x" * (2 * 1024 * 1024)))
        connection.execute("PRAGMA ignore_check_constraints = OFF")
    connection.execute("PRAGMA journal_mode = DELETE")
    problems = connection.execute("PRAGMA foreign_key_check").fetchall()
    integrity = connection.execute("PRAGMA integrity_check").fetchone()[0]
    info = connection.execute("SELECT schema_version, min_reader, min_writer, committed_sequence FROM catalog_info").fetchone()
    connection.close()
    if problems or (integrity != "ok" and mutate != "oversized-value"):
        raise SystemExit(f"fixture database invalid: {problems} {integrity}")
    # The source SQL runs in WAL mode; after the switch to DELETE SQLite can leave an unused -shm
    # (and an empty -wal) beside the closed file. A set holds one self-contained file (as the
    # app's copy does), so they are removed once the header says rollback journal.
    with open(path, "rb") as handle:
        header = handle.read(20)
    if header[18:20] != b"\x01\x01":
        raise SystemExit("fixture database is not in rollback-journal mode")
    for sidecar in ("-wal", "-shm"):
        if os.path.exists(path + sidecar):
            if sidecar == "-wal" and os.path.getsize(path + sidecar) != 0:
                raise SystemExit("fixture database left a non-empty write-ahead log")
            os.remove(path + sidecar)
    return info


def manifest_for(database, info, artifacts):
    with open(database, "rb") as handle:
        data = handle.read()
    hexes = sorted(digest for digest, _, _ in {(d, l, r) for d, l, r in artifacts})
    unique = {digest: length for digest, length, _ in artifacts}
    return {
        "app": {"build": "1", "version": "0.1.0"},
        "artifacts": {"copied": len(unique), "count": len(unique), "linked": 0,
                      "listSHA256": sha("\n".join(sorted(unique)).encode()), "totalBytes": sum(unique.values())},
        "backupID": BACKUP_ID,
        "createdAtUTC": "2026-10-01T12:00:00Z",
        "database": {"byteLength": len(data), "path": "catalog.sqlite", "sha256": sha(data)},
        "excluded": ["originals", "caches", "previews"],
        "format": "app.truongroom.catalog-backup",
        "formatVersion": 1,
        "originalsIncluded": False,
        "reason": "manual",
        "sourceCatalogID": CATALOG_ID,
        "sourceCatalogName": "S05b Fixture",
        "sourceCommittedSequence": info[3],
        "sourceMinReader": info[1],
        "sourceMinWriter": info[2],
        "sourceSchemaVersion": info[0],
        "volume": dict(APFS_VOLUME),
    }


def write_set(output, kind):
    chain = os.path.join(output, kind, "TruongRoom Backups", CHAIN)
    folder = os.path.join(chain, "sets", SET_NAME)
    os.makedirs(folder)
    for sub in ("staging", "trash"):
        os.makedirs(os.path.join(chain, sub))
    artifacts = []
    for name, role in ARTIFACTS:
        with open(os.path.join(FIXTURES, "artifacts", "pealpha", name), "rb") as handle:
            data = handle.read()
        artifacts.append((sha(data), len(data), role))
        target = os.path.join(folder, "artifacts", sha(data)[:2], sha(data))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as handle:
            handle.write(data)
        os.chmod(target, 0o644 if kind == "set-exfat-valid" else 0o444)
    database = os.path.join(folder, "catalog.sqlite")
    info = build_database(database, artifacts, mutate=kind)
    manifest = manifest_for(database, info, artifacts)
    if kind == "manifest-newer-version":
        manifest["formatVersion"] = 2
    if kind == "list-hash-mismatch":
        manifest["artifacts"]["listSHA256"] = "0" * 64
    if kind == "wrong-database-hash":
        manifest["database"]["sha256"] = "f" * 64
    if kind == "set-exfat-valid":
        manifest["volume"] = dict(EXFAT_VOLUME)
    text = canonical(manifest)
    if kind == "manifest-duplicate-key":
        text = text[:-1] + b',"reason":"manual"}'
    with open(os.path.join(folder, "backup-manifest.json"), "wb") as handle:
        handle.write(text)
    with open(database, "rb") as handle:
        seal = sha(handle.read())
    with open(os.path.join(folder, "catalog.sqlite.sha256"), "w", encoding="ascii") as handle:
        handle.write(manifest["database"]["sha256"] if kind == "wrong-database-hash" else seal)
    first = os.path.join(folder, "artifacts", artifacts[0][0][:2], artifacts[0][0])
    if kind == "missing-artifact":
        os.chmod(first, 0o644)
        os.remove(first)
    if kind == "extra-file":
        with open(os.path.join(folder, "notes.txt"), "w", encoding="utf-8") as handle:
            handle.write("not part of a set\n")
    if kind == "partial-left":
        with open(first + ".partial", "wb") as handle:
            handle.write(b"\0" * 16)
    if kind == "symlinked-artifact":
        os.chmod(first, 0o644)
        moved = os.path.join(output, kind, "elsewhere.pealpha")
        shutil.move(first, moved)
        os.symlink(moved, first)
    return {"kind": kind, "set": os.path.relpath(folder, output), "expect": "valid" if kind in VALID_KINDS else "refused",
            "databaseSHA256": seal, "artifacts": [digest for digest, _, _ in artifacts]}


def write_seeds():
    """Manifest seeds for the parser fuzzing (synthetic; committed)."""
    artifacts = [("a" * 64, 4120, "mask.a"), ("b" * 64, 5995, "mask.b")]
    base = {
        "app": {"build": "1", "version": "0.1.0"},
        "artifacts": {"copied": 1, "count": 2, "linked": 1, "listSHA256": "c" * 64, "totalBytes": 10115},
        "backupID": BACKUP_ID, "createdAtUTC": "2026-10-01T12:00:00Z",
        "database": {"byteLength": 4096, "path": "catalog.sqlite", "sha256": "d" * 64},
        "excluded": ["originals", "caches", "previews"], "format": "app.truongroom.catalog-backup", "formatVersion": 1,
        "originalsIncluded": False, "reason": "manual", "sourceCatalogID": CATALOG_ID, "sourceCatalogName": "S05b Fixture",
        "sourceCommittedSequence": 10, "sourceMinReader": 1, "sourceMinWriter": 5, "sourceSchemaVersion": 5,
        "volume": dict(APFS_VOLUME),
    }
    del artifacts
    os.makedirs(SEEDS, exist_ok=True)
    seeds = {"01-valid.json": canonical(base)}
    empty = json.loads(json.dumps(base))
    empty["artifacts"] = {"copied": 0, "count": 0, "linked": 0, "listSHA256": sha(b""), "totalBytes": 0}
    empty["reason"] = "preMigration"
    empty["sourceSchemaVersion"], empty["sourceMinWriter"] = 2, 2
    seeds["02-empty-premigration.json"] = canonical(empty)
    pretty = json.dumps(base, indent=2, sort_keys=False, ensure_ascii=False).encode()
    seeds["03-pretty-unsorted.json"] = pretty
    named = json.loads(json.dumps(base))
    named["sourceCatalogName"] = "Café été — 2026"
    seeds["04-unicode-name.json"] = json.dumps(named, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    seeds["05-duplicate-key.json"] = canonical(base)[:-1] + b',"reason":"manual"}'
    newer = json.loads(json.dumps(base))
    newer["formatVersion"] = 2
    seeds["06-newer-version.json"] = canonical(newer)
    counts = json.loads(json.dumps(base))
    counts["artifacts"]["linked"] = 5
    seeds["07-counts-disagree.json"] = canonical(counts)
    exfat = json.loads(json.dumps(base))
    exfat["volume"] = dict(EXFAT_VOLUME)
    exfat["artifacts"]["copied"], exfat["artifacts"]["linked"] = 2, 0
    seeds["08-exfat-volume.json"] = canonical(exfat)
    linked = json.loads(json.dumps(exfat))
    linked["artifacts"]["copied"], linked["artifacts"]["linked"] = 1, 1
    seeds["09-links-without-hard-links.json"] = canonical(linked)
    novolume = json.loads(json.dumps(base))
    del novolume["volume"]
    seeds["10-no-volume.json"] = canonical(novolume)
    for name, data in seeds.items():
        with open(os.path.join(SEEDS, name), "wb") as handle:
            handle.write(data)
    with open(os.path.join(SEEDS, "expect.json"), "w", encoding="utf-8") as handle:
        json.dump({"01-valid.json": "accept", "02-empty-premigration.json": "accept", "03-pretty-unsorted.json": "accept",
                   "04-unicode-name.json": "accept", "05-duplicate-key.json": "reject:malformed",
                   "06-newer-version.json": "reject:unsupported", "07-counts-disagree.json": "reject:integrity",
                   "08-exfat-volume.json": "accept", "09-links-without-hard-links.json": "reject:integrity",
                   "10-no-volume.json": "reject:malformed"},
                  handle, indent=2, sort_keys=True)
        handle.write("\n")
    return sorted(seeds)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output")
    parser.add_argument("--seeds", action="store_true")
    args = parser.parse_args()
    if args.seeds:
        print(json.dumps({"seeds": write_seeds()}, indent=2))
        return 0
    if not args.output:
        parser.error("--output or --seeds is required")
    output = os.path.abspath(args.output)
    if os.path.lexists(output) and os.listdir(output):
        parser.error("output must be a new or empty folder")
    os.makedirs(output, exist_ok=True)
    index = [write_set(output, kind) for kind in KINDS]
    with open(os.path.join(output, "index.json"), "w", encoding="utf-8") as handle:
        json.dump(index, handle, indent=2, sort_keys=True)
        handle.write("\n")
    print(json.dumps(index, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
