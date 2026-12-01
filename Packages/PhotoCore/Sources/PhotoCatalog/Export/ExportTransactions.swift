import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S21d command kinds (document 17 ordering; separate from S06's ``ExportCommandKind``).
enum ExportGrantCommandKind {
    static let grant = "export.grantSourceFolder"
    static let revoke = "export.revokeSourceFolder"
}

/// S21d: destination locations, "same folder as original" write grants and the exported-file
/// ledger for Synchronize Folder (S21 brief 5.4, C21-4, C21-16). Uses only migration v6 with the
/// S21 amendment (`output_subpath`, `output_roots.kind`/`source_root_id`): no migration.
///
/// Grant rows: one `sourceFolder` row per source root (the application keeps it unique; V113b
/// checks it). Granting again replaces the bookmark in place; revoking stores
/// ``OutputRootRecord/revokedBookmark`` because items may still reference the row. Both are
/// ledger commands.
extension GRDBCatalogStore {
    public func reservedOutputKeys(location: ExportOutputLocation, names: [String]) async throws -> Set<String> {
        try await read("read export reservations at a location") { db in
            var reserved: Set<String> = []
            for name in names {
                let key = OutputNaming.collisionKey(name, subpath: location.subpath)
                if try ExportQueries.isReserved(db, root: location.rootID, key: key) { reserved.insert(key) }
            }
            return reserved
        }
    }

    public func exportLocations(job: JobID) async throws -> [ExportOutputLocation] {
        try await read("read export locations") { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT output_root_id, output_subpath FROM job_items WHERE job_id = ?
                    GROUP BY output_root_id, output_subpath ORDER BY min(item_id) LIMIT ?
                    """,
                arguments: [StoredValues.blob(job), ExportLimits.maximumDestinationFolders]
            )
            return try rows.map { row in
                ExportOutputLocation(rootID: try StoredValues.entityID(row["output_root_id"], column: "output_root_id"),
                                     subpath: row["output_subpath"])
            }
        }
    }

    public func outputRoots(limit: Int) async throws -> [OutputRootRecord] {
        try await read("read output roots") { db in
            try Row.fetchAll(
                db, sql: "SELECT \(ExportQueries.rootColumns) FROM output_roots ORDER BY created_sequence DESC LIMIT ?",
                arguments: [min(max(limit, 1), 1000)]
            ).map { try ExportQueries.root($0) }
        }
    }

    public func sourceFolderGrant(sourceRoot: SourceRootID) async throws -> OutputRootRecord? {
        try await read("read source folder grant") { db in try Self.grant(db, sourceRoot: sourceRoot) }
    }

    public func recordSourceFolderGrant(_ grant: SourceFolderGrant) async throws -> OutputRootRecord {
        guard (1...65_536).contains(grant.bookmark.count), grant.bookmark != OutputRootRecord.revokedBookmark else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a write grant needs a bookmark")
        }
        // In the table constraint's own unit (code points, not Swift characters).
        let name = SourceFolderGrant.storedDisplayName(grant.displayName)
        guard !name.isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "a write grant needs the folder's name") }
        let intent = try CanonicalJSON.encode(["sourceRootID": grant.sourceRootID.description])
        return try await write("record source folder grant") { db in
            if try CommandLedger.replay(db, id: grant.commandID, kind: ExportGrantCommandKind.grant, intent: intent) != nil {
                guard let recorded = try Self.grant(db, sourceRoot: grant.sourceRootID) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "the recorded write grant disappeared")
                }
                return recorded
            }
            guard try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM source_roots WHERE root_id = ?)", arguments: [StoredValues.blob(grant.sourceRootID)]
            ) == true else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the source folder is not in this catalog")
            }
            let sequence = try CommandLedger.insert(db, id: grant.commandID, kind: ExportGrantCommandKind.grant, intent: intent,
                                                    result: Data("{}".utf8))
            if let existing = try Self.grant(db, sourceRoot: grant.sourceRootID) {
                try db.execute(
                    sql: "UPDATE output_roots SET bookmark = ?, volume_uuid = ?, display_name = ? WHERE root_id = ?",
                    arguments: [grant.bookmark, grant.volumeUUID, name, StoredValues.blob(existing.rootID)]
                )
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO output_roots(root_id, kind, source_root_id, bookmark, volume_uuid, display_name, created_sequence)
                        VALUES(?, 'sourceFolder', ?, ?, ?, ?, ?)
                        """,
                    arguments: [StoredValues.blob(grant.rootID), StoredValues.blob(grant.sourceRootID), grant.bookmark, grant.volumeUUID, name,
                                sequence.rawValue]
                )
            }
            guard let recorded = try Self.grant(db, sourceRoot: grant.sourceRootID) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the write grant was not recorded")
            }
            return recorded
        }
    }

    public func revokeSourceFolderGrant(sourceRoot: SourceRootID) async throws -> Bool {
        let intent = try CanonicalJSON.encode(["sourceRootID": sourceRoot.description])
        return try await write("revoke source folder grant") { db in
            guard let existing = try Self.grant(db, sourceRoot: sourceRoot), !existing.isRevoked else { return false }
            _ = try CommandLedger.insert(db, id: CommandID(), kind: ExportGrantCommandKind.revoke, intent: intent, result: Data("{}".utf8))
            try db.execute(
                sql: "UPDATE output_roots SET bookmark = ? WHERE root_id = ?",
                arguments: [OutputRootRecord.revokedBookmark, StoredValues.blob(existing.rootID)]
            )
            return true
        }
    }

    // MARK: Batch B1-G: a "same folder as original" item follows its original (batch B1-E decision 5)

    /// Moves one pending item of the running job to the grant folder its original is in now and
    /// reallocates its name there (``ExportStore/relocateExportItem(job:generation:itemID:attempt:location:occupied:)``).
    /// One writer transaction. Not a ledger command, like the other item mutations of a running job
    /// (accept, fail, reallocate): the frozen intent names no folder for such a configuration, and
    /// the independent check of the result is V114-locations (the item is in the grant of its
    /// photo's present source root, in the original's present folder).
    public func relocateExportItem(
        job: JobID, generation: Int64, itemID: Int64, attempt: Int, location: ExportOutputLocation, occupied: ExportOccupiedNames
    ) async throws -> ExportItemRecord {
        if let subpath = location.subpath {
            guard ExportDestinationSpec.isSafeSubpath(subpath) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the original's folder can't be used as an export folder name")
            }
        }
        return try await write("relocate export item") { db in
            guard let item = try ExportQueries.item(db, job: job, itemID: itemID) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "no such export item")
            }
            guard item.state == .pending, item.attempt == attempt else {
                throw PhotoError(.invalidInput, safeDiagnostic: "export item is \(item.state.rawValue); its folder is final")
            }
            guard let running = try ExportQueries.jobState(db, job: job), running.state == .running, running.generation == generation else {
                throw PhotoError(.cancelled, safeDiagnostic: "the export job is no longer running in this generation")
            }
            // Only between "same folder as original" grants: a chosen folder is never left or entered.
            guard let from = try ExportQueries.root(db, id: item.outputRootID), from.kind == .sourceFolder,
                  let to = try ExportQueries.root(db, id: location.rootID), to.kind == .sourceFolder
            else {
                throw PhotoError(.invalidInput, safeDiagnostic: "only an item saved beside its original can follow it to another folder")
            }
            guard !to.isRevoked else {
                throw PhotoError(.permissionDenied, safeDiagnostic: "write permission for this original's folder was revoked; grant it again")
            }
            if item.location == location { return item }
            // The plain name when it is free in the new folder, else the next suffix there.
            let base = ExportQueries.stem(of: item.outputName, suffix: item.nameSuffix)
            let allocated = try ExportQueries.allocateName(
                db, root: location.rootID, stem: base.stem, fileExtension: base.fileExtension, occupied: occupied.keys(at: location),
                assigned: [], startingAfter: nil, except: (job, itemID), subpath: location.subpath
            )
            try db.execute(
                sql: """
                    UPDATE job_items SET output_root_id = ?, output_subpath = ?, output_name = ?, output_key = ?, name_suffix = ?
                    WHERE job_id = ? AND item_id = ? AND state = 'pending' AND attempt = ?
                    """,
                arguments: [StoredValues.blob(location.rootID), location.subpath, allocated.name, ExportQueries.keyHash(allocated.key),
                            allocated.suffix.map { Int64($0) }, StoredValues.blob(job), itemID, Int64(attempt)]
            )
            guard db.changesCount == 1, let moved = try ExportQueries.item(db, job: job, itemID: itemID) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the export item was not moved")
            }
            return moved
        }
    }

    /// One pass over the succeeded outputs (no index on output hashes exists; the pass is bounded
    /// by the catalog's output count and runs once per Synchronize Folder).
    public func exportedOutputMatches(_ candidates: [ExportedFileCandidate]) async throws -> [Bool] {
        guard !candidates.isEmpty else { return [] }
        struct Output: Hashable {
            let nameKey: String
            let subpathKey: String
            let kind: OutputRootKindValue
            let sourceRoot: SourceRootID?
        }
        return try await read("match exported outputs") { db in
            var byHash: [String: [Output]] = [:]
            let wanted = Set(candidates.map { $0.contentHash.hex + ":" + String($0.byteCount) })
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT i.output_hash, i.output_bytes, i.output_name, i.output_subpath, r.kind, r.source_root_id
                    FROM job_items i JOIN output_roots r ON r.root_id = i.output_root_id
                    WHERE i.state = 'succeeded'
                    """
            )
            while let row = try rows.next() {
                let hash = try StoredValues.digest(row["output_hash"], column: "output_hash")
                let bytes: Int64 = row["output_bytes"]
                let key = hash.hex + ":" + String(bytes)
                guard wanted.contains(key) else { continue }
                let kindText: String = row["kind"]
                let name: String = row["output_name"]
                let subpath: String? = row["output_subpath"]
                byHash[key, default: []].append(Output(
                    nameKey: OutputNaming.collisionKey(name), subpathKey: OutputNaming.collisionKey(subpath ?? ""),
                    kind: OutputRootKindValue(rawValue: kindText) ?? .chosenFolder,
                    sourceRoot: try StoredValues.optionalEntityID(row["source_root_id"], column: "source_root_id")
                ))
            }
            return candidates.map { candidate in
                let outputs = byHash[candidate.contentHash.hex + ":" + String(candidate.byteCount)] ?? []
                let name = (candidate.relativePath as NSString).lastPathComponent
                var folder = (candidate.relativePath as NSString).deletingLastPathComponent
                if folder == "." { folder = "" }
                let nameKey = OutputNaming.collisionKey(name)
                let folderKey = OutputNaming.collisionKey(folder)
                return outputs.contains { output in
                    guard output.nameKey == nameKey else { return false }
                    switch output.kind {
                    case .sourceFolder: return output.sourceRoot == candidate.sourceRootID && output.subpathKey == folderKey
                    // A chosen folder's place relative to a source root is unknown without resolving
                    // bookmarks; the name, size and SHA-256 together identify the export.
                    case .chosenFolder: return true
                    }
                }
            }
        }
    }

    static func grant(_ db: Database, sourceRoot: SourceRootID) throws -> OutputRootRecord? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT \(ExportQueries.rootColumns) FROM output_roots
                WHERE kind = 'sourceFolder' AND source_root_id = ? ORDER BY created_sequence LIMIT 1
                """,
            arguments: [StoredValues.blob(sourceRoot)]
        ).map { try ExportQueries.root($0) }
    }
}
