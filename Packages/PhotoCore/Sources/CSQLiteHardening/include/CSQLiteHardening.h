#ifndef CSQLITEHARDENING_H
#define CSQLITEHARDENING_H

// ADR-057: hardening of a connection to an untrusted SQLite file (another person's Lightroom
// catalog; S05b: a backup being restored). `sqlite3_db_config` is variadic, so Swift cannot call
// it directly; these three functions are the whole C surface. Only PhotoCatalog depends on this
// target, and only its LightroomSource and Backup folders import it (Scripts/verify-dependencies.sh).

#include <sqlite3.h>

/// Turns on `SQLITE_DBCONFIG_DEFENSIVE` and sets `SQLITE_LIMIT_LENGTH` to `maximum_length`, then
/// reads both back. Returns 0 when both are in effect; otherwise the number of the step that
/// failed (1 no connection or a bad length, 2 defensive mode, 3 the length limit).
int trsqlite_harden_untrusted(sqlite3 *db, int maximum_length);

/// 1 when `SQLITE_DBCONFIG_DEFENSIVE` is on, 0 when it is off, -1 when it cannot be read.
int trsqlite_defensive_enabled(sqlite3 *db);

/// The connection's current `SQLITE_LIMIT_LENGTH`, or -1 without a connection.
int trsqlite_length_limit(sqlite3 *db);

#endif
