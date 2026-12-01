#!/usr/bin/env python3
"""Independent read-only SQL reader for package tests (Python stdlib sqlite3).

  read_catalog_sql.py <database> <select statement>

Opens `file:<database>?mode=ro` (never writes data), runs one statement and prints JSON:
{"rows": [[...], ...]} with BLOBs as lowercase hex, or {"error": "<exception type>"} when
the database cannot be read. Always exits 0 after printing, 2 on usage errors.
"""

import json
import sqlite3
import sys
from urllib.parse import quote


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__)
        return 2
    database, statement = argv[1], argv[2]
    try:
        connection = sqlite3.connect("file:" + quote(database) + "?mode=ro", uri=True)
        try:
            rows = connection.execute(statement).fetchall()
        finally:
            connection.close()
        encoded = [[value.hex() if isinstance(value, bytes) else value for value in row] for row in rows]
        print(json.dumps({"rows": encoded}))
    except sqlite3.Error as error:
        print(json.dumps({"error": type(error).__name__}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
