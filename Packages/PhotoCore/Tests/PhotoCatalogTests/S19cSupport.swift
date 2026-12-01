import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S19c store tests: descriptive chunks and keyword definition chunks planned
/// from the persisted state exactly as the main actor plans them, on real catalogs created by the
/// production factory. Intents carry the keys the independent verifier reads (`patch`,
/// `createKeywords`), so every test can end with `verify_catalog.py`.
enum S19c {
    static let codec = StrictDescriptiveCodec()

    struct Draft: Encodable {
        let id: KeywordID
        let name: String
        let parent: KeywordID?
    }

    struct Target: Encodable {
        let baseRevision: RevisionID
        let expectedGeneration: Int64
        let index: Int
        let newRevisionID: RevisionID
        let variant: VariantID
    }

    struct SetIntent: Encodable {
        let action: String
        let batchID: BatchID
        let chunkIndex: Int
        let createKeywords: [Draft]
        let definition: String?
        let label: String
        let patch: String
        let salt: String
        let subject: KeywordID?
        let targets: [Target]
    }

    struct DefinitionIntent: Encodable {
        let action: String
        let batchID: BatchID
        let changes: String
        let label: String
        let salt: String
        let subject: KeywordID
    }

    struct MoveIntent: Encodable {
        let action: String
        let batchID: BatchID
        let items: [String]
        let sourceBatchID: BatchID
    }

    static func heads(_ store: GRDBCatalogStore, _ variants: [VariantID]) async throws -> [VariantID: DescriptiveHead] {
        Dictionary(uniqueKeysWithValues: try await store.descriptiveHeads(for: variants).map { ($0.variantID, $0) })
    }

    static func set(_ store: GRDBCatalogStore, _ variant: VariantID) async throws -> DescriptiveSet {
        try #require(try await store.descriptiveHeads(for: [variant]).first).set
    }

    static func tree(_ store: GRDBCatalogStore) async throws -> KeywordTree {
        KeywordTree(entries: try await store.keywordList())
    }

    /// The mirror rows of a variant, read with test-side SQL.
    static func mirror(_ store: GRDBCatalogStore, _ variant: VariantID) async throws -> Set<KeywordID> {
        try await store.pool.read { db in
            Set(try DatabaseValue.fetchAll(
                db, sql: "SELECT keyword_id FROM variant_keywords WHERE variant_id = ?", arguments: [StoredValues.blob(variant)]
            ).map { try StoredValues.entityID($0, column: "keyword_id") as KeywordID })
        }
    }

    /// One chunk of a batch over `variants` (item indices from `firstIndex`), based on their
    /// persisted heads. `kind` is `descriptive.set`, or `keyword.delete` with `subject`.
    static func setChunk(
        _ store: GRDBCatalogStore, _ patch: DescriptivePatch, _ variants: [VariantID], create: [KeywordDraft] = [],
        batchID: BatchID = BatchID(), chunkIndex: Int = 0, chunkCount: Int = 1, targetCount: Int? = nil, firstIndex: Int = 0,
        commandID: CommandID = CommandID(), step: String = "Metadata", kind: String = DescriptiveBatchKind.set, subject: KeywordID? = nil,
        definition: KeywordDefinition? = nil, intentSalt: String = "", scope: BatchScope = .selection
    ) async throws -> DescriptiveSetChunk {
        let current = try await heads(store, variants)
        let count = targetCount ?? variants.count
        let targets = try variants.enumerated().map { offset, variant in
            let head = try #require(current[variant])
            return MetadataSetTarget(itemIndex: firstIndex + offset, variantID: variant, baseRevisionID: head.head,
                                     expectedGeneration: head.generation, newRevisionID: RevisionID())
        }
        let label = DescriptiveLabels.batch(step, count: count)
        let isDelete = kind == DescriptiveBatchKind.keywordDelete
        let value: String
        if isDelete {
            value = try #require(subject).description
        } else {
            value = try codec.batchValue(for: patch)
        }
        let header = BatchHeader(
            batchID: batchID, kind: kind, role: .apply,
            field: isDelete ? DescriptiveBatchKind.keywordField : DescriptiveBatchKind.descriptiveField, value: value,
            sourceBatchID: nil, scope: scope, targetCount: count, chunkCount: chunkCount, label: label
        )
        let intent = try CanonicalJSON.encode(SetIntent(
            action: kind, batchID: batchID, chunkIndex: chunkIndex,
            createKeywords: create.map { Draft(id: $0.id, name: $0.name, parent: $0.parentID) },
            definition: try definition.map { String(decoding: try codec.encode($0.changes), as: UTF8.self) }, label: label,
            patch: String(decoding: try codec.encode(patch), as: UTF8.self), salt: intentSalt, subject: subject,
            targets: targets.map { Target(baseRevision: $0.baseRevisionID, expectedGeneration: $0.expectedGeneration.rawValue,
                                          index: $0.itemIndex, newRevisionID: $0.newRevisionID, variant: $0.variantID) }
        ))
        return DescriptiveSetChunk(
            commandID: commandID, intent: intent, header: header, patch: patch, chunkIndex: chunkIndex,
            eventLabel: DescriptiveLabels.event(step, count: count), targets: targets, createKeywords: create, definition: definition
        )
    }

    /// The whole batch in chunks of `size` (each planned from the heads when it is built, so
    /// build and commit them in order).
    static func commit(
        _ store: GRDBCatalogStore, _ patch: DescriptivePatch, _ variants: [VariantID], create: [KeywordDraft] = [], size: Int = 500,
        step: String = "Metadata", batchID: BatchID = BatchID()
    ) async throws -> [BatchChunkAcknowledgement] {
        let slices = stride(from: 0, to: variants.count, by: size).map { Array(variants[$0..<min($0 + size, variants.count)]) }
        var acknowledgements: [BatchChunkAcknowledgement] = []
        var first = 0
        for (index, slice) in slices.enumerated() {
            let chunk = try await setChunk(
                store, patch, slice, create: index == 0 ? create : [], batchID: batchID, chunkIndex: index, chunkCount: slices.count,
                targetCount: variants.count, firstIndex: first, step: step
            )
            acknowledgements.append(try await store.commitDescriptiveChunk(chunk))
            first += slice.count
        }
        return acknowledgements
    }

    /// A definition chunk without photo targets.
    static func definitionChunk(
        _ kind: String, _ definition: KeywordDefinition, label: String, batchID: BatchID = BatchID(), commandID: CommandID = CommandID(),
        intentSalt: String = ""
    ) throws -> KeywordDefinitionChunk {
        let header = BatchHeader(
            batchID: batchID, kind: kind, role: .apply, field: DescriptiveBatchKind.keywordField, value: definition.subjectID.description,
            sourceBatchID: nil, scope: .selection, targetCount: 1, chunkCount: 1, label: label
        )
        let intent = try CanonicalJSON.encode(DefinitionIntent(
            action: kind, batchID: batchID, changes: String(decoding: try codec.encode(definition.changes), as: UTF8.self), label: label,
            salt: intentSalt, subject: definition.subjectID
        ))
        return KeywordDefinitionChunk(commandID: commandID, intent: intent, header: header, definition: definition)
    }

    static func state(_ id: KeywordID, _ name: String, parent: KeywordID? = nil, deleted: Bool = false) -> KeywordState {
        KeywordState(id: id, parentID: parent, attributes: KeywordAttributes(name: name), isDeleted: deleted)
    }

    /// Creates a keyword through a `keyword.create` command and returns its ID.
    @discardableResult
    static func create(_ store: GRDBCatalogStore, _ name: String, parent: KeywordID? = nil) async throws -> KeywordID {
        let id = KeywordID()
        let definition = KeywordDefinition(subjectID: id, changes: [KeywordChange(before: nil, after: state(id, name, parent: parent))])
        _ = try await store.commitKeywordDefinition(
            try definitionChunk(DescriptiveBatchKind.keywordCreate, definition, label: DescriptiveLabels.keywordCreate(name))
        )
        return id
    }

    /// The one-keyword change of a rename, move or edit, planned from the stored row.
    static func change(
        _ store: GRDBCatalogStore, _ id: KeywordID, kind: String, label: String, _ mutate: (inout KeywordState) -> Void
    ) async throws -> KeywordDefinitionChunk {
        let before = try #require(try await tree(store).keyword(id)).state
        var after = before
        mutate(&after)
        return try definitionChunk(kind, KeywordDefinition(subjectID: id, changes: [KeywordChange(before: before, after: after)]), label: label)
    }

    /// The chunks of a keyword delete, planned as the main actor plans them: the subtree's
    /// tombstones, and the removal from every head that carries one of them (chunks of `size`).
    static func deleteChunks(_ store: GRDBCatalogStore, _ id: KeywordID, size: Int = 500) async throws -> [LibraryBatchChunk] {
        let tree = try await tree(store)
        let subtree = tree.subtree(of: id)
        let root = try #require(subtree.first)
        let definition = KeywordDefinition(subjectID: id, changes: subtree.map { KeywordChange(before: $0.state, after: $0.state.deleted(true)) })
        let carrying = try await store.variantsCarrying(subtree.map(\.id))
        guard !carrying.isEmpty else {
            return [.definition(try definitionChunk(
                DescriptiveBatchKind.keywordDelete, definition, label: DescriptiveLabels.keywordDelete(root.name, photos: 0)
            ))]
        }
        // Every chunk is planned up front: a delete's targets are distinct photos, so one chunk
        // never changes another chunk's bases.
        let patch = try DescriptivePatch(removeKeywords: subtree.map(\.id))
        let slices = stride(from: 0, to: carrying.count, by: size).map { Array(carrying[$0..<min($0 + size, carrying.count)]) }
        let batchID = BatchID()
        var chunks: [LibraryBatchChunk] = []
        var first = 0
        for (index, slice) in slices.enumerated() {
            chunks.append(.descriptive(try await setChunk(
                store, patch, slice, batchID: batchID, chunkIndex: index, chunkCount: slices.count, targetCount: carrying.count,
                firstIndex: first, step: "Delete Keyword \(root.name)", kind: DescriptiveBatchKind.keywordDelete, subject: id,
                definition: index == slices.count - 1 ? definition : nil
            )))
            first += slice.count
        }
        return chunks
    }

    @discardableResult
    static func commit(_ store: GRDBCatalogStore, _ chunks: [LibraryBatchChunk]) async throws -> [BatchChunkAcknowledgement] {
        var acknowledgements: [BatchChunkAcknowledgement] = []
        for chunk in chunks {
            switch chunk {
            case .descriptive(let set): acknowledgements.append(try await store.commitDescriptiveChunk(set))
            case .definition(let definition): acknowledgements.append(try await store.commitKeywordDefinition(definition))
            }
        }
        return acknowledgements
    }

    /// The Library undo (or redo) of the batch on top of its list, as one chunk, planned like
    /// the main actor: a definition-only source has no items and a target count of 1.
    static func moveChunk(_ store: GRDBCatalogStore, _ direction: HeadMove.Direction) async throws -> BatchMoveChunk {
        let state = try await store.libraryUndoState()
        let source = try #require(direction == .undo ? state.undo : state.redo, "nothing on the Library \(direction) list")
        let items = try await store.batchItems(source.batchID)
        let current = try await S05a.heads(store, items.map(\.variantID))
        let planned = try items.map { item in
            let head = try #require(current[item.variantID])
            let action = BatchMoveAction.classify(direction, sourceStatus: item.status, before: item.beforeRevision, after: item.afterRevision,
                                                  head: head.head, redoTop: head.redoTop)
            let target = switch action {
            case .revert: item.beforeRevision
            case .reapply: item.afterRevision
            case .skip, .conflict: head.head
            }
            return BatchMoveItem(itemIndex: item.itemIndex, variantID: item.variantID, action: action, head: head.head,
                                 expectedGeneration: head.generation, target: target)
        }
        let batchID = BatchID()
        let label = direction == .undo ? MetadataLabels.undo(source.label) : MetadataLabels.redo(source.label)
        let header = BatchHeader(
            batchID: batchID, kind: source.kind, role: direction == .undo ? .undo : .redo, field: source.field, value: source.value,
            sourceBatchID: source.batchID, scope: source.scope, targetCount: max(planned.count, 1), chunkCount: 1, label: label
        )
        return BatchMoveChunk(
            commandID: CommandID(),
            intent: try CanonicalJSON.encode(MoveIntent(
                action: direction == .undo ? "batch.undo" : "batch.redo", batchID: batchID,
                items: planned.map { "\($0.itemIndex):\($0.action.rawValue):\($0.head):\($0.target)" }, sourceBatchID: source.batchID
            )),
            header: header, chunkIndex: 0, eventLabel: label, items: planned
        )
    }

    /// A new catalog whose photos declare these descriptive values (nil: none), imported through
    /// the production registration path.
    static func catalog(_ name: String, embedded: [EmbeddedDescriptive?]) async throws -> S05.Catalog {
        let workspace = try TestWorkspace(name)
        let (paths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: catalogID)
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let job = try await S03.startJob(store, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: embedded.indices.map { "s19c/IMG_\($0).CR3" })
        var registrations: [ImportRegistration] = []
        for item in items {
            let plain = try S03.registration(item, job: job, workspace: workspace, captureTime: 1_750_000_000_000 + item.ordinal)
            let base = plain.metadata
            let metadata = SourceImageMetadata(
                width: base.width, height: base.height, orientation: base.orientation, orientationInvalid: base.orientationInvalid,
                captureTime: base.captureTime, captureOffset: base.captureOffset, make: base.make, model: base.model, lensModel: base.lensModel,
                lensMake: base.lensMake, focalLength: base.focalLength, fNumber: base.fNumber, exposureTime: base.exposureTime, iso: base.iso,
                typeIdentifier: base.typeIdentifier, embedded: embedded[Int(item.ordinal)]
            )
            registrations.append(ImportRegistration(
                ordinal: plain.ordinal, commandID: plain.commandID, intent: plain.intent, intentBytes: plain.intentBytes, assetID: plain.assetID,
                variantID: plain.variantID, revisionID: plain.revisionID, historyEventID: plain.historyEventID, locationID: plain.locationID,
                locationRootID: plain.locationRootID, locationRelativePath: plain.locationRelativePath, locationFacts: plain.locationFacts,
                sourceHash: plain.sourceHash, sourceLocationKey: plain.sourceLocationKey, metadata: metadata,
                metadataJSON: try AssetMetadataEncoding.encode(metadata, originalFileName: (item.relativePath as NSString).lastPathComponent),
                recipe: plain.recipe, recipeHash: plain.recipeHash, transferDetail: plain.transferDetail
            ))
        }
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: registrations.map { .imported($0) })
        try await store.completeImportJob(job: job.id, generation: 0)
        return S05.Catalog(workspace: workspace, paths: paths, lease: lease, store: store, photos: registrations)
    }

    static func expectVerified(_ c: S05.Catalog) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(2000))")
    }
}
