import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Command kinds of the relink (S23c; migration v14). Every result records its own sequence.
enum LightroomRelinkKind {
    /// One relink window (≤ 32 originals): the anchor; makes no revision and no history event.
    static let window = "lightroom.relink"
    /// One variant re-created on an existing asset by a merge: its parentless baseline revision and
    /// its `variant.create` event.
    static let variant = "lightroom.relink.variant"
    /// The re-created head of a variant that was edited before the relink: one `edit` revision.
    static let edits = "lightroom.relink.edits"
    /// One re-created snapshot: its revision (a child of the new baseline) and `snapshots` row.
    static let snapshot = "lightroom.relink.snapshot"

    static let all: Set<String> = [window, variant, edits, snapshot]
}

/// The relink of offline Lightroom originals (S23 brief section 10; ADR-050.3; C23-13; proposed
/// ADR-074). One writer transaction per window, all or nothing:
///
/// 1. **Plan** from the catalog, before anything is written: an original no longer offline is
///    `skipped`; so is one whose identity is not proven and that the user did not confirm — the
///    identity is decided again here from the catalog's own rows (name, pixel size, capture time,
///    camera model) and the found facts of the intent (``LightroomRelinkIdentity``; batch B1-I
///    follow-up round 2, orchestrator decision 1) and recorded in the window's result per item
///    (`identity`, read by verifier check V-L17); a file that is already the location of an asset with the same bytes, or whose
///    bytes equal a catalogued asset's (or an earlier original's of this window), is `merged`; a
///    file that is the location of an asset whose bytes differ is `skipped` (it changed since it
///    was imported); otherwise `relinked`. A merge whose recipes cannot be re-encoded is `skipped`.
/// 2. The window command (its result is final at insert), then the located folder's `source_roots`
///    row (read-only Add source) when it is new.
/// 3. **Relinked**: the one-time fill of the asset's size and hash (v13 trigger), its metadata from
///    the file, a primary `asset_locations` row, the `lightroom_relinks` row, then
///    `offline_originals` → `relinked` (v14 trigger: only with its relink row).
/// 4. **Merged**: the `lightroom_relinks` row; each live variant of the offline asset re-created on
///    the existing asset with re-encoded recipes (new `sourceAssetID`, same bytes otherwise): its
///    baseline (`lightroom.relink.variant`), its head when it was edited (`lightroom.relink.edits`:
///    the steps that led to it collapse into this one step, counted in the item's `merge` record and
///    the report line), its snapshots (`lightroom.relink.snapshot`), flags/ratings/labels/descriptive
///    sets, keywords, manual-collection and Quick Collection memberships (appended), its folder-stack
///    membership (right after the old variant, whose row stays dormant; not when the stack is full),
///    Lightroom history and kept history settings (orchestrator decision 2); then
///    the old variants are tombstoned under one Library op of kind `lightroom.relinkMerge` (not on
///    the undo list) and the original becomes `relinked`. Nothing is overwritten: the old variants'
///    rows stay as they were (dormant).
enum LightroomRelinkTransactions {
    // MARK: Intent and results (sorted-key JSON)

    /// The found file's facts the identity is decided from travel in the intent (`capture`: floating-local
    /// milliseconds; `model`; `width`/`height`), so a retry with other facts is another command. Absent
    /// facts are left out.
    struct ItemIntent: Codable {
        let asset: String
        let capture: Int64?
        let confirmed: Bool
        let hash: String
        let height: Int?
        let locationKey: String
        let model: String?
        let path: String
        let size: Int64
        let width: Int?
        /// ADR-147 item 1: the decoder resolved for the found file (absent when none, so earlier intents are unchanged).
        var pin: ImportBaselinePin? = nil
    }

    struct WindowIntent: Codable {
        let items: [ItemIntent]
        let mergeOp: String
        let root: String
    }

    /// How one binding was decided (orchestrator decision 1): each fact of the identity rule, the two
    /// capture times compared (floating-local milliseconds; `catalogCapture` is `assets.capture_time`),
    /// and `decidedBy` `automatic` (every fact proven), `user` (ticked although a fact differed or was
    /// missing) or `notConfirmed` (not bound: the item is `skipped`). Every key is always present.
    struct IdentityRecord: Codable, Equatable {
        let camera: String
        let captureTime: String
        let catalogCapture: Int64?
        let decidedBy: String
        let dimensions: String
        let fileCapture: Int64?
        let name: String

        enum CodingKeys: String, CodingKey { case camera, captureTime, catalogCapture, decidedBy, dimensions, fileCapture, name }

        init(_ evidence: LightroomRelinkEvidence, decidedBy: LightroomRelinkDecidedBy) {
            camera = evidence.camera.rawValue
            captureTime = evidence.captureTime.rawValue
            catalogCapture = evidence.catalogCaptureTime
            self.decidedBy = decidedBy.rawValue
            dimensions = evidence.dimensions.rawValue
            fileCapture = evidence.fileCaptureTime
            name = evidence.name.rawValue
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(camera, forKey: .camera)
            try container.encode(captureTime, forKey: .captureTime)
            try container.encode(catalogCapture, forKey: .catalogCapture)
            try container.encode(decidedBy, forKey: .decidedBy)
            try container.encode(dimensions, forKey: .dimensions)
            try container.encode(fileCapture, forKey: .fileCapture)
            try container.encode(name, forKey: .name)
        }

        var evidence: LightroomRelinkEvidence? {
            guard let name = LightroomRelinkNameFact(rawValue: name), let dimensions = LightroomRelinkDimensionsFact(rawValue: dimensions),
                  let captureTime = LightroomRelinkCaptureTimeFact(rawValue: captureTime), let camera = LightroomRelinkCameraFact(rawValue: camera)
            else { return nil }
            return LightroomRelinkEvidence(name: name, dimensions: dimensions, captureTime: captureTime, camera: camera, catalogCaptureTime: catalogCapture,
                                           fileCaptureTime: fileCapture)
        }
    }

    /// A merge (orchestrator decision 2): the history steps of the offline photo's live variants after
    /// each one's first event (they collapse into one `lightroom.relink.edits` step per edited variant),
    /// whether any such step was made, and how many variants could not join their full folder stack.
    struct MergeRecord: Codable, Equatable {
        let editsKept: Bool
        let historySteps: Int
        let stackNotKept: Int
    }

    /// Every key is always present (`null` when absent), so the result has one shape (V-L17).
    struct ItemResult: Codable, Equatable {
        let asset: String
        /// Nil only when the asset is not a Lightroom original at all (then the item is skipped).
        let identity: IdentityRecord?
        let location: String?
        /// Set exactly for a `merged` item.
        let merge: MergeRecord?
        let mergedInto: String?
        let result: String

        enum CodingKeys: String, CodingKey { case asset, identity, location, merge, mergedInto, result }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(asset, forKey: .asset)
            try container.encode(identity, forKey: .identity)
            try container.encode(location, forKey: .location)
            try container.encode(merge, forKey: .merge)
            try container.encode(mergedInto, forKey: .mergedInto)
            try container.encode(result, forKey: .result)
        }
    }

    struct WindowResult: Codable {
        let items: [ItemResult]
        let mergeOp: String?
        /// The located folder's `source_roots` row; nil when the window relinked nothing (merges and
        /// skips add no location, so no root row is written).
        let root: String?
        let sequence: Int64

        enum CodingKeys: String, CodingKey { case items, mergeOp, root, sequence }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(items, forKey: .items)
            try container.encode(mergeOp, forKey: .mergeOp)
            try container.encode(root, forKey: .root)
            try container.encode(sequence, forKey: .sequence)
        }
    }

    struct VariantIntent: Codable {
        let asset: String
        let new: String
        let old: String
        let window: String
        /// ADR-144 F1 (ADR-147 item 1): the pin this re-created revision records (a Lightroom baseline unresolved at import,
        /// pinned now that its original is online, and its children that keep the pin), or that the baseline is still
        /// unresolved. Absent otherwise, so every earlier intent encodes exactly as before.
        var baselinePin: ImportBaselinePin? = nil
        var baselinePinUnresolved: Bool? = nil
    }

    /// `collections`: the manual and Quick Collection memberships copied from the old variant;
    /// `stack`/`stackPosition`: the folder stack the new variant joined (right after the old one) and
    /// its row there, or null; `stackNotKept`: the old variant's stack was full (orchestrator decision 2).
    struct VariantResult: Codable {
        let asset: String
        let baseline: String
        let collections: Int
        let label: String
        let new: String
        let old: String
        let sequence: Int64
        let stack: String?
        let stackNotKept: Bool
        let stackPosition: Int?
        /// ADR-147 item 1: the OS RAW identity when a re-created revision of this variant was pinned (absent otherwise).
        var osRawIdentity: String? = nil

        enum CodingKeys: String, CodingKey {
            case asset, baseline, collections, label, new, old, sequence, stack, stackNotKept, stackPosition, osRawIdentity
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(asset, forKey: .asset)
            try container.encode(baseline, forKey: .baseline)
            try container.encode(collections, forKey: .collections)
            try container.encode(label, forKey: .label)
            try container.encode(new, forKey: .new)
            try container.encode(old, forKey: .old)
            try container.encode(sequence, forKey: .sequence)
            try container.encode(stack, forKey: .stack)
            try container.encode(stackNotKept, forKey: .stackNotKept)
            try container.encode(stackPosition, forKey: .stackPosition)
            try container.encodeIfPresent(osRawIdentity, forKey: .osRawIdentity)
        }
    }

    struct EditsResult: Codable {
        let old: String
        let revisionID: String
        let sequence: Int64
        let variant: String
    }

    static func hex<Kind>(_ id: EntityID<Kind>) -> String { id.description }

    // MARK: Plan

    enum Decision {
        case relink(location: AssetLocationID)
        case merge(into: AssetID, variants: [OldVariant])
        case skip(String)
    }

    /// One live variant of a merged original and everything that is re-created from it.
    struct OldVariant {
        let id: VariantID
        let label: String
        let baseline: RevisionID
        let head: RevisionID
        let snapshots: [(id: SnapshotID, revision: RevisionID, name: String)]
        /// History events after the variant's first one (the steps a merge collapses).
        let historySteps: Int
        /// The folder stack it is in, and whether the re-created variant can join it (decided for the
        /// whole window before anything is written: a stack holds at most 500 rows).
        var stack: StackID?
        var stackFull = false
    }

    /// The identity of a window item, decided again from the catalog's rows (nil: not a Lightroom original).
    struct Identity {
        let evidence: LightroomRelinkEvidence
        let decidedBy: LightroomRelinkDecidedBy
    }

    static func identity(_ db: Database, _ item: LightroomRelinkItem) throws -> Identity? {
        guard let original = try LightroomRelinkQueries.identityOriginal(db, asset: item.assetID) else { return nil }
        let evidence = LightroomRelinkIdentity.evidence(for: original, found: item.foundFacts)
        return Identity(evidence: evidence, decidedBy: LightroomRelinkIdentity.decidedBy(evidence, confirmedByUser: item.confirmedMismatch))
    }

    static func commit(_ db: Database, _ w: LightroomRelinkWindow, package: CatalogPackagePaths?) throws -> LightroomRelinkAcknowledgement {
        let intent = try CanonicalJSON.encode(WindowIntent(
            items: w.items.map { item in
                ItemIntent(asset: hex(item.assetID), capture: item.foundCaptureTime, confirmed: item.confirmedMismatch, hash: item.file.sourceHash.hex,
                           height: item.foundHeight, locationKey: item.file.locationKey.hex, model: item.foundCameraModel, path: item.file.relativePath,
                           size: item.file.byteLength, width: item.foundWidth, pin: item.pin)
            },
            mergeOp: hex(w.mergeOpID), root: hex(w.root.sourceRootID)
        ))
        if let recorded = try CommandLedger.replay(db, id: w.commandID, kind: LightroomRelinkKind.window, intent: intent) {
            return try acknowledgement(db, recorded: recorded)
        }
        guard try db.tableExists("lightroom_relinks") else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, commandID: w.commandID,
                             safeDiagnostic: "relinking Lightroom originals needs catalog schema \(V14LightroomRelinkSchema.version)")
        }
        guard (1...LightroomRelinkWindow.maximumItems).contains(w.items.count), Set(w.items.map(\.assetID)).count == w.items.count,
              !w.root.bookmark.isEmpty, w.root.bookmark.count <= 65536
        else {
            throw PhotoError(.invalidInput, commandID: w.commandID, safeDiagnostic: "a relink window holds 1…32 distinct originals and a folder bookmark")
        }
        for item in w.items {
            guard item.file.byteLength > 0, ImportPaths.isSafeRelativePath(item.file.relativePath), item.file.rootID == w.root.sourceRootID,
                  (item.metadataJSON?.count ?? 0) <= AssetMetadataEncoding.maximumByteCount, (item.foundCameraModel?.utf8.count ?? 0) <= 255
            else {
                throw PhotoError(.invalidInput, commandID: w.commandID, safeDiagnostic: "a relinked file has no size, an unsafe path or another root")
            }
        }

        // 1. Plan (reads only).
        var decisions: [(LightroomRelinkItem, Identity?, Decision)] = []
        var plannedHashes: [SHA256Digest: AssetID] = [:]
        var plannedKeys: [SHA256Digest: AssetID] = [:]
        // Folder stacks the window's merges join, and their rows so far (≤ 500 each).
        var stackRows: [StackID: Int] = [:]
        for item in w.items {
            let decided = try Self.identity(db, item)
            var decision = try plan(db, item, identity: decided, plannedHashes: plannedHashes, plannedKeys: plannedKeys)
            switch decision {
            case .relink:
                plannedHashes[item.file.sourceHash] = item.assetID
                plannedKeys[item.file.locationKey] = item.assetID
            case .merge(let into, var variants):
                for index in variants.indices {
                    guard let stack = variants[index].stack else { continue }
                    if stackRows[stack] == nil { stackRows[stack] = try StackRows.fetch(db, stack)?.state.members.count ?? StackLimits.maximumMembers }
                    if let rows = stackRows[stack], rows < StackLimits.maximumMembers {
                        stackRows[stack] = rows + 1
                    } else {
                        variants[index].stackFull = true
                    }
                }
                decision = .merge(into: into, variants: variants)
            case .skip:
                break
            }
            decisions.append((item, decided, decision))
        }
        let tombstones = decisions.reduce(into: [VariantID]()) { list, entry in
            if case .merge(_, let variants) = entry.2 { list += variants.map(\.id) }
        }
        let results = decisions.map { item, identity, decision -> ItemResult in
            let record = identity.map { IdentityRecord($0.evidence, decidedBy: $0.decidedBy) }
            switch decision {
            case .relink(let location):
                return ItemResult(asset: hex(item.assetID), identity: record, location: hex(location), merge: nil, mergedInto: nil, result: "relinked")
            case .merge(let into, let variants):
                let merge = MergeRecord(editsKept: variants.contains { $0.head != $0.baseline }, historySteps: variants.reduce(0) { $0 + $1.historySteps },
                                        stackNotKept: variants.filter(\.stackFull).count)
                return ItemResult(asset: hex(item.assetID), identity: record, location: nil, merge: merge, mergedInto: hex(into), result: "merged")
            case .skip:
                return ItemResult(asset: hex(item.assetID), identity: record, location: nil, merge: nil, mergedInto: nil, result: "skipped")
            }
        }
        let mergeOp: LibraryOpID? = tombstones.isEmpty ? nil : w.mergeOpID
        let relinks = decisions.contains(where: { if case .relink = $0.2 { true } else { false } })

        // 2. The window command, then the folder.
        let sequence = try CommandLedger.insert(db, id: w.commandID, kind: LightroomRelinkKind.window, intent: intent) { sequence in
            try CanonicalJSON.encode(WindowResult(items: results, mergeOp: mergeOp.map(hex), root: relinks ? hex(w.root.sourceRootID) : nil,
                                                  sequence: sequence.rawValue))
        }
        if relinks {
            let exists = try Int.fetchOne(db, sql: "SELECT count(*) FROM source_roots WHERE root_id = ?",
                                          arguments: [StoredValues.blob(w.root.sourceRootID)]) ?? 0
            if exists == 0 {
                let display = String(w.root.displayName.prefix(255))
                try db.execute(sql: """
                    INSERT INTO source_roots(root_id, role, bookmark, read_only, volume_uuid, display_path, created_sequence)
                    VALUES(?, 'addSource', ?, 1, ?, ?, ?)
                    """, arguments: [
                        StoredValues.blob(w.root.sourceRootID), w.root.bookmark, w.root.volumeUUID, display.isEmpty ? "Located folder" : display,
                        sequence.rawValue,
                    ])
            }
        }
        if let mergeOp {
            var payload = LibraryOpPayload()
            payload.chunks = 1
            let header = LibraryOpHeader(opID: mergeOp, kind: LibraryOpKind.lightroomRelinkMerge, payload: payload, targetCount: tombstones.count,
                                         sourceOpID: nil, label: LibraryOpLabels.bounded(LightroomRelinkLabels.mergeOp(count: tombstones.count)))
            try LibraryOpRows.insert(db, header, payload: payload, commandID: w.commandID)
        }

        // 3./4. The writes.
        var outcome: [AssetID: LightroomRelinkResult] = [:]
        var merged: [VariantID: VariantID] = [:]
        var tombstoneIndex = 0
        for (item, identity, decision) in decisions {
            // The `confirmed_mismatch` column records a binding the user confirmed (never a proven one).
            let confirmed = identity?.decidedBy == .user
            switch decision {
            case .skip:
                outcome[item.assetID] = .skipped
            case .relink(let location):
                try relink(db, item, location: location, confirmed: confirmed, dimensionsDiffer: identity?.evidence.dimensions == .differs,
                           sequence: sequence, commandID: w.commandID)
                outcome[item.assetID] = .relinked
            case .merge(let into, let variants):
                try db.execute(sql: """
                    INSERT INTO lightroom_relinks(asset_id, command_id, outcome, source_hash, byte_length, location_id, merged_into, confirmed_mismatch)
                    VALUES(?, ?, 'merged', ?, ?, NULL, ?, ?)
                    """, arguments: [
                        StoredValues.blob(item.assetID), StoredValues.blob(w.commandID), StoredValues.blob(item.file.sourceHash), item.file.byteLength,
                        StoredValues.blob(into), confirmed ? 1 : 0,
                    ])
                for old in variants {
                    let new = try recreate(db, old, offlineAsset: item.assetID, into: into, window: w.commandID, pin: item.pin,
                                           osRawIdentity: item.osRawIdentity)
                    merged[old.id] = new
                    guard let mergeOp else { continue }
                    try db.execute(sql: """
                        INSERT INTO library_op_items(op_id, item_index, variant_id, command_id, status, position) VALUES(?, ?, ?, ?, 'applied', NULL)
                        """, arguments: [StoredValues.blob(mergeOp), Int64(tombstoneIndex), StoredValues.blob(old.id), StoredValues.blob(w.commandID)])
                    try RemoveFromCatalog.insert(db, variant: old.id, op: mergeOp)
                    tombstoneIndex += 1
                }
                try markRelinked(db, item.assetID, sequence: sequence, commandID: w.commandID)
                outcome[item.assetID] = .merged
            }
        }
        return LightroomRelinkAcknowledgement(sequence: sequence, results: outcome, mergedVariants: merged, replayed: false,
                                              report: try report(db, results))
    }

    static func plan(
        _ db: Database, _ item: LightroomRelinkItem, identity: Identity?, plannedHashes: [SHA256Digest: AssetID], plannedKeys: [SHA256Digest: AssetID]
    ) throws -> Decision {
        guard let state = try String.fetchOne(db, sql: "SELECT state FROM offline_originals WHERE asset_id = ?", arguments: [StoredValues.blob(item.assetID)]),
              state == "offline"
        else { return .skip("not an offline Lightroom original") }
        // A relink is permanent: a file whose identity is not proven is bound only with the user's tick.
        guard let identity, identity.decidedBy != .notConfirmed else { return .skip("the file's identity is not proven and was not confirmed") }
        // The same file twice in one window, or the same bytes as an earlier original of it.
        if let earlier = plannedKeys[item.file.locationKey] ?? plannedHashes[item.file.sourceHash] {
            return try mergeDecision(db, offline: item.assetID, into: earlier)
        }
        if let owner = try Row.fetchOne(db, sql: """
            SELECT l.asset_id, a.source_hash FROM asset_locations l JOIN assets a ON a.asset_id = l.asset_id WHERE l.location_key = ?
            """, arguments: [StoredValues.blob(item.file.locationKey)]) {
            let ownerID: AssetID = try StoredValues.entityID(owner["asset_id"], column: "asset_id")
            let ownerHash = try StoredValues.optionalDigest(owner["source_hash"], column: "source_hash")
            guard ownerHash == item.file.sourceHash else { return .skip("the file is another photo's original and changed since it was imported") }
            return try mergeDecision(db, offline: item.assetID, into: ownerID)
        }
        if let value = try DatabaseValue.fetchOne(db, sql: """
            SELECT asset_id FROM assets WHERE source_hash = ? AND asset_id <> ? ORDER BY asset_id LIMIT 1
            """, arguments: [StoredValues.blob(item.file.sourceHash), StoredValues.blob(item.assetID)]) {
            return try mergeDecision(db, offline: item.assetID, into: try StoredValues.entityID(value, column: "asset_id"))
        }
        return .relink(location: AssetLocationID())
    }

    /// The live variants of the offline asset, each with its baseline, head and snapshots; skipped
    /// when a recipe cannot be re-encoded for the existing asset.
    static func mergeDecision(_ db: Database, offline: AssetID, into: AssetID) throws -> Decision {
        var variants: [OldVariant] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT v.variant_id, v.label, v.head_revision,
                   coalesce(v.baseline_revision, (SELECT r.revision_id FROM revisions r WHERE r.variant_id = v.variant_id AND r.parent_revision IS NULL
                                                  ORDER BY r.sequence LIMIT 1)) AS baseline
            FROM variants v WHERE v.asset_id = ? AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id)
            ORDER BY v.created_sequence, v.variant_id
            """, arguments: [StoredValues.blob(offline)]) {
            let id: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
            let baselineValue: DatabaseValue = row["baseline"]
            guard !baselineValue.isNull else { return .skip("a variant without a baseline") }
            let baseline: RevisionID = try StoredValues.entityID(baselineValue, column: "baseline_revision")
            let head: RevisionID = try StoredValues.entityID(row["head_revision"], column: "head_revision")
            var snapshots: [(id: SnapshotID, revision: RevisionID, name: String)] = []
            for snapshot in try Row.fetchAll(db, sql: "SELECT snapshot_id, revision_id, name FROM snapshots WHERE variant_id = ? ORDER BY sequence LIMIT 1000",
                                             arguments: [StoredValues.blob(id)]) {
                let snapshotID: SnapshotID = try StoredValues.entityID(snapshot["snapshot_id"], column: "snapshot_id")
                let revision: RevisionID = try StoredValues.entityID(snapshot["revision_id"], column: "revision_id")
                let name: String = snapshot["name"]
                snapshots.append((id: snapshotID, revision: revision, name: name))
            }
            for revision in [baseline, head] + snapshots.map(\.revision) {
                guard (try? rebound(db, revision: revision, from: offline, to: into)) != nil else {
                    return .skip("a recipe of this photo cannot be re-encoded for the matching photo")
                }
            }
            let events = try Int.fetchOne(db, sql: "SELECT count(*) FROM history_events WHERE variant_id = ?", arguments: [StoredValues.blob(id)]) ?? 0
            let stack = try db.tableExists("stack_members") ? try StackRows.stackOf(db, id) : nil
            variants.append(OldVariant(id: id, label: row["label"], baseline: baseline, head: head, snapshots: snapshots, historySteps: max(0, events - 1),
                                       stack: stack))
        }
        return .merge(into: into, variants: variants)
    }

    // MARK: Relinked

    static func relink(
        _ db: Database, _ item: LightroomRelinkItem, location: AssetLocationID, confirmed: Bool, dimensionsDiffer: Bool, sequence: CommandSequence,
        commandID: CommandID
    ) throws {
        let asset = StoredValues.blob(item.assetID)
        try db.execute(sql: "UPDATE assets SET byte_length = ?, source_hash = ? WHERE asset_id = ?",
                       arguments: [item.file.byteLength, StoredValues.blob(item.file.sourceHash), asset])
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "the relinked asset was not updated")
        }
        if let metadata = item.metadataJSON {
            try db.execute(sql: "UPDATE assets SET metadata = ? WHERE asset_id = ?", arguments: [metadata, asset])
        }
        // A confirmed dimension mismatch: the file's own dimensions replace Lightroom's.
        if confirmed, dimensionsDiffer, let width = item.foundWidth, let height = item.foundHeight, width > 0, height > 0 {
            try db.execute(sql: "UPDATE assets SET width = ?, height = ? WHERE asset_id = ?", arguments: [width, height, asset])
        }
        try db.execute(sql: """
            INSERT INTO asset_locations(location_id, asset_id, root_id, relative_path, location_key, volume_uuid, verified_size, verified_mtime_ns,
                verified_hash, verified_sequence, availability, is_primary)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'available', 1)
            """, arguments: [
                StoredValues.blob(location), asset, StoredValues.blob(item.file.rootID), item.file.relativePath, StoredValues.blob(item.file.locationKey),
                item.file.volumeUUID, item.file.byteLength, item.file.modificationNanoseconds, StoredValues.blob(item.file.sourceHash), sequence.rawValue,
            ])
        try db.execute(sql: """
            INSERT INTO lightroom_relinks(asset_id, command_id, outcome, source_hash, byte_length, location_id, merged_into, confirmed_mismatch)
            VALUES(?, ?, 'relinked', ?, ?, ?, NULL, ?)
            """, arguments: [
                asset, StoredValues.blob(commandID), StoredValues.blob(item.file.sourceHash), item.file.byteLength, StoredValues.blob(location),
                confirmed ? 1 : 0,
            ])
        try markRelinked(db, item.assetID, sequence: sequence, commandID: commandID)
    }

    static func markRelinked(_ db: Database, _ asset: AssetID, sequence: CommandSequence, commandID: CommandID) throws {
        try db.execute(sql: "UPDATE offline_originals SET state = 'relinked', relinked_sequence = ? WHERE asset_id = ? AND state = 'offline'",
                       arguments: [sequence.rawValue, StoredValues.blob(asset)])
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "the offline original was not marked relinked")
        }
    }

    // MARK: Merged (C23-13)

    /// The recipe bytes of `revision` (owned by `from`) re-encoded for `to`: the one
    /// `"sourceAssetID":"<from>"` member replaced, then the strict decoder must accept the new bytes
    /// for `to` and re-encoding them must reproduce them exactly (the S05 write-time gate). Every
    /// operation, parameter and artifact reference is kept byte for byte.
    static func rebound(_ db: Database, revision: RevisionID, from: AssetID, to: AssetID) throws -> (bytes: Data, hash: SHA256Digest) {
        guard let stored = try Data.fetchOne(db, sql: "SELECT recipe FROM revisions WHERE revision_id = ?", arguments: [StoredValues.blob(revision)]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a revision to re-encode is missing")
        }
        _ = try RevisionWriter.codec.decode(stored, ownerAssetID: from, context: .read)
        let needle = Array("\"sourceAssetID\":\"\(from.description)\"".utf8)
        let replacement = Array("\"sourceAssetID\":\"\(to.description)\"".utf8)
        let bytes = [UInt8](stored)
        var matches: [Int] = []
        if bytes.count >= needle.count {
            var index = 0
            while index <= bytes.count - needle.count {
                if bytes[index] == needle[0], Array(bytes[index..<(index + needle.count)]) == needle {
                    matches.append(index)
                    index += needle.count
                } else {
                    index += 1
                }
            }
        }
        guard matches.count == 1, let at = matches.first else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the recipe does not name its asset exactly once")
        }
        let rebound = Data(bytes[..<at] + replacement + bytes[(at + needle.count)...])
        let decoded = try RevisionWriter.codec.decode(rebound, ownerAssetID: to, context: .write)
        guard try RecipeEncoder.encode(decoded) == rebound else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the re-encoded recipe does not survive a strict decode and re-encode")
        }
        return (rebound, try SHA256Digest(bytes: ParserSHA256.digest([UInt8](rebound))))
    }

    struct StoredRevision {
        let graphVersion: Int64
        let recipeVersion: Int64
        let pick: Int64
        let rating: Int64
        let colorLabel: String
        let descriptiveHash: Data?
    }

    static func storedRevision(_ db: Database, _ revision: RevisionID) throws -> StoredRevision {
        let descriptive = try DescriptiveSchema.isPresent(db) ? "descriptive_hash" : "NULL AS descriptive_hash"
        guard let row = try Row.fetchOne(db, sql: """
            SELECT graph_version, recipe_version, pick, rating, color_label, \(descriptive) FROM revisions WHERE revision_id = ?
            """, arguments: [StoredValues.blob(revision)]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a revision to re-create is missing")
        }
        return StoredRevision(graphVersion: row["graph_version"], recipeVersion: row["recipe_version"], pick: row["pick"], rating: row["rating"],
                              colorLabel: row["color_label"], descriptiveHash: row["descriptive_hash"])
    }

    static func insertRevision(
        _ db: Database, revision: RevisionID, variant: VariantID, parent: RevisionID?, command: CommandID, sequence: CommandSequence,
        recipe: (bytes: Data, hash: SHA256Digest), copying source: StoredRevision
    ) throws {
        var values: [(any DatabaseValueConvertible)?] = [
            StoredValues.blob(revision), StoredValues.blob(variant), parent.map { StoredValues.blob($0) }, StoredValues.blob(command), sequence.rawValue,
            source.graphVersion, source.recipeVersion, recipe.bytes, StoredValues.blob(recipe.hash), source.pick, source.rating, source.colorLabel,
        ]
        if let descriptive = source.descriptiveHash { values.append(descriptive) }
        try db.execute(sql: """
            INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, recipe_hash,
                pick, rating, color_label\(source.descriptiveHash == nil ? "" : ", descriptive_hash"))
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?\(source.descriptiveHash == nil ? "" : ", ?"))
            """, arguments: StatementArguments(values))
    }

    /// Re-creates one live variant of a merged original on `into`; returns the new variant.
    /// ADR-147 item 1: whether `revision` was written by a Lightroom import command whose intent says its decoder was
    /// unresolved (an offline original at import).
    static func importUnresolved(_ db: Database, revision: RevisionID) throws -> Bool {
        guard let intent = try Data.fetchOne(db, sql: """
            SELECT c.intent FROM revisions r JOIN commands c ON c.command_id = r.command_id
            WHERE r.revision_id = ? AND c.kind IN ('lightroom.import.photo', 'lightroom.import.snapshot')
            """, arguments: [StoredValues.blob(revision)]),
              let object = try? JSONSerialization.jsonObject(with: intent) as? [String: Any]
        else { return false }
        return object["baselinePinUnresolved"] as? Bool == true
    }

    /// ADR-147 item 1: `recipe` (owned by `owner`) pinned to `pin` when it is an unpinned camera-RAW recipe, through the
    /// write-time gate; returned unchanged otherwise (already pinned, or rendered).
    static func pinned(_ recipe: (bytes: Data, hash: SHA256Digest), owner: AssetID, pin: ImportBaselinePin) throws -> (bytes: Data, hash: SHA256Digest, changed: Bool) {
        let decoded = try RevisionWriter.codec.decode(recipe.bytes, ownerAssetID: owner, context: .write)
        guard decoded.providerConfig.needsDecoderPin else { return (recipe.bytes, recipe.hash, false) }
        let bytes = try RevisionWriter.codec.encodeForWrite(decoded.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion))
        return (bytes, try SHA256Digest(bytes: ParserSHA256.digest([UInt8](bytes))), true)
    }

    static func recreate(
        _ db: Database, _ old: OldVariant, offlineAsset: AssetID, into: AssetID, window: CommandID, pin: ImportBaselinePin? = nil,
        osRawIdentity: String? = nil
    ) throws -> VariantID {
        let new = VariantID()
        let baseline = RevisionID()
        let variantCommand = CommandID()
        guard let first = try DatabaseValue.fetchOne(db, sql: """
            SELECT variant_id FROM variants WHERE asset_id = ? ORDER BY created_sequence, variant_id LIMIT 1
            """, arguments: [StoredValues.blob(into)]) else {
            throw PhotoError(.integrityFailure, commandID: window, safeDiagnostic: "the photo a Lightroom original merges into has no variant")
        }
        let copyOf: VariantID = try StoredValues.entityID(first, column: "variant_id")
        let label = try LightroomImportTransactions.uniqueLabel(db, asset: into, preferred: old.label.isEmpty ? LightroomImportLabels.existingAssetVariant : old.label)
        var baselineRecipe = try rebound(db, revision: old.baseline, from: offlineAsset, to: into)
        let baselineSource = try storedRevision(db, old.baseline)
        // ADR-144 F1 (ADR-147 item 1): a Lightroom baseline whose decoder was unresolved at import (an offline original) is
        // pinned now that its original is online, to the found file's own decoder: the re-created baseline is a new revision
        // (older revisions are never rewritten). Its re-created children keep that pin (V146). Without a resolved decoder it
        // stays unresolved and says so.
        let unresolvedAtImport = try importUnresolved(db, revision: old.baseline)
        var baselinePinned = false
        if unresolvedAtImport, let pin {
            let result = try pinned(baselineRecipe, owner: into, pin: pin)
            baselineRecipe = (result.bytes, result.hash)
            baselinePinned = result.changed
        }
        var variantIntentValue = VariantIntent(asset: hex(into), new: hex(new), old: hex(old.id), window: hex(window))
        if baselinePinned { variantIntentValue.baselinePin = pin } else if unresolvedAtImport && pin == nil { variantIntentValue.baselinePinUnresolved = true }
        /// A child re-created under a pinned baseline: pinned too when it is an unpinned camera RAW recipe.
        func child(_ recipe: (bytes: Data, hash: SHA256Digest)) throws -> (recipe: (bytes: Data, hash: SHA256Digest), pinned: Bool) {
            guard baselinePinned, let pin else { return (recipe, false) }
            let result = try pinned(recipe, owner: into, pin: pin)
            return ((result.bytes, result.hash), result.changed)
        }
        var anyPinned = baselinePinned
        // Orchestrator decision 2: the memberships the new variant keeps — every live manual collection and
        // the Quick Collection — and its folder stack (decided for the window in the plan), known before
        // the command's result is recorded.
        let collections: [CollectionID] = try DatabaseValue.fetchAll(db, sql: """
            SELECT m.collection_id FROM collection_members m JOIN collections c ON c.collection_id = m.collection_id
            WHERE m.variant_id = ? AND c.deleted_sequence IS NULL AND c.kind IN ('manual', 'quick') ORDER BY m.collection_id
            """, arguments: [StoredValues.blob(old.id)]).map { try StoredValues.entityID($0, column: "collection_id") }
        var joining: (state: StackState, createdSequence: Int64, position: Int)?
        if let stack = old.stack, !old.stackFull {
            guard let stored = try StackRows.fetch(db, stack), let index = stored.state.members.firstIndex(of: old.id),
                  stored.state.members.count < StackLimits.maximumMembers
            else {
                throw PhotoError(.integrityFailure, commandID: window, safeDiagnostic: "the stack of a merged photo changed while it was planned")
            }
            var state = stored.state
            state.members.insert(new, at: index + 1)
            joining = (state, stored.createdSequence, index + 1)
        }
        let joined = joining
        // The children's recipes are decided first: the variant command's result names the provenance of every pin it led to.
        var headPlan: (recipe: (bytes: Data, hash: SHA256Digest), pinned: Bool)?
        if old.head != old.baseline {
            headPlan = try child(try rebound(db, revision: old.head, from: offlineAsset, to: into))
            anyPinned = anyPinned || headPlan?.pinned == true
        }
        var snapshotPlans: [(recipe: (bytes: Data, hash: SHA256Digest), pinned: Bool)] = []
        for snapshot in old.snapshots {
            let plan = try child(try rebound(db, revision: snapshot.revision, from: offlineAsset, to: into))
            snapshotPlans.append(plan)
            anyPinned = anyPinned || plan.pinned
        }
        let provenance = anyPinned ? osRawIdentity : nil
        let variantIntent = try CanonicalJSON.encode(variantIntentValue)
        let sequence = try CommandLedger.insert(db, id: variantCommand, kind: LightroomRelinkKind.variant, intent: variantIntent) { sequence in
            try CanonicalJSON.encode(VariantResult(
                asset: hex(into), baseline: hex(baseline), collections: collections.count, label: label, new: hex(new), old: hex(old.id),
                sequence: sequence.rawValue, stack: joined.map { hex($0.state.stack) }, stackNotKept: old.stackFull, stackPosition: joined?.position,
                osRawIdentity: provenance
            ))
        }
        try db.execute(sql: """
            INSERT INTO variants(variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant, copy_of_revision, baseline_revision)
            VALUES(?, ?, ?, 0, ?, ?, ?, NULL, NULL)
            """, arguments: [
                StoredValues.blob(new), StoredValues.blob(into), StoredValues.blob(baseline), label, sequence.rawValue, StoredValues.blob(copyOf),
            ])
        try insertRevision(db, revision: baseline, variant: new, parent: nil, command: variantCommand, sequence: sequence, recipe: baselineRecipe,
                           copying: baselineSource)
        // The baseline is an immediate foreign key: set once its revision exists (batch B1-I, as in the window commit).
        try db.execute(sql: "UPDATE variants SET baseline_revision = ? WHERE variant_id = ?",
                       arguments: [StoredValues.blob(baseline), StoredValues.blob(new)])
        try db.execute(sql: """
            INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
            VALUES(?, ?, ?, ?, NULL, ?, 'variant.create', ?)
            """, arguments: [
                StoredValues.blob(HistoryEventID()), StoredValues.blob(new), StoredValues.blob(variantCommand), sequence.rawValue,
                StoredValues.blob(baseline), LightroomRelinkLabels.mergedBaseline,
            ])
        // Keywords (the head's set), manual-collection and Quick Collection memberships (appended), the
        // folder stack (right after the old variant, whose row stays dormant), Lightroom history.
        try db.execute(sql: "INSERT OR IGNORE INTO variant_keywords(variant_id, keyword_id) SELECT ?, keyword_id FROM variant_keywords WHERE variant_id = ?",
                       arguments: [StoredValues.blob(new), StoredValues.blob(old.id)])
        for collection in collections {
            try CollectionRows.insertMember(db, collection: collection, variant: new, position: try CollectionRows.nextPosition(db, collection: collection),
                                            sequence: sequence)
        }
        if let joined { try StackRows.write(db, joined.state, createdSequence: joined.createdSequence) }
        try db.execute(sql: """
            INSERT INTO lightroom_history(variant_id, position, name, step_date, settings_sha256, command_id)
            SELECT ?, position, name, step_date, settings_sha256, ? FROM lightroom_history WHERE variant_id = ? ORDER BY position
            """, arguments: [StoredValues.blob(new), StoredValues.blob(variantCommand), StoredValues.blob(old.id)])
        // The retained develop-settings and metadata texts (C23-11: masks are rebuilt from them later)
        // and the kept history settings, in the one retained-interchange store (batch B1-I).
        try RetainedInterchange.copyLightroomRows(db, from: old.id.uuid, to: new.uuid, command: variantCommand)

        // The head, when the offline variant was edited (on its Smart Preview, or its metadata).
        if old.head != old.baseline, let headPlan {
            let headRevision = RevisionID()
            let editsCommand = CommandID()
            let headRecipe = headPlan.recipe
            let headSource = try storedRevision(db, old.head)
            var editsIntentValue = VariantIntent(asset: hex(into), new: hex(new), old: hex(old.id), window: hex(window))
            if headPlan.pinned { editsIntentValue.baselinePin = pin }
            let editsIntent = try CanonicalJSON.encode(editsIntentValue)
            let editsSequence = try CommandLedger.insert(db, id: editsCommand, kind: LightroomRelinkKind.edits, intent: editsIntent) { sequence in
                try CanonicalJSON.encode(EditsResult(old: hex(old.head), revisionID: hex(headRevision), sequence: sequence.rawValue, variant: hex(new)))
            }
            try insertRevision(db, revision: headRevision, variant: new, parent: baseline, command: editsCommand, sequence: editsSequence,
                               recipe: headRecipe, copying: headSource)
            try db.execute(sql: """
                INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
                VALUES(?, ?, ?, ?, ?, ?, 'edit', ?)
                """, arguments: [
                    StoredValues.blob(HistoryEventID()), StoredValues.blob(new), StoredValues.blob(editsCommand), editsSequence.rawValue,
                    StoredValues.blob(baseline), StoredValues.blob(headRevision), LightroomRelinkLabels.mergedEdits,
                ])
            try db.execute(sql: "UPDATE variants SET head_revision = ?, generation = 1 WHERE variant_id = ? AND generation = 0",
                           arguments: [StoredValues.blob(headRevision), StoredValues.blob(new)])
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, commandID: window, safeDiagnostic: "the re-created head did not advance")
            }
        }

        // Snapshots: each pins a re-encoded copy of its revision, a child of the new baseline.
        for (snapshot, plan) in zip(old.snapshots, snapshotPlans) {
            let revision = RevisionID()
            let snapshotID = SnapshotID()
            let command = CommandID()
            let recipe = plan.recipe
            let source = try storedRevision(db, snapshot.revision)
            var snapshotIntentValue = VariantIntent(asset: hex(into), new: hex(new), old: hex(snapshot.id), window: hex(window))
            if plan.pinned { snapshotIntentValue.baselinePin = pin }
            let snapshotIntent = try CanonicalJSON.encode(snapshotIntentValue)
            let snapshotSequence = try CommandLedger.insert(db, id: command, kind: LightroomRelinkKind.snapshot, intent: snapshotIntent) { sequence in
                try CanonicalJSON.encode(LightroomImportTransactions.SnapshotResult(
                    snapshotID: snapshotID, revisionID: revision, sequence: sequence.rawValue, name: snapshot.name
                ))
            }
            try insertRevision(db, revision: revision, variant: new, parent: baseline, command: command, sequence: snapshotSequence, recipe: recipe,
                               copying: source)
            try db.execute(sql: "INSERT INTO snapshots(snapshot_id, variant_id, revision_id, command_id, sequence, name) VALUES(?, ?, ?, ?, ?, ?)",
                           arguments: [
                               StoredValues.blob(snapshotID), StoredValues.blob(new), StoredValues.blob(revision), StoredValues.blob(command),
                               snapshotSequence.rawValue, snapshot.name,
                           ])
        }
        try db.execute(sql: "INSERT INTO lightroom_merged_variants(old_variant_id, new_variant_id, asset_id, command_id) VALUES(?, ?, ?, ?)",
                       arguments: [StoredValues.blob(old.id), StoredValues.blob(new), StoredValues.blob(offlineAsset), StoredValues.blob(variantCommand)])
        return new
    }

    // MARK: Replay

    static func acknowledgement(_ db: Database, recorded: CommandLedger.Recorded) throws -> LightroomRelinkAcknowledgement {
        let result = try CanonicalJSON.decode(WindowResult.self, from: recorded.result)
        var outcome: [AssetID: LightroomRelinkResult] = [:]
        for item in result.items {
            guard let uuid = UUID(uuidString: item.asset), let value = LightroomRelinkResult(rawValue: item.result) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a recorded relink result is malformed")
            }
            outcome[AssetID(uuid: uuid)] = value
        }
        var merged: [VariantID: VariantID] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT m.old_variant_id, m.new_variant_id FROM lightroom_merged_variants m JOIN lightroom_relinks r ON r.asset_id = m.asset_id
            JOIN commands c ON c.command_id = r.command_id WHERE c.sequence = ?
            """, arguments: [recorded.sequence.rawValue]) {
            merged[try StoredValues.entityID(row[0], column: "old_variant_id")] = try StoredValues.entityID(row[1], column: "new_variant_id")
        }
        return LightroomRelinkAcknowledgement(sequence: recorded.sequence, results: outcome, mergedVariants: merged, replayed: true,
                                              report: try report(db, result.items))
    }

    /// The relink report's lines of one window, from its recorded item results (so a replay returns the
    /// same lines): what happened, how each binding was decided, and for a merge the collapsed history.
    static func report(_ db: Database, _ items: [ItemResult]) throws -> [LightroomRelinkReportLine] {
        try items.map { item in
            guard let uuid = UUID(uuidString: item.asset), let outcome = LightroomRelinkOutcome(rawValue: item.result) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a recorded relink result is malformed")
            }
            let asset = AssetID(uuid: uuid)
            let fileName = try String.fetchOne(db, sql: "SELECT file_name FROM offline_originals WHERE asset_id = ?", arguments: [StoredValues.blob(asset)]) ?? ""
            var mergedIntoFileName: String?
            if let target = item.mergedInto.flatMap(UUID.init(uuidString:)) {
                mergedIntoFileName = try String.fetchOne(db, sql: "SELECT relative_path FROM asset_locations WHERE asset_id = ? AND is_primary = 1",
                                                         arguments: [StoredValues.blob(AssetID(uuid: target))]).map { ($0 as NSString).lastPathComponent }
            }
            return LightroomRelinkReportLine(
                assetID: asset, fileName: fileName, outcome: outcome, evidence: item.identity?.evidence,
                decidedBy: item.identity.flatMap { LightroomRelinkDecidedBy(rawValue: $0.decidedBy) }, mergedIntoFileName: mergedIntoFileName,
                historySteps: item.merge?.historySteps ?? 0, editsKept: item.merge?.editsKept ?? false, stackNotKept: item.merge?.stackNotKept ?? 0
            )
        }
    }
}
