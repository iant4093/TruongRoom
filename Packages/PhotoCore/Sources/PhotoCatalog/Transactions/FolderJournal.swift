import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// The folder journal (`folder_ops`, migration v8; S19 brief section 5.2). An in-app folder
/// rename, move or new subfolder is three steps, and a crash between any two is reconciled at
/// the next open from the journal row and what the disk shows (``FolderJournalRule``):
///
/// 1. **begin** (one command, one transaction): the `pending` journal row. Nothing else changes.
/// 2. the disk step, outside any transaction (PhotoFiles: an exclusive rename(2), or mkdir).
/// 3. **finish** (one command, one transaction): `completed` rewrites the relative path and the
///    location key of every catalogued location under the old path, moves the in-app folder
///    rows, and sets the journal row; `rolledBack` and `conflict` change no location.
///
/// So the catalog never names a path that neither exists nor is covered by a `pending` journal
/// row, and a journal row is never left half applied (V92). Folder operations are not on the
/// Library undo list: they are file operations, a distinct kind of command (WF-04).
///
/// Locate Missing Folder (`folder.relocate`) is catalog-only: one command, one transaction.
enum FolderJournal {
    static func invalid(_ commandID: CommandID, _ diagnostic: String) -> PhotoError {
        PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: diagnostic)
    }

    /// `l.relative_path` inside `folder` (`""`: every path), as a predicate and its arguments.
    static func insideFolder(_ column: String, _ folder: String) -> (sql: String, arguments: [String]) {
        guard let range = FolderPaths.childRange(of: folder) else { return ("1", []) }
        return ("\(column) >= ? AND \(column) < ?", [range.lower, range.upper])
    }

    static func rootExists(_ db: Database, _ root: SourceRootID) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM source_roots WHERE root_id = ?", arguments: [StoredValues.blob(root)]) ?? 0 > 0
    }

    static func locationCount(_ db: Database, root: SourceRootID, folder: String) throws -> Int {
        let inside = insideFolder("relative_path", folder)
        var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(root)]
        for value in inside.arguments { arguments.append(value) }
        return try Int.fetchOne(
            db, sql: "SELECT count(*) FROM asset_locations WHERE root_id = ? AND \(inside.sql)", arguments: StatementArguments(arguments)
        ) ?? 0
    }

    // MARK: S19d sidecars

    /// Every `asset_sidecars` row inside `folder` (`""`: the whole root); none before schema 11.
    static func sidecars(_ db: Database, root: SourceRootID, folder: String) throws -> [FolderSidecarRecord] {
        guard try db.tableExists("asset_sidecars") else { return [] }
        let inside = insideFolder("relative_path", folder)
        var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(root)]
        for value in inside.arguments { arguments.append(value) }
        return try Row.fetchAll(
            db,
            sql: "SELECT sidecar_id, relative_path, verified_size, verified_hash FROM asset_sidecars WHERE root_id = ? AND \(inside.sql) ORDER BY relative_path, sidecar_id",
            arguments: StatementArguments(arguments)
        ).map { row in
            FolderSidecarRecord(
                sidecarID: try StoredValues.entityID(row["sidecar_id"], column: "sidecar_id"), relativePath: row["relative_path"],
                verifiedSize: try StoredValues.integer(row["verified_size"], column: "verified_size"),
                verifiedHash: try StoredValues.digest(row["verified_hash"], column: "verified_hash")
            )
        }
    }

    /// Rewrites sidecars (each must be under `from`, moving to the same path under `to`, unless
    /// `from` is nil: Locate Missing Folder validated each one by hash) and, when `markAvailable`,
    /// marks them available. Refused (nothing changes) unless the rewrites are exactly valid.
    static func rewriteSidecars(
        _ db: Database, root: SourceRootID, rewrites: [FolderSidecarRewrite], from: String?, to: String?, markAvailable: Bool, command: CommandID
    ) throws {
        guard !rewrites.isEmpty else { return }
        guard try db.tableExists("asset_sidecars") else { throw invalid(command, "this catalog has no sidecars to rewrite") }
        guard Set(rewrites.map(\.sidecarID)).count == rewrites.count, rewrites.allSatisfy({ ImportPaths.isSafeRelativePath($0.relativePath) }) else {
            throw invalid(command, "the sidecar rewrites are not valid")
        }
        for rewrite in rewrites {
            if let from, let to {
                guard let old = try String.fetchOne(
                    db, sql: "SELECT relative_path FROM asset_sidecars WHERE sidecar_id = ? AND root_id = ?",
                    arguments: [StoredValues.blob(rewrite.sidecarID), StoredValues.blob(root)]
                ), let expected = FolderPaths.rewritten(old, from: from, to: to), expected.utf8.elementsEqual(rewrite.relativePath.utf8)
                else { throw invalid(command, "a sidecar rewrite does not move its file from the old path to the new one") }
            }
            try db.execute(
                sql: "UPDATE asset_sidecars SET relative_path = ?, location_key = ?\(markAvailable ? ", availability = 'available'" : "") WHERE sidecar_id = ? AND root_id = ?",
                arguments: [rewrite.relativePath, StoredValues.blob(rewrite.locationKey), StoredValues.blob(rewrite.sidecarID), StoredValues.blob(root)]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, commandID: command, safeDiagnostic: "a sidecar rewrite changed \(db.changesCount) rows")
            }
        }
    }

    static func record(_ row: Row) throws -> FolderOpRecord {
        guard let state = FolderOpState(rawValue: row["state"]), let kind = FolderOpKind(commandKind: row["kind"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "folder journal row outside its domain")
        }
        return FolderOpRecord(
            id: try StoredValues.entityID(row["folder_op_id"], column: "folder_op_id"), kind: kind,
            rootID: try StoredValues.entityID(row["root_id"], column: "root_id"), fromPath: row["from_path"], toPath: row["to_path"],
            state: state, affectedCount: Int(row["affected_count"] as Int64), sequence: try StoredValues.integer(row["sequence"], column: "sequence")
        )
    }

    static let selectOp = """
        SELECT f.folder_op_id, f.root_id, f.from_path, f.to_path, f.state, f.affected_count, c.kind, c.sequence
        FROM folder_ops f JOIN commands c ON c.command_id = f.command_id
        """

    static func fetch(_ db: Database, _ id: FolderOpID) throws -> FolderOpRecord? {
        try Row.fetchOne(db, sql: selectOp + " WHERE f.folder_op_id = ?", arguments: [StoredValues.blob(id)]).map(record)
    }

    static func pending(_ db: Database) throws -> [FolderOpRecord] {
        try Row.fetchAll(db, sql: selectOp + " WHERE f.state = 'pending' ORDER BY c.sequence").map(record)
    }

    // MARK: begin

    static func begin(_ db: Database, _ begin: FolderOpBegin) throws -> FolderCommandResult {
        let kind = begin.kind.commandKind
        if let recorded = try CommandLedger.replay(db, id: begin.commandID, kind: kind, intent: begin.intent) {
            return try CanonicalJSON.decode(FolderCommandResult.self, from: recorded.result)
        }
        let command = begin.commandID
        guard try rootExists(db, begin.rootID) else { throw invalid(command, "the folder's root is not in the catalog") }
        guard ImportPaths.isSafeRelativePath(begin.toPath) else { throw invalid(command, "the new folder path is not a safe relative path") }
        switch begin.kind {
        case .create:
            guard begin.fromPath.isEmpty else { throw invalid(command, "a new subfolder has no old path") }
        case .rename, .move:
            guard ImportPaths.isSafeRelativePath(begin.fromPath) else { throw invalid(command, "the root folder itself cannot be renamed or moved") }
            guard !FolderPaths.isSameOrInside(begin.toPath, folder: begin.fromPath) else { throw invalid(command, "a folder cannot move into itself") }
            let sameParent = FolderPaths.parent(of: begin.fromPath).utf8.elementsEqual(FolderPaths.parent(of: begin.toPath).utf8)
            guard sameParent == (begin.kind == .rename) else { throw invalid(command, "a rename keeps the parent folder; a move changes it") }
        }
        // One operation per root at a time: a pending row is reconciled before the next begins.
        guard try Int.fetchOne(
            db, sql: "SELECT count(*) FROM folder_ops WHERE root_id = ? AND state = 'pending'", arguments: [StoredValues.blob(begin.rootID)]
        ) ?? 0 == 0 else { throw invalid(command, "an earlier folder operation in this root is still pending") }
        // The catalog must not already name anything at the new path.
        guard try locationCount(db, root: begin.rootID, folder: begin.toPath) == 0,
              try Int.fetchOne(
                  db, sql: "SELECT count(*) FROM asset_locations WHERE root_id = ? AND relative_path = ?",
                  arguments: [StoredValues.blob(begin.rootID), begin.toPath]
              ) ?? 0 == 0
        else { throw invalid(command, "the catalog already holds photos at the new path") }
        let affected = try begin.kind == .create ? 0 : locationCount(db, root: begin.rootID, folder: begin.fromPath)
        var result = FolderCommandResult(folderOp: begin.folderOpID, state: .pending, sequence: 0, rewritten: 0)
        let sequence = try CommandLedger.insert(db, id: command, kind: kind, intent: begin.intent) { sequence in
            result = FolderCommandResult(folderOp: begin.folderOpID, state: .pending, sequence: sequence.rawValue, rewritten: 0)
            return try CanonicalJSON.encode(result)
        }
        _ = sequence
        try db.execute(
            sql: "INSERT INTO folder_ops(folder_op_id, command_id, root_id, from_path, to_path, state, affected_count) VALUES(?, ?, ?, ?, ?, 'pending', ?)",
            arguments: [StoredValues.blob(begin.folderOpID), StoredValues.blob(command), StoredValues.blob(begin.rootID), begin.fromPath, begin.toPath, Int64(affected)]
        )
        return result
    }

    // MARK: finish

    static func finish(_ db: Database, _ finish: FolderOpFinish) throws -> FolderCommandResult {
        if let recorded = try CommandLedger.replay(db, id: finish.commandID, kind: FolderOpKind.finishCommandKind, intent: finish.intent) {
            return try CanonicalJSON.decode(FolderCommandResult.self, from: recorded.result)
        }
        let command = finish.commandID
        guard let op = try fetch(db, finish.folderOpID), op.state == .pending else { throw invalid(command, "the folder operation is not pending") }
        guard finish.state != .pending else { throw invalid(command, "a finish command names a final state") }
        var rewritten = 0
        if finish.state == .completed, op.kind != .create {
            // Exactly one rewrite per catalogued location under the old path, each to the same
            // path with the new prefix; anything else is refused and nothing changes.
            let catalogued = try locationCount(db, root: op.rootID, folder: op.fromPath)
            guard finish.rewrites.count == catalogued, Set(finish.rewrites.map(\.locationID)).count == finish.rewrites.count
            else { throw invalid(command, "the rewrites do not cover exactly the locations under the old path") }
            for rewrite in finish.rewrites {
                guard let old = try String.fetchOne(
                    db, sql: "SELECT relative_path FROM asset_locations WHERE location_id = ? AND root_id = ?",
                    arguments: [StoredValues.blob(rewrite.locationID), StoredValues.blob(op.rootID)]
                ), let expected = FolderPaths.rewritten(old, from: op.fromPath, to: op.toPath), expected.utf8.elementsEqual(rewrite.relativePath.utf8)
                else { throw invalid(command, "a rewrite does not move its location from the old path to the new one") }
            }
            // S19d: the sidecars under the old path move too, exactly once each.
            let sidecars = try sidecars(db, root: op.rootID, folder: op.fromPath)
            guard finish.sidecarRewrites.count == sidecars.count,
                  Set(finish.sidecarRewrites.map(\.sidecarID)) == Set(sidecars.map(\.sidecarID))
            else { throw invalid(command, "the sidecar rewrites do not cover exactly the sidecars under the old path") }
        } else {
            guard finish.rewrites.isEmpty, finish.sidecarRewrites.isEmpty else {
                throw invalid(command, "only a completed rename or move rewrites locations")
            }
        }
        var result = FolderCommandResult(folderOp: op.id, state: finish.state, sequence: 0, rewritten: 0)
        let count = finish.rewrites.count
        let sequence = try CommandLedger.insert(db, id: command, kind: FolderOpKind.finishCommandKind, intent: finish.intent) { sequence in
            result = FolderCommandResult(folderOp: op.id, state: finish.state, sequence: sequence.rawValue, rewritten: count)
            return try CanonicalJSON.encode(result)
        }
        if finish.state == .completed {
            switch op.kind {
            case .create:
                try db.execute(
                    sql: "INSERT OR IGNORE INTO catalog_folders(root_id, relative_path, created_sequence) VALUES(?, ?, ?)",
                    arguments: [StoredValues.blob(op.rootID), op.toPath, sequence.rawValue]
                )
            case .rename, .move:
                for rewrite in finish.rewrites {
                    try db.execute(
                        sql: "UPDATE asset_locations SET relative_path = ?, location_key = ? WHERE location_id = ? AND root_id = ?",
                        arguments: [rewrite.relativePath, StoredValues.blob(rewrite.locationKey), StoredValues.blob(rewrite.locationID), StoredValues.blob(op.rootID)]
                    )
                    guard db.changesCount == 1 else {
                        throw PhotoError(.integrityFailure, commandID: command, safeDiagnostic: "a location rewrite changed \(db.changesCount) rows")
                    }
                    rewritten += 1
                }
                try rewriteSidecars(
                    db, root: op.rootID, rewrites: finish.sidecarRewrites, from: op.fromPath, to: op.toPath, markAvailable: false, command: command
                )
                try moveFolderRows(db, root: op.rootID, from: op.fromPath, to: op.toPath)
                // Batch B1-H: the export items written beside the originals of this folder follow it.
                _ = try moveExportItems(db, root: op.rootID, from: op.fromPath, to: op.toPath)
            }
        }
        _ = rewritten
        try db.execute(
            sql: "UPDATE folder_ops SET state = ? WHERE folder_op_id = ? AND state = 'pending'",
            arguments: [finish.state.rawValue, StoredValues.blob(op.id)]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: command, safeDiagnostic: "the journal row was not pending")
        }
        return result
    }

    /// The in-app folder rows (`catalog_folders`) at or under `from` follow the folder.
    static func moveFolderRows(_ db: Database, root: SourceRootID, from: String, to: String) throws {
        let inside = insideFolder("relative_path", from)
        var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(root), from]
        for value in inside.arguments { arguments.append(value) }
        let rows = try Row.fetchAll(
            db, sql: "SELECT relative_path, created_sequence FROM catalog_folders WHERE root_id = ? AND (relative_path = ? OR (\(inside.sql)))",
            arguments: StatementArguments(arguments)
        )
        for row in rows {
            let old: String = row["relative_path"]
            guard let new = FolderPaths.rewritten(old, from: from, to: to) else { continue }
            try db.execute(sql: "DELETE FROM catalog_folders WHERE root_id = ? AND relative_path = ?", arguments: [StoredValues.blob(root), old])
            try db.execute(
                sql: "INSERT OR IGNORE INTO catalog_folders(root_id, relative_path, created_sequence) VALUES(?, ?, ?)",
                arguments: [StoredValues.blob(root), new, row["created_sequence"] as Int64]
            )
        }
    }

    /// Batch B1-H (S19b × S21d; orchestrator decision 2026-10-11 on batch B1-G): **the stored
    /// location of export items follows a Library folder rename or move**, in the same transaction
    /// as the originals' locations. An output written beside its original ("same folder as
    /// original": an output root of kind `sourceFolder` of this source root, `output_subpath` the
    /// original's folder plus the configured subfolder) moved on disk with the folder, so its row
    /// is rewritten to the same path with the new prefix and its name key is recomputed. A finished
    /// row's "Reveal in Finder" then points at the real file, and the independent check V114 needs
    /// no folder history.
    ///
    /// Every state is rewritten (a pending item of an interrupted job then already names the folder
    /// its original is in; the run-time relocation of batch B1-G finds nothing to move). The one
    /// exception: an item whose name is still reserved (pending, promoting or failed) and whose new
    /// key another reserved item of that grant already holds is left where it is; the run-time
    /// relocation gives it a free name when it runs (``GRDBCatalogStore/relocateExportItem``), and
    /// the folder command itself never fails because of export bookkeeping. Chosen-folder
    /// destinations are bookmarks and need no rewrite. Returns the number of rows rewritten.
    @discardableResult
    static func moveExportItems(_ db: Database, root: SourceRootID, from: String, to: String) throws -> Int {
        guard !from.isEmpty, try db.tableExists("job_items"), try db.tableExists("output_roots") else { return 0 }
        let inside = insideFolder("i.output_subpath", from)
        var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(root), from]
        for value in inside.arguments { arguments.append(value) }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT i.job_id, i.item_id, i.output_root_id, i.output_subpath, i.output_name, i.state
                FROM job_items i JOIN output_roots r ON r.root_id = i.output_root_id
                WHERE r.kind = 'sourceFolder' AND r.source_root_id = ? AND (i.output_subpath = ? OR (\(inside.sql)))
                ORDER BY i.job_id, i.item_id
                """,
            arguments: StatementArguments(arguments)
        )
        var moved = 0
        for row in rows {
            let old: String = row["output_subpath"]
            guard let new = FolderPaths.rewritten(old, from: from, to: to), !new.isEmpty, new.utf8.count <= 4096 else { continue }
            let job: JobID = try StoredValues.entityID(row["job_id"], column: "job_id")
            let itemID: Int64 = row["item_id"]
            let outputRoot: OutputRootID = try StoredValues.entityID(row["output_root_id"], column: "output_root_id")
            let name: String = row["output_name"]
            let state: String = row["state"]
            let key = OutputNaming.collisionKey(name, subpath: new)
            if ["pending", "promoting", "failed"].contains(state), try ExportQueries.isReserved(db, root: outputRoot, key: key, except: (job, itemID)) {
                continue
            }
            try db.execute(
                sql: "UPDATE job_items SET output_subpath = ?, output_key = ? WHERE job_id = ? AND item_id = ?",
                arguments: [new, ExportQueries.keyHash(key), StoredValues.blob(job), itemID]
            )
            moved += db.changesCount
        }
        return moved
    }

    // MARK: relocate

    /// Locate Missing Folder: every rewrite was validated against the file at its new place
    /// (size and full SHA-256) before this command; here the catalog follows, in one transaction.
    static func relocate(_ db: Database, _ relocation: FolderRelocation) throws -> FolderCommandResult {
        if let recorded = try CommandLedger.replay(db, id: relocation.commandID, kind: FolderOpKind.relocateCommandKind, intent: relocation.intent) {
            return try CanonicalJSON.decode(FolderCommandResult.self, from: recorded.result)
        }
        let command = relocation.commandID
        guard try rootExists(db, relocation.rootID) else { throw invalid(command, "the folder's root is not in the catalog") }
        guard try Int.fetchOne(
            db, sql: "SELECT count(*) FROM folder_ops WHERE root_id = ? AND state = 'pending'", arguments: [StoredValues.blob(relocation.rootID)]
        ) ?? 0 == 0 else { throw invalid(command, "a folder operation in this root is still pending") }
        guard Set(relocation.rewrites.map(\.locationID)).count == relocation.rewrites.count,
              relocation.rewrites.allSatisfy({ ImportPaths.isSafeRelativePath($0.relativePath) }),
              relocation.newRoot != nil || !relocation.rewrites.isEmpty
        else { throw invalid(command, "the relocation's rewrites are not valid") }
        var result = FolderCommandResult(folderOp: nil, state: nil, sequence: 0, rewritten: 0)
        let count = relocation.rewrites.count
        _ = try CommandLedger.insert(db, id: command, kind: FolderOpKind.relocateCommandKind, intent: relocation.intent) { sequence in
            result = FolderCommandResult(folderOp: nil, state: nil, sequence: sequence.rawValue, rewritten: count)
            return try CanonicalJSON.encode(result)
        }
        if let root = relocation.newRoot {
            guard (1...65536).contains(root.bookmark.count), (1...4096).contains(root.displayName.unicodeScalars.count) else {
                throw invalid(command, "the new root's bookmark or name is out of bounds")
            }
            try db.execute(
                sql: "UPDATE source_roots SET bookmark = ?, volume_uuid = ?, display_path = ? WHERE root_id = ?",
                arguments: [root.bookmark, root.volumeUUID, root.displayName, StoredValues.blob(relocation.rootID)]
            )
        }
        // Batch B1-H (orchestrator decision 7): the export items written beside the originals follow a
        // located folder too, by the rule of a rename or move (`moveExportItems`). The folder moves are
        // read from the rewrites themselves: each original's folder before and after. A folder whose
        // originals were located in more than one place is not guessed (its export rows stay).
        var folderMoves: [String: String] = [:]
        var ambiguous: Set<String> = []
        for rewrite in relocation.rewrites {
            guard let old = try String.fetchOne(
                db, sql: "SELECT relative_path FROM asset_locations WHERE location_id = ? AND root_id = ?",
                arguments: [StoredValues.blob(rewrite.locationID), StoredValues.blob(relocation.rootID)]
            ) else { continue }
            let from = (old as NSString).deletingLastPathComponent
            let to = (rewrite.relativePath as NSString).deletingLastPathComponent
            guard from != to, !from.isEmpty, !to.isEmpty else { continue }
            if let known = folderMoves[from], known != to { ambiguous.insert(from) }
            folderMoves[from] = to
        }
        for rewrite in relocation.rewrites {
            // The volume follows the root when the whole root moved; a folder moved inside its
            // root stays on the root's volume.
            if let root = relocation.newRoot {
                try db.execute(
                    sql: """
                        UPDATE asset_locations SET relative_path = ?, location_key = ?, volume_uuid = ?, availability = 'available'
                        WHERE location_id = ? AND root_id = ?
                        """,
                    arguments: [rewrite.relativePath, StoredValues.blob(rewrite.locationKey), root.volumeUUID, StoredValues.blob(rewrite.locationID),
                                StoredValues.blob(relocation.rootID)]
                )
            } else {
                try db.execute(
                    sql: "UPDATE asset_locations SET relative_path = ?, location_key = ?, availability = 'available' WHERE location_id = ? AND root_id = ?",
                    arguments: [rewrite.relativePath, StoredValues.blob(rewrite.locationKey), StoredValues.blob(rewrite.locationID),
                                StoredValues.blob(relocation.rootID)]
                )
            }
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, commandID: command, safeDiagnostic: "a relocation rewrite changed \(db.changesCount) rows")
            }
        }
        // S19d: sidecars validated by hash at their new place follow (marked available).
        try rewriteSidecars(db, root: relocation.rootID, rewrites: relocation.sidecarRewrites, from: nil, to: nil, markAvailable: true, command: command)
        // Decision 7: outer folders first, so a folder and the folders inside it move once.
        for (from, to) in folderMoves.sorted(by: { ($0.key.count, $0.key) < ($1.key.count, $1.key) }) where !ambiguous.contains(from) {
            _ = try moveExportItems(db, root: relocation.rootID, from: from, to: to)
        }
        return result
    }
}
