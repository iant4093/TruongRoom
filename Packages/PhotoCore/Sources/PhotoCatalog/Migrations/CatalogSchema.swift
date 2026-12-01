import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// The identity of a catalog being created. Only the creation path supplies it, so
/// opening an existing package can never "create" a catalog in an empty or foreign
/// database (brief section 2.3, accepted).
struct CatalogBootstrap: Sendable {
    let catalogID: CatalogID
}

/// One registered schema migration. Identifiers are `"v1"`, `"v2"`, … and version N is
/// identifier `"vN"`.
struct CatalogMigration: Sendable {
    let version: CatalogSchemaVersion
    let minimumReader: Int64
    let minimumWriter: Int64
    let foreignKeyChecks: DatabaseMigrator.ForeignKeyChecks
    let migrate: @Sendable (Database, CatalogBootstrap?) throws -> Void

    var identifier: String { "v\(version.rawValue)" }
}

/// Catalog schema versions, their migrations and the open-time version gates.
///
/// Two version records exist and must agree (orchestrator decision C-5): GRDB's
/// `grdb_migrations` identifiers and `catalog_info.schema_version/min_reader/min_writer`.
/// Each migration updates `catalog_info` in its own transaction, so the version is
/// unchanged until the migration completes (document 30).
struct CatalogSchema: Sendable {
    /// `PRAGMA application_id` of every TruongRoom catalog: 0x54524354 ("TRCT").
    static let applicationID: Int32 = 0x5452_4354
    /// Reader and writer compatibility levels this build implements.
    static let supportedReaderLevel: Int64 = 1
    /// S03 raised the writer level to 2 with migration v2 (import tables): a v1-only build
    /// can still read a v2 catalog (`min_reader` 1) but never write it. S05 raises it to 3
    /// with migration v3 (history, undo/redo, snapshots, recovery checkpoints); S05a to 4 with
    /// migration v4 (flags/ratings/labels on revisions, batches, the Library undo list); S05b to
    /// 5 with migration v5 (backup settings, runs, live pins, lineage events); S06 to 6 with
    /// migration v6 (export jobs and items, output roots; `jobs` rebuilt, C6-1/C6-2); S07 to 7 with
    /// migration v7 (background preview-build job intents, ADR-044); S19b to 8 with migration v8
    /// (collections, Library ops, Remove from Catalog tombstones, the folder journal; dispatched as
    /// v9 and renumbered contiguously at integration: S19a needed no migration); S19c to 9 with
    /// migration v9 (descriptive metadata, keywords, templates; dispatched as v10, renumbered); S20c
    /// to 10 with migration v10 (virtual copies and stacks; dispatched as v11, renumbered); S19d to
    /// 11 with migration v11 (asset sidecars, second copies, import pairing; the next number after
    /// the rehearsal's v10); S22b to 12 with migration v12 (sidecar reads and retained sidecar bytes;
    /// dispatched as v13, renumbered in batch B1-H); S23b to 13 with migration v13 (Lightroom catalog
    /// import; dispatched as v12, renumbered in batch B1-I); S23c to 14 with migration v14 (Lightroom
    /// relink, merges, full history, kept previews).
    static let supportedWriterLevel: Int64 = Int64(V14LightroomRelinkSchema.version)

    let migrations: [CatalogMigration]

    /// The production schema: v1 (S02 core), v2 (S03 import jobs and locations), v3 (S05
    /// history, undo/redo, snapshots, recovery checkpoints), v4 (S05a flags, ratings, color
    /// labels, batches and the Library undo list) and v5 (S05b backup settings, runs, pins and
    /// lineage) and v6 (S06 export jobs, items and output roots), v7 (S07 preview-build job intents) and v8 (S19b collections,
    /// Library ops, tombstones and the folder journal), v9 (S19c descriptive metadata, keywords and
    /// templates), v10 (S20c virtual copies and stacks), v11 (S19d sidecars, second copies and
    /// import pairing), v12 (S22b sidecar reads), v13 (S23b Lightroom import) and v14 (S23c Lightroom relink). New catalogs run all of them at
    /// creation, each in its own transaction. An existing older catalog is `pendingMigration`: the factory still refuses its writable open
    /// (`migrationRequiresBackup`), and only ``GRDBCatalogMaintenance/migrate(_:lease:backup:)``
    /// migrates it, after a verified pre-migration backup (S05b brief section 4; ADR-043 item 5).
    /// Versions are contiguous (the merge renumbered S19b to v8 and S19c to v9): ``inspect(_:)``
    /// requires a catalog at schema N to have applied exactly v1…vN.
    static let production = CatalogSchema(migrations: [
        v1Migration(), v2Migration(), v3Migration(), v4Migration(), v5Migration(), v6Migration(), v7Migration(), v8Migration(),
        v9Migration(), v10Migration(), v11Migration(), v12Migration(), v13Migration(), v14Migration(),
    ])

    /// The production list with the pause-only barrier MG1 inside the v5 step (UI-test launches
    /// only; nil in normal use).
    static func production(barriers: (any FaultBarrierHook)?) -> CatalogSchema {
        guard let barriers else { return production }
        return CatalogSchema(migrations: [
            v1Migration(), v2Migration(), v3Migration(), v4Migration(), v5Migration(barrier: { barriers.reach(.mg1) }), v6Migration(),
            v7Migration(), v8Migration(), v9Migration(), v10Migration(), v11Migration(), v12Migration(), v13Migration(), v14Migration(),
        ])
    }

    /// v14 (S23c): Lightroom relink, merges on relink, the full-history option and the Lightroom
    /// previews and Smart Previews kept for offline originals. Additive DDL (new tables and
    /// triggers, including two on S23b's `offline_originals`); immediate foreign-key checks.
    static func v14Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V14LightroomRelinkSchema.version), minimumReader: 1,
            minimumWriter: Int64(V14LightroomRelinkSchema.version), foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V14LightroomRelinkSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v13 (S23b; dispatched as v12): Lightroom catalog import. Additive DDL (new tables and
    /// triggers); immediate foreign-key checks.
    static func v13Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V13LightroomImportSchema.version), minimumReader: 1,
            minimumWriter: Int64(V13LightroomImportSchema.version), foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V13LightroomImportSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v12 (S22b; dispatched as v13): sidecar reads and retained sidecar bytes. Additive DDL (two
    /// append-only tables and their triggers), immediate foreign-key checks.
    static func v12Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V12SidecarReadSchema.version), minimumReader: 1,
            minimumWriter: Int64(V12SidecarReadSchema.version), foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V12SidecarReadSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v11 (S19d): asset sidecars, second copies, the import pairing columns. Additive DDL (two
    /// tables, three nullable or defaulted columns), immediate foreign-key checks.
    static func v11Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V11ImportOptionsSchema.version), minimumReader: 1,
            minimumWriter: Int64(V11ImportOptionsSchema.version), foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V11ImportOptionsSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v10 (S20c; dispatched as v11): virtual copies and stacks. Additive DDL plus a backfill of
    /// `created_sequence` and `baseline_revision` from each variant's revisions; immediate
    /// foreign-key checks (the new columns are NULL or name existing rows).
    static func v10Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V10VariantsStacksSchema.version), minimumReader: 1,
            minimumWriter: Int64(V10VariantsStacksSchema.version), foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V10VariantsStacksSchema.ddl)
            // The backfill leaves no variant without a baseline (every variant has its import
            // revision); a catalog that breaks this is not migrated.
            let missing = try Int.fetchOne(db, sql: "SELECT count(*) FROM variants WHERE baseline_revision IS NULL OR created_sequence = 0") ?? 0
            guard missing == 0 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "\(missing) variants have no parentless first revision to use as baseline")
            }
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v8 (S19b): collections, Library ops, tombstones, the folder journal (the generic Library
    /// undo list exists since v4). Additive DDL, immediate foreign-key checks.
    static func v8Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V8LibrarySchema.version), minimumReader: 1, minimumWriter: Int64(V8LibrarySchema.version),
            foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V8LibrarySchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v9 (S19c; dispatched as v10): descriptive sets, keywords, the keyword mirror, templates and definition ops.
    /// Additive DDL (new tables, one nullable column on `revisions`), immediate foreign-key checks.
    static func v9Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(V9DescriptiveSchema.version), minimumReader: 1,
            minimumWriter: Int64(V9DescriptiveSchema.version), foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V9DescriptiveSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v7 (S07): preview-build job intents. Plain additive DDL, immediate foreign-key checks.
    static func v7Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(7), minimumReader: 1, minimumWriter: 7,
            foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V7PreviewBuildSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    /// v6 rebuilds `jobs` (a CHECK cannot be altered), so it runs with GRDB's deferred foreign-key
    /// checks: `PRAGMA foreign_keys=OFF` outside the transaction, the DDL, then
    /// `PRAGMA foreign_key_check` before COMMIT (verified against GRDB 7.11.1's Migration.swift).
    static func v6Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(6), minimumReader: 1, minimumWriter: 6,
            foreignKeyChecks: .deferred
        ) { db, _ in
            try db.execute(sql: V6ExportSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    static func v5Migration(
        failureInjection: (@Sendable (Database) throws -> Void)? = nil, barrier: (@Sendable () -> Void)? = nil
    ) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(5), minimumReader: 1, minimumWriter: 5,
            foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V5BackupSchema.ddl)
            barrier?()
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    static func v4Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(4), minimumReader: 1, minimumWriter: 4,
            foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V4MetadataSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    static func v3Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(3), minimumReader: 1, minimumWriter: 3,
            foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V3HistorySchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    static func v2Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        CatalogMigration(
            version: try! CatalogSchemaVersion(2), minimumReader: 1, minimumWriter: 2,
            foreignKeyChecks: .immediate
        ) { db, _ in
            try db.execute(sql: V2ImportSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
        }
    }

    static func v1Migration(failureInjection: (@Sendable (Database) throws -> Void)? = nil) -> CatalogMigration {
        // Fresh database with foreign keys ON (document 30), so immediate FK checks.
        CatalogMigration(
            version: try! CatalogSchemaVersion(1), minimumReader: 1, minimumWriter: 1,
            foreignKeyChecks: .immediate
        ) { db, bootstrap in
            guard let bootstrap else {
                throw PhotoError(
                    .unsupportedFormat, detail: .incompleteCatalog,
                    safeDiagnostic: "refusing to create a catalog schema while opening an existing catalog"
                )
            }
            try db.execute(sql: "PRAGMA application_id = \(applicationID)")
            try db.execute(sql: V1CoreSchema.ddl)
            #if DEBUG
            try failureInjection?(db)
            #endif
            try db.execute(sql: V1CoreSchema.insertCatalogInfo, arguments: [StoredValues.blob(bootstrap.catalogID)])
        }
    }

    var newest: CatalogMigration { migrations[migrations.count - 1] }
    var knownIdentifiers: [String] { migrations.map(\.identifier) }

    var versionSupport: VersionSupport<CatalogSchemaVersionKind> {
        let versions = Set(migrations.map(\.version))
        return VersionSupport(readable: versions, writable: [newest.version])
    }

    func makeMigrator(bootstrap: CatalogBootstrap?) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        // Never erase on schema change (brief 2.3).
        migrator.eraseDatabaseOnSchemaChange = false
        for migration in migrations {
            let version = migration.version.rawValue
            let minimumReader = migration.minimumReader
            let minimumWriter = migration.minimumWriter
            let body = migration.migrate
            migrator.registerMigration(migration.identifier, foreignKeyChecks: migration.foreignKeyChecks) { db in
                try body(db, bootstrap)
                try db.execute(
                    sql: "UPDATE catalog_info SET schema_version = ?, min_reader = ?, min_writer = ? WHERE singleton = 1",
                    arguments: [Int64(version), minimumReader, minimumWriter]
                )
                guard db.changesCount == 1 else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info row missing during migration")
                }
            }
        }
        return migrator
    }

    // MARK: Open-time inspection

    /// What an existing catalog database declares, read on a read-only connection.
    struct Inspection: Sendable {
        enum State: Sendable, Equatable {
            /// Schema equals the newest registered version.
            case current
            /// Registered migrations are not yet applied (needs a verified backup first).
            case pendingMigration
            /// Written by a newer build. `readable` when its minimum reader allows us.
            case newer(readable: Bool)
        }

        let catalogID: CatalogID
        let schemaVersion: Int64
        let minimumReader: Int64
        let minimumWriter: Int64
        let committedSequence: CatalogSequence
        let appliedIdentifiers: Set<String>
        let state: State
    }

    func inspect(_ db: Database) throws -> Inspection {
        let applicationID = try Int64.fetchOne(db, sql: "PRAGMA application_id") ?? 0
        let tables = try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        // Empty, or only GRDB's bookkeeping table left by a creation whose v1 transaction
        // rolled back: an incomplete catalog, never something the open path completes.
        if applicationID == 0 && tables.subtracting(["grdb_migrations"]).isEmpty {
            throw PhotoError(.unsupportedFormat, detail: .incompleteCatalog, safeDiagnostic: "catalog database has no schema")
        }
        guard applicationID == Int64(Self.applicationID) else {
            throw PhotoError(
                .unsupportedFormat, detail: .notACatalog,
                safeDiagnostic: "database application_id \(applicationID) is not a TruongRoom catalog"
            )
        }
        let applied: Set<String> = tables.contains("grdb_migrations")
            ? try String.fetchSet(db, sql: "SELECT identifier FROM grdb_migrations")
            : []
        guard !applied.isEmpty else {
            throw PhotoError(.unsupportedFormat, detail: .incompleteCatalog, safeDiagnostic: "catalog has no applied schema migration")
        }
        guard tables.contains("catalog_info") else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info table is missing")
        }
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT catalog_id, schema_version, min_reader, min_writer, committed_sequence FROM catalog_info"
        )
        guard rows.count == 1, let row = rows.first else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info has \(rows.count) rows, expected 1")
        }
        let catalogID: CatalogID = try StoredValues.entityID(row["catalog_id"], column: "catalog_id")
        let schemaVersion = try StoredValues.integer(row["schema_version"], column: "schema_version")
        let minimumReader = try StoredValues.integer(row["min_reader"], column: "min_reader")
        let minimumWriter = try StoredValues.integer(row["min_writer"], column: "min_writer")
        let committed = try CatalogSequence(try StoredValues.integer(row["committed_sequence"], column: "committed_sequence"))

        let known = Set(knownIdentifiers)
        let newestVersion = Int64(newest.version.rawValue)
        let state: Inspection.State
        if !applied.isSubset(of: known) || schemaVersion > newestVersion || minimumWriter > Self.supportedWriterLevel {
            state = .newer(readable: minimumReader <= Self.supportedReaderLevel)
        } else {
            // The catalog's version must be a registered one, and exactly the registered
            // migrations up to it must be applied.
            guard schemaVersion >= 1, migrations.contains(where: { Int64($0.version.rawValue) == schemaVersion }) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info.schema_version \(schemaVersion) is invalid")
            }
            // Contiguous versions (restored at integration; the merge renumbered the slices' migrations
            // v1…vN with no gap; batch B1-H: S19d v11, S22b v12): a catalog at schema N has applied
            // exactly v1…vN.
            let expected = Set((1...schemaVersion).map { "v\($0)" })
            guard applied == expected else {
                throw PhotoError(
                    .integrityFailure,
                    safeDiagnostic: "grdb_migrations (\(applied.count) applied) disagrees with schema_version \(schemaVersion)"
                )
            }
            state = schemaVersion < newestVersion ? .pendingMigration : .current
        }
        return Inspection(
            catalogID: catalogID, schemaVersion: schemaVersion, minimumReader: minimumReader,
            minimumWriter: minimumWriter, committedSequence: committed, appliedIdentifiers: applied, state: state
        )
    }
}
