import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// S23c rows an imported photo may carry, written inside its window transaction by its own
/// `lightroom.import.photo` command (migration v14):
///
/// - `retained_interchange` rows of role `historyStepSettings`: *Keep full Lightroom history*
///   (ADR-050.5). Each row's framing must decode to exactly the recorded bytes, whose SHA-256 must
///   equal both the recorded one and the `lightroom_history` row's `settings_sha256` (never stored
///   unchecked; batch B1-I: the one retained-interchange store instead of a table of their own).
/// - `lightroom_previews` / `lightroom_smart_previews` (ADR-054.2): the artifacts were staged,
///   verified by their codec and promoted before the transaction (S05 order); here the `artifacts`
///   row is inserted (an existing row must agree, a missing file fails the command) and the media
///   row names it. The v14 triggers refuse media for a photo that is not offline.
enum LightroomKeptMedia {
    static func insert(
        _ db: Database, photo p: LightroomPhotoCommit, assetID: AssetID, importID: LightroomImportID, package: CatalogPackagePaths?
    ) throws {
        guard try db.tableExists("lightroom_relinks") else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, commandID: p.commandID,
                             safeDiagnostic: "keeping Lightroom history settings or previews needs catalog schema \(V14LightroomRelinkSchema.version)")
        }
        // Only what the import's frozen options ask for (ADR-050.5 option; ADR-054.2 option).
        guard let stored = try Data.fetchOne(db, sql: "SELECT options FROM lightroom_imports WHERE import_id = ?", arguments: [StoredValues.blob(importID)]) else {
            throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "no such Lightroom import")
        }
        let options = try CanonicalJSON.decode(LightroomImportOptions.self, from: stored)
        guard p.historySettings.isEmpty || options.historyMode == .full, p.media.isEmpty || options.keepLightroomMedia else {
            throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "kept history settings or media the import's options do not ask for")
        }
        let digests = Dictionary(p.history.map { ($0.position, $0.settingsSHA256) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<Int>()
        for setting in p.historySettings {
            guard seen.insert(setting.position).inserted, let expected = digests[setting.position], let recorded = expected,
                  recorded == setting.decodedSHA256
            else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "kept history settings do not match a readable history step")
            }
            // The one retained-interchange store (batch B1-I): the insert checks the bounds, that the
            // framing decodes to exactly the recorded bytes and their hash; the v14 trigger ties the
            // row to its `lightroom_history` step and that step's hash.
            try RetainedInterchange.insertLightroomFramed(
                db, owner: p.variantID.uuid, role: RetainedInterchange.historyStepSettingsRole, position: setting.position, framed: setting.framed,
                decodedSHA256: setting.decodedSHA256, decodedLength: setting.decodedLength, command: p.commandID, what: "kept history settings"
            )
        }

        var kinds = Set<LightroomMediaKind>()
        for media in p.media {
            guard kinds.insert(media.kind).inserted else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "two kept media of one kind for one photo")
            }
            let expectedFormat = media.kind == .smartPreview ? LightroomMediaFormats.smartPreviewFormatID : LightroomMediaFormats.previewFormatID
            let maximum = media.kind == .smartPreview ? LightroomMediaFormats.maximumSmartPreviewBytes : LightroomMediaFormats.maximumPreviewBytes
            guard media.artifact.formatID == expectedFormat, media.artifact.formatVersion == LightroomMediaFormats.formatVersion,
                  media.artifact.byteLength >= 1, media.artifact.byteLength <= Int64(maximum),
                  (1...65535).contains(media.width), (1...65535).contains(media.height), (1...65535).contains(media.longDimension)
            else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "a kept Lightroom preview has a wrong format or size")
            }
            try RevisionWriter.insertArtifact(db, CommittedArtifact(
                hash: media.artifact.hash, byteLength: media.artifact.byteLength, formatID: media.artifact.formatID,
                formatVersion: media.artifact.formatVersion, role: media.kind.rawValue
            ), commandID: p.commandID, package: package)
            switch media.kind {
            case .lightroomPreview:
                try db.execute(sql: """
                    INSERT INTO lightroom_previews(variant_id, artifact_hash, width, height, long_dimension, command_id) VALUES(?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        StoredValues.blob(p.variantID), StoredValues.blob(media.artifact.hash), media.width, media.height, media.longDimension,
                        StoredValues.blob(p.commandID),
                    ])
            case .smartPreview:
                // A Smart Preview belongs to the file: only a master that created its asset keeps one.
                guard case .newAsset = p.placement, let uuid = media.lrFileUUID, LightroomMediaPaths.isUUID(uuid) else {
                    throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "a Smart Preview on a photo that is not a new offline master")
                }
                try db.execute(sql: """
                    INSERT INTO lightroom_smart_previews(asset_id, artifact_hash, width, height, lr_file_uuid, command_id) VALUES(?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        StoredValues.blob(assetID), StoredValues.blob(media.artifact.hash), media.width, media.height, uuid, StoredValues.blob(p.commandID),
                    ])
            }
        }
    }
}
