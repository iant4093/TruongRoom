#include "CSQLiteHardening.h"

#include <stddef.h>

int trsqlite_defensive_enabled(sqlite3 *db) {
    int enabled = -1;
    if (db == NULL) {
        return -1;
    }
    // A negative value queries the flag without changing it.
    if (sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, -1, &enabled) != SQLITE_OK) {
        return -1;
    }
    return enabled;
}

int trsqlite_length_limit(sqlite3 *db) {
    if (db == NULL) {
        return -1;
    }
    return sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1);
}

int trsqlite_harden_untrusted(sqlite3 *db, int maximum_length) {
    int enabled = -1;
    if (db == NULL || maximum_length < 1) {
        return 1;
    }
    if (sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, 1, &enabled) != SQLITE_OK || enabled != 1) {
        return 2;
    }
    // A value above the compile-time maximum is silently truncated, so the read-back decides.
    sqlite3_limit(db, SQLITE_LIMIT_LENGTH, maximum_length);
    if (sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1) != maximum_length) {
        return 3;
    }
    return 0;
}
