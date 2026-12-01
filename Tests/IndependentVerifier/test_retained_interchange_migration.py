#!/usr/bin/env python3
"""Self-test of the one retained-interchange store's migration (batch B1-I; ADR-075 item 1; migrations v13 and v14).

  python3 -B Tests/IndependentVerifier/test_retained_interchange_migration.py

Standard library only; the DDL comes from the migration files' markers (as `build_golden_schema.py` reads it), never
from the app. A schema-12 catalog (the committed synthetic `v12-populated.sql`) is given two retained sidecars the way
S22b's schema-12 build stored them (`sidecar_reads` + `retained_sidecars`); then the v13 DDL runs and must

- move every `retained_sidecars` row into `retained_interchange` as (`xmpSidecar`, `sidecar`, position 0) with the same
  owner, bytes, length, SHA-256 and command, and drop the v12 table;
- leave a store that is append-only and refuses rows without an owner, rows with a source and role that do not belong
  together, a position on a row that is not a history step's, and a second row for one (owner, role, position);
- pass V-RI1 (`catalog_sidecar_checks.verify_retained_interchange`).

The v14 DDL must then refuse kept history settings without their `lightroom_history` step or with another hash.
A v13 step that fails in its transaction must leave the schema-12 catalog exactly as it was (rows included), and
v12 + v13 + v14 must render the committed golden `schema-v14.sql`.

Synthetic rows only: this proves what the DDL does, never that the app's migrator ran (that is a phase-2 check).
Exit status: 0 when every case behaves as expected, 1 otherwise.
"""

import hashlib
import os
import sqlite3
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "..", "Fixtures", "catalog")
sys.dont_write_bytecode = True
sys.path.insert(0, HERE)
sys.path.insert(0, FIXTURES)
import catalog_sidecar_checks  # noqa: E402
from build_golden_schema import extract_ddl, render  # noqa: E402

SIDECARS = {1: b"<x:xmpmeta xmlns:x='adobe:ns:meta/'>synthetic sidecar one</x:xmpmeta>",
            2: b"<x:xmpmeta xmlns:x='adobe:ns:meta/'>synthetic sidecar two, a little longer than the first</x:xmpmeta>"}


def schema12_catalog():
    """v12-populated with a retained sidecar for the imported RAW items at ordinals 1 and 2 of its completed import."""
    connection = sqlite3.connect(":memory:", isolation_level=None)
    connection.execute("PRAGMA foreign_keys = ON")
    with open(os.path.join(FIXTURES, "v12-populated.sql"), encoding="utf-8") as handle:
        connection.executescript(handle.read())
    for ordinal, text in SIDECARS.items():
        job, variant, command = connection.execute(
            """SELECT i.job_id, v.variant_id, r.command_id FROM import_items i
               JOIN variants v ON v.asset_id = i.asset_id AND v.copy_of_variant IS NULL
               JOIN revisions r ON r.revision_id = v.baseline_revision
               WHERE i.state = 'imported' AND i.ordinal = ?""", (ordinal,)).fetchone()
        digest = hashlib.sha256(text).digest()
        connection.execute(
            """INSERT INTO sidecar_reads(job_id, ordinal, variant_id, command_id, sidecar_ordinal, sidecar_file_name, sidecar_sha256, sidecar_size,
                   process_version, outcome, reason, error, applied, substituted, deferred, unsupported, unknown, default_assumed,
                   unverified_mapping, local_corrections, lens_settings, rating, label, label_slot, detail, table_version)
               VALUES(?, ?, ?, ?, NULL, ?, ?, ?, NULL, 'metadataOnly', NULL, NULL, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL, NULL, NULL, ?, 'synthetic')""",
            (job, ordinal, variant, command, f"IMG_{ordinal}.xmp", digest, len(text), b"{}"))
        connection.execute("INSERT INTO retained_sidecars(variant_id, sidecar_sha256, decoded_length, compressed, command_id) VALUES(?, ?, ?, ?, ?)",
                           (variant, digest, len(text), zlib.compress(text), command))
    return connection


def migrate_atomically(connection, version, fail):
    """One migration step as the app runs it: the DDL and the version record in one transaction, statement by
    statement (`executescript` would commit first), so an injected failure rolls the whole step back."""
    statements, buffer = [], ""
    for line in extract_ddl(version).splitlines(True):
        buffer += line
        if sqlite3.complete_statement(buffer):
            statements.append(buffer)
            buffer = ""
    connection.execute("BEGIN")
    try:
        for statement in statements:
            connection.execute(statement)
        connection.execute(f"INSERT INTO grdb_migrations VALUES('v{version}')")
        connection.execute(f"UPDATE catalog_info SET schema_version = {version}, min_writer = {version}")
        if fail:
            raise RuntimeError("injected failure after the last statement")
        connection.execute("COMMIT")
    except Exception:
        connection.execute("ROLLBACK")
        raise


def snapshot(connection):
    """Everything a failed step must leave untouched: the schema, the version record, the retained rows."""
    return (render(connection), connection.execute("SELECT schema_version, min_reader, min_writer FROM catalog_info").fetchall(),
            connection.execute("SELECT identifier FROM grdb_migrations ORDER BY identifier").fetchall(),
            [tuple(bytes(v) if isinstance(v, (bytes, memoryview)) else v for v in row)
             for row in connection.execute("SELECT * FROM retained_sidecars ORDER BY variant_id")])


class Report:
    def __init__(self):
        self.results = {}

    def check(self, identifier, description, passed, expected=None, actual=None):
        self.results[identifier] = (bool(passed), actual)


def refuses(connection, sql, parameters=(), message=None):
    try:
        connection.execute(sql, parameters)
    except sqlite3.IntegrityError as error:
        return message is None or message in str(error)
    return False


def main():
    failures = []

    def expect(name, condition, detail=None):
        if not condition:
            failures.append((name, detail))
        print(("ok   " if condition else "FAIL ") + name + ("" if condition or detail is None else f"  {detail!r}"))

    # ---- a failed v13 step leaves schema 12 exactly as it was -------------------------------------------------
    failed = schema12_catalog()
    before = snapshot(failed)
    try:
        migrate_atomically(failed, 13, fail=True)
        expect("the injected failure is raised", False)
    except RuntimeError:
        pass
    expect("a v13 step that fails leaves the schema-12 catalog, its version record and its retained sidecars as they were",
           snapshot(failed) == before)
    failed.close()

    # ---- v13 moves the rows -----------------------------------------------------------------------------------
    connection = schema12_catalog()
    old = {bytes(v): (bytes(sha), length, bytes(data), bytes(command)) for v, sha, length, data, command in
           connection.execute("SELECT variant_id, sidecar_sha256, decoded_length, compressed, command_id FROM retained_sidecars")}
    expect("the schema-12 catalog holds two retained sidecars", len(old) == 2)
    migrate_atomically(connection, 13, fail=False)
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    expect("v12's retained_sidecars is gone and retained_interchange exists", "retained_sidecars" not in tables and "retained_interchange" in tables)
    moved = {bytes(owner): (role, position, source, bytes(sha), length, bytes(data), bytes(command))
             for owner, role, position, source, data, sha, length, command in
             connection.execute("SELECT owner_id, role, position, source, compressed, decoded_sha256, decoded_length, command_id FROM retained_interchange")}
    expect("every retained sidecar was moved with its owner, bytes, length, SHA-256 and command",
           moved == {variant: ("sidecar", 0, "xmpSidecar", sha, length, data, command) for variant, (sha, length, data, command) in old.items()})
    expect("the moved bytes inflate to the sidecars that were read",
           sorted(zlib.decompress(row[5]) for row in moved.values()) == sorted(SIDECARS.values()))
    expect("the sidecar reads are untouched", connection.execute("SELECT count(*) FROM sidecar_reads").fetchone()[0] == 2)
    expect("foreign keys hold after the move", connection.execute("PRAGMA foreign_key_check").fetchall() == [])
    report = Report()
    catalog_sidecar_checks.verify_retained_interchange(connection, report, {})
    expect("V-RI1 passes on the migrated catalog", report.results["V-RI1-retained-interchange"][0], report.results["V-RI1-retained-interchange"][1])
    expect("the verifier reads the moved rows as the retained sidecars",
           {bytes(row[0]) for row in catalog_sidecar_checks.retained_sidecar_rows(connection)} == set(old))

    # ---- the store's own rules ----------------------------------------------------------------------------------
    variant = next(iter(old))
    command = old[variant][3]
    other = connection.execute("SELECT variant_id FROM variants WHERE variant_id NOT IN (SELECT owner_id FROM retained_interchange) LIMIT 1").fetchone()[0]
    snapshot_id = connection.execute("SELECT snapshot_id FROM snapshots LIMIT 1").fetchone()[0]
    text = b"s = { Exposure2012 = 0.5 }"
    row = (zlib.compress(text), hashlib.sha256(text).digest(), len(text), command)
    insert = "INSERT INTO retained_interchange(owner_id, role, position, source, compressed, decoded_sha256, decoded_length, command_id) VALUES(?, ?, ?, ?, ?, ?, ?, ?)"
    expect("an update is refused (append-only)", refuses(connection, "UPDATE retained_interchange SET decoded_length = 1", message="immutable"))
    expect("a delete is refused (append-only)", refuses(connection, "DELETE FROM retained_interchange", message="permanent"))
    expect("a row whose owner is no variant is refused", refuses(connection, insert, (os.urandom(16), "developSettings", 0, "lightroomCatalog") + row,
                                                               message="need their variant or snapshot"))
    expect("snapshot settings owned by a variant are refused", refuses(connection, insert, (other, "snapshotSettings", 0, "lightroomCatalog") + row,
                                                                      message="need their variant or snapshot"))
    expect("a sidecar filed under the Lightroom source is refused", refuses(connection, insert, (other, "sidecar", 0, "lightroomCatalog") + row))
    expect("a Lightroom text filed under the sidecar source is refused", refuses(connection, insert, (other, "developSettings", 0, "xmpSidecar") + row))
    expect("an unknown role is refused", refuses(connection, insert, (other, "script", 0, "lightroomCatalog") + row))
    expect("an unknown source is refused", refuses(connection, insert, (other, "developSettings", 0, "plugin") + row))
    expect("a position on a row that is not a history step's is refused", refuses(connection, insert, (other, "developSettings", 1, "lightroomCatalog") + row))
    expect("more than 8 MiB of declared text is refused",
           refuses(connection, insert, (other, "developSettings", 0, "lightroomCatalog", row[0], row[1], (8 << 20) + 1, command)))
    expect("a second sidecar for one photo is refused", refuses(connection, insert, (variant, "sidecar", 0, "xmpSidecar") + row))
    connection.execute(insert, (other, "developSettings", 0, "lightroomCatalog") + row)
    connection.execute(insert, (other, "metadataPacket", 0, "lightroomCatalog") + row)
    connection.execute(insert, (snapshot_id, "snapshotSettings", 0, "lightroomCatalog") + row)
    expect("a Lightroom photo's settings and packet and a snapshot's settings are accepted",
           connection.execute("SELECT count(*) FROM retained_interchange WHERE source = 'lightroomCatalog'").fetchone()[0] == 3)

    # ---- v14: kept history settings need their step -------------------------------------------------------------
    before14 = (render(connection), connection.execute("SELECT count(*) FROM retained_interchange").fetchone()[0])
    try:
        migrate_atomically(connection, 14, fail=True)
        expect("the injected failure is raised", False)
    except RuntimeError:
        pass
    expect("a v14 step that fails leaves the schema-13 catalog and the store's rows as they were",
           (render(connection), connection.execute("SELECT count(*) FROM retained_interchange").fetchone()[0]) == before14
           and connection.execute("SELECT schema_version FROM catalog_info").fetchone()[0] == 13)
    migrate_atomically(connection, 14, fail=False)
    with open(os.path.join(FIXTURES, "schema-v14.sql"), encoding="utf-8") as handle:
        expect("v12 + v13 + v14 render the committed golden schema-v14.sql", render(connection) == handle.read())
    step = (other, "historyStepSettings", 0, "lightroomCatalog") + row
    expect("kept history settings without a Lightroom history step are refused", refuses(connection, insert, step, message="need their Lightroom history step"))
    connection.execute("INSERT INTO lightroom_history(variant_id, position, name, step_date, settings_sha256, command_id) VALUES(?, 0, 'Import', NULL, ?, ?)",
                       (other, hashlib.sha256(b"another text").digest(), command))
    expect("kept history settings whose hash is not the step's are refused", refuses(connection, insert, step, message="need their Lightroom history step"))
    connection.execute("INSERT INTO lightroom_history(variant_id, position, name, step_date, settings_sha256, command_id) VALUES(?, 1, 'Exposure', NULL, ?, ?)",
                       (other, row[1], command))
    connection.execute(insert, (other, "historyStepSettings", 1, "lightroomCatalog") + row)
    expect("kept history settings with their step and its hash are accepted",
           connection.execute("SELECT count(*) FROM retained_interchange WHERE role = 'historyStepSettings'").fetchone()[0] == 1)
    report = Report()
    catalog_sidecar_checks.verify_retained_interchange(connection, report, {})
    expect("V-RI1 passes with every source and role present", report.results["V-RI1-retained-interchange"][0],
           report.results["V-RI1-retained-interchange"][1])
    connection.close()

    print(f"{len(failures)} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
