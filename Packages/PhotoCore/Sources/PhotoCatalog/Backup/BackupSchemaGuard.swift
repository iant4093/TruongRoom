import Foundation
import GRDB
import PhotoDomain

/// Hardening for backup databases, which are untrusted bytes when restored (S05b review F4).
///
/// Before any table of a backup database is read or the restored copy is opened writable:
/// - every connection runs with `trusted_schema=OFF` (no SQL function with side effects from a
///   view or trigger) and `cell_size_check=ON`;
/// - the schema must equal, object for object (type, name, table and whitespace-normalized SQL),
///   the schema this build creates for one of its known versions, so a set with an extra
///   trigger or view, a changed CHECK or a renamed column is refused as `integrityFailure`;
/// - `PRAGMA integrity_check` runs on the private restored copy over a read-write connection
///   before anything is written: only then does SQLite evaluate CHECK and NOT NULL (measured: on a
///   read-only connection it reports "ok" for a 2 MiB value that breaks a CHECK), so an oversized
///   value inserted with checks off is refused.
///
/// - every such connection also runs with `SQLITE_DBCONFIG_DEFENSIVE` and a 64 MiB
///   `SQLITE_LIMIT_LENGTH` (ADR-057 addendum), set through ``UntrustedSQLiteHardening`` (the
///   `CSQLiteHardening` C shim S23a brought; `sqlite3_db_config` is variadic and cannot be called
///   from Swift) and read back: a connection on which either is not in effect is not used. The
///   catalog's own largest value is 1 MiB (the schema's CHECK bounds), far below the limit.
///
/// The three connections that open a backup's bytes all take their settings from ``harden(_:)``:
/// the read-only inspection of a backup set (``SnapshotCopy/inspectBackup(at:schema:)``: verify,
/// and restore's first step), and restore's two opens of its private copy
/// (``GRDBCatalogMaintenance/finalizeRestoredDatabase(at:_:)``: the read-only schema guard, then
/// the read-write finalize). The installed catalog is opened afterwards like any catalog.
enum BackupSchemaGuard {
    /// Connection settings for reading or finalizing a backup database.
    static func harden(_ configuration: inout Configuration) {
        configuration.prepareDatabase { db in
            // ADR-057: defensive mode and the value-length limit, before any statement reads.
            try UntrustedSQLiteHardening.apply(db)
            try db.execute(sql: "PRAGMA trusted_schema = OFF")
            try db.execute(sql: "PRAGMA cell_size_check = ON")
        }
    }

    /// The schema objects of `db` in comparable form, read from `sqlite_master` only.
    static func objects(_ db: Database) throws -> [String] {
        try Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name").map { row in
            let type: String = row["type"]
            let name: String = row["name"]
            let table: String = row["tbl_name"]
            let sql: String? = row["sql"]
            return "\(type)|\(name)|\(table)|" + (sql.map(normalize) ?? "")
        }
    }

    static func normalize(_ sql: String) -> String {
        sql.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }).joined(separator: " ")
    }

    /// The schema versions a backup database may carry, one row per migration, with what that
    /// version adds (S06 phase 2, orchestrator note after the pre-build review). Every migration
    /// slice (v7–v11 …) **adds its row here** together with its golden `schema-vN.sql`; a test
    /// fails when a registered migration has no row, and each row's backup is restored in the
    /// tests. A version without a row is never accepted as known, even if a migration exists.
    static let restorableVersions: [Int64: String] = [
        1: "S02 core: catalog_info, assets, variants, revisions, history, commands, artifacts",
        2: "S03 import: source_roots, asset_locations, jobs (import), import_items",
        3: "S05 history: redo_entries, snapshots, recovery_checkpoints",
        4: "S05a metadata: pick/rating/label on revisions, batches, batch_items, library_undo_entries",
        5: "S05b backups: backup_settings, backup_manifests, backup_artifacts, catalog_events",
        6: "S06 export: jobs rebuilt (open kind, queued), output_roots, job_items",
        7: "S07 preview building: preview_build_jobs, preview_build_scope and their kind triggers",
        8: "S19b Library: collections, collection_members, library_settings, library_ops and items, removed_variants, folder_ops",
        9: "S19c descriptive metadata: keywords, descriptive_sets, revisions.descriptive_hash, variant_keywords, metadata_templates, definition_ops",
        10: "S20c virtual copies and stacks: variants.created_sequence/copy_of_variant/copy_of_revision/baseline_revision, stacks, stack_members",
        11: "S19d import options: asset_sidecars, import_second_copies, import_items.pair_key/phase/options_note, import_defaults_steps",
        12: "S22b sidecars at import: sidecar_reads, retained_sidecars and their immutability triggers",
        13: "S23b Lightroom import: lightroom_imports, import map, skips, roots, offline_originals, lightroom_history, collection_origins, keyword map; retained_interchange (retained_sidecars moved into it)",
        14: "S23c Lightroom relink: lightroom_relinks, lightroom_merged_variants, lightroom_previews, lightroom_smart_previews, the history-step trigger on retained_interchange",
    ]

    /// The schema objects after each known migration (built once, in memory, from this build's
    /// own migrations), keyed by schema version; only versions in ``restorableVersions``.
    static let expected: [Int64: [String]] = {
        var result: [Int64: [String]] = [:]
        let schema = CatalogSchema.production
        guard let queue = try? DatabaseQueue() else { return result }
        let migrator = schema.makeMigrator(bootstrap: CatalogBootstrap(catalogID: CatalogID()))
        for migration in schema.migrations {
            guard (try? migrator.migrate(queue, upTo: migration.identifier)) != nil,
                  let objects = try? queue.read({ db in try Self.objects(db) })
            else { continue }
            let version = Int64(migration.version.rawValue)
            guard restorableVersions[version] != nil else { continue }
            result[version] = objects
        }
        return result
    }()

    /// Refuses a backup database whose schema is not exactly one this build knows; returns the
    /// matching schema version.
    @discardableResult
    static func requireKnownSchema(_ db: Database) throws -> Int64 {
        let actual = try objects(db)
        for (version, objects) in expected where objects == actual {
            return version
        }
        let known = Set(expected.values.flatMap { $0 })
        // A newer catalog's schema is legitimately unknown: let the version gate refuse it by name
        // (`unsupportedFormat`), but only when it carries no view and no trigger this build does
        // not know (checked before anything is read from a table), and `catalog_info` is a table.
        let hostile = actual.contains { ($0.hasPrefix("view|") || $0.hasPrefix("trigger|")) && !known.contains($0) }
        let infoIsTable = actual.contains { $0.hasPrefix("table|catalog_info|") }
        if !hostile, infoIsTable,
           let declared = try? Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info WHERE singleton = 1"),
           declared > CatalogSchema.supportedWriterLevel {
            return declared
        }
        let extra = actual.filter { !known.contains($0) }
        let kinds = Set(extra.map { String($0.split(separator: "|").first ?? "") }).sorted()
        throw PhotoError(
            .integrityFailure,
            safeDiagnostic: "the backup database's schema is not one this build creates (unexpected \(kinds.isEmpty ? "objects" : kinds.joined(separator: ", ")))"
        )
    }
}
