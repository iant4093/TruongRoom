import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Copies a source revision's descriptive metadata (keywords, title, caption: S19c's
/// `revisions.descriptive_hash` and its `variant_keywords` mirror) into a new virtual copy (U20-3).
///
/// S19c is not in this slice's base: on a schema without those columns and tables the production
/// implementation copies nothing and says so (``SchemaDescriptiveInheritance``), and the store
/// tests drive the call path with a recording double. Once S19c is integrated the same code copies
/// the column and refreshes the mirror in the copy's own transaction, with no change here.
/// Revisions are immutable, so the descriptive column is part of the copy revision's INSERT.
protocol DescriptiveInheritance: Sendable {
    /// Extra `revisions` columns (name, value) the copy's first revision takes from `source`.
    /// Names come from a fixed list of the implementation, never from data.
    func revisionColumns(_ db: Database, source: RevisionID) throws -> [(name: String, value: DatabaseValue)]
    /// After the copy's variant and revision rows exist: refresh rows derived from the head's
    /// descriptive set (S19c's keyword mirror). Returns true when descriptive state was copied.
    func didCreate(_ db: Database, copy: VariantID, source: VariantID) throws -> Bool
}

/// The production inheritance: copies `revisions.descriptive_hash` and the `variant_keywords`
/// mirror when the catalog has them (S19c, schema ≥ its number), nothing otherwise.
struct SchemaDescriptiveInheritance: DescriptiveInheritance {
    static let descriptiveColumn = "descriptive_hash"
    static let keywordMirror = "variant_keywords"

    func revisionColumns(_ db: Database, source: RevisionID) throws -> [(name: String, value: DatabaseValue)] {
        guard try db.columns(in: "revisions").contains(where: { $0.name == Self.descriptiveColumn }) else { return [] }
        let value = try DatabaseValue.fetchOne(
            db, sql: "SELECT descriptive_hash FROM revisions WHERE revision_id = ?", arguments: [StoredValues.blob(source)]
        ) ?? .null
        return [(Self.descriptiveColumn, value)]
    }

    func didCreate(_ db: Database, copy: VariantID, source: VariantID) throws -> Bool {
        let hasColumn = try db.columns(in: "revisions").contains(where: { $0.name == Self.descriptiveColumn })
        guard hasColumn else { return false }
        if try db.tableExists(Self.keywordMirror) {
            // The mirror holds the head's keyword set; the copy's head carries the source head's
            // descriptive hash, so its rows are the source variant's rows.
            try db.execute(
                sql: "INSERT INTO variant_keywords(variant_id, keyword_id) SELECT ?, keyword_id FROM variant_keywords WHERE variant_id = ?",
                arguments: [StoredValues.blob(copy), StoredValues.blob(source)]
            )
        }
        return true
    }
}

/// `variants` reads and small writes for virtual copies, inside the caller's transaction.
enum VariantRows {
    struct Stored: Equatable {
        let id: VariantID
        let assetID: AssetID
        let head: RevisionID
        let generation: Int64
        let label: String
        let copyOf: VariantID?
        let baseline: RevisionID?
    }

    static func hasVirtualCopyColumns(_ db: Database) throws -> Bool {
        try db.columns(in: "variants").contains { $0.name == "copy_of_variant" }
    }

    /// Import (S03) on schema 11: the master's creation order and its baseline.
    static func recordMasterOrigin(_ db: Database, variant: VariantID, baseline: RevisionID, sequence: CommandSequence) throws {
        guard try hasVirtualCopyColumns(db) else { return }
        try db.execute(
            sql: "UPDATE variants SET created_sequence = ?, baseline_revision = ? WHERE variant_id = ?",
            arguments: [sequence.rawValue, StoredValues.blob(baseline), StoredValues.blob(variant)]
        )
    }

    static func fetch(_ db: Database, _ id: VariantID) throws -> Stored? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT asset_id, head_revision, generation, label, copy_of_variant, baseline_revision FROM variants WHERE variant_id = ?",
            arguments: [StoredValues.blob(id)]
        ) else { return nil }
        return Stored(
            id: id, assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id"),
            head: try StoredValues.entityID(row["head_revision"], column: "head_revision"),
            generation: try StoredValues.integer(row["generation"], column: "generation"), label: row["label"],
            copyOf: try StoredValues.optionalEntityID(row["copy_of_variant"], column: "copy_of_variant"),
            baseline: try StoredValues.optionalEntityID(row["baseline_revision"], column: "baseline_revision")
        )
    }

    /// Every label of the asset's variants, removed ones included (`variants_label` is unique).
    static func labels(_ db: Database, asset: AssetID) throws -> Set<String> {
        try String.fetchSet(db, sql: "SELECT label FROM variants WHERE asset_id = ?", arguments: [StoredValues.blob(asset)])
    }

    static func isRemoved(_ db: Database, _ id: VariantID) throws -> Bool {
        try RemoveFromCatalog.removingOp(db, id) != nil
    }

    /// The last component of the asset's primary location ("IMG_0042.CR3").
    static func fileName(_ db: Database, asset: AssetID) throws -> String {
        let path = try String.fetchOne(
            db, sql: "SELECT relative_path FROM asset_locations WHERE asset_id = ? AND is_primary = 1", arguments: [StoredValues.blob(asset)]
        ) ?? ""
        return (path as NSString).lastPathComponent
    }

    static func setLabel(_ db: Database, _ id: VariantID, to label: String) throws {
        try db.execute(sql: "UPDATE variants SET label = ? WHERE variant_id = ?", arguments: [label, StoredValues.blob(id)])
    }
}

/// The plans of `variant.create` and `variant.rename` and of their Library undo/redo (S20 brief
/// sections 4.2–4.3; ADR-051). Every function reads and checks only; the returned plan writes.
enum VirtualCopies {
    typealias Plan = LibraryOpTransactions.Plan
    typealias PlannedItem = LibraryOpTransactions.PlannedItem

    static func invalid(_ chunk: LibraryOpChunk, _ diagnostic: String, detail: PhotoErrorDetail? = nil) -> PhotoError {
        PhotoError(.invalidInput, detail: detail, commandID: chunk.commandID, safeDiagnostic: diagnostic)
    }

    // MARK: variant.create

    /// One new copy per target (`target.variantID` is the copy; `target.copy` names the source and
    /// the copy's revision, event and possible new stack). In one transaction per chunk, for each:
    /// 1. the variant row: same asset, head = its revision, generation 0, label "Copy N" (smallest
    ///    unused for the asset), created_sequence = the command, copy_of_variant / copy_of_revision
    ///    (the source's Saved head now), baseline_revision = the source's baseline;
    /// 2. its first revision: parent NULL, the head's recipe bytes and hash verbatim (same asset, so
    ///    the same sourceAssetID and decoder pin), its accepted artifacts shared by hash, the head's
    ///    rating and label, the flag unflagged, the descriptive set through ``DescriptiveInheritance``;
    /// 3. its first history event `variant.create` ("Virtual Copy of IMG_0042.CR3"), before NULL;
    /// 4. the source's stack, right after the source (a new expanded folder stack of the two when
    ///    the source is not stacked), and the op's collection when it names one.
    static func planCreate(
        _ db: Database, _ chunk: LibraryOpChunk, inheritance: any DescriptiveInheritance = SchemaDescriptiveInheritance()
    ) throws -> Plan {
        guard try VariantRows.hasVirtualCopyColumns(db), try db.tableExists("stack_members") else {
            throw invalid(chunk, "virtual copies need catalog schema \(V10VariantsStacksSchema.version)")
        }
        let payload = chunk.header.payload
        var collectionNext: Int64?
        if let collection = payload.collection {
            guard let row = try CollectionRows.fetch(db, id: collection), row.isLive, row.kind.holdsMembers else {
                throw invalid(chunk, "copies join only a collection or the quick collection")
            }
            collectionNext = try CollectionRows.nextPosition(db, collection: collection)
        }
        struct Pending {
            let target: LibraryOpTarget
            let request: VariantCopyRequest
            let source: VariantRows.Stored
            let head: Row
            let label: String
            let fileName: String
            let collectionPosition: Int64?
            let descriptive: [(name: String, value: DatabaseValue)]
        }
        var pending: [Pending] = []
        var allocated: [AssetID: Set<String>] = [:]
        var stacks = StackSimulation()
        var created: [CreatedCopy] = []
        for target in chunk.targets {
            guard let request = target.copy else { throw invalid(chunk, "a copy item names its source") }
            guard try VariantRows.fetch(db, target.variantID) == nil else { throw invalid(chunk, "the copy's variant ID already exists") }
            guard try HistoryQueries.revision(db, id: request.revision) == nil else { throw invalid(chunk, "the copy's revision ID already exists") }
            guard let source = try VariantRows.fetch(db, request.source), source.baseline != nil else {
                throw invalid(chunk, "the source photo is not in the catalog")
            }
            guard try !VariantRows.isRemoved(db, request.source) else { throw invalid(chunk, "the source photo was removed from the catalog") }
            guard let head = try Row.fetchOne(
                db,
                sql: """
                    SELECT graph_version, recipe_version, recipe, recipe_hash, rating, color_label FROM revisions
                    WHERE revision_id = ? AND variant_id = ?
                    """,
                arguments: [StoredValues.blob(source.head), StoredValues.blob(source.id)]
            ) else { throw PhotoError(.integrityFailure, commandID: chunk.commandID, safeDiagnostic: "the source head revision is missing") }
            var used = try allocated[source.assetID] ?? VariantRows.labels(db, asset: source.assetID)
            let label = VirtualCopyNames.next(used: used)
            used.insert(label)
            allocated[source.assetID] = used
            let position = try stacks.insert(db, copy: target.variantID, after: source.id, newStack: request.stack)
            var memberPosition: Int64?
            if let next = collectionNext {
                memberPosition = next
                collectionNext = next + 1
            }
            let descriptive = try inheritance.revisionColumns(db, source: source.head)
            pending.append(Pending(
                target: target, request: request, source: source, head: head, label: label,
                fileName: try VariantRows.fileName(db, asset: source.assetID), collectionPosition: memberPosition, descriptive: descriptive
            ))
            created.append(CreatedCopy(
                itemIndex: target.itemIndex, variant: target.variantID, source: source.id, sourceRevision: source.head, revision: request.revision,
                label: label, stack: position.stack, stackPosition: position.index, joinedCollection: memberPosition != nil,
                descriptiveCopied: !descriptive.isEmpty
            ))
        }
        let items = pending.map { PlannedItem(target: $0.target, status: .applied, position: $0.collectionPosition) }
        let planned = pending
        let simulated = stacks
        let collection = payload.collection
        let commandID = chunk.commandID
        var plan = Plan(outcome: nil, items: items, payload: payload) { db, sequence in
            for copy in planned {
                let source = copy.source
                // The variant row first (its head FK is deferred), then its revision.
                try db.execute(
                    sql: """
                        INSERT INTO variants(variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant,
                            copy_of_revision, baseline_revision)
                        VALUES(?, ?, ?, 0, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        StoredValues.blob(copy.target.variantID), StoredValues.blob(source.assetID), StoredValues.blob(copy.request.revision),
                        copy.label, sequence.rawValue, StoredValues.blob(source.id), StoredValues.blob(source.head),
                        source.baseline.map { StoredValues.blob($0) },
                    ]
                )
                var columns = ["revision_id", "variant_id", "parent_revision", "command_id", "sequence", "graph_version", "recipe_version",
                               "recipe", "recipe_hash", "pick", "rating", "color_label"]
                var values: [DatabaseValue] = [
                    StoredValues.blob(copy.request.revision), StoredValues.blob(copy.target.variantID), .null, StoredValues.blob(commandID),
                    sequence.rawValue.databaseValue, copy.head["graph_version"], copy.head["recipe_version"], copy.head["recipe"],
                    copy.head["recipe_hash"],
                    // U20-3: the flag starts unflagged; rating and label are inherited.
                    0.databaseValue, copy.head["rating"], copy.head["color_label"],
                ]
                for (name, value) in copy.descriptive {
                    guard name == SchemaDescriptiveInheritance.descriptiveColumn else {
                        throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "unknown inherited revision column")
                    }
                    columns.append(name)
                    values.append(value)
                }
                try db.execute(
                    sql: "INSERT INTO revisions(\(columns.joined(separator: ", "))) VALUES(\(Array(repeating: "?", count: columns.count).joined(separator: ", ")))",
                    arguments: StatementArguments(values)
                )
                try db.execute(
                    sql: "INSERT INTO revision_artifacts(revision_id, artifact_hash, role) SELECT ?, artifact_hash, role FROM revision_artifacts WHERE revision_id = ?",
                    arguments: [StoredValues.blob(copy.request.revision), StoredValues.blob(source.head)]
                )
                try db.execute(
                    sql: """
                        INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
                        VALUES(?, ?, ?, ?, NULL, ?, ?, ?)
                        """,
                    arguments: [
                        StoredValues.blob(copy.request.event), StoredValues.blob(copy.target.variantID), StoredValues.blob(commandID),
                        sequence.rawValue, StoredValues.blob(copy.request.revision), HistoryAction.variantCreate.rawValue,
                        VirtualCopyLabels.history(fileName: copy.fileName),
                    ]
                )
                _ = try inheritance.didCreate(db, copy: copy.target.variantID, source: source.id)
                if let collection, let position = copy.collectionPosition {
                    try CollectionRows.insertMember(db, collection: collection, variant: copy.target.variantID, position: position, sequence: sequence)
                }
            }
            try simulated.write(db, sequence: sequence, commandID: commandID)
        }
        plan.created = created
        return plan
    }

    /// Library ⌘Z of new copies: each copy not changed since (generation 0) is removed from the
    /// catalog with a tombstone naming the create op (`reverted`); a copy edited, rated or flagged
    /// since is kept and reported (`conflict`); one already removed is `skipped`. Its stack and
    /// collection rows stay dormant, so ⇧⌘Z (the tombstone deleted) brings it back exactly.
    static func planCreateMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        let moved: BatchItemStatus = undo ? .reverted : .reapplied
        var items: [PlannedItem] = []
        for target in chunk.targets {
            let recorded = try LibraryOpTransactions.sourceItem(db, source: source.opID, target: target, commandID: chunk.commandID)
            guard recorded.status == .applied, let copy = try VariantRows.fetch(db, target.variantID) else {
                items.append(PlannedItem(target: target, status: .skipped, position: nil))
                continue
            }
            let remover = try RemoveFromCatalog.removingOp(db, target.variantID)
            let status: BatchItemStatus
            if undo {
                if remover != nil {
                    status = .skipped
                } else {
                    status = copy.generation == 0 ? moved : .conflict
                }
            } else {
                status = remover == source.opID ? moved : .skipped
            }
            items.append(PlannedItem(target: target, status: status, position: nil))
        }
        let planned = items
        let sourceOp = source.opID
        let commandID = chunk.commandID
        return Plan(outcome: nil, items: items, payload: chunk.header.payload) { db, _ in
            for item in planned where item.status == moved {
                if undo {
                    try RemoveFromCatalog.insert(db, variant: item.target.variantID, op: sourceOp)
                } else {
                    try db.execute(
                        sql: "DELETE FROM removed_variants WHERE variant_id = ? AND op_id = ?",
                        arguments: [StoredValues.blob(item.target.variantID), StoredValues.blob(sourceOp)]
                    )
                    guard db.changesCount == 1 else {
                        throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "a planned tombstone was not there")
                    }
                }
            }
        }
    }

    // MARK: variant.rename

    /// Renames a virtual copy (a master keeps its empty label). Names are unique per asset.
    static func planRename(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.variant, let name = payload.name, let before = payload.beforeName,
              let row = try VariantRows.fetch(db, id), row.copyOf != nil, try !VariantRows.isRemoved(db, id)
        else { throw invalid(chunk, "variant.rename names a virtual copy in the catalog and both names") }
        guard CollectionCommands.sameText(row.label, before) else { throw invalid(chunk, "the copy was renamed since") }
        guard let normalized = VirtualCopyNames.normalized(name), CollectionCommands.sameText(normalized, name),
              !CollectionCommands.sameText(name, before)
        else { throw invalid(chunk, "the new name is empty, too long, not normalized or unchanged") }
        guard try !VariantRows.labels(db, asset: row.assetID).contains(name) else {
            throw invalid(chunk, "another variant of the photo has this name", detail: .targetExists)
        }
        return Plan(outcome: .applied, payload: payload) { db, _ in
            try VariantRows.setLabel(db, id, to: name)
        }
    }

    static func planRenameMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let id = source.payload.variant, let after = source.payload.name, let before = source.payload.beforeName,
              let row = try VariantRows.fetch(db, id)
        else { throw invalid(chunk, "the source rename is incomplete") }
        let from = undo ? after : before
        let to = undo ? before : after
        let done: BatchItemStatus = undo ? .reverted : .reapplied
        var payload = chunk.header.payload
        payload.variant = id
        func moved(_ outcome: BatchItemStatus) -> LibraryOpPayload {
            var copy = payload
            copy.outcome = outcome
            return copy
        }
        if CollectionCommands.sameText(row.label, to) { return Plan(outcome: .skipped, payload: moved(.skipped)) }
        guard CollectionCommands.sameText(row.label, from), try !VariantRows.labels(db, asset: row.assetID).contains(to) else {
            return Plan(outcome: .conflict, payload: moved(.conflict))
        }
        return Plan(outcome: done, payload: moved(done)) { db, _ in
            try VariantRows.setLabel(db, id, to: to)
        }
    }
}
