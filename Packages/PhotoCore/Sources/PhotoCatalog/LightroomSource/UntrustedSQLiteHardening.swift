internal import CSQLiteHardening
import GRDB
import PhotoDomain

/// ADR-057: `SQLITE_DBCONFIG_DEFENSIVE` and `SQLITE_LIMIT_LENGTH` on a connection to an untrusted
/// SQLite file, through the `CSQLiteHardening` C shim (`sqlite3_db_config` is variadic and cannot
/// be called from Swift). These add to the pragmas and SQL rules of the caller; they replace none.
///
/// Used by the Lightroom reader on the staged catalog copy, and by S05b's backup inspection and
/// restore on a backup's database (``BackupSchemaGuard/harden(_:)``). Only this file imports the
/// shim: `Scripts/verify-dependencies.sh` (rule 9b) admits it in `PhotoCatalog/LightroomSource` and
/// `PhotoCatalog/Backup` only.
enum UntrustedSQLiteHardening {
    /// 64 MiB: above the 8 MiB Lua-table bound, and the cap the S23 brief (section 2.7) names for
    /// any legitimate value of a Lightroom catalog.
    static let maximumValueLength: Int32 = 64 << 20

    /// Applies both settings and reads them back; throws `databaseFailure` when either is not in
    /// effect (the connection must then not be used).
    static func apply(_ db: Database, maximumValueLength: Int32 = UntrustedSQLiteHardening.maximumValueLength) throws {
        guard let connection = db.sqliteConnection else {
            throw PhotoError(.databaseFailure, safeDiagnostic: "untrusted SQLite hardening: no open connection")
        }
        let failedStep = trsqlite_harden_untrusted(connection, maximumValueLength)
        guard failedStep == 0 else {
            throw PhotoError(.databaseFailure, safeDiagnostic: "untrusted SQLite hardening not in effect (step \(failedStep))")
        }
    }

    /// S23c: a read-only GRDB configuration for another untrusted Lightroom SQLite file (the staged
    /// `previews.db`), with exactly the S23a catalog reader's hardening: this shim's two settings,
    /// then `trusted_schema = OFF`, `cell_size_check = ON`, `mmap_size = 0`, `query_only = ON`, each
    /// read back. No foreign keys, a 2 s busy timeout.
    static func readOnlyConfiguration(label: String) -> Configuration {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.foreignKeysEnabled = false
        configuration.busyMode = .timeout(2)
        configuration.label = label
        configuration.prepareDatabase { db in
            try UntrustedSQLiteHardening.apply(db)
            try db.execute(sql: """
                PRAGMA trusted_schema = OFF;
                PRAGMA cell_size_check = ON;
                PRAGMA mmap_size = 0;
                PRAGMA query_only = ON;
                """)
            for (pragma, expected) in [("trusted_schema", Int64(0)), ("cell_size_check", 1), ("query_only", 1)] {
                let value = try DatabaseValue.fetchOne(db, sql: "PRAGMA \(pragma)").flatMap(LightroomValues.int64)
                guard value == expected else {
                    throw PhotoError(.databaseFailure, safeDiagnostic: "untrusted SQLite hardening not in effect: \(pragma)")
                }
            }
        }
        return configuration
    }

    /// The connection's defensive flag (1 on, 0 off, -1 unreadable) and value-length limit.
    static func state(_ db: Database) -> (defensive: Int, lengthLimit: Int) {
        guard let connection = db.sqliteConnection else { return (-1, -1) }
        return (Int(trsqlite_defensive_enabled(connection)), Int(trsqlite_length_limit(connection)))
    }
}
