import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Connection settings for catalog databases (document 26, "Catalog bundle and
/// durability"): one DatabasePool per open catalog, at most four readers, foreign keys
/// ON, WAL, synchronous FULL, fullfsync ON, busy timeout 2 seconds.
///
/// Settings are applied **and read back** on every connection inside `prepareDatabase`,
/// which runs for the writer and for every lazily created reader. A connection whose
/// read-back differs fails to open, so no connection with weaker settings can exist.
///
/// Two GRDB 7.11.1 behaviors (read in its source at the pinned revision) require extra
/// steps, both handled here and verified by tests:
/// - `DatabasePool` enables WAL on the writer *after* `prepareDatabase` and then executes
///   `PRAGMA synchronous = NORMAL`. ``reassertWriterDurability(_:)`` therefore sets FULL
///   again on the writer once the pool is open, and the post-open audit re-reads it.
/// - Pool readers default to a 10-second busy timeout. `PRAGMA busy_timeout = 2000` in
///   `prepareDatabase` (which runs after GRDB's busy-mode setup) applies 2 s to all.
enum CatalogConnectionSettings {
    static let busyTimeoutMilliseconds = 2000
    static let maximumReaderCount = 4

    /// Test-only step run after the settings are applied and before they are read back
    /// (for example to weaken `synchronous`). Only reachable through internal (testable)
    /// initializers, and its call is compiled out of Release builds.
    typealias TestHook = @Sendable (Database, ConnectionSettingsAudit.Role) throws -> Void

    static func configuration(readonly: Bool, testHook: TestHook? = nil) -> Configuration {
        var configuration = Configuration()
        configuration.readonly = readonly
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(TimeInterval(busyTimeoutMilliseconds) / 1000)
        configuration.maximumReaderCount = maximumReaderCount
        configuration.label = "TruongRoom.catalog"
        configuration.prepareDatabase { db in
            try applyDurabilitySettings(db)
            let role: ConnectionSettingsAudit.Role = db.configuration.readonly ? .reader : .writer
            #if DEBUG
            try testHook?(db, role)
            #endif
            let audit = try readSettings(db, role: role)
            try requireBaseline(audit, includingJournalMode: false)
        }
        return configuration
    }

    static func applyDurabilitySettings(_ db: Database) throws {
        try db.execute(sql: """
            PRAGMA foreign_keys = ON;
            PRAGMA synchronous = FULL;
            PRAGMA fullfsync = ON;
            PRAGMA checkpoint_fullfsync = ON;
            PRAGMA busy_timeout = \(busyTimeoutMilliseconds);
            """)
    }

    /// Sets synchronous FULL again on the writer after GRDB's WAL setup lowered it.
    static func reassertWriterDurability(_ db: Database) throws {
        try db.execute(sql: "PRAGMA synchronous = FULL")
    }

    static func readSettings(_ db: Database, role: ConnectionSettingsAudit.Role) throws -> ConnectionSettingsAudit {
        func integer(_ pragma: String) throws -> Int {
            guard let value = try Int.fetchOne(db, sql: "PRAGMA \(pragma)") else {
                throw PhotoError(
                    .databaseFailure, detail: .durabilitySettingsUnavailable,
                    safeDiagnostic: "PRAGMA \(pragma) returned no value"
                )
            }
            return value
        }
        return ConnectionSettingsAudit(
            role: role,
            foreignKeys: try integer("foreign_keys"),
            synchronous: try integer("synchronous"),
            fullfsync: try integer("fullfsync"),
            checkpointFullfsync: try integer("checkpoint_fullfsync"),
            busyTimeoutMilliseconds: try integer("busy_timeout"),
            journalMode: try String.fetchOne(db, sql: "PRAGMA journal_mode")?.lowercased() ?? "unknown"
        )
    }

    /// Throws `databaseFailure` / `durabilitySettingsUnavailable` unless the audit meets the
    /// document 26 baseline. The journal mode is checked only once the pool has set WAL.
    static func requireBaseline(_ audit: ConnectionSettingsAudit, includingJournalMode: Bool) throws {
        var failures: [String] = []
        if audit.foreignKeys != 1 { failures.append("foreign_keys=\(audit.foreignKeys)") }
        if audit.synchronous != 2 { failures.append("synchronous=\(audit.synchronous)") }
        if audit.fullfsync != 1 { failures.append("fullfsync=\(audit.fullfsync)") }
        if audit.checkpointFullfsync != 1 { failures.append("checkpoint_fullfsync=\(audit.checkpointFullfsync)") }
        if audit.busyTimeoutMilliseconds != busyTimeoutMilliseconds {
            failures.append("busy_timeout=\(audit.busyTimeoutMilliseconds)")
        }
        if includingJournalMode && audit.journalMode != "wal" { failures.append("journal_mode=\(audit.journalMode)") }
        guard failures.isEmpty else {
            throw PhotoError(
                .databaseFailure, detail: .durabilitySettingsUnavailable,
                safeDiagnostic: "\(audit.role.rawValue) connection settings not in effect: " + failures.joined(separator: ", ")
            )
        }
    }
}
