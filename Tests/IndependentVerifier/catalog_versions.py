"""The catalog schema versions the independent verifier knows (standard library only).

One place for what every check module needs to agree on: which schema versions are registered,
their `(schema_version, min_reader, min_writer)` record and the `grdb_migrations` identifiers a
catalog at a given version must hold. Migrations are contiguous: the merge renumbered S19b's v9 to
v8, S19c's v10 to v9 and S20c's v11 to v10 (S19a needed no migration), batch B1-H S22b's v13 to v12 (S19d is v11)
and batch B1-I S23b's v12 to v13 (S23c is v14), so a schema N catalog has applied v1…vN.
Adding a migration means adding its number here (and its own check module), nothing else. Written
from the migration list in document 30, not from the Swift code.

S19b and S19c each wrote this module with different helper names; both sets are kept:
`identifiers()` = `migrations()`, `values()`, `is_registered()`, `registered_from()`.
"""

REGISTERED = (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14)
CURRENT = REGISTERED[-1]


def values(schema):
    """(schema_version, min_reader, min_writer): every migration so far keeps reader level 1."""
    return (schema, 1, schema)


def migrations(schema):
    """The sorted `grdb_migrations` identifiers of a catalog at `schema`."""
    return sorted(f"v{n}" for n in REGISTERED if n <= (schema or 0))


def identifiers(schema_version):
    """The grdb_migrations identifiers of a catalog at `schema_version`, sorted as text (S19b name)."""
    return migrations(schema_version)


def is_registered(schema_version):
    return schema_version in REGISTERED


def registered_from(schema, minimum):
    """`schema` when it is a registered version ≥ `minimum`, else `minimum` (what a check expects)."""
    return schema if schema in REGISTERED and schema >= minimum else minimum
