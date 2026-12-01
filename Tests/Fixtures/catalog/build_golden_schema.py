#!/usr/bin/env python3
"""Renders the catalog schema golden files from the migration DDL in the Swift sources.

  build_golden_schema.py --version N [--check]   print (or --check against the file) the normalized
                                                 schema after every registered migration up to vN

Registered versions are contiguous (the merge renumbered S19b's v9 to v8, S19c's v10 to v9 and S20c's
v11 to v10; S19a needed no migration). REGISTERED must equal the `BEGIN Vn DDL` markers found in the
migration sources (`registered_versions()`); the script refuses to run otherwise.

The DDL is extracted between the `BEGIN Vn DDL` / `END Vn DDL` markers of
Packages/PhotoCore/Sources/PhotoCatalog/Migrations/*.swift, executed in an in-memory SQLite
database together with GRDB's own `grdb_migrations` table, and rendered in the normalized
form shared by SchemaSnapshot.swift and verify_catalog.py (whitespace runs collapsed).
This is independent of the app code path; the Swift schema tests compare the app-created
database with the same golden file.
"""

import argparse
import os
import re
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MIGRATIONS = os.path.join(REPO_ROOT, "Packages", "PhotoCore", "Sources", "PhotoCatalog", "Migrations")
APPLICATION_ID = 0x54524354
# The registered migrations in order (contiguous; S19b's v9, S19c's v10 and S20c's v11 were renumbered
# v8, v9 and v10 at integration; batch B1-H: S19d is v11 and S22b's v13 was renumbered v12; batch B1-I:
# S23b's v12 was renumbered v13; S23c is v14).
REGISTERED = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]
HEADER = (
    "-- TruongRoom catalog schema golden file (normalized sqlite_master). "
    "Frozen: a registered migration must never change it."
)


def extract_ddl(version):
    marker = re.compile(r"// BEGIN V%d DDL.*?\"\"\"\n(.*?)\n\s*\"\"\"\s*\n\s*// END V%d DDL" % (version, version), re.S)
    for name in sorted(os.listdir(MIGRATIONS)):
        with open(os.path.join(MIGRATIONS, name), encoding="utf-8") as handle:
            match = marker.search(handle.read())
        if match:
            return match.group(1)
    raise SystemExit(f"no V{version} DDL markers found")


def registered_versions():
    """Every migration version with DDL markers in the Swift sources, ascending."""
    found = set()
    for name in sorted(os.listdir(MIGRATIONS)):
        with open(os.path.join(MIGRATIONS, name), encoding="utf-8") as handle:
            found.update(int(number) for number in re.findall(r"// BEGIN V(\d+) DDL", handle.read()))
    return sorted(found)


def render(connection):
    lines = [HEADER, f"-- application_id: {connection.execute('PRAGMA application_id').fetchone()[0]}"]
    for kind, name, table, sql in connection.execute(
        "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name"
    ):
        lines.append(f"-- object: {kind}|{name}|{table}")
        if sql is not None:
            lines.append(" ".join(sql.split()) + ";")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    found = registered_versions()
    if found != REGISTERED or REGISTERED != list(range(1, len(REGISTERED) + 1)):
        sys.exit(f"build_golden_schema: REGISTERED {REGISTERED} must be contiguous and equal the DDL markers {found}")
    parser.add_argument("--version", type=int, required=True, choices=REGISTERED)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    connection = sqlite3.connect(":memory:")
    connection.execute(f"PRAGMA application_id = {APPLICATION_ID}")
    connection.execute("CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
    for version in REGISTERED:
        if version <= args.version:
            connection.executescript(extract_ddl(version))
    text = render(connection)
    golden = os.path.join(HERE, f"schema-v{args.version}.sql")
    if args.check:
        with open(golden, encoding="utf-8") as handle:
            same = handle.read() == text
        print("identical" if same else "DIFFERENT")
        return 0 if same else 1
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
