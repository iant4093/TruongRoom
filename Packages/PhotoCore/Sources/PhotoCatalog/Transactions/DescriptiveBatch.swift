import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Whether the open database has the S19c tables. Checked by name, not by version, because the
/// revision-insert and head-move paths below also run in catalogs built from a shorter test
/// migration list.
enum DescriptiveSchema {
    static func isPresent(_ db: Database) throws -> Bool {
        try db.tableExists("descriptive_sets")
    }
}

/// `descriptive_sets` rows: content-addressed canonical bodies.
enum DescriptiveSets {
    static let codec = StrictDescriptiveCodec()

    /// The `descriptive_hash` of one revision of `variant` (nil: the empty set).
    static func hash(_ db: Database, revision: RevisionID, variant: VariantID) throws -> SHA256Digest? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT descriptive_hash FROM revisions WHERE revision_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(revision), StoredValues.blob(variant)]
        ) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "revision is not part of the variant")
        }
        return try StoredValues.optionalDigest(row["descriptive_hash"], column: "descriptive_hash")
    }

    /// The `descriptive_hash` of a variant's current head (nil also for an unknown variant: the
    /// head move that follows then changes no row and reports it).
    static func headHash(_ db: Database, variant: VariantID) throws -> SHA256Digest? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT r.descriptive_hash FROM variants v
                JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id WHERE v.variant_id = ?
                """,
            arguments: [StoredValues.blob(variant)]
        ) else { return nil }
        return try StoredValues.optionalDigest(row["descriptive_hash"], column: "descriptive_hash")
    }

    /// The set a hash names. The stored body must hash to its key and decode strictly.
    static func load(_ db: Database, hash: SHA256Digest?) throws -> DescriptiveSet {
        guard let hash else { return .empty }
        guard let body = try Data.fetchOne(
            db, sql: "SELECT body FROM descriptive_sets WHERE descriptive_hash = ?", arguments: [StoredValues.blob(hash)]
        ) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a revision names a descriptive set that is not stored")
        }
        return try decode(body, hash: hash)
    }

    static func decode(_ body: Data, hash: SHA256Digest) throws -> DescriptiveSet {
        guard codec.digest(body) == hash else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a descriptive set's bytes do not match its hash")
        }
        return try codec.decodeSet(body, context: .read)
    }

    /// Stores the set under the SHA-256 of its canonical bytes and returns that hash; nil for the
    /// empty set (no row). An existing row must hold the same bytes.
    static func store(_ db: Database, _ set: DescriptiveSet) throws -> SHA256Digest? {
        guard !set.isEmpty else { return nil }
        let body = try codec.encode(set)
        let hash = codec.digest(body)
        if let existing = try Data.fetchOne(
            db, sql: "SELECT body FROM descriptive_sets WHERE descriptive_hash = ?", arguments: [StoredValues.blob(hash)]
        ) {
            guard existing == body else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a descriptive set row with this hash holds other bytes")
            }
            return hash
        }
        try db.execute(
            sql: "INSERT INTO descriptive_sets(descriptive_hash, body, body_version) VALUES(?, ?, ?)",
            arguments: [StoredValues.blob(hash), body, Int64(DescriptiveSet.bodyVersion)]
        )
        return hash
    }
}

/// `variant_keywords`: the mirror of each head's keyword IDs (verifier V85). It is refreshed by
/// ``CatalogSequencing/advanceHead(_:variant:expected:newHead:)``, the one place a head moves, in
/// the same transaction: an edit, an undo, a redo, a recovery or a batch item.
enum KeywordMirror {
    /// `oldHash` is the descriptive hash of the head before the move.
    static func refresh(_ db: Database, variant: VariantID, oldHash: SHA256Digest?, newHead: RevisionID) throws {
        let newHash = try DescriptiveSets.hash(db, revision: newHead, variant: variant)
        guard newHash != oldHash else { return }
        let before = Set(try DescriptiveSets.load(db, hash: oldHash).keywords)
        let after = Set(try DescriptiveSets.load(db, hash: newHash).keywords)
        for keyword in before.subtracting(after) {
            try db.execute(
                sql: "DELETE FROM variant_keywords WHERE variant_id = ? AND keyword_id = ?",
                arguments: [StoredValues.blob(variant), StoredValues.blob(keyword)]
            )
        }
        for keyword in after.subtracting(before) {
            try db.execute(
                sql: "INSERT OR IGNORE INTO variant_keywords(variant_id, keyword_id) VALUES(?, ?)",
                arguments: [StoredValues.blob(variant), StoredValues.blob(keyword)]
            )
        }
    }
}

/// Descriptive batch chunks (S19c; S19 brief section 2.4). One chunk (≤500 targets) is one
/// command and one writer transaction, exactly like S05a's `metadata.set`:
///
/// 1. `CommandLedger.replay`: the same command ID and intent returns the recorded result.
/// 2. Per target, the head and generation must equal the intent's (else `staleGeneration`
///    rolls the chunk back). The head's descriptive set with the chunk's patch applied is the
///    new set; a target whose set does not change is `unchanged` (no revision, no event).
/// 3. The command row (result final at insert); chunk 0 inserts the `batches` row, pushes it on
///    the Library undo list, clears the Library redo list and creates the keywords the change
///    introduces. Every added keyword must be a live keyword.
/// 4. Each changing target gets a new revision through ``RevisionWriter``: recipe bytes, hash,
///    artifacts, flag, rating and label copied from the base, the new `descriptive_hash`, an
///    `action='metadata'` history event, the head advanced (which refreshes the keyword mirror)
///    and the variant's redo stack cleared. Then one `batch_items` row per target.
/// 5. `keyword.delete` only, in its last chunk: the keyword and its descendants become
///    tombstones and the `definition_ops` row records it.
///
/// Library ⌘Z / ⇧⌘Z of these batches is S05a's `batch.undo` / `batch.redo`
/// (``BatchTransactions/commitMove``): each item's head moves like Develop ⌘Z, so each photo's
/// own history shows the step and the mirror follows.
enum DescriptiveTransactions {
    static func commitSet(_ db: Database, _ chunk: DescriptiveSetChunk) throws -> BatchChunkAcknowledgement {
        let header = chunk.header
        let kind = header.kind
        guard kind == DescriptiveBatchKind.set || kind == DescriptiveBatchKind.keywordDelete else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "not a descriptive batch kind")
        }
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: kind, intent: chunk.intent) {
            return try BatchTransactions.acknowledgement(recorded, commandID: chunk.commandID, batchID: header.batchID)
        }
        guard try DescriptiveSchema.isPresent(db) else {
            throw PhotoError(
                .unsupportedOperation, detail: .migrationRequiresBackup, commandID: chunk.commandID,
                safeDiagnostic: "descriptive metadata needs a newer catalog schema"
            )
        }
        guard header.role == .apply, header.sourceBatchID == nil else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a descriptive chunk applies a change")
        }
        let isLastChunk = chunk.chunkIndex == header.chunkCount - 1
        if kind == DescriptiveBatchKind.set {
            let expectedValue = try DescriptiveSets.codec.batchValue(for: chunk.patch)
            guard header.field == DescriptiveBatchKind.descriptiveField, chunk.definition == nil, header.value == expectedValue else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "descriptive.set header does not match its change")
            }
        } else {
            // A delete only removes keywords from photos; its last chunk carries the tombstones.
            let subject = try? KeywordID(string: header.value)
            guard header.field == DescriptiveBatchKind.keywordField, let subject, chunk.createKeywords.isEmpty,
                  chunk.patch.set.isEmpty, chunk.patch.clear.isEmpty, chunk.patch.addKeywords.isEmpty,
                  (chunk.definition != nil) == isLastChunk, chunk.definition.map({ $0.subjectID == subject }) ?? true
            else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "keyword.delete chunk does not match its header")
            }
            if let definition = chunk.definition {
                let tombstoned = Set(definition.changes.map(\.keywordID))
                guard definition.changes.allSatisfy({ $0.after.isDeleted && $0.before?.isDeleted == false }),
                      tombstoned == Set(chunk.patch.removeKeywords)
                else {
                    throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "keyword.delete removes exactly the keywords it tombstones")
                }
            }
        }
        guard chunk.createKeywords.isEmpty || chunk.chunkIndex == 0 else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "only the first chunk creates keywords")
        }
        try BatchTransactions.validateShape(
            header, chunkIndex: chunk.chunkIndex, indices: chunk.targets.map(\.itemIndex), variants: chunk.targets.map(\.variantID),
            commandID: chunk.commandID
        )

        // Classify against the persisted heads before anything is written.
        struct Planned {
            let target: MetadataSetTarget
            let assetID: AssetID
            let set: DescriptiveSet
            let changes: Bool
        }
        var loaded: [SHA256Digest: DescriptiveSet] = [:]
        var planned: [Planned] = []
        planned.reserveCapacity(chunk.targets.count)
        for target in chunk.targets {
            let head = try VariantHeadQuery.head(db, variant: target.variantID)
            guard head.revision == target.baseRevisionID, head.generation == target.expectedGeneration else {
                throw PhotoError(
                    .staleGeneration, retryability: .permanent, commandID: chunk.commandID,
                    safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(target.expectedGeneration.rawValue))"
                )
            }
            let current: DescriptiveSet
            if let hash = try DescriptiveSets.hash(db, revision: head.revision, variant: target.variantID) {
                if let cached = loaded[hash] {
                    current = cached
                } else {
                    current = try DescriptiveSets.load(db, hash: hash)
                    loaded[hash] = current
                }
            } else {
                current = .empty
            }
            let updated: DescriptiveSet
            do {
                updated = try current.applying(chunk.patch)
            } catch {
                let reason = ((error as Any) as? PhotoError)?.safeDiagnostic ?? "invalid change"
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the change does not fit a target photo: \(reason)")
            }
            planned.append(Planned(target: target, assetID: head.assetID, set: updated, changes: updated != current))
        }
        let outcomes: [BatchItemOutcome] = try planned.map { item in
            let advanced = try item.target.expectedGeneration.next().rawValue
            return BatchItemOutcome(
                itemIndex: item.target.itemIndex, variantID: item.target.variantID, status: item.changes ? .applied : .unchanged,
                beforeRevision: item.target.baseRevisionID,
                afterRevision: item.changes ? item.target.newRevisionID : item.target.baseRevisionID,
                generation: item.changes ? advanced : item.target.expectedGeneration.rawValue
            )
        }
        if let definition = chunk.definition {
            try KeywordDefinitions.validateApply(db, definition.changes, commandID: chunk.commandID)
        }
        let definitionStatus: DefinitionStatus? = chunk.definition == nil ? nil : .applied
        let payload = try chunk.definition.map { try DescriptiveSets.codec.encode($0.changes) }
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: kind, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(BatchChunkResult(
                batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes, definition: definitionStatus
            ))
        }
        try BatchTransactions.recordBatch(db, header, chunkIndex: chunk.chunkIndex, sequence: sequence, commandID: chunk.commandID)
        if chunk.chunkIndex == 0 {
            // A new applied batch joins the Library undo list; the redo list is cleared.
            try LibraryUndoList.clearRedo(db)  // rehearsal: the one generic list's writer (S19b)
            try BatchTransactions.push(db, header.batchID, on: "undo")
            try KeywordRows.create(db, chunk.createKeywords, sequence: sequence, commandID: chunk.commandID)
        }
        try KeywordRows.requireLive(db, chunk.patch.addKeywords, commandID: chunk.commandID)
        for item in planned where item.changes {
            let base = item.target.baseRevisionID
            guard let row = try Row.fetchOne(
                db, sql: "SELECT recipe, recipe_hash FROM revisions WHERE revision_id = ? AND variant_id = ?",
                arguments: [StoredValues.blob(base), StoredValues.blob(item.target.variantID)]
            ) else {
                throw PhotoError(.integrityFailure, commandID: chunk.commandID, safeDiagnostic: "base revision is missing")
            }
            let commit = RevisionCommit(
                commandID: chunk.commandID, kind: kind, intent: chunk.intent, variantID: item.target.variantID,
                baseRevisionID: base, expectedGeneration: item.target.expectedGeneration, newRevisionID: item.target.newRevisionID,
                historyEventID: HistoryEventID(), action: .metadata, label: chunk.eventLabel, recipe: row["recipe"],
                recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
                artifacts: try RevisionWriter.artifacts(db, of: base),
                // Flag, rating and label are copied from the base explicitly (V86).
                metadata: try MetadataColumns.read(db, revision: base, variant: item.target.variantID),
                descriptive: .set(try DescriptiveSets.store(db, item.set))
            )
            _ = try RevisionWriter.insertAndAdvance(db, commit, sequence: sequence)
        }
        for (item, outcome) in zip(planned, outcomes) {
            try BatchTransactions.insertItem(
                db, batch: header.batchID, outcome: outcome, commandID: chunk.commandID, expected: item.target.expectedGeneration
            )
        }
        if let definition = chunk.definition, let payload {
            try KeywordDefinitions.write(db, definition.changes.map(\.after), sequence: sequence)
            try DefinitionOps.insert(
                db, batch: header.batchID, command: chunk.commandID, subject: definition.subjectID, photoTargets: header.targetCount,
                status: .applied, payload: payload
            )
        }
        return BatchChunkAcknowledgement(
            commandID: chunk.commandID, sequence: sequence,
            result: BatchChunkResult(
                batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes, definition: definitionStatus
            ),
            replayed: false
        )
    }
}
