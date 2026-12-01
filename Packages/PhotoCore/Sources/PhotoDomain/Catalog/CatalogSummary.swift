import Foundation

/// Why a catalog session is read-only.
public enum CatalogReadOnlyReason: String, Sendable, Hashable, Codable {
    /// Another process holds the writer lock (document 26: "a second process opens the
    /// same catalog read-only or reports already open").
    case openInAnotherProcess
    /// The catalog was written by a newer TruongRoom whose minimum reader version still
    /// allows reading.
    case newerCatalog
    /// The catalog needs a schema migration, which requires a verified backup first.
    case migrationPending
    /// The catalog lives on a read-only volume.
    case readOnlyVolume
}

/// How a catalog session may be used.
public enum CatalogAccessMode: Sendable, Hashable {
    case writable
    case readOnly(CatalogReadOnlyReason)

    public var isWritable: Bool {
        if case .writable = self { return true }
        return false
    }
}

/// What a caller asks for when opening a catalog.
public enum CatalogOpenRequest: Sendable, Hashable {
    /// Take the writer lock; fail with a typed error if that is impossible.
    case writable
    /// Never take the writer lock and never migrate.
    case readOnly(CatalogReadOnlyReason)
}

/// Immutable description of an open catalog, safe to hand to the UI.
public struct CatalogSummary: Sendable, Hashable {
    public let catalogID: CatalogID
    /// The package name without its `.trcat` extension, shown in the toolbar.
    public let displayName: String
    public let schemaVersion: CatalogSchemaVersion
    public let committedSequence: CatalogSequence
    public let mode: CatalogAccessMode

    public init(
        catalogID: CatalogID,
        displayName: String,
        schemaVersion: CatalogSchemaVersion,
        committedSequence: CatalogSequence,
        mode: CatalogAccessMode
    ) {
        self.catalogID = catalogID
        self.displayName = displayName
        self.schemaVersion = schemaVersion
        self.committedSequence = committedSequence
        self.mode = mode
    }
}
