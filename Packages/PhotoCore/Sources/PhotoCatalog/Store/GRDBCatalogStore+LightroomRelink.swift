import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S23c: relink of offline Lightroom originals on catalogs at schema ≥ 14. Each relink window is one
/// writer transaction with the S05 error mapping. Barrier LR3 pauses inside the transaction after
/// its rows are written and before COMMIT; LR4 after the COMMIT (UI-test and host launches only).
extension GRDBCatalogStore: LightroomRelinkStore {
    var hasLightroomRelinkTables: Bool { summary.schemaVersion.rawValue >= V14LightroomRelinkSchema.version }

    public var lightroomRelinkStore: (any LightroomRelinkStore)? {
        hasLightroomRelinkTables ? self : nil
    }

    private func requireRelinkTables() throws {
        guard hasLightroomRelinkTables else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup,
                             safeDiagnostic: "relinking Lightroom originals needs catalog schema \(V14LightroomRelinkSchema.version)")
        }
    }

    public func lightroomOfflineRoots() async throws -> [LightroomOfflineRootSummary] {
        guard hasLightroomRelinkTables else { return [] }
        return try await read("read offline Lightroom roots") { db in try LightroomRelinkQueries.offlineRoots(db) }
    }

    public func lightroomOfflineOriginals(root: LightroomRootRowID, after: AssetID?, limit: Int) async throws -> [LightroomOfflineOriginal] {
        try requireRelinkTables()
        return try await read("read offline Lightroom originals") { db in
            try LightroomRelinkQueries.offlineOriginals(db, root: root, after: after, limit: limit)
        }
    }

    public func lightroomSettingsWaitingCount(assets: [AssetID]) async throws -> Int {
        guard hasLightroomRelinkTables, !assets.isEmpty else { return 0 }
        return try await read("count settings waiting for their original") { db in try LightroomRelinkQueries.settingsWaitingCount(db, assets: assets) }
    }

    public func lightroomOfflineOriginal(asset: AssetID) async throws -> LightroomOfflineOriginal? {
        guard hasLightroomRelinkTables else { return nil }
        return try await read("read an offline Lightroom original") { db in try LightroomRelinkQueries.offlineOriginal(db, asset: asset) }
    }

    public func lightroomRelinkTarget(sourceHash: SHA256Digest, locationKey: SHA256Digest, excluding: AssetID) async throws -> LightroomRelinkTargetFacts {
        try requireRelinkTables()
        return try await read("find a relinked file's photo") { db in
            try LightroomRelinkQueries.target(db, sourceHash: sourceHash, locationKey: locationKey, excluding: excluding)
        }
    }

    public func commitLightroomRelink(_ window: LightroomRelinkWindow) async throws -> LightroomRelinkAcknowledgement {
        try requireRelinkTables()
        let package = paths
        let acknowledgement = try await editWrite("commit \(LightroomRelinkKind.window)", barrier: .lr3) { db in
            try LightroomRelinkTransactions.commit(db, window, package: package)
        }
        barriers?.reach(.lr4)
        return acknowledgement
    }

    public func lightroomImportLiveVariants(importID: LightroomImportID) async throws -> [VariantID] {
        guard hasLightroomTables else { return [] }
        return try await read("read an import's live photos") { db in try LightroomRelinkQueries.liveVariants(db, importID: importID) }
    }
}
