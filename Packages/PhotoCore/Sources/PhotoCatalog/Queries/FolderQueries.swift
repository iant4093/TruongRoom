import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S19b: the Folders tree and the folder journal on schema 8 catalogs. The catalog step of a
/// folder operation is one writer transaction; barrier F2 pauses after its rows are written and
/// before COMMIT (UI-test launches only).
extension GRDBCatalogStore: FolderStore {
    public var folderStore: (any FolderStore)? {
        hasLibraryOrganization ? self : nil
    }

    public func foldersSnapshot() async throws -> FoldersSnapshot {
        guard hasLibraryOrganization else { return .empty }
        return try await read("read the folder tree") { db in try FolderQueries.snapshot(db) }
    }

    public func folderLocations(root: SourceRootID, folder: String) async throws -> [FolderLocationRecord] {
        guard hasLibraryOrganization, FolderPaths.isValidFolderPath(folder) else { return [] }
        return try await read("read folder locations") { db in try FolderQueries.locations(db, root: root, folder: folder) }
    }

    public func beginFolderOp(_ begin: FolderOpBegin) async throws -> FolderCommandResult {
        try await editWrite("commit \(begin.kind.commandKind)") { db in try FolderJournal.begin(db, begin) }
    }

    public func finishFolderOp(_ finish: FolderOpFinish) async throws -> FolderCommandResult {
        try await editWrite("commit \(FolderOpKind.finishCommandKind)", barrier: .f2) { db in try FolderJournal.finish(db, finish) }
    }

    public func pendingFolderOps() async throws -> [FolderOpRecord] {
        guard hasLibraryOrganization else { return [] }
        return try await read("read pending folder operations") { db in try FolderJournal.pending(db) }
    }

    public func relocateFolder(_ relocation: FolderRelocation) async throws -> FolderCommandResult {
        try await editWrite("commit \(FolderOpKind.relocateCommandKind)") { db in try FolderJournal.relocate(db, relocation) }
    }

    /// S19d (schema 11): the sidecars a folder operation moves with the photos.
    public func folderSidecars(root: SourceRootID, folder: String) async throws -> [FolderSidecarRecord] {
        guard hasImportOptions, FolderPaths.isValidFolderPath(folder) else { return [] }
        return try await read("read folder sidecars") { db in try FolderJournal.sidecars(db, root: root, folder: folder) }
    }
}

/// Reads of the Folders panel (S19 brief sections 3.2 Q6 and 4; acceptance B7).
enum FolderQueries {
    /// The folder of a relative path: everything up to and including the last `/` (`rtrim`
    /// removes every trailing character that is not `/`), or empty for a file directly in the root.
    static let folderOfPath = "rtrim(l.relative_path, replace(l.relative_path, '/', ''))"

    static func snapshot(_ db: Database) throws -> FoldersSnapshot {
        // Photos (variants) directly in each folder; a folder whose photos were all removed from
        // the catalog stays in the tree with 0.
        let counted = try Row.fetchAll(
            db,
            sql: """
                SELECT l.root_id AS root_id, \(folderOfPath) AS folder,
                       sum(CASE WHEN EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id) THEN 0 ELSE 1 END) AS photos
                FROM asset_locations l JOIN variants v ON v.asset_id = l.asset_id
                WHERE l.is_primary = 1
                GROUP BY l.root_id, folder
                """
        )
        var counts: [SourceRootID: [String: Int]] = [:]
        for row in counted {
            let root: SourceRootID = try StoredValues.entityID(row["root_id"], column: "root_id")
            var folder: String = row["folder"]
            if folder.hasSuffix("/") { folder.removeLast() }
            counts[root, default: [:]][folder, default: 0] += Int(row["photos"] as Int64)
        }
        var explicit: [SourceRootID: [String]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT root_id, relative_path FROM catalog_folders") {
            let root: SourceRootID = try StoredValues.entityID(row["root_id"], column: "root_id")
            explicit[root, default: []].append(row["relative_path"])
        }
        let shown = Set(counts.keys).union(explicit.keys)
        let roots = try ImportJobQueries.roots(db, where: "1", []).filter { shown.contains($0.rootID) }
        let built = roots.map { record in
            FolderRoot(
                rootID: record.rootID, displayName: record.displayName, role: record.role, readOnly: record.readOnly,
                tree: FolderTreeBuilder.build(
                    rootID: record.rootID, rootName: record.displayName, directCounts: counts[record.rootID] ?? [:],
                    explicitFolders: explicit[record.rootID] ?? []
                )
            )
        }
        // By name (the folded key, then the exact spelling), then by ID: a total, stable order.
        return FoldersSnapshot(roots: built.sorted { a, b in
            let keyA = ImportPaths.destinationKey(a.displayName)
            let keyB = ImportPaths.destinationKey(b.displayName)
            if keyA != keyB { return keyA < keyB }
            if a.displayName != b.displayName { return a.displayName < b.displayName }
            return a.rootID.networkOrderBytes.lexicographicallyPrecedes(b.rootID.networkOrderBytes)
        })
    }

    /// Every catalogued location (primary or not) inside `folder` (`""`: the whole root).
    static func locations(_ db: Database, root: SourceRootID, folder: String) throws -> [FolderLocationRecord] {
        let inside = FolderJournal.insideFolder("relative_path", folder)
        var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(root)]
        for value in inside.arguments { arguments.append(value) }
        return try Row.fetchAll(
            db,
            sql: """
                SELECT location_id, relative_path, verified_size, verified_hash FROM asset_locations
                WHERE root_id = ? AND \(inside.sql) ORDER BY relative_path, location_id
                """,
            arguments: StatementArguments(arguments)
        ).map { row in
            FolderLocationRecord(
                locationID: try StoredValues.entityID(row["location_id"], column: "location_id"), relativePath: row["relative_path"],
                verifiedSize: try StoredValues.integer(row["verified_size"], column: "verified_size"),
                verifiedHash: try StoredValues.digest(row["verified_hash"], column: "verified_hash")
            )
        }
    }
}
