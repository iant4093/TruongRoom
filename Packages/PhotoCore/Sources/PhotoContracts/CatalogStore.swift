import Foundation
import PhotoDomain

/// Effective SQLite settings read back from one connection (document 26: "verify
/// effective settings on configured connections").
public struct ConnectionSettingsAudit: Sendable, Hashable, Codable {
    public enum Role: String, Sendable, Hashable, Codable {
        case writer
        case reader
    }

    public let role: Role
    public let foreignKeys: Int
    /// `PRAGMA synchronous`: 2 is FULL.
    public let synchronous: Int
    public let fullfsync: Int
    public let checkpointFullfsync: Int
    public let busyTimeoutMilliseconds: Int
    public let journalMode: String

    public init(
        role: Role, foreignKeys: Int, synchronous: Int, fullfsync: Int,
        checkpointFullfsync: Int, busyTimeoutMilliseconds: Int, journalMode: String
    ) {
        self.role = role
        self.foreignKeys = foreignKeys
        self.synchronous = synchronous
        self.fullfsync = fullfsync
        self.checkpointFullfsync = checkpointFullfsync
        self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
        self.journalMode = journalMode
    }

    /// Foreign keys ON, synchronous FULL, fullfsync ON, checkpoint_fullfsync ON,
    /// busy timeout 2 s, WAL (document 26).
    public var meetsBaseline: Bool {
        foreignKeys == 1 && synchronous == 2 && fullfsync == 1 && checkpointFullfsync == 1
            && busyTimeoutMilliseconds == 2000 && journalMode == "wal"
    }
}

/// The settings audit of every connection of an open catalog, plus SQLite identity.
public struct CatalogDurabilityAudit: Sendable, Hashable, Codable {
    public let connections: [ConnectionSettingsAudit]
    public let maximumReaderCount: Int
    public let sqliteVersion: String
    public let compileOptions: [String]

    public init(connections: [ConnectionSettingsAudit], maximumReaderCount: Int, sqliteVersion: String, compileOptions: [String]) {
        self.connections = connections
        self.maximumReaderCount = maximumReaderCount
        self.sqliteVersion = sqliteVersion
        self.compileOptions = compileOptions
    }

    public var allConnectionsMeetBaseline: Bool {
        !connections.isEmpty && connections.allSatisfy(\.meetsBaseline)
    }
}

/// An open catalog database (S02 subset: identity, audit, close). Edit, import and query
/// APIs arrive with their slices (S03/S05). Every method throws ``PhotoError`` only.
public protocol CatalogStore: AnyObject, Sendable {
    var summary: CatalogSummary { get }

    /// Reads back the settings of the writer (if any) and of every reader connection
    /// held simultaneously.
    func durabilityAudit() async throws -> CatalogDurabilityAudit

    /// Checkpoints (writable sessions) and closes every connection. Idempotent.
    func close() async throws

    /// Import job persistence (S03), or nil when this store has none.
    var importStore: (any ImportStore)? { get }
    /// Library grid queries (S03), or nil when this store has none.
    var libraryQuery: (any LibraryQuery)? { get }
    /// Develop's read-only source queries (S04), or nil when this store has none.
    var developQuery: (any DevelopQuery)? { get }
    /// Durable edits, history, checkpoints and snapshots (S05), or nil when this store has
    /// none (an older-schema or read-only session still answers reads through it, and refuses
    /// writes with `readOnlyCatalog`).
    var editStore: (any EditStore)? { get }
    /// Flag/rating/label batches and the Library undo list (S05a; schema 4), or nil when this
    /// store has none (an older schema).
    var batchStore: (any BatchStore)? { get }
    /// S20b: History-panel reads, history moves and snapshot rename/update (schema ≥ 3; no
    /// migration of its own), or nil when this store has none.
    var historyStore: (any HistoryStore)? { get }
    /// S05b: backup settings, runs, pins and the storage GC mark (schema ≥ 5), or nil.
    var backupStore: (any BackupCatalogStore)? { get }
    /// S06: export jobs, items and output roots (schema ≥ 6), or nil.
    var exportStore: (any ExportStore)? { get }
    /// S07: background preview-build job intents (schema ≥ 7), or nil.
    var previewBuildStore: (any PreviewBuildStore)? { get }
    /// S19b: collections, membership, Remove from Catalog and the generic Library undo list
    /// (schema ≥ 8), or nil.
    var collectionStore: (any CollectionStore)? { get }
    /// S19b: the Folders tree and the folder journal (schema ≥ 8), or nil.
    var folderStore: (any FolderStore)? { get }
    /// S19c: descriptive metadata, keywords and metadata templates (a schema with the S19c
    /// tables), or nil.
    var descriptiveStore: (any DescriptiveStore)? { get }
    /// S20c: reads of virtual copies and stacks (schema ≥ 11), or nil. Their commands are Library
    /// ops through ``collectionStore``.
    var variantStackStore: (any VariantStackStore)? { get }
    /// S19d: import options, companions, second copies and Synchronize Folder reads (schema ≥ 11),
    /// or nil.
    var importOptionsStore: (any ImportOptionsStore)? { get }
    /// S22b: sidecar reads at import, their report and retained bytes (schema ≥ 12), or nil.
    var sidecarStore: (any SidecarReadStore)? { get }
    /// S23b: Lightroom catalog imports (schema ≥ 13), or nil.
    var lightroomImportStore: (any LightroomImportStore)? { get }
    /// S23c: relink of offline Lightroom originals and Remove Imported Photos reads (schema ≥ 14), or nil.
    var lightroomRelinkStore: (any LightroomRelinkStore)? { get }
}

extension CatalogStore {
    public var importStore: (any ImportStore)? { nil }
    public var libraryQuery: (any LibraryQuery)? { nil }
    public var developQuery: (any DevelopQuery)? { nil }
    public var editStore: (any EditStore)? { nil }
    public var batchStore: (any BatchStore)? { nil }
    public var historyStore: (any HistoryStore)? { nil }
    public var backupStore: (any BackupCatalogStore)? { nil }
    public var exportStore: (any ExportStore)? { nil }
    public var previewBuildStore: (any PreviewBuildStore)? { nil }
    public var collectionStore: (any CollectionStore)? { nil }
    public var folderStore: (any FolderStore)? { nil }
    public var descriptiveStore: (any DescriptiveStore)? { nil }
    public var variantStackStore: (any VariantStackStore)? { nil }
    public var importOptionsStore: (any ImportOptionsStore)? { nil }
    public var sidecarStore: (any SidecarReadStore)? { nil }
    public var lightroomImportStore: (any LightroomImportStore)? { nil }
    public var lightroomRelinkStore: (any LightroomRelinkStore)? { nil }
}

/// Creates or opens catalog databases inside a package (implemented by PhotoCatalog).
public protocol CatalogStoreFactory: Sendable {
    /// Creates the schema (migration v1) and the `catalog_info` row in one transaction in
    /// a package that has no database yet. Requires the package's held writer lease.
    func createCatalog(
        in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease
    ) async throws -> any CatalogStore

    /// Opens an existing catalog. `.writable` requires the held writer lease; `.readOnly`
    /// takes no lock and never migrates.
    func openCatalog(
        in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?
    ) async throws -> any CatalogStore
}
