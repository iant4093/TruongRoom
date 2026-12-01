#!/usr/bin/env python3
"""Independent verifier for TruongRoom catalog packages (documents 30 and 35).

Uses only the Python standard library (sqlite3, fcntl, json). It never imports app code and
never trusts an app-reported status: it opens the package's database read-only
(`file:...?mode=ro`) and checks the bytes, schema and rows itself.

Usage:
  verify_catalog.py --package <Name.trcat> [--golden <schema-vN.sql>] [--output verification.json]
                    [--lock expect-free|expect-held|skip] [--expect-catalog-id <uuid>]
                    [--schema-version 1|2|3|4|5|6|7|8|9|10|11|12] [--root NAME=PATH ...] [--source-root NAME=PATH ...]
                    [--expect-assets N] [--no-active-jobs] [--gc-removed <json>] [--migration-set <set folder>]
  verify_catalog.py --emit-schema <catalog.sqlite>     # print the normalized schema form

S03 (schema 2) adds V20–V31: registration row counts and links, recipe bytes and hashes,
metadata JSON, no orphan rows, one primary location per asset, per-job item-state sums
and, with --root (source_roots.display_path=folder), independent SHA-256 of every
location's file plus "no .partial file remains"; with --source-root, the Copy sources.

S05 (schema 3) adds V32–V41 (catalog_history_checks.py): schema 3, every recipe under an
independent strict parser, parent chains, per-variant history and the generation invariant,
redo stacks, checkpoints, snapshots, commands, artifact files (independently decoded where
a reader exists) and an orphan report; with --originals-manifest/--originals-root, V43 (the
originals' SHA-256 unchanged). V42 (the ledger comparison) is verify_ledger.py.
S05a (schema 4) adds V44–V48 and V50a (catalog_metadata_checks.py): schema 4, metadata domains,
metadata copied by every other revision path, batch/item consistency, the Library undo/redo
lists against a replay, and recipe-hash stability of metadata steps. V49 is verify_ledger.py.
S05b (schema 5) adds V51, V52, V57 and V59 (catalog_backup_checks.py): schema 5, backup rows, pins
and settings, the storage GC (with --gc-removed) and the migration against its pre-migration set
(with --migration-set). The backup sets themselves are verify_backup.py (V53–V56, V58).
S06 (schema 6) adds V71 (catalog_export_checks.py): schema 6 with the rebuilt `jobs` (import rows
intact), export jobs and items, output roots, name reservations, the count identity, contiguous
item IDs, at most one promoting item per job, facts present exactly on promoting/succeeded rows,
and (with --expect-history-counts) revisions/history/artifacts unchanged by export. The output
files themselves are verify_exports.py (V60–V70, V72).
S16 (no schema change; every schema-3 or later package) adds V153–V155 (catalog_geometry_checks.py):
valid `crop` v1 operations in graph-3 recipes only, each `edit.geometry` command's one revision
equal to its intent, and crops changing only through geometry commands, recoveries, snapshot
applies or develop batches.
S16b (no schema change; every schema-3 or later package) adds V140–V142 (catalog_perspective_checks.py):
valid `perspective` v1 operations in graph-3 recipes only, each Transform command's one revision equal
to its intent with the crop valid under the warp when Constrain is on, and perspectives changing only
through geometry commands, recoveries, snapshot applies or develop batches.
S17b (no schema change; every schema-3 or later package) adds V170–V174, and S17c V175 (catalog_lens_checks.py): valid
`lensProfile`/`lensManual` v1 operations in graph-3 recipes only, each `edit.lens` revision equal to its
intent (the crop rectangle refitted only with Constrain on), resolutions made for the asset's orientation,
lens defaults/update batch items changing only `lensProfile`, and no profile naming an Adobe file.
S18a/S18b (no schema change; every schema-3 or later package) add V180–V185 (catalog_look_checks.py): valid
`cameraLook` v1 references in graph-3 recipes only (never in an import baseline), each `edit.cameraLook`
revision equal to its intent with its "Profile: …" label, import-defaults and camera-default batch items
changing only `cameraLook` (and `lensProfile` for the import step), no Adobe or vendor profile named as a
look, one hash per look id and version (`--looks <folder>` adds the folder's own hashes), and the scope of
the import-defaults step (V185: on the import baseline, once per photo, the photos of one import job).
S17d (no schema change; every schema-3 or later package) adds V176 and V177 (catalog_defringe_checks.py): valid
`defringe` v1 operations in graph-3 recipes only (six ranged integers, each hue window's low end not above
its high end, never every default, between crop and postCropVignette), and defringe values changing only
through `edit.lens` commands whose intent is setDefringe or sampleDefringe, develop batches, recoveries and
snapshot applies, every sampled window being one the eyedropper can make. V171 checks each such revision
against its intent applied to the parent and its label; V171 and V173 require defringe unchanged by every
other lens edit and lens batch item.
S20b (no migration; schema ≥ 3) adds V102, V102b and V103 (catalog_history_panel_checks.py): every
History-panel move is k consecutive undo/redo events of one command, the redo stacks equal a
replay of the whole history, and the snapshots equal a replay of the snapshot commands. V102p (the
panel rows a UI test observed against the independent ancestry, history_oracle.py) is verify_ledger.py.
S20a (no migration; schema ≥ 4) adds V100, V101 and V109 (catalog_develop_batch_checks.py): every
develop batch item (Paste, Sync, Reset, Auto Tone on each photo) against the documented merge
re-applied from its frozen source, the batches and chunk intents against their items and recorded
results, and that such a batch never touches flags, ratings, labels, artifacts or decoder pins.
S07 (schema 7) adds V73 (catalog_preview_checks.py): preview-build job intents (one row per job,
canonical intents with longEdges [1024, 256], import scopes without scope rows, selection scopes
matching their manifest hash, `failed` only with previewCacheFull). The preview files and the
scheduler log are s07_realuse.py and s07_scheduler_replay.py.
S08 (no schema change) adds V120–V122 (catalog_history_checks.py): every `edit.whiteBalance` command
made one revision whose white balance is its patch's and changed nothing else, with the label of
its change; a revision's white balance differs from its parent's only through such a command, a
recovered gesture or a snapshot; and no stored recipe or command is an Auto white balance (not
available in this build). V33 parses `whiteBalance` v1 strictly; V39 knows `edit.whiteBalance`.
S13 (no schema change) adds V132–V135 (catalog_history_checks.py): every `edit.detail` and `edit.noise`
command made one revision in which exactly its field has its value, with that field's label; a
revision's sharpening or noise reduction differs from its parent's only through such a command, a
recovered gesture or a snapshot; no stored recipe has a Luminance Detail, Color Detail or Color
Smoothness value other than its default; and a recipe with a Luminance noise reduction value is
pinned to provider decoder 8. V33 parses `sharpen` v1 and `noiseReduction` v1 strictly; V39 knows the
two kinds; V77's available operations include both.
S14 (no schema change) adds V136–V138 (catalog_history_checks.py): every `edit.detailBand` command made
one revision in which exactly its field (Clarity or Texture) has its value, with that field's label; a
revision's detailBand differs from its parent's only through such a command, a recovered gesture or a
snapshot; and no stored recipe, checkpoint or command carries Dehaze (blocked after two cards, ADR-062
item 4). V33 parses `detailBand` v1 strictly; V39 knows `edit.detailBand`; V77's available operations
include it. (V139 is the S14 real-use hook's frame check, s14_realuse.py.)
S04b (no schema change) adds V144–V146 (catalog_decoder_checks.py): every `decoder.upgrade` revision
differs from its base only in the pinned decoder (one `edit` event with the upgrade label, metadata
kept); every `decoder.upgrade` command belongs to one applied `decoder.upgrade` batch with one revision
per applied item; and no other command changes or drops a pin (no silent decoder change). V39 and
V45/V47 know the `decoder.upgrade` command and batch kind.
S19b (schema 8; dispatched as v9 and renumbered at integration) adds V80–V82, V87, V92 and V93
(catalog_library_checks.py): the v8 objects, collections and sets, membership, Library ops and the generic Library undo list,
the folder journal with location keys recomputed independently, and Remove from Catalog tombstones.
S20c (schema 10; dispatched as 11) adds V104–V107 (catalog_variant_checks.py): virtual
copies (same asset, baseline, labels, made by variant.createCopy from the source's Saved head),
what a copy inherits (U20-3), stacks against a replay of their ops, and the display of stacks and
copies through the oracle. V20/V23 count and check import baselines of masters only (a copy's root
revision copies an edited head).
S23b (schema 13; dispatched as 12) adds V-L9–V-L14 (catalog_lightroom_checks.py): offline originals, the
import map, retained Lightroom texts, the read-only Lightroom history, collection origins and the import
jobs. Photos a Lightroom import created are not S03 registrations: V20/V23/V24 leave them to those checks
(their baselines carry Lightroom's mapped settings, an offline original has no location or import item).
S23c (schema 14) adds V-L6 and V-L15–V-L18 (catalog_lightroom_relink_checks.py): relink and
merge-as-variant, the full Lightroom history, kept Lightroom previews and Smart Previews, the relink commands
and the offline/relinked state machine.

Exit status: 0 when every assertion passes, 1 when any fails, 2 on usage errors.
The JSON output lists each assertion as PASS or FAIL with expected/actual values. Paths in
the output are relative to the repository root when inside it, otherwise the basename.
"""

import argparse
import errno
import hashlib
import fcntl
import json
import os
import platform
import sqlite3
import sys
import uuid
from urllib.parse import quote

sys.dont_write_bytecode = True  # never a __pycache__ beside the verifier (it would embed paths)
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import catalog_history_checks  # noqa: E402  (S05 checks V32–V41, V43)
import catalog_metadata_checks  # noqa: E402  (S05a checks V44–V48, V50a)
import catalog_backup_checks  # noqa: E402  (S05b checks V51, V52, V57, V59)
import catalog_export_checks  # noqa: E402  (S06 check V71)
import catalog_preview_checks  # noqa: E402  (S07 check V73)
import catalog_decoder_checks  # noqa: E402  (S04b checks V144–V146)
import catalog_geometry_checks  # noqa: E402  (S16 checks V153–V155)
import catalog_perspective_checks  # noqa: E402  (S16b checks V140–V142)
import catalog_lens_checks  # noqa: E402  (S17b checks V170–V174)
import catalog_look_checks  # noqa: E402  (S18a/S18b checks V180–V185)
import catalog_defringe_checks  # noqa: E402  (S17d checks V176, V177)
import catalog_library_checks  # noqa: E402  (S19b checks V80–V82, V87, V92, V93)
import catalog_descriptive_checks  # noqa: E402  (S19c checks V83–V86, V96)
import catalog_versions  # noqa: E402  (the registered schema versions, contiguous)
import catalog_history_panel_checks  # noqa: E402  (S20b checks V102, V102b, V103)
import catalog_develop_batch_checks  # noqa: E402  (S20a checks V100, V101, V109)
import catalog_variant_checks  # noqa: E402  (S20c checks V104–V107)
import catalog_import_options_checks  # noqa: E402  (S19d checks V88–V91, catalog part)
import catalog_sidecar_checks  # noqa: E402  (S22b checks V-SC1–V-SC6, catalog part)
import catalog_lightroom_checks  # noqa: E402  (S23b checks V-L9–V-L14; schema 13, dispatched as v12)
import catalog_lightroom_relink_checks  # noqa: E402  (S23c checks V-L6, V-L15–V-L18; schema 14)

APPLICATION_ID = 0x54524354  # "TRCT", document 30 / migration v1
GOLDEN_HEADER = (
    "-- TruongRoom catalog schema golden file (normalized sqlite_master). "
    "Frozen: a registered migration must never change it."
)
REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
GOLDEN_FOLDER = os.path.join(REPO_ROOT, "Tests", "Fixtures", "catalog")
# The current schema (S19c: migration v9, dispatched as v10) and its compatibility levels.
CURRENT_SCHEMA = catalog_versions.CURRENT
VERSION_VALUES = {version: catalog_versions.values(version) for version in catalog_versions.REGISTERED}
# S05 (schema 3) tables' ID and hash columns.
V3_ID_COLUMNS = {
    "redo_entries": ["variant_id", "target_revision", "source_event"],
    "snapshots": ["snapshot_id", "variant_id", "revision_id", "command_id"],
    "recovery_checkpoints": ["gesture_id", "variant_id", "base_revision"],
}
V3_HASH_COLUMNS = {"recovery_checkpoints": ["recipe_hash"]}
# S05a (schema 4) tables' ID columns (no hash columns).
V4_ID_COLUMNS = {
    "batches": ["batch_id", "source_batch"],
    "batch_items": ["batch_id", "variant_id", "command_id", "before_revision", "after_revision"],
    "library_undo_entries": ["entry_id"],
}
# S05b (schema 5) tables' ID and hash columns.
V5_ID_COLUMNS = {
    "backup_manifests": ["backup_id", "source_catalog_id"],
    "backup_artifacts": ["backup_id"],
    "catalog_events": ["event_id", "source_catalog_id", "backup_id"],
}
V5_HASH_COLUMNS = {
    "backup_manifests": ["database_sha256", "manifest_sha256"],
    "backup_artifacts": ["artifact_hash"],
}

# Columns that hold 16-byte network-order UUIDs or 32-byte SHA-256 values (document 30).
ID_COLUMNS = {
    "catalog_info": ["catalog_id"],
    "source_roots": ["root_id"],
    "asset_locations": ["location_id", "asset_id", "root_id"],
    "jobs": ["job_id", "start_command_id"],
    "import_items": ["job_id", "command_id", "asset_id", "matched_asset_id", "destination_root_id"],
    "assets": ["asset_id"],
    "commands": ["command_id"],
    "variants": ["variant_id", "asset_id", "head_revision"],
    "revisions": ["revision_id", "variant_id", "command_id", "parent_revision"],
    "revision_artifacts": ["revision_id"],
    "history_events": ["event_id", "variant_id", "command_id", "before_revision", "after_revision"],
}
HASH_COLUMNS = {
    "assets": ["source_hash"],
    "asset_locations": ["location_key", "verified_hash"],
    "jobs": ["intent_hash"],
    "import_items": ["source_hash", "source_location_key"],
    "revisions": ["recipe_hash"],
    "artifacts": ["artifact_hash"],
    "revision_artifacts": ["artifact_hash"],
}
EXPECTED_DIRECTORIES = ["artifacts", "staging", "recovery"]
EXPECTED_FILES = ["catalog.sqlite", "catalog.lock", "catalog-manifest.json"]
OPTIONAL_FILES = ["catalog.sqlite-wal", "catalog.sqlite-shm"]


def normalize(sql):
    return " ".join(sql.split())


def render_schema(connection):
    """Same normalized form as the Swift tests' SchemaSnapshot (rendered independently)."""
    lines = [GOLDEN_HEADER]
    application_id = connection.execute("PRAGMA application_id").fetchone()[0]
    lines.append(f"-- application_id: {application_id}")
    rows = connection.execute(
        "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name"
    ).fetchall()
    for kind, name, table, sql in rows:
        lines.append(f"-- object: {kind}|{name}|{table}")
        if sql is not None:
            lines.append(normalize(sql) + ";")
    return "\n".join(lines) + "\n"


def display_path(path):
    absolute = os.path.abspath(path)
    if absolute.startswith(REPO_ROOT + os.sep):
        return os.path.relpath(absolute, REPO_ROOT)
    return os.path.basename(absolute)


def open_read_only(database_path, force_immutable=False):
    """Opens the database read-only. With no -wal file present (no writer running and a
    clean close), `immutable=1` is added so SQLite creates no -wal/-shm siblings; with a
    -wal present (a writer may be running or the last writer was killed) plain `mode=ro`
    is used so committed WAL content is read. Returns (connection, mode)."""
    absolute = os.path.abspath(database_path)
    mode = "ro"
    wal = absolute + "-wal"
    if force_immutable or not os.path.exists(wal) or os.path.getsize(wal) == 0:
        mode = "ro+immutable"
    uri = "file:" + quote(absolute) + "?mode=ro" + ("&immutable=1" if mode == "ro+immutable" else "")
    return sqlite3.connect(uri, uri=True), mode


class Report:
    def __init__(self):
        self.assertions = []

    def check(self, identifier, description, passed, expected=None, actual=None):
        self.assertions.append(
            {
                "id": identifier,
                "description": description,
                "result": "PASS" if passed else "FAIL",
                "expected": expected,
                "actual": actual,
            }
        )
        return passed

    def not_run(self, identifier, description, reason):
        """Batch B1-H: a rule that could not judge its subject (V-SC2b: a sidecar field the independent oracle does
        not convert). Recorded as NOT RUN: never a pass, and not a failure of the catalog."""
        self.assertions.append({"id": identifier, "description": description, "result": "NOT RUN", "expected": None, "actual": reason})

    @property
    def passed(self):
        return any(a["result"] == "PASS" for a in self.assertions) and all(a["result"] in ("PASS", "NOT RUN") for a in self.assertions)


def probe_lock(lock_path):
    """Returns 'free' if an exclusive non-blocking flock succeeds (then releases it),
    'held' if another open file description holds it."""
    fd = os.open(lock_path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                return "held"
            raise
        fcntl.flock(fd, fcntl.LOCK_UN)
        return "free"
    finally:
        os.close(fd)


def verify(args):
    report = Report()
    package = os.path.abspath(args.package)
    database = os.path.join(package, "catalog.sqlite")

    # V01 layout
    is_package = os.path.isdir(package) and not os.path.islink(package) and package.endswith(".trcat")
    report.check("V01-package", "package is a real directory named *.trcat", is_package, True, is_package)
    if not is_package:
        return report, {}
    entries = sorted(os.listdir(package))
    missing = [name for name in EXPECTED_FILES if not os.path.isfile(os.path.join(package, name))]
    missing += [name for name in EXPECTED_DIRECTORIES if not os.path.isdir(os.path.join(package, name))]
    unexpected = [
        name for name in entries if name not in EXPECTED_FILES + EXPECTED_DIRECTORIES + OPTIONAL_FILES
    ]
    report.check(
        "V02-layout",
        "exact document 26 layout (+ catalog.lock); only SQLite's -wal/-shm besides it",
        not missing and not unexpected,
        {"required": EXPECTED_FILES + EXPECTED_DIRECTORIES},
        {"missing": missing, "unexpected": unexpected},
    )
    lock_path = os.path.join(package, "catalog.lock")
    if os.path.isfile(lock_path):
        size = os.path.getsize(lock_path)
        report.check("V03-lock-file", "catalog.lock is a zero-length regular file", size == 0, 0, size)

    # V04 header bytes
    with open(database, "rb") as handle:
        header = handle.read(100)
    magic_ok = header[:16] == b"SQLite format 3\x00"
    report.check("V04-sqlite-magic", "SQLite header magic", magic_ok, "SQLite format 3\\0", header[:16].hex())
    if not magic_ok:
        return report, {}
    report.check(
        "V05-wal-header",
        "file format write/read versions (bytes 18/19) are 2 (WAL)",
        header[18] == 2 and header[19] == 2,
        [2, 2],
        [header[18], header[19]],
    )
    header_application_id = int.from_bytes(header[68:72], "big")
    wal_present = os.path.exists(database + "-wal") and os.path.getsize(database + "-wal") > 0
    connection, open_mode = open_read_only(database, force_immutable=args.immutable)
    facts_wal = os.path.getsize(database + "-wal") if os.path.exists(database + "-wal") else None
    facts = {"openMode": open_mode, "walBytes": facts_wal}
    try:
        pragma_application_id = connection.execute("PRAGMA application_id").fetchone()[0]
        # With a -wal file present, page 1 (and so the header) may still live in the WAL
        # (for example after a killed writer), so the database's own view is authoritative.
        effective = pragma_application_id if wal_present else header_application_id
        report.check(
            "V06-application-id",
            "application_id is 0x54524354 (file header; PRAGMA when a -wal file holds newer pages)",
            effective == APPLICATION_ID and pragma_application_id == APPLICATION_ID,
            APPLICATION_ID,
            {"header": header_application_id, "pragma": pragma_application_id, "walPresent": wal_present},
        )
        # Schema vs golden
        rendered = render_schema(connection)
        golden_path = args.golden or os.path.join(GOLDEN_FOLDER, f"schema-v{args.schema_version}.sql")
        with open(golden_path, "r", encoding="utf-8") as handle:
            golden = handle.read()
        report.check(
            "V07-golden-schema",
            f"normalized sqlite_master equals {display_path(golden_path)}",
            rendered == golden,
            display_path(golden_path),
            "identical" if rendered == golden else first_difference(golden, rendered),
        )

        journal = connection.execute("PRAGMA journal_mode").fetchone()[0]
        if open_mode == "ro+immutable":
            # An immutable open reports its own journal mode, not the file's; the persistent
            # WAL marker is the header check V05.
            wal = header[18] == 2 and header[19] == 2
            report.check(
                "V08-journal-mode", "journal mode is WAL (header bytes; immutable open)", wal, "wal",
                {"headerBytes18_19": [header[18], header[19]], "pragmaUnderImmutableOpen": journal},
            )
        else:
            report.check("V08-journal-mode", "journal_mode is wal", journal == "wal", "wal", journal)

        integrity = [row[0] for row in connection.execute("PRAGMA integrity_check").fetchall()]
        report.check("V09-integrity", "PRAGMA integrity_check is ok", integrity == ["ok"], ["ok"], integrity)

        fk_rows = connection.execute("PRAGMA foreign_key_check").fetchall()
        report.check("V10-foreign-keys", "PRAGMA foreign_key_check is empty", fk_rows == [], [], [list(r) for r in fk_rows])

        migrations = sorted(r[0] for r in connection.execute("SELECT identifier FROM grdb_migrations"))
        info = connection.execute(
            "SELECT singleton, catalog_id, schema_version, min_reader, min_writer, committed_sequence FROM catalog_info"
        ).fetchall()
        report.check("V11-catalog-info-row", "catalog_info has exactly one row", len(info) == 1, 1, len(info))
        if len(info) == 1:
            singleton, catalog_id, schema_version, min_reader, min_writer, committed = info[0]
            expected_ids = catalog_versions.identifiers(schema_version)
            report.check(
                "V12-version-agreement",
                "grdb_migrations identifiers equal the registered migrations up to schema_version (C-5)",
                migrations == expected_ids and catalog_versions.is_registered(schema_version),
                expected_ids,
                migrations,
            )
            expected_values = VERSION_VALUES[args.schema_version]
            report.check(
                "V13-version-values",
                f"(schema_version, min_reader, min_writer) = {expected_values}, committed_sequence>=0",
                (schema_version, min_reader, min_writer) == expected_values and committed >= 0,
                dict(zip(["schema_version", "min_reader", "min_writer"], expected_values)),
                {"schema_version": schema_version, "min_reader": min_reader, "min_writer": min_writer, "committed_sequence": committed},
            )
            id_ok = isinstance(catalog_id, bytes) and len(catalog_id) == 16
            report.check(
                "V14-catalog-id-bytes", "catalog_id is a 16-byte BLOB", id_ok, 16,
                len(catalog_id) if isinstance(catalog_id, (bytes, str)) else None,
            )
            if id_ok:
                facts["catalogID"] = str(uuid.UUID(bytes=catalog_id))
                facts["catalogIDHex"] = catalog_id.hex()
                facts["committedSequence"] = committed

        bad_lengths = {}
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        id_columns = dict(ID_COLUMNS)
        hash_columns = dict(HASH_COLUMNS)
        if args.schema_version >= 3:
            id_columns.update(V3_ID_COLUMNS)
            hash_columns.update(V3_HASH_COLUMNS)
        if args.schema_version >= 4:
            id_columns.update(V4_ID_COLUMNS)
        if args.schema_version >= 5:
            id_columns.update(V5_ID_COLUMNS)
            hash_columns.update(V5_HASH_COLUMNS)
        if args.schema_version >= 6:
            id_columns.update(catalog_export_checks.V6_ID_COLUMNS)
            hash_columns.update(catalog_export_checks.V6_HASH_COLUMNS)
        if args.schema_version >= 7:
            id_columns.update(catalog_preview_checks.V7_ID_COLUMNS)
            hash_columns.update(catalog_preview_checks.V7_HASH_COLUMNS)
        if args.schema_version >= 8:
            # S19b's v8 (dispatched as v9). The generic Library undo list exists since v4 (S05a review).
            id_columns.update(catalog_library_checks.V9_ID_COLUMNS)
            hash_columns.update(catalog_library_checks.V9_HASH_COLUMNS)
        if args.schema_version >= 9:  # S19c (dispatched as schema 10)
            id_columns.update(catalog_descriptive_checks.V10_ID_COLUMNS)
            hash_columns.update(catalog_descriptive_checks.V10_HASH_COLUMNS)
        if args.schema_version >= 10:  # S20c (dispatched as schema 11)
            id_columns.update(catalog_variant_checks.V11_ID_COLUMNS)
        if args.schema_version >= 11:  # S19d
            id_columns.update(catalog_import_options_checks.V11_ID_COLUMNS)
            hash_columns.update(catalog_import_options_checks.V11_HASH_COLUMNS)
        if args.schema_version >= 12:  # S22b (dispatched as v13; v12 since batch B1-H)
            id_columns.update(catalog_sidecar_checks.id_columns(args.schema_version))
            hash_columns.update(catalog_sidecar_checks.hash_columns(args.schema_version))
        if args.schema_version >= 14:  # S23c: the v14 tables' IDs and hashes
            id_columns.update(catalog_lightroom_relink_checks.V14_ID_COLUMNS)
            hash_columns.update(catalog_lightroom_relink_checks.V14_HASH_COLUMNS)
        missing_tables = sorted((set(id_columns) | set(hash_columns)) - tables)
        for table in missing_tables:
            bad_lengths[table] = "table missing"
        for table, columns in id_columns.items():
            if table not in tables:
                continue
            for column in columns:
                count = connection.execute(
                    f"SELECT count(*) FROM {table} WHERE {column} IS NOT NULL "
                    f"AND (typeof({column}) != 'blob' OR length({column}) != 16)"
                ).fetchone()[0]
                if count:
                    bad_lengths[f"{table}.{column}"] = count
        for table, columns in hash_columns.items():
            if table not in tables:
                continue
            for column in columns:
                count = connection.execute(
                    f"SELECT count(*) FROM {table} WHERE {column} IS NOT NULL "
                    f"AND (typeof({column}) != 'blob' OR length({column}) != 32)"
                ).fetchone()[0]
                if count:
                    bad_lengths[f"{table}.{column}"] = count
        report.check("V15-id-hash-lengths", "every UUID column is a 16-byte BLOB and every hash 32 bytes", not bad_lengths, {}, bad_lengths)
        if args.schema_version >= 2 and "import_items" in tables:
            verify_s03(connection, report, facts, args)
        if args.schema_version >= 3:
            catalog_history_checks.verify_s05(connection, report, facts, args, package)
            # S04b (no schema change): decoder upgrades change only the pin; no silent decoder change.
            catalog_decoder_checks.verify_s04b(connection, report, facts, args, package)
            # S16 (no schema change): crop operations and edit.geometry commands, V153–V155.
            catalog_geometry_checks.verify_s16(connection, report, facts, args, package)
            # S16b (no schema change): perspective operations and Transform commands, V140–V142.
            catalog_perspective_checks.verify_s16b(connection, report, facts, args, package)
            # S17b (no schema change): lens operations, edit.lens commands and lens batches, V170–V174.
            catalog_lens_checks.verify_s17b(connection, report, facts, args, package)
            # S18a/S18b (no schema change): cameraLook operations, edit.cameraLook commands and the defaults batches, V180–V185.
            catalog_look_checks.verify_s18(connection, report, facts, args, package)
            # S17d (no schema change): defringe operations and the commands that may change them, V176, V177.
            catalog_defringe_checks.verify_s17d(connection, report, facts, args, package)
            # S20b adds no migration: history moves and snapshot rename/update use the v1/v3 tables.
            catalog_history_panel_checks.verify_s20b(connection, report, facts, args, package)
        if args.schema_version >= 4:
            catalog_metadata_checks.verify_s05a(connection, report, facts, args, package)
            # S20a adds no migration: develop batches use the v4 batch tables.
            catalog_develop_batch_checks.verify_s20a(connection, report, facts, args, package)
        if args.schema_version >= 5:
            catalog_backup_checks.verify_s05b(connection, report, facts, args, package)
        if args.schema_version >= 6:
            catalog_export_checks.verify_s06(connection, report, facts, args, package)
        if args.schema_version >= 7:
            catalog_preview_checks.verify_s07(connection, report, facts, args, package)
        if args.schema_version >= 8:
            catalog_library_checks.verify_s19b(connection, report, facts, args, package)
        if args.schema_version >= 9:  # S19c (dispatched as schema 10)
            catalog_descriptive_checks.verify_s19c(connection, report, facts, args, package)
        if args.schema_version >= 10:  # S20c (dispatched as schema 11)
            catalog_variant_checks.verify_s20c(connection, report, facts, args, package)
        if args.schema_version >= 11:  # S19d
            catalog_import_options_checks.verify_s19d(connection, report, facts, args, package)
        if args.schema_version >= 12:  # S22b (dispatched as v13; v12 since batch B1-H)
            catalog_sidecar_checks.verify_s22b(connection, report, facts, args, package, catalog_history_checks.parse_recipe,
                                               catalog_history_checks.neutral_baseline)
        if args.schema_version >= 13:  # S23b (Lightroom import; dispatched as v12, v13 since batch B1-I)
            catalog_sidecar_checks.verify_retained_interchange(connection, report, facts)  # batch B1-I: V-RI1, the one store
            catalog_lightroom_checks.verify_s23b(connection, report, facts, args)
            catalog_lightroom_checks.verify_lightroom_pins(connection, report, facts)  # ADR-144 F1: V-L21
        if args.schema_version >= 14:  # S23c (relink, merged variants, full history, kept Lightroom media)
            catalog_lightroom_relink_checks.verify_s23c(connection, report, facts, args, package)
    finally:
        connection.close()

    # Manifest
    manifest_path = os.path.join(package, "catalog-manifest.json")
    if os.path.isfile(manifest_path):
        size = os.path.getsize(manifest_path)
        with open(manifest_path, "rb") as handle:
            raw = handle.read(65537)
        try:
            manifest = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            manifest = {"_error": str(error)}
        shape_ok = (
            size <= 65536
            and manifest.get("format") == "app.truongroom.catalog"
            and manifest.get("layoutVersion") == 1
        )
        report.check("V16-manifest-shape", "manifest ≤64 KiB, format app.truongroom.catalog, layoutVersion 1", shape_ok, True, manifest)
        manifest_id = manifest.get("catalogID")
        report.check(
            "V17-manifest-id",
            "manifest catalogID (lowercase) equals catalog_info.catalog_id",
            manifest_id is not None and manifest_id == facts.get("catalogID") and manifest_id == manifest_id.lower(),
            facts.get("catalogID"),
            manifest_id,
        )
    if args.expect_catalog_id:
        report.check(
            "V18-expected-catalog-id", "catalog ID equals the expected value",
            facts.get("catalogID") == args.expect_catalog_id.lower(), args.expect_catalog_id.lower(), facts.get("catalogID"),
        )

    if args.lock != "skip" and os.path.isfile(lock_path):
        state = probe_lock(lock_path)
        expected = "free" if args.lock == "expect-free" else "held"
        report.check("V19-lock-probe", f"flock(LOCK_EX|LOCK_NB) on catalog.lock is {expected}", state == expected, expected, state)

    return report, facts


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(1 << 20)
            if not chunk:
                break
            digest.update(chunk)
    return digest.digest()


def parse_mapping(values):
    mapping = {}
    for value in values:
        name, _, path = value.partition("=")
        if not name or not path:
            raise SystemExit(f"bad NAME=PATH mapping: {value}")
        mapping[name] = os.path.abspath(path)
    return mapping


def load_json_strict(data):
    """json.loads that rejects duplicate keys and non-finite numbers."""
    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate key")
        return dict(items)

    def bad_constant(name):
        raise ValueError(f"non-finite number {name}")

    return json.loads(data.decode("utf-8"), object_pairs_hook=pairs, parse_constant=bad_constant)


REQUIRED_RECIPE_KEYS = [
    "acceptedArtifacts", "graphVersion", "maskRoots", "operations", "profileDependencies", "providerConfig",
    "schemaVersion", "sourceAssetID",
]
RENDERED_TYPE_IDENTIFIERS = {"public.jpeg", "public.heic", "public.heif", "public.tiff", "public.png"}
PRIVATE_METADATA_KEYS = {"gps", "GPS", "serialNumber", "bodySerialNumber", "lensSerialNumber", "ownerName", "makerNote"}
DESCRIPTIVE_METADATA_KEYS = {"title", "caption", "creator", "copyright", "sublocation", "city", "state", "country", "keywords"}


def verify_s03(connection, report, facts, args):
    """S03 registration, recipe, location and job invariants (brief section 6(b))."""
    scalar = lambda sql, *a: connection.execute(sql, a).fetchone()[0]
    # S20c (schema 10): virtual copies are variants with their own parentless first revision; the
    # registration counts and the baseline checks cover masters only (copies: V104/V105).
    has_copies = "copy_of_variant" in {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    masters = " AND v.copy_of_variant IS NULL" if has_copies else ""
    # S19d (schema 11): a companion attached to its RAW is an `imported` item of the RAW's asset with
    # `outcome_detail = 'attachedSidecar'` and an `asset_sidecars` row, never an asset or location of
    # its own (C19-7); the registration counts cover the other imported items.
    sidecar_table = "asset_sidecars" in {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    not_companion = " AND (outcome_detail IS NULL OR outcome_detail <> 'attachedSidecar')" if sidecar_table else ""
    # S23b: Lightroom-imported photos are checked by V-L9–V-L14, not as S03 registrations.
    lightroom = catalog_lightroom_checks.present(connection)
    if lightroom:
        masters += " AND v.variant_id NOT IN (SELECT variant_id FROM lightroom_import_map)"
    not_lightroom_asset = (" AND a.asset_id NOT IN (SELECT v2.asset_id FROM lightroom_import_map m2 JOIN variants v2 ON v2.variant_id = m2.variant_id"
                           " WHERE m2.placement = 'newAsset')") if lightroom else ""
    # Since S05 edits add revisions and history events: count the import baselines and events.
    counts = {
        "assets": scalar("SELECT count(*) FROM assets a WHERE 1" + not_lightroom_asset),
        "variants": scalar("SELECT count(*) FROM variants v WHERE 1" + masters),
        "revisions": scalar("SELECT count(*) FROM revisions r JOIN variants v ON v.variant_id = r.variant_id WHERE r.parent_revision IS NULL" + masters),
        "historyEvents": scalar("SELECT count(*) FROM history_events h WHERE action = 'import'"
                                + (" AND h.variant_id NOT IN (SELECT variant_id FROM lightroom_import_map)" if lightroom else "")),
        "registerCommands": scalar("SELECT count(*) FROM commands WHERE kind = 'import.registerAsset'"),
        "importedItems": scalar("SELECT count(*) FROM import_items WHERE state = 'imported'" + not_companion),
        "locations": scalar("SELECT count(*) FROM asset_locations"),
        "primaryLocations": scalar("SELECT count(*) FROM asset_locations l WHERE is_primary = 1"
                                   + (" AND l.asset_id NOT IN (SELECT v2.asset_id FROM lightroom_import_map m2 JOIN variants v2"
                                      " ON v2.variant_id = m2.variant_id WHERE m2.placement = 'newAsset')" if lightroom else "")),
        "distinctSourceHashes": scalar("SELECT count(DISTINCT source_hash) FROM assets a WHERE 1" + not_lightroom_asset),
    }
    # S05b C-14: the v1 format had no import items or locations, so an asset registered by a v1
    # build has neither after migrating (it shows as offline). Such assets are expected only in a
    # catalog whose lineage records a migration from format 1; anywhere else they stay orphans.
    pre_v2 = 0
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "catalog_events" in tables and scalar("SELECT count(*) FROM catalog_events WHERE kind = 'migrated' AND from_schema = 1") > 0:
        pre_v2 = scalar("""SELECT count(*) FROM assets a
                           WHERE NOT EXISTS(SELECT 1 FROM import_items i WHERE i.asset_id = a.asset_id)
                             AND NOT EXISTS(SELECT 1 FROM asset_locations l WHERE l.asset_id = a.asset_id)""")
    counts["preV2AssetsWithoutLocation"] = pre_v2
    facts["s03Counts"] = counts
    equal = (len({counts[k] for k in ("assets", "variants", "revisions", "historyEvents", "registerCommands")}) == 1
             and counts["importedItems"] == counts["primaryLocations"] == counts["assets"] - pre_v2)
    report.check("V20-registration-counts",
                 "assets = variants = baseline revisions = import events = import.registerAsset commands; imported items = primary "
                 "locations = assets minus the pre-v2 assets of a catalog migrated from format 1 (C-14)",
                 equal, "all equal", counts)
    if args.expect_assets is not None:
        report.check("V20b-expected-assets", "asset count equals the expected value",
                     counts["assets"] == args.expect_assets, args.expect_assets, counts["assets"])

    unresolved = scalar("""SELECT count(*) FROM variants v LEFT JOIN revisions r
                           ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id WHERE r.revision_id IS NULL""")
    report.check("V21-heads-resolve", "every variant head_revision is a revision of that variant", unresolved == 0, 0, unresolved)

    mismatched = scalar("""SELECT count(*) FROM revisions r JOIN commands c ON c.command_id = r.command_id
                           WHERE c.sequence != r.sequence""")
    history_mismatch = scalar("""SELECT count(*) FROM history_events h JOIN commands c ON c.command_id = h.command_id
                                 WHERE c.sequence != h.sequence""")
    report.check("V22-sequences", "revisions.sequence and history_events.sequence equal their command's sequence",
                 mismatched == 0 and history_mismatch == 0, 0, {"revisions": mismatched, "history": history_mismatch})

    # The ImageIO type recorded at import (assets.metadata typeIdentifier): a rendered baseline
    # belongs to exactly the JPEG, HEIC/HEIF, TIFF and PNG types (S19d-1).
    asset_types = {}
    for asset_id, metadata in connection.execute("SELECT asset_id, metadata FROM assets"):
        try:
            asset_types[asset_id] = json.loads(metadata.decode("utf-8")).get("typeIdentifier")
        except (ValueError, UnicodeDecodeError, AttributeError):
            asset_types[asset_id] = None
    recipe_problems = []
    # S22b (schema 12): a baseline built from a sidecar's settings carries operations (V-SC2 checks them).
    # ADR-144 F1: its provider configuration is the import default or a decoder pin (V-SC11 judges which and to what).
    sidecar_baselines = catalog_sidecar_checks.applied_sidecar_variants(connection)
    for revision_id, recipe, recipe_hash, asset_id, variant_id in connection.execute(
        """SELECT r.revision_id, r.recipe, r.recipe_hash, v.asset_id, v.variant_id FROM revisions r
           JOIN variants v ON v.variant_id = r.variant_id WHERE r.parent_revision IS NULL""" + masters
    ):
        rid = revision_id.hex()
        if hashlib.sha256(recipe).digest() != recipe_hash:
            recipe_problems.append({"revision": rid, "problem": "recipe_hash != SHA-256(recipe bytes)"})
            continue
        try:
            parsed = load_json_strict(recipe)
        except (ValueError, UnicodeDecodeError) as error:
            recipe_problems.append({"revision": rid, "problem": f"not strict JSON: {error}"})
            continue
        canonical = json.dumps(parsed, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        if canonical != recipe:
            recipe_problems.append({"revision": rid, "problem": "bytes are not sorted-key compact JSON"})
        if sorted(parsed) != REQUIRED_RECIPE_KEYS:
            recipe_problems.append({"revision": rid, "problem": f"keys {sorted(parsed)}"})
        if parsed.get("sourceAssetID") != str(uuid.UUID(bytes=asset_id)):
            recipe_problems.append({"revision": rid, "problem": "sourceAssetID is not the owning asset"})
        # S19d-1 (ADR-047): a rendered (JPEG/HEIC/TIFF/PNG) asset's baseline names the rendered
        # provider instead: exactly {"provider": "imageio-rendered", "version": 1}.
        provider = parsed.get("providerConfig", {})
        rendered = provider == {"provider": "imageio-rendered", "version": 1} and type(provider.get("version")) is int
        # ADR-101: a camera RAW baseline may record its built-in lens correction (checked, then set aside).
        try:
            catalog_history_checks.builtin_lens_correction(provider if isinstance(provider, dict) else {})
            provider = catalog_history_checks.without_builtin_lens(provider)
        except catalog_history_checks.RecipeError as error:
            recipe_problems.append({"revision": rid, "problem": f"baseline builtInLensCorrection: {error}"})
        operations_allowed = bytes(variant_id) in sidecar_baselines
        sidecar_pin = operations_allowed and isinstance(provider, dict) and provider.get("decoderSelection") == "pinned" \
            and sorted(provider) == ["decoderSelection", "decoderVersion", "kind", "providerID"] and provider.get("kind") == "cameraRaw" \
            and all(isinstance(provider.get(k), str) and provider.get(k) for k in ("decoderVersion", "providerID"))
        if not (rendered or sidecar_pin or provider == {"decoderSelection": "providerDefault", "kind": "cameraRaw"}) \
                or (parsed.get("operations") != [] and not operations_allowed):
            recipe_problems.append({"revision": rid, "problem": "baseline is not providerDefault (or the rendered provider) with no operations"})
        elif rendered != (asset_types.get(asset_id) in RENDERED_TYPE_IDENTIFIERS):
            recipe_problems.append({"revision": rid, "problem": "baseline provider kind does not match the asset's recorded ImageIO type",
                                    "type": asset_types.get(asset_id)})
    report.check("V23-recipes", "baseline recipe bytes are strict sorted-key JSON, hash matches, sourceAssetID is the owner, baseline v1 (edited heads: V33)",
                 not recipe_problems, [], recipe_problems[:20])

    orphans = {
        "assetsWithoutVariant": scalar("SELECT count(*) FROM assets a WHERE NOT EXISTS(SELECT 1 FROM variants v WHERE v.asset_id = a.asset_id)"),
        "assetsWithoutPrimaryLocation": scalar("""SELECT count(*) FROM assets a WHERE NOT EXISTS(
                                                  SELECT 1 FROM asset_locations l WHERE l.asset_id = a.asset_id AND l.is_primary = 1)"""
                                               + not_lightroom_asset),
        "variantsWithoutHistory": scalar("SELECT count(*) FROM variants v WHERE NOT EXISTS(SELECT 1 FROM history_events h WHERE h.variant_id = v.variant_id)"),
        "commandsWithoutRevision": scalar("""SELECT count(*) FROM commands c WHERE c.kind = 'import.registerAsset'
                                             AND NOT EXISTS(SELECT 1 FROM revisions r WHERE r.command_id = c.command_id)"""),
        "importedItemsWithoutAsset": scalar("""SELECT count(*) FROM import_items i WHERE i.state = 'imported'
                                               AND NOT EXISTS(SELECT 1 FROM assets a WHERE a.asset_id = i.asset_id)"""),
        "assetsWithoutImportedItem": scalar("""SELECT count(*) FROM assets a WHERE NOT EXISTS(
                                               SELECT 1 FROM import_items i WHERE i.asset_id = a.asset_id AND i.state = 'imported'""" + not_companion + ")"
                                            + not_lightroom_asset),
        "locationsWithUnknownRoot": scalar("""SELECT count(*) FROM asset_locations l WHERE NOT EXISTS(
                                              SELECT 1 FROM source_roots s WHERE s.root_id = l.root_id)"""),
        "sourceHashNotLocationHash": scalar("""SELECT count(*) FROM assets a JOIN asset_locations l ON l.asset_id = a.asset_id
                                               AND l.is_primary = 1 WHERE l.verified_hash != a.source_hash OR l.verified_size != a.byte_length"""),
        "lightroomAssetWithoutOfflineOrLocation": scalar("""SELECT count(*) FROM assets a WHERE a.asset_id IN (
                                               SELECT v2.asset_id FROM lightroom_import_map m2 JOIN variants v2 ON v2.variant_id = m2.variant_id
                                               WHERE m2.placement = 'newAsset') AND NOT EXISTS(SELECT 1 FROM asset_locations l WHERE l.asset_id = a.asset_id
                                               AND l.is_primary = 1) AND NOT EXISTS(SELECT 1 FROM offline_originals o WHERE o.asset_id = a.asset_id)""")
                                               if lightroom else 0,
    }
    orphans["assetsWithoutPrimaryLocation"] -= pre_v2
    orphans["assetsWithoutImportedItem"] -= pre_v2
    orphans["preV2AssetsExpected"] = 0
    facts["s03PreV2Assets"] = pre_v2
    report.check("V24-no-orphans", "no orphan or inconsistent rows across assets, locations, variants, history, commands, items "
                 "(pre-v2 assets of a catalog migrated from format 1 excepted, C-14)",
                 all(value == 0 for value in orphans.values()), 0, orphans)

    metadata_problems = []
    for asset_id, metadata, width, height in connection.execute("SELECT asset_id, metadata, width, height FROM assets"):
        try:
            parsed = load_json_strict(metadata)
        except (ValueError, UnicodeDecodeError) as error:
            metadata_problems.append({"asset": asset_id.hex(), "problem": str(error)})
            continue
        canonical = json.dumps(parsed, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        problems = []
        # S19c: version 2 adds the descriptive values a file declares; a file without any keeps version 1.
        descriptive = DESCRIPTIVE_METADATA_KEYS & set(parsed)
        if parsed.get("v") not in (1, 2) or (parsed.get("v") == 2) != bool(descriptive): problems.append("v is not 1, or 2 with descriptive keys")
        for key in descriptive - {"keywords"}:
            if not isinstance(parsed[key], str) or not parsed[key].strip() or len(parsed[key]) > 2000: problems.append(f"bad {key}")
        if "keywords" in parsed and (not isinstance(parsed["keywords"], list) or not parsed["keywords"]
                                     or any(not isinstance(k, str) or not k.strip() for k in parsed["keywords"])):
            problems.append("bad keywords")
        if canonical != metadata: problems.append("not sorted-key compact JSON")
        if len(metadata) > 16384: problems.append("over 16 KiB")
        if PRIVATE_METADATA_KEYS & set(parsed): problems.append("private keys present")
        if (parsed.get("width"), parsed.get("height")) != (width, height): problems.append("dimensions differ from columns")
        for key in ("lensModel", "make", "model", "lensMake"):
            if key in parsed and not str(parsed[key]).strip(): problems.append(f"empty {key}")
        for key in ("focalLength", "fNumber", "exposureTime", "iso"):
            if key in parsed and not (isinstance(parsed[key], (int, float)) and parsed[key] > 0): problems.append(f"non-positive {key}")
        if "lensType" in parsed or "lensID" in parsed: problems.append("Canon LensType/LensID stored")
        if problems:
            metadata_problems.append({"asset": asset_id.hex(), "problems": problems})
    report.check("V25-metadata-json", "asset metadata is v1 (or v2 with a file's descriptive values) sorted-key JSON ≤16 KiB, no private "
                 "keys, no empty/zero values, no LensType",
                 not metadata_problems, [], metadata_problems[:20])

    job_problems = []
    # Every job's intent hash (import and, from schema 6, export); item sums are import's here (V71 covers export).
    for job_id, state, intent, intent_hash in connection.execute("SELECT job_id, state, intent, intent_hash FROM jobs"):
        if hashlib.sha256(intent).digest() != intent_hash:
            job_problems.append({"job": job_id.hex(), "problem": "intent_hash != SHA-256(intent)"})
        if args.no_active_jobs and state in ("discovering", "queued", "running"):
            job_problems.append({"job": job_id.hex(), "problem": f"job left {state}"})
        if state == "completed":
            pending = scalar("SELECT count(*) FROM import_items WHERE job_id = ? AND state = 'pending'", job_id)
            if pending:
                job_problems.append({"job": job_id.hex(), "problem": f"completed with {pending} pending items"})
    facts["jobs"] = [
        {"job": job_id.hex(), "state": state, "items": dict(connection.execute(
            "SELECT state, count(*) FROM import_items WHERE job_id = ? GROUP BY state", (job_id,)).fetchall())}
        for job_id, state in connection.execute("SELECT job_id, state FROM jobs ORDER BY enqueue_sequence")
    ]
    report.check("V26-jobs", "job intent hashes match; completed jobs have no pending items" + ("; no active job" if args.no_active_jobs else ""),
                 not job_problems, [], job_problems)

    roots = parse_mapping(args.root)
    if roots:
        file_problems = []
        checked = 0
        for relative, verified_hash, verified_size, name in connection.execute(
            """SELECT l.relative_path, l.verified_hash, l.verified_size, s.display_path FROM asset_locations l
               JOIN source_roots s ON s.root_id = l.root_id"""
        ):
            base = roots.get(name)
            if base is None:
                file_problems.append({"root": name, "problem": "no --root mapping"})
                continue
            path = os.path.join(base, relative)
            if not os.path.isfile(path):
                file_problems.append({"file": relative, "problem": "missing"})
                continue
            checked += 1
            if os.path.getsize(path) != verified_size or sha256_file(path) != verified_hash:
                file_problems.append({"file": relative, "problem": "size/SHA-256 differs from the catalog"})
        facts["locationFilesHashed"] = checked
        report.check("V27-location-files", "every location's file exists and independently hashes to its verified/source hash",
                     not file_problems and checked == counts["locations"], counts["locations"], {"checked": checked, "problems": file_problems[:20]})
        # V31: every regular file in a Copy destination is a catalogued location (review
        # MUST-FIX 1: a verified copy must never be left uncatalogued beside a "(2)" copy).
        # Hidden names (the app's own .partial, .DS_Store, volume bookkeeping) are excluded.
        uncatalogued = []
        destination_names = [row[0] for row in connection.execute(
            "SELECT DISTINCT display_path FROM source_roots WHERE role = 'copyDestination'")]
        for name in destination_names:
            base = roots.get(name)
            if base is None:
                continue
            catalogued = {row[0] for row in connection.execute(
                """SELECT l.relative_path FROM asset_locations l JOIN source_roots s ON s.root_id = l.root_id
                   WHERE s.display_path = ?""", (name,))}
            if sidecar_table:
                # S19d: companions copied beside their RAW (sidecars) and non-photo files copied
                # alongside (WF-19; reported, never catalogued) belong in the destination too.
                catalogued |= {row[0] for row in connection.execute(
                    """SELECT c.relative_path FROM asset_sidecars c JOIN source_roots s ON s.root_id = c.root_id
                       WHERE s.display_path = ?""", (name,))}
                catalogued |= {row[0] for row in connection.execute(
                    """SELECT i.destination_relpath FROM import_items i JOIN source_roots s ON s.root_id = i.destination_root_id
                       WHERE s.display_path = ? AND i.state = 'unsupported' AND i.outcome_detail = 'copiedAlongside'""", (name,))}
            for directory, subdirectories, files in os.walk(base):
                subdirectories[:] = [d for d in subdirectories if not d.startswith(".")]
                for file in files:
                    relative = os.path.relpath(os.path.join(directory, file), base)
                    if not file.startswith(".") and relative not in catalogued:
                        uncatalogued.append(f"{name}/{relative}")
        destination_roots = connection.execute(
            "SELECT display_path, count(*) FROM source_roots WHERE role = 'copyDestination' GROUP BY display_path").fetchall()
        report.check("V31-destinations-catalogued",
                     "every regular file in a Copy destination is catalogued; one destination root per folder name",
                     not uncatalogued and all(count == 1 for _, count in destination_roots), [],
                     {"uncatalogued": uncatalogued[:20], "destinationRoots": destination_roots})
        partials = []
        for base in roots.values():
            for directory, _, files in os.walk(base):
                partials += [os.path.relpath(os.path.join(directory, f), base) for f in files if f.endswith(".partial")]
        report.check("V28-no-partials", "no .partial file remains in any mapped root", not partials, [], partials[:20])

    sources = parse_mapping(args.source_root)
    if sources:
        source_problems = []
        checked = 0
        for relative, source_hash, intent in connection.execute(
            """SELECT i.relative_path, i.source_hash, j.intent FROM import_items i JOIN jobs j ON j.job_id = i.job_id
               WHERE i.state = 'imported'"""
        ):
            name = json.loads(intent.decode("utf-8")).get("sourceName")
            base = sources.get(name)
            if base is None:
                continue
            path = os.path.join(base, relative)
            checked += 1
            if not os.path.isfile(path) or sha256_file(path) != source_hash:
                source_problems.append({"file": relative, "problem": "source missing or hash differs"})
        facts["sourceFilesHashed"] = checked
        report.check("V29-copy-sources", "each imported item's source file hashes to the recorded source hash (copies equal sources)",
                     not source_problems and checked > 0, "all equal", {"checked": checked, "problems": source_problems[:20]})

    duplicate_keys = scalar("SELECT count(*) FROM (SELECT location_key FROM asset_locations GROUP BY location_key HAVING count(*) > 1)")
    duplicate_primary = scalar("SELECT count(*) FROM (SELECT asset_id FROM asset_locations WHERE is_primary = 1 GROUP BY asset_id HAVING count(*) > 1)")
    report.check("V30-location-uniqueness", "location keys unique; one primary location per asset",
                 duplicate_keys == 0 and duplicate_primary == 0, 0, {"duplicateKeys": duplicate_keys, "duplicatePrimary": duplicate_primary})


def first_difference(expected, actual):
    expected_lines = expected.splitlines()
    actual_lines = actual.splitlines()
    for index, (e, a) in enumerate(zip(expected_lines, actual_lines)):
        if e != a:
            return {"line": index + 1, "expected": e, "actual": a}
    return {"lineCountExpected": len(expected_lines), "lineCountActual": len(actual_lines)}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--package")
    parser.add_argument("--golden")
    parser.add_argument("--output")
    parser.add_argument("--lock", choices=["expect-free", "expect-held", "skip"], default="skip")
    parser.add_argument("--expect-catalog-id")
    parser.add_argument("--looks", metavar="FOLDER", help="S18: a look folder (camera-looks.json) whose hashes V184 compares references with")
    parser.add_argument("--emit-schema", metavar="DATABASE")
    parser.add_argument("--immutable", action="store_true",
                        help="read catalog.sqlite alone (immutable=1), ignoring any -wal content")
    parser.add_argument("--schema-version", type=int, choices=sorted(VERSION_VALUES), default=CURRENT_SCHEMA,
                        help="the schema version the package must have (default: current)")
    parser.add_argument("--root", action="append", default=[], metavar="NAME=PATH",
                        help="map a source root (source_roots.display_path) to a folder for file checks")
    parser.add_argument("--source-root", action="append", default=[], metavar="NAME=PATH",
                        help="map an import source root to a folder: Copy sources are hashed too")
    parser.add_argument("--expect-assets", type=int, help="the exact number of assets")
    parser.add_argument("--no-active-jobs", action="store_true",
                        help="no job may be discovering/running (after a clean close or a reconcile)")
    parser.add_argument("--originals-manifest", help="S05 V43: JSON {relative path: sha256} (or {\"sha256\": {...}}) of the originals")
    parser.add_argument("--artifact-coverage", help="S05 V40: JSON {artifact sha256 hex: {\"swift\": coverage sha256, "
                        "\"producer\": coverage sha256}} recorded by the DurabilityHost")
    parser.add_argument("--originals-root", help="S05 V43: the folder the manifest's paths are relative to")
    parser.add_argument("--gc-removed", help="S05b V57: JSON {\"removed\": [{hash, mtime, sweptAt}], \"kept\": [{hash, why}]} "
                        "recorded around a storage cleanup")
    parser.add_argument("--migration-set", help="S05b V59: the pre-migration backup set folder of this catalog")
    parser.add_argument("--expect-history-counts", help="S06 V71: JSON {\"revisions\": n, \"history_events\": n, \"artifacts\": n} "
                        "recorded before the exports (export creates none of them)")
    parser.add_argument("--allow-pending-folder-ops", action="store_true",
                        help="S19b V92: a `pending` folder journal row is expected (the catalog was copied between a kill and the "
                        "reconciliation at the next open)")
    args = parser.parse_args()

    if args.emit_schema:
        connection, _ = open_read_only(args.emit_schema, force_immutable=True)
        try:
            sys.stdout.write(render_schema(connection))
        finally:
            connection.close()
        return 0
    if not args.package:
        parser.error("--package is required")

    report, facts = verify(args)
    result = {
        "schemaVersion": 1,
        "tool": "Tests/IndependentVerifier/verify_catalog.py",
        "python": platform.python_version(),
        "sqlite": sqlite3.sqlite_version,
        "package": display_path(args.package),
        "facts": facts,
        "assertions": report.assertions,
        "result": "PASS" if report.passed else "FAIL",
    }
    text = json.dumps(result, indent=2, sort_keys=True, default=str)
    if args.output:
        with open(args.output, "w", encoding="utf-8") as handle:
            handle.write(text + "\n")
    print(text)
    return 0 if report.passed else 1


if __name__ == "__main__":
    sys.exit(main())
