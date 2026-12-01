import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Reads of S23c (migration v14): offline Lightroom roots and originals for the relink sheets, the
/// merge/location facts of a found file, and the live variants of an import (Remove Imported
/// Photos). Everything is re-derived from the catalog.
enum LightroomRelinkQueries {
    /// Batch B1-I: the imported Lightroom photos of `assets` whose report lists settings waiting for their original.
    static func settingsWaitingCount(_ db: Database, assets: [AssetID]) throws -> Int {
        var count = 0
        var start = 0
        while start < assets.count {
            let window = Array(assets[start..<min(start + 500, assets.count)])
            start += window.count
            let marks = Array(repeating: "?", count: window.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db, sql: "SELECT m.detail FROM lightroom_import_map m JOIN variants v ON v.variant_id = m.variant_id WHERE v.asset_id IN (\(marks))",
                arguments: StatementArguments(window.map { StoredValues.blob($0) })
            )
            for row in rows {
                if let report = try? CanonicalJSON.decode(LightroomPhotoReport.self, from: row["detail"] as Data), report.waitsForOriginal { count += 1 }
            }
        }
        return count
    }

    static let maximumRoots = 1000

    static func offlineRoots(_ db: Database) throws -> [LightroomOfflineRootSummary] {
        try Row.fetchAll(db, sql: """
            SELECT r.lr_root_id, r.import_id, l.catalog_file_name, r.lr_id_local, r.lr_name, r.lr_absolute_path,
                   (SELECT count(*) FROM offline_originals o WHERE o.lr_root_id = r.lr_root_id AND o.state = 'offline') AS offline,
                   (SELECT count(*) FROM offline_originals o JOIN lightroom_relinks x ON x.asset_id = o.asset_id
                    WHERE o.lr_root_id = r.lr_root_id AND x.outcome = 'relinked') AS relinked,
                   (SELECT count(*) FROM offline_originals o JOIN lightroom_relinks x ON x.asset_id = o.asset_id
                    WHERE o.lr_root_id = r.lr_root_id AND x.outcome = 'merged') AS merged
            FROM lightroom_roots r JOIN lightroom_imports l ON l.import_id = r.import_id
            WHERE EXISTS(SELECT 1 FROM offline_originals o WHERE o.lr_root_id = r.lr_root_id)
            ORDER BY l.created_sequence DESC, r.lr_id_local LIMIT \(maximumRoots)
            """).map { row in
            LightroomOfflineRootSummary(
                rootRowID: try StoredValues.entityID(row["lr_root_id"], column: "lr_root_id"),
                importID: try StoredValues.entityID(row["import_id"], column: "import_id"), catalogFileName: row["catalog_file_name"],
                lrIDLocal: row["lr_id_local"], lrName: row["lr_name"], lrAbsolutePath: row["lr_absolute_path"],
                offline: row["offline"], relinked: row["relinked"], merged: row["merged"]
            )
        }
    }

    static let originalColumns = """
        SELECT o.asset_id, o.lr_root_id, o.relative_path, o.file_name, a.width, a.height, a.capture_time, a.metadata,
               (SELECT count(*) FROM variants v WHERE v.asset_id = o.asset_id
                  AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id)) AS live
        FROM offline_originals o JOIN assets a ON a.asset_id = o.asset_id
        """

    /// Batch B1-I follow-up round 2 (orchestrator decision 1): the identity facts come with the original —
    /// `assets.capture_time` (Lightroom's capture time, floating local; never changed by a relink) and the
    /// camera model of the asset's metadata JSON, which the Lightroom import does not record for an offline
    /// original (so it is nil there and the camera fact is "not compared").
    static func original(_ row: Row) throws -> LightroomOfflineOriginal {
        let captureTime: Int64? = row["capture_time"]
        let metadata: Data? = row["metadata"]
        return LightroomOfflineOriginal(
            assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id"), rootRowID: try StoredValues.entityID(row["lr_root_id"], column: "lr_root_id"),
            relativePath: row["relative_path"], fileName: row["file_name"], width: row["width"], height: row["height"], liveVariants: row["live"],
            captureTime: captureTime, cameraModel: cameraModel(metadata)
        )
    }

    /// The `model` member of an asset's metadata JSON (S03 encoding), when it is a non-blank string.
    static func cameraModel(_ metadata: Data?) -> String? {
        guard let metadata, let object = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any], let model = object["model"] as? String,
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return model
    }

    /// The identity facts of a Lightroom original in any state (the relink transaction decides from them).
    static func identityOriginal(_ db: Database, asset: AssetID) throws -> LightroomOfflineOriginal? {
        try Row.fetchOne(db, sql: originalColumns + " WHERE o.asset_id = ?", arguments: [StoredValues.blob(asset)]).map(original)
    }

    static func offlineOriginals(_ db: Database, root: LightroomRootRowID, after: AssetID?, limit: Int) throws -> [LightroomOfflineOriginal] {
        try Row.fetchAll(db, sql: originalColumns + """
             WHERE o.lr_root_id = ? AND o.state = 'offline' AND o.asset_id > ? ORDER BY o.asset_id LIMIT ?
            """, arguments: [StoredValues.blob(root), after.map { StoredValues.blob($0) } ?? Data().databaseValue, max(1, min(limit, 500))]).map(original)
    }

    static func offlineOriginal(_ db: Database, asset: AssetID) throws -> LightroomOfflineOriginal? {
        try Row.fetchOne(db, sql: originalColumns + " WHERE o.asset_id = ? AND o.state = 'offline'", arguments: [StoredValues.blob(asset)]).map(original)
    }

    static func target(_ db: Database, sourceHash: SHA256Digest, locationKey: SHA256Digest, excluding: AssetID) throws -> LightroomRelinkTargetFacts {
        var owner: AssetID?
        var ownerDiffers = false
        if let row = try Row.fetchOne(db, sql: """
            SELECT l.asset_id, a.source_hash FROM asset_locations l JOIN assets a ON a.asset_id = l.asset_id WHERE l.location_key = ?
            """, arguments: [StoredValues.blob(locationKey)]) {
            owner = try StoredValues.entityID(row["asset_id"], column: "asset_id")
            ownerDiffers = try StoredValues.optionalDigest(row["source_hash"], column: "source_hash") != sourceHash
        }
        let merge: AssetID?
        if let owner, !ownerDiffers {
            merge = owner
        } else if owner == nil, let value = try DatabaseValue.fetchOne(db, sql: """
            SELECT asset_id FROM assets WHERE source_hash = ? AND asset_id <> ? ORDER BY asset_id LIMIT 1
            """, arguments: [StoredValues.blob(sourceHash), StoredValues.blob(excluding)]) {
            merge = try StoredValues.entityID(value, column: "asset_id")
        } else {
            merge = nil
        }
        var fileName: String?
        if let merge {
            let path = try String.fetchOne(db, sql: "SELECT relative_path FROM asset_locations WHERE asset_id = ? AND is_primary = 1",
                                           arguments: [StoredValues.blob(merge)])
            fileName = path.map { ($0 as NSString).lastPathComponent }
        }
        return LightroomRelinkTargetFacts(mergeInto: merge, mergeFileName: fileName, locationOwner: owner, locationOwnerDiffers: ownerDiffers)
    }

    /// The import's live variants (and the variants a merge re-created from them), in Lightroom
    /// `id_local` order: what *Remove Imported Photos…* removes (at most 1,000,000, the op bound).
    static func liveVariants(_ db: Database, importID: LightroomImportID) throws -> [VariantID] {
        let blob = StoredValues.blob(importID)
        let merged = try db.tableExists("lightroom_merged_variants")
            ? """
              UNION ALL
              SELECT g.new_variant_id AS variant_id, m.lr_id_local AS lr, 1 AS k FROM lightroom_merged_variants g
              JOIN lightroom_import_map m ON m.variant_id = g.old_variant_id WHERE m.import_id = ?
              """
            : ""
        let arguments: StatementArguments = merged.isEmpty ? [blob] : [blob, blob]
        return try DatabaseValue.fetchAll(db, sql: """
            SELECT variant_id FROM (
              SELECT m.variant_id AS variant_id, m.lr_id_local AS lr, 0 AS k FROM lightroom_import_map m WHERE m.import_id = ?
              \(merged)
            ) AS imported WHERE NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = imported.variant_id)
            ORDER BY lr, k LIMIT \(LibraryOpLimits.maximumTargets)
            """, arguments: arguments).map { try StoredValues.entityID($0, column: "variant_id") }
    }

    // MARK: Offline presentation (grid and Develop)

    /// The kept Lightroom preview of a variant, and whether its asset has a Smart Preview, for each
    /// variant of `ids` whose original is offline (state `offline`).
    static func offlinePresentations(_ db: Database, ids: [VariantID]) throws -> [VariantID: LightroomOfflinePresentation] {
        guard !ids.isEmpty, try db.tableExists("lightroom_previews") else { return [:] }
        var result: [VariantID: LightroomOfflinePresentation] = [:]
        var start = 0
        while start < ids.count {
            let slice = ids[start..<min(start + 256, ids.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: """
                SELECT v.variant_id, p.artifact_hash, a.byte_length AS preview_bytes, a.format_id, a.format_version,
                       EXISTS(SELECT 1 FROM lightroom_smart_previews s WHERE s.asset_id = v.asset_id) AS smart
                FROM variants v JOIN offline_originals o ON o.asset_id = v.asset_id AND o.state = 'offline'
                LEFT JOIN lightroom_previews p ON p.variant_id = v.variant_id
                LEFT JOIN artifacts a ON a.artifact_hash = p.artifact_hash
                WHERE v.variant_id IN (\(placeholders))
                """, arguments: StatementArguments(slice.map { StoredValues.blob($0) })) {
                let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
                var preview: LightroomMediaArtifact?
                if let hash = try StoredValues.optionalDigest(row["artifact_hash"], column: "artifact_hash"), let bytes = row["preview_bytes"] as Int64? {
                    preview = LightroomMediaArtifact(hash: hash, byteLength: bytes, formatID: row["format_id"],
                                                     formatVersion: UInt32(clamping: row["format_version"] as Int64))
                }
                result[variant] = LightroomOfflinePresentation(preview: preview, hasSmartPreview: (row["smart"] as Int64) == 1)
            }
        }
        return result
    }

    /// The Smart Preview of an offline asset (for Develop's proxy), or nil.
    static func smartPreview(_ db: Database, asset: AssetID) throws -> (artifact: LightroomMediaArtifact, width: Int, height: Int)? {
        guard try db.tableExists("lightroom_smart_previews"), let row = try Row.fetchOne(db, sql: """
            SELECT s.artifact_hash, s.width, s.height, a.byte_length, a.format_id, a.format_version FROM lightroom_smart_previews s
            JOIN artifacts a ON a.artifact_hash = s.artifact_hash
            JOIN offline_originals o ON o.asset_id = s.asset_id AND o.state = 'offline'
            WHERE s.asset_id = ?
            """, arguments: [StoredValues.blob(asset)]) else { return nil }
        return (LightroomMediaArtifact(hash: try StoredValues.digest(row["artifact_hash"], column: "artifact_hash"), byteLength: row["byte_length"],
                                       formatID: row["format_id"], formatVersion: UInt32(clamping: row["format_version"] as Int64)),
                row["width"], row["height"])
    }
}
