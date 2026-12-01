import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Reads of Lightroom imports (S23b; migration v13). Everything is re-derived from the catalog.
enum LightroomQueries {
    static func summary(_ db: Database, importID: LightroomImportID) throws -> LightroomImportSummary? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT l.job_id, l.phase, l.last_committed_id_local, l.last_committed_stack_id, l.notes, l.discarded, j.state, j.generation, j.intent
            FROM lightroom_imports l JOIN jobs j ON j.job_id = l.job_id WHERE l.import_id = ?
            """, arguments: [StoredValues.blob(importID)]) else { return nil }
        guard let phase = LightroomImportPhase(rawValue: row["phase"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown Lightroom import phase")
        }
        let intent = try CanonicalJSON.decode(LightroomImportIntent.self, from: row["intent"])
        let notes = try CanonicalJSON.decode([String].self, from: row["notes"])
        let blob = StoredValues.blob(importID)
        var skipped: [LightroomSkipReason: Int] = [:]
        for skip in try Row.fetchAll(db, sql: "SELECT reason, count(*) AS n FROM lightroom_import_skips WHERE import_id = ? GROUP BY reason", arguments: [blob]) {
            if let reason = LightroomSkipReason(rawValue: skip["reason"]) { skipped[reason] = skip["n"] }
        }
        var outcomes: [LightroomPhotoOutcome: Int] = [:]
        for outcome in try Row.fetchAll(db, sql: "SELECT outcome, count(*) AS n FROM lightroom_import_map WHERE import_id = ? GROUP BY outcome", arguments: [blob]) {
            if let value = LightroomPhotoOutcome(rawValue: outcome["outcome"]) { outcomes[value] = outcome["n"] }
        }
        func count(_ sql: String) throws -> Int { try Int.fetchOne(db, sql: sql, arguments: [blob]) ?? 0 }
        return LightroomImportSummary(
            importID: importID, jobID: try StoredValues.entityID(row["job_id"], column: "job_id"), jobState: row["state"],
            generation: try StoredValues.integer(row["generation"], column: "generation"), phase: phase, intent: intent,
            lastCommittedIDLocal: row["last_committed_id_local"], lastCommittedStackID: row["last_committed_stack_id"],
            importedVariants: try count("SELECT count(*) FROM lightroom_import_map WHERE import_id = ?"), skipped: skipped, outcomes: outcomes,
            offlineAssets: try count("""
                SELECT count(*) FROM offline_originals o JOIN lightroom_roots r ON r.lr_root_id = o.lr_root_id WHERE r.import_id = ? AND o.state = 'offline'
                """),
            stacks: try count("""
                SELECT count(DISTINCT s.stack_id) FROM stacks s JOIN commands c ON c.sequence = s.created_sequence AND c.kind = 'lightroom.import.stacks'
                JOIN stack_members m ON m.stack_id = s.stack_id JOIN lightroom_import_map x ON x.variant_id = m.variant_id WHERE x.import_id = ?
                """),
            collections: try count("SELECT count(*) FROM collection_origins WHERE import_id = ?"),
            keywords: try count("SELECT count(*) FROM lightroom_keyword_map WHERE import_id = ?"),
            historyRows: try count("SELECT count(*) FROM lightroom_history h JOIN lightroom_import_map m ON m.variant_id = h.variant_id WHERE m.import_id = ?"),
            snapshots: try count("SELECT count(*) FROM snapshots s JOIN lightroom_import_map m ON m.variant_id = s.variant_id WHERE m.import_id = ?"),
            masksPending: try count("SELECT coalesce(sum(masks_pending), 0) FROM lightroom_import_map WHERE import_id = ?"), notes: notes,
            discarded: (row["discarded"] as Int64) != 0
        )
    }

    static func imports(_ db: Database, limit: Int) throws -> [LightroomImportSummary] {
        let ids = try DatabaseValue.fetchAll(db, sql: "SELECT import_id FROM lightroom_imports ORDER BY created_sequence DESC LIMIT ?",
                                             arguments: [max(1, min(limit, 100))])
        return try ids.compactMap { value in try summary(db, importID: try StoredValues.entityID(value, column: "import_id")) }
    }

    static func mapped(_ db: Database, identity: String, globalIDs: [String]) throws -> [String: LightroomMappedVariant] {
        var result: [String: LightroomMappedVariant] = [:]
        for global in Set(globalIDs) {
            if let mapped = try LightroomImportTransactions.mapped(db, identity: identity, globalID: global) { result[global] = mapped }
        }
        return result
    }

    /// The imported baseline recipe and report of a Lightroom-imported variant (a virtual copy's master).
    static func masterLensFacts(_ db: Database, variantID: VariantID) throws -> LightroomMasterLensFacts? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT r.recipe, m.detail FROM lightroom_import_map m JOIN variants v ON v.variant_id = m.variant_id
            JOIN revisions r ON r.revision_id = v.baseline_revision WHERE m.variant_id = ?
            """, arguments: [StoredValues.blob(variantID)]) else { return nil }
        return LightroomMasterLensFacts(baselineRecipe: row["recipe"], report: try CanonicalJSON.decode(LightroomPhotoReport.self, from: row["detail"]))
    }

    /// ADR-129 item 6: the size and orientation an asset was placed with (its `assets` row; NOT NULL and checked there).
    static func assetFrame(_ db: Database, assetID: AssetID) throws -> LightroomAssetFrame? {
        guard let row = try Row.fetchOne(db, sql: "SELECT width, height, orientation FROM assets WHERE asset_id = ?",
                                         arguments: [StoredValues.blob(assetID)]) else { return nil }
        return LightroomAssetFrame(width: row["width"], height: row["height"], orientation: row["orientation"])
    }

    static func existingAsset(_ db: Database, locationKey: SHA256Digest, sourceHash: SHA256Digest) throws -> (assetID: AssetID, fileName: String)? {
        let row = try Row.fetchOne(db, sql: """
            SELECT a.asset_id, l.relative_path FROM asset_locations l JOIN assets a ON a.asset_id = l.asset_id WHERE l.location_key = ?
            UNION ALL
            SELECT a.asset_id, coalesce((SELECT p.relative_path FROM asset_locations p WHERE p.asset_id = a.asset_id AND p.is_primary = 1), '')
            FROM assets a WHERE a.source_hash = ?
            LIMIT 1
            """, arguments: [StoredValues.blob(locationKey), StoredValues.blob(sourceHash)])
        guard let row else { return nil }
        let path: String = row[1]
        return (try StoredValues.entityID(row[0], column: "asset_id"), path.split(separator: "/").last.map(String.init) ?? "")
    }

    static func resumeFacts(_ db: Database, importID: LightroomImportID) throws -> LightroomImportResumeFacts? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT staged_folder, source_bookmark, catalog_file_name FROM lightroom_imports WHERE import_id = ?
            """, arguments: [StoredValues.blob(importID)]) else { return nil }
        var bindings: [LightroomRootBinding] = []
        for root in try Row.fetchAll(db, sql: """
            SELECT r.lr_id_local, s.root_id, s.bookmark, s.volume_uuid, s.display_path FROM lightroom_roots r JOIN source_roots s ON s.root_id = r.mapped_root_id
            WHERE r.import_id = ? ORDER BY r.lr_id_local
            """, arguments: [StoredValues.blob(importID)]) {
            bindings.append(LightroomRootBinding(
                lrRootID: root["lr_id_local"], sourceRootID: try StoredValues.entityID(root["root_id"], column: "root_id"), bookmark: root["bookmark"],
                volumeUUID: root["volume_uuid"], displayName: root["display_path"]
            ))
        }
        // Follow-up round 2 (item 3): every root's decision is its row's (the intent holds only their seal).
        var decisions: [Int64: LightroomRootDecision] = [:]
        for root in try Row.fetchAll(db, sql: "SELECT lr_id_local, decision FROM lightroom_roots WHERE import_id = ? LIMIT 10000",
                                     arguments: [StoredValues.blob(importID)]) {
            if let decision = LightroomRootDecision(rawValue: root["decision"]) { decisions[root["lr_id_local"]] = decision }
        }
        return LightroomImportResumeFacts(
            stagedFolderName: row["staged_folder"], sourceFolderBookmark: row["source_bookmark"], sourceCatalogFileName: row["catalog_file_name"],
            bindings: bindings, decisions: decisions
        )
    }

    /// Report rows in Lightroom `id_local` order: file name (never a folder path, C23-7), variant
    /// label and the stored report.
    static func reportRows(_ db: Database, importID: LightroomImportID, after: Int64, limit: Int) throws -> [(idLocal: Int64, row: LightroomReportRow)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.lr_id_local, m.lr_image_global_id, m.detail, v.label,
                   coalesce(o.file_name,
                            (SELECT p.relative_path FROM asset_locations p WHERE p.asset_id = v.asset_id AND p.is_primary = 1),
                            (SELECT q.file_name FROM offline_originals q JOIN variants w ON w.asset_id = q.asset_id WHERE w.variant_id = v.copy_of_variant),
                            '') AS file
            FROM lightroom_import_map m JOIN variants v ON v.variant_id = m.variant_id
            LEFT JOIN offline_originals o ON o.asset_id = v.asset_id
            WHERE m.import_id = ? AND m.lr_id_local > ? ORDER BY m.lr_id_local LIMIT ?
            """, arguments: [StoredValues.blob(importID), after, max(1, min(limit, 500))])
        return try rows.map { row in
            let report = try CanonicalJSON.decode(LightroomPhotoReport.self, from: row["detail"])
            let file: String = row["file"]
            return (row["lr_id_local"], LightroomReportRow(
                lrGlobalID: row["lr_image_global_id"], fileName: file.split(separator: "/").last.map(String.init) ?? file, variantLabel: row["label"],
                report: report
            ))
        }
    }

    static func variantInfo(_ db: Database, variant: VariantID) throws -> LightroomVariantImportInfo? {
        // S23c: a variant re-created by a merge on relink reads the import facts of the variant it
        // replaced (the map row stays on the old one); its history rows were copied to it.
        let v14 = try db.tableExists("lightroom_merged_variants")
        var imported = variant
        var merged = false
        if v14, let old = try DatabaseValue.fetchOne(db, sql: "SELECT old_variant_id FROM lightroom_merged_variants WHERE new_variant_id = ?",
                                                     arguments: [StoredValues.blob(variant)]) {
            imported = try StoredValues.entityID(old, column: "old_variant_id")
            merged = true
        }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT m.outcome, m.masks_pending FROM lightroom_import_map m WHERE m.variant_id = ?
            """, arguments: [StoredValues.blob(imported)]) else { return nil }
        guard let outcome = LightroomPhotoOutcome(rawValue: row["outcome"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown Lightroom import outcome")
        }
        let offline = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM offline_originals o JOIN variants v ON v.asset_id = o.asset_id WHERE v.variant_id = ? AND o.state = 'offline')
            """, arguments: [StoredValues.blob(variant)]) ?? false
        let history = try Row.fetchAll(db, sql: """
            SELECT position, name, step_date, settings_sha256 FROM lightroom_history WHERE variant_id = ? ORDER BY position LIMIT 10000
            """, arguments: [StoredValues.blob(variant)]).map { step in
            LightroomHistoryRow(
                position: Int(step["position"] as Int64), name: step["name"], stepDate: step["step_date"],
                settingsSHA256: try StoredValues.optionalDigest(step["settings_sha256"], column: "settings_sha256")
            )
        }
        var fullSettings = Set<Int>()
        var smartPreview = false
        if v14 {
            fullSettings = Set(try Int.fetchAll(db, sql: """
                SELECT position FROM retained_interchange WHERE owner_id = ? AND role = 'historyStepSettings' LIMIT 10000
                """, arguments: [StoredValues.blob(variant)]))
            smartPreview = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM lightroom_smart_previews s JOIN variants v ON v.asset_id = s.asset_id
                              JOIN offline_originals o ON o.asset_id = s.asset_id AND o.state = 'offline' WHERE v.variant_id = ?)
                """, arguments: [StoredValues.blob(variant)]) ?? false
        }
        return LightroomVariantImportInfo(
            history: history, outcome: outcome, masksPending: row["masks_pending"], offline: offline, fullSettingsPositions: fullSettings,
            mergedOnRelink: merged, hasSmartPreview: smartPreview
        )
    }
}
