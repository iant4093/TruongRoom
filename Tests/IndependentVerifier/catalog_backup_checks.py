"""S05b checks of the independent catalog verifier (V51, V52, V57, V59). Standard library only.

Imported by verify_catalog.py for schema-5 packages. Written from the S05b brief (sections 2.4,
2.6, 4, 5, 6 and 8.4) and document 30, not from the Swift code: everything is derived from the
catalog bytes, the package's files and (for V59) the pre-migration backup set, read-only.

- V51 schema 5: the version records agree (grdb_migrations v1…v5, catalog_info 5/1/5) and the v5
  objects exist (the golden comparison is V07).
- V52 backup rows: at most one `running` row per catalog; pins only for `running` rows; `complete`
  rows carry their hashes, sizes and finish time; `failed` ⇔ an error code; set names follow
  `<yyyyMMdd-HHmmss>Z-<backup-uuid>` with the row's own ID; display names hold no path;
  `backup_settings` has exactly one row with in-range values; `catalog_events` in their domain.
- V57 storage GC: every `artifacts` row has its file (V40 checks bytes); every table with a foreign
  key to `artifacts` is in the GC registry; with --gc-removed (the probe's record of what a sweep
  removed, taken before and after it): every removed hash is neither a row nor a pin now and was
  older than the 24 h grace when removed.
- V59 migration (--migration-set <set>): every row of the pre-migration set's database is present,
  unchanged in the set's columns, in the migrated catalog (rows created after the migration are
  allowed only where a sequence orders them after the set); the `migrated` event names that set's
  backup ID, schema and sequence; a `complete` `preMigration` row of this catalog ID records it.
"""

import catalog_versions
import json
import os
import re
import sqlite3
import time
import uuid
from urllib.parse import quote

import catalog_versions  # the registered schema versions (8 is reserved and unused)

V5_TABLES = {"backup_settings", "backup_manifests", "backup_artifacts", "catalog_events"}
STATES = {"running", "complete", "failed", "cancelled", "abandoned"}
REASONS = {"scheduled", "manual", "preMigration"}
SET_NAME = re.compile(r"^(\d{8})-(\d{6})Z-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$")
# The tables the GC mark covers (brief section 5); a new artifact FK table must be added in the
# app's registry and here, or V57 fails.
GC_REGISTRY = {"revision_artifacts", "backup_artifacts"}
# S23c (v14): kept Lightroom previews and Smart Previews (`artifact_hash` columns) are GC roots too.
GC_REGISTRY = GC_REGISTRY | {"lightroom_previews", "lightroom_smart_previews"}
GRACE_SECONDS = 24 * 3600
# Tables whose rows never change once written (they may only gain rows); a sequence column orders
# rows made after the migration.
APPEND_ONLY = {"assets", "commands", "revisions", "history_events", "artifacts", "revision_artifacts", "source_roots",
               "asset_locations", "jobs", "import_items", "snapshots", "batches", "batch_items"}
SEQUENCE_COLUMN = {"commands": "sequence", "revisions": "sequence", "history_events": "sequence", "snapshots": "sequence"}
# Columns later commands may change in place (a refreshed bookmark; S19b: a journaled folder
# rename or move and Locate Missing Folder rewrite a location's path, key and availability). They
# are left out of the "unchanged in the set's columns" comparison; V92 checks them on their own.
MUTABLE_COLUMNS = {"asset_locations": {"relative_path", "location_key", "volume_uuid", "availability"},
                   "source_roots": {"bookmark", "volume_uuid", "display_path"},
                   # S23c: a relink fills an offline Lightroom original's size and hash once (trigger
                   # assets_offline_fill_once; V-L9, V-L6 and V-L18 check the fill).
                   "assets": {"byte_length", "source_hash"}}
# Tables a later migration rebuilt with other columns: the set's rows are read through this
# statement instead (the generic Library undo list keeps the batch entries in order).
RESHAPED = {"library_undo_entries": ("batch_id", "SELECT stack, position, entry_id FROM library_undo_entries WHERE entry_kind = 'batch'")}
VERSION_TABLES = {"catalog_info", "grdb_migrations"}


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def verify_s05b(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    # V51
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    version = rows("SELECT schema_version, min_reader, min_writer FROM catalog_info")
    migrations = sorted(identifier for (identifier,) in rows("SELECT identifier FROM grdb_migrations"))
    # S06: schema 6 keeps every v5 object (the expected record follows the package's own schema).
    expected_schema = catalog_versions.registered_from(version[0][0] if version else None, 5)
    expected_migrations = catalog_versions.migrations(expected_schema)
    report.check("V51-schema-v5", "schema ≥5 (min_reader 1, min_writer = schema; grdb_migrations v1…vN) with backup_settings, "
                 "backup_manifests, backup_artifacts and catalog_events",
                 version == [(expected_schema, 1, expected_schema)] and migrations == expected_migrations and V5_TABLES <= tables,
                 {"version": [expected_schema, 1, expected_schema], "migrations": expected_migrations},
                 {"version": version, "migrations": migrations, "tables": sorted(tables & V5_TABLES)})
    if not V5_TABLES <= tables:
        return

    # V52
    problems = []
    catalog_id = rows("SELECT catalog_id FROM catalog_info")[0][0]
    settings = rows("SELECT singleton, destination_bookmark, destination_display, trigger_mode, overdue_after_hours, keep_daily, keep_weekly, "
                    "keep_monthly FROM backup_settings")
    if len(settings) != 1:
        problems.append({"problem": f"backup_settings has {len(settings)} rows"})
    else:
        singleton, bookmark, display, mode, hours, daily, weekly, monthly = settings[0]
        if singleton != 1 or mode not in ("overdueIdle", "manual") or not (type(hours) is int and 1 <= hours <= 8760):
            problems.append({"problem": "backup_settings mode or threshold outside its domain"})
        if not all(type(v) is int for v in (daily, weekly, monthly)) or not (0 <= daily <= 366 and 0 <= weekly <= 520 and 0 <= monthly <= 1200) \
                or daily + weekly + monthly < 1:
            problems.append({"problem": "backup_settings retention outside its domain"})
        if (bookmark is None) != (display is None):
            problems.append({"problem": "a destination bookmark without a display name (or the reverse)"})
        if display is not None and ("/" in display or not 1 <= len(display.encode()) <= 255):
            problems.append({"problem": "the destination display name holds a path"})
    running_per_catalog = {}
    pins = {}
    for backup, artifact in rows("SELECT backup_id, artifact_hash FROM backup_artifacts"):
        pins.setdefault(backup, set()).add(artifact)
    known = set()
    states = {}
    for (backup, source_catalog, sequence, schema, reason, state, set_name, display, database_bytes, database_sha, manifest_sha,
         artifact_count, artifact_bytes, error_code, started, finished) in rows(
            "SELECT backup_id, source_catalog_id, source_sequence, source_schema_version, reason, state, set_name, destination_display, "
            "database_bytes, database_sha256, manifest_sha256, artifact_count, artifact_bytes, error_code, started_at_ms, finished_at_ms "
            "FROM backup_manifests"):
        known.add(backup)
        bid = hexid(backup)
        states[state] = states.get(state, 0) + 1
        if state not in STATES or reason not in REASONS:
            problems.append({"backup": bid, "problem": "state or reason outside its domain"})
        if state == "running":
            running_per_catalog[source_catalog] = running_per_catalog.get(source_catalog, 0) + 1
        elif backup in pins:
            problems.append({"backup": bid, "problem": f"a {state} backup still holds {len(pins[backup])} pins"})
        if state == "complete":
            if not (isinstance(database_sha, bytes) and len(database_sha) == 32 and isinstance(manifest_sha, bytes) and len(manifest_sha) == 32
                    and type(database_bytes) is int and database_bytes > 0 and type(artifact_count) is int and artifact_count >= 0
                    and type(artifact_bytes) is int and artifact_bytes >= 0 and type(finished) is int):
                problems.append({"backup": bid, "problem": "a complete backup without its hashes, sizes or finish time"})
        if (state == "failed") != (error_code is not None):
            problems.append({"backup": bid, "problem": "failed ⇔ error code violated"})
        match = SET_NAME.match(set_name or "")
        if not match or match.group(3) != bid:
            problems.append({"backup": bid, "problem": "set name does not follow <stamp>Z-<own backup id>"})
        if "/" in (display or "/"):
            problems.append({"backup": bid, "problem": "destination display holds a path"})
        if not (type(sequence) is int and sequence >= 0 and type(schema) is int and schema >= 1 and type(started) is int):
            problems.append({"backup": bid, "problem": "sequence, schema or start time outside its domain"})
    for catalog, count in running_per_catalog.items():
        if count > 1:
            problems.append({"catalog": hexid(catalog), "problem": f"{count} running backups"})
    for backup in pins:
        if backup not in known:
            problems.append({"backup": hexid(backup), "problem": "pins of an unknown backup"})
    for event, kind, source_catalog, backup, recorded in rows(
            "SELECT event_id, kind, source_catalog_id, backup_id, recorded_at_ms FROM catalog_events"):
        if kind not in ("migrated", "restored") or type(recorded) is not int:
            problems.append({"event": hexid(event), "problem": "catalog event outside its domain"})
    facts["s05bBackups"] = {"states": states, "pins": sum(len(v) for v in pins.values()),
                            "events": dict(rows("SELECT kind, count(*) FROM catalog_events GROUP BY kind")),
                            "ownRuns": sum(1 for (c,) in rows("SELECT source_catalog_id FROM backup_manifests") if c == catalog_id)}
    report.check("V52-backup-rows", "≤1 running backup per catalog; pins only for running rows; complete rows carry hashes/sizes/finish; "
                 "failed ⇔ error code; set names <stamp>Z-<own id>; no paths; one in-range backup_settings row; events in domain",
                 not problems, [], problems[:20])

    # V57
    gc_problems = []
    for table in sorted(tables):
        for reference in rows(f"SELECT \"table\" FROM pragma_foreign_key_list('{table}')"):
            if reference[0] == "artifacts" and table not in GC_REGISTRY:
                gc_problems.append({"table": table, "problem": "references artifacts but is not in the GC registry"})
    missing = []
    for (artifact,) in rows("SELECT artifact_hash FROM artifacts"):
        hexhash = artifact.hex()
        if not os.path.isfile(os.path.join(package, "artifacts", hexhash[:2], hexhash)):
            missing.append(hexhash)
    if missing:
        gc_problems.append({"problem": f"{len(missing)} registered artifacts have no file", "first": missing[:5]})
    removed_checked = 0
    if getattr(args, "gc_removed", None):
        with open(args.gc_removed, encoding="utf-8") as handle:
            record = json.load(handle)
        registered = {artifact.hex() for (artifact,) in rows("SELECT artifact_hash FROM artifacts")}
        pinned = {artifact.hex() for (artifact,) in rows("SELECT artifact_hash FROM backup_artifacts")}
        for entry in record.get("removed", []):
            removed_checked += 1
            hexhash = entry.get("hash", "")
            if hexhash in registered or hexhash in pinned:
                gc_problems.append({"artifact": hexhash, "problem": "a removed file is referenced or pinned"})
            sweep_time = float(entry.get("sweptAt", time.time()))
            if sweep_time - float(entry.get("mtime", sweep_time)) <= GRACE_SECONDS:
                gc_problems.append({"artifact": hexhash, "problem": "a removed file was younger than the 24 h grace"})
            if os.path.exists(os.path.join(package, "artifacts", hexhash[:2], hexhash)):
                gc_problems.append({"artifact": hexhash, "problem": "a file reported removed still exists"})
        for entry in record.get("kept", []):
            hexhash = entry.get("hash", "")
            if not os.path.exists(os.path.join(package, "artifacts", hexhash[:2], hexhash)):
                gc_problems.append({"artifact": hexhash, "problem": f"a file that had to be kept ({entry.get('why')}) is gone"})
    facts["s05bStorage"] = {"registry": sorted(GC_REGISTRY), "missingFiles": len(missing), "removedChecked": removed_checked}
    report.check("V57-storage-gc", "every artifacts row has its file; every artifact FK table is in the GC registry; removed files were "
                 "unreferenced, unpinned and older than 24 h; kept files remain", not gc_problems, [], gc_problems[:20])

    # V59
    if getattr(args, "migration_set", None):
        verify_migration(connection, report, facts, args.migration_set, catalog_id)


def open_set_database(path):
    uri = "file:" + quote(os.path.abspath(path)) + "?mode=ro&immutable=1"
    return sqlite3.connect(uri, uri=True)


def verify_migration(connection, report, facts, set_folder, catalog_id):
    problems = []
    with open(os.path.join(set_folder, "backup-manifest.json"), "rb") as handle:
        manifest = json.loads(handle.read().decode("utf-8"))
    old = open_set_database(os.path.join(set_folder, "catalog.sqlite"))
    try:
        set_info = old.execute("SELECT catalog_id, schema_version, committed_sequence FROM catalog_info").fetchone()
        set_sequence = set_info[2]
        old_tables = sorted(name for (name,) in old.execute("SELECT name FROM sqlite_master WHERE type = 'table'"))
        compared = {}
        for table in old_tables:
            if table in VERSION_TABLES:
                continue
            columns = [row[1] for row in old.execute(f"PRAGMA table_info('{table}')") if row[1] not in MUTABLE_COLUMNS.get(table, ())]
            select = ", ".join(f'"{c}"' for c in columns)
            before = sorted(old.execute(f"SELECT {select} FROM \"{table}\"").fetchall(), key=repr)
            new_columns = {row[1] for row in connection.execute(f"PRAGMA table_info('{table}')")}
            statement = f"SELECT {select} FROM \"{table}\""
            if table in RESHAPED and RESHAPED[table][0] in columns and RESHAPED[table][0] not in new_columns:
                statement = RESHAPED[table][1]
            try:
                after_rows = connection.execute(statement).fetchall()
            except sqlite3.Error as error:
                problems.append({"table": table, "problem": f"missing after the migration: {type(error).__name__}"})
                continue
            if table in SEQUENCE_COLUMN:
                index = columns.index(SEQUENCE_COLUMN[table])
                after_rows = [row for row in after_rows if row[index] <= set_sequence]
            after = sorted(after_rows, key=repr)
            if table in APPEND_ONLY or table in SEQUENCE_COLUMN:
                missing = [row for row in before if row not in set(after)]
                extra = [row for row in after if row not in set(before)] if table in SEQUENCE_COLUMN else []
                if missing or extra:
                    problems.append({"table": table, "problem": f"{len(missing)} rows of the set missing or changed, {len(extra)} extra at ≤ S"})
            compared[table] = len(before)
        facts["s05bMigrationCompared"] = compared
    finally:
        old.close()
    if manifest.get("reason") != "preMigration" or manifest.get("sourceCatalogID") != hexid(catalog_id) \
            or manifest.get("sourceSchemaVersion") != set_info[1] or manifest.get("sourceCommittedSequence") != set_sequence:
        problems.append({"problem": "the set's manifest is not this catalog's pre-migration backup of that state"})
    events = connection.execute(
        "SELECT from_schema, to_schema, backup_id, source_sequence FROM catalog_events WHERE kind = 'migrated'").fetchall()
    matching = [e for e in events if hexid(e[2]) == manifest.get("backupID")]
    # The migration ends at the schema the catalog now has (5 at S05b, 6 since S06; later slices add migrations).
    current = connection.execute("SELECT schema_version FROM catalog_info").fetchone()[0]
    if len(matching) != 1 or matching[0][0] != set_info[1] or matching[0][1] != current or matching[0][3] != set_sequence:
        problems.append({"problem": "no single migrated event naming the set's backup, schema and sequence", "events": len(events)})
    recorded = connection.execute(
        "SELECT reason, state, source_catalog_id, source_sequence FROM backup_manifests WHERE backup_id = ?",
        (uuid.UUID(manifest.get("backupID", "00000000-0000-0000-0000-000000000000")).bytes,)).fetchall()
    if recorded != [("preMigration", "complete", catalog_id, set_sequence)]:
        problems.append({"problem": "the pre-migration set is not recorded as a complete preMigration run of this catalog"})
    report.check("V59-migration", "every row of the pre-migration set is in the migrated catalog unchanged (in the set's columns); the "
                 "migrated event and a complete preMigration row name that set, schema and sequence", not problems, [], problems[:20])
