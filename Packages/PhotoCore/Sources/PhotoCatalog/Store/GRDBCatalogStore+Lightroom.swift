import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S23b: Lightroom catalog imports on catalogs at schema ≥ 13. Each commit is one writer
/// transaction with the S05 error mapping. Barrier LR1 pauses inside a window's (or stack chunk's)
/// transaction after its rows are written and before COMMIT; LR2 after its COMMIT (UI-test
/// launches only), so a kill can be anchored to exactly these commits (V-L5).
extension GRDBCatalogStore: LightroomImportStore {
    var hasLightroomTables: Bool { summary.schemaVersion.rawValue >= V13LightroomImportSchema.version }

    public var lightroomImportStore: (any LightroomImportStore)? {
        hasLightroomTables ? self : nil
    }

    private func requireLightroomTables() throws {
        guard hasLightroomTables else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup,
                             safeDiagnostic: "Lightroom import needs catalog schema \(V13LightroomImportSchema.version)")
        }
    }

    public func startLightroomImport(_ start: LightroomImportStart, stagedFolderName: String, sourceFolderBookmark: Data?) async throws -> LightroomImportSummary {
        try requireLightroomTables()
        return try await editWrite("commit \(LightroomImportKind.start)") { db in
            let importID = try LightroomImportTransactions.start(db, start, stagedFolder: stagedFolderName, sourceBookmark: sourceFolderBookmark)
            guard let summary = try LightroomQueries.summary(db, importID: importID) else {
                throw PhotoError(.integrityFailure, commandID: start.commandID, safeDiagnostic: "the started Lightroom import is not readable")
            }
            return summary
        }
    }

    public func mappedVariants(identity: String, globalIDs: [String]) async throws -> [String: LightroomMappedVariant] {
        try requireLightroomTables()
        guard !globalIDs.isEmpty else { return [:] }
        return try await read("read imported Lightroom photos") { db in try LightroomQueries.mapped(db, identity: identity, globalIDs: globalIDs) }
    }

    /// Follow-up round 2 (item 1): the folder bindings earlier imports of this catalog identity made.
    public func lightroomEarlierBindings(identity: String) async throws -> [LightroomRootBinding] {
        try requireLightroomTables()
        guard LightroomImportTransactions.sharesStructure(identity) else { return [] }
        return try await read("read a Lightroom catalog's earlier folders") { db in try LightroomImportTransactions.earlierBindings(db, identity: identity) }
    }

    public func lightroomMasterLensFacts(variantID: VariantID) async throws -> LightroomMasterLensFacts? {
        try requireLightroomTables()
        return try await read("read a master's imported state") { db in try LightroomQueries.masterLensFacts(db, variantID: variantID) }
    }

    public func lightroomAssetVariant(assetID: AssetID) async throws -> VariantID? {
        try await read("read a photo's first variant") { db -> VariantID? in
            guard let value = try DatabaseValue.fetchOne(db, sql: """
                SELECT variant_id FROM variants WHERE asset_id = ? ORDER BY created_sequence, variant_id LIMIT 1
                """, arguments: [StoredValues.blob(assetID)]) else { return nil }
            return try StoredValues.entityID(value, column: "variant_id")
        }
    }

    public func lightroomAssetFrame(assetID: AssetID) async throws -> LightroomAssetFrame? {
        try requireLightroomTables()
        return try await read("read a photo's placed size and orientation") { db in try LightroomQueries.assetFrame(db, assetID: assetID) }
    }

    public func existingAsset(locationKey: SHA256Digest, sourceHash: SHA256Digest) async throws -> (assetID: AssetID, fileName: String)? {
        try requireLightroomTables()
        let found = try await read("find an existing original") { db -> ExistingAssetBox? in
            try LightroomQueries.existingAsset(db, locationKey: locationKey, sourceHash: sourceHash).map { ExistingAssetBox(assetID: $0.assetID, fileName: $0.fileName) }
        }
        return found.map { ($0.assetID, $0.fileName) }
    }

    public func commitLightroomWindow(_ window: LightroomImportWindow) async throws -> LightroomWindowAcknowledgement {
        try requireLightroomTables()
        // S23c: kept media reference promoted artifacts; their files must exist (review F2 rule).
        let package = paths
        let acknowledgement = try await editWrite("commit \(LightroomImportKind.window)", barrier: .lr1) { db in
            try LightroomImportTransactions.commitWindow(db, window, package: package)
        }
        barriers?.reach(.lr2)
        return acknowledgement
    }

    public func commitLightroomStacks(_ chunk: LightroomStackChunk) async throws -> LightroomWindowAcknowledgement {
        try requireLightroomTables()
        let acknowledgement = try await editWrite("commit \(LightroomImportKind.stacks)", barrier: .lr1) { db in
            try LightroomImportTransactions.commitStacks(db, chunk)
        }
        barriers?.reach(.lr2)
        return acknowledgement
    }

    public func advanceLightroomPhase(_ command: LightroomImportCommand, to phase: LightroomImportPhase) async throws -> LightroomImportSummary {
        try await lightroomStateWrite(command, kind: LightroomImportKind.phase) { db in try LightroomImportTransactions.advancePhase(db, command, to: phase) }
    }

    public func finishLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary {
        try await lightroomStateWrite(command, kind: LightroomImportKind.finish) { db in try LightroomImportTransactions.finish(db, command) }
    }

    public func cancelLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary {
        try await lightroomStateWrite(command, kind: LightroomImportKind.cancel) { db in try LightroomImportTransactions.cancel(db, command) }
    }

    public func discardLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary {
        try await lightroomStateWrite(command, kind: LightroomImportKind.discard) { db in try LightroomImportTransactions.discard(db, command) }
    }

    public func resumeLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary {
        try await lightroomStateWrite(command, kind: LightroomImportKind.resume) { db in try LightroomImportTransactions.resume(db, command) }
    }

    private func lightroomStateWrite(
        _ command: LightroomImportCommand, kind: String, _ body: @escaping @Sendable (Database) throws -> Void
    ) async throws -> LightroomImportSummary {
        try requireLightroomTables()
        return try await editWrite("commit \(kind)") { db in
            try body(db)
            guard let summary = try LightroomQueries.summary(db, importID: command.importID) else {
                throw PhotoError(.integrityFailure, commandID: command.commandID, safeDiagnostic: "the Lightroom import is not readable")
            }
            return summary
        }
    }

    public func markInterruptedLightroomImports(commandID: CommandID) async throws -> [JobID] {
        guard hasLightroomTables, summary.mode.isWritable else { return [] }
        return try await editWrite("commit \(LightroomImportKind.interrupt)") { db in
            try LightroomImportTransactions.markInterrupted(db, commandID: commandID)
        }
    }

    public func setLightroomStagedFolder(importID: LightroomImportID, folderName: String?) async throws {
        try requireLightroomTables()
        try await editWrite("record the Lightroom staged copy") { db in
            try LightroomImportTransactions.setStagedFolder(db, importID: importID, folderName: folderName)
        }
    }

    public func lightroomImportSummary(importID: LightroomImportID) async throws -> LightroomImportSummary? {
        guard hasLightroomTables else { return nil }
        return try await read("read a Lightroom import") { db in try LightroomQueries.summary(db, importID: importID) }
    }

    public func lightroomImports(limit: Int) async throws -> [LightroomImportSummary] {
        guard hasLightroomTables else { return [] }
        return try await read("read Lightroom imports") { db in try LightroomQueries.imports(db, limit: limit) }
    }

    public func lightroomResumeFacts(importID: LightroomImportID) async throws -> LightroomImportResumeFacts? {
        guard hasLightroomTables else { return nil }
        return try await read("read a Lightroom import's resume facts") { db in try LightroomQueries.resumeFacts(db, importID: importID) }
    }

    public func lightroomReportRows(importID: LightroomImportID, afterIDLocal: Int64, limit: Int) async throws -> [(idLocal: Int64, row: LightroomReportRow)] {
        guard hasLightroomTables else { return [] }
        let rows = try await read("read a Lightroom import report") { db in
            try LightroomQueries.reportRows(db, importID: importID, after: afterIDLocal, limit: limit).map { ReportRowBox(idLocal: $0.idLocal, row: $0.row) }
        }
        return rows.map { ($0.idLocal, $0.row) }
    }

    public func lightroomVariantInfo(variant: VariantID) async throws -> LightroomVariantImportInfo? {
        guard hasLightroomTables else { return nil }
        return try await read("read a photo's Lightroom history") { db in try LightroomQueries.variantInfo(db, variant: variant) }
    }
}

/// Sendable carriers for tuples crossing GRDB's read closures.
private struct ExistingAssetBox: Sendable {
    let assetID: AssetID
    let fileName: String
}

private struct ReportRowBox: Sendable {
    let idLocal: Int64
    let row: LightroomReportRow
}
