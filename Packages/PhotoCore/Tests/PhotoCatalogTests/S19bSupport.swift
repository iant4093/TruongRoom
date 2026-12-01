import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S19b store tests: Library op chunks shaped exactly as the main actor builds
/// them (one header for every chunk, ≤`size` photos per chunk, sorted-key intents), the Library
/// undo/redo of the op on top of the generic list, and folder journal commands, on real schema 8
/// catalogs created by the production factory and filled through the production import path.
enum S19b {
    struct Intent: Encodable {
        let chunk: Int
        let command: String
        let items: [String]
        let op: LibraryOpID
        let salt: String
    }

    /// The chunks of one op over `variants` (item indices in order), `size` photos per chunk.
    static func chunks(
        _ kind: String, _ payload: LibraryOpPayload = LibraryOpPayload(), variants: [VariantID] = [], size: Int = LibraryOpLimits.maximumChunkSize,
        opID: LibraryOpID = LibraryOpID(), source: LibraryOpID? = nil, label: String = "Test op", salt: String = ""
    ) throws -> [LibraryOpChunk] {
        let slices = stride(from: 0, to: variants.count, by: size).map { Array(variants[$0..<min($0 + size, variants.count)]) }
        let count = max(1, slices.count)
        var stored = payload
        stored.chunks = count
        let header = LibraryOpHeader(opID: opID, kind: kind, payload: stored, targetCount: variants.count, sourceOpID: source, label: label)
        var result: [LibraryOpChunk] = []
        var first = 0
        for index in 0..<count {
            let slice = index < slices.count ? slices[index] : []
            let targets = slice.enumerated().map { LibraryOpTarget(itemIndex: first + $0.offset, variantID: $0.element) }
            first += slice.count
            result.append(LibraryOpChunk(
                commandID: CommandID(),
                intent: try CanonicalJSON.encode(Intent(chunk: index, command: LibraryOpKind.commandKind(kind),
                                                        items: targets.map { "\($0.itemIndex):\($0.variantID)" }, op: opID, salt: salt)),
                header: header, chunkIndex: index, targets: targets
            ))
        }
        return result
    }

    /// Commits every chunk of an op in order and returns the acknowledgements.
    @discardableResult
    static func commit(
        _ store: GRDBCatalogStore, _ kind: String, _ payload: LibraryOpPayload = LibraryOpPayload(), variants: [VariantID] = [],
        size: Int = LibraryOpLimits.maximumChunkSize, opID: LibraryOpID = LibraryOpID(), label: String = "Test op"
    ) async throws -> [LibraryOpAcknowledgement] {
        var acknowledgements: [LibraryOpAcknowledgement] = []
        for chunk in try chunks(kind, payload, variants: variants, size: size, opID: opID, label: label) {
            acknowledgements.append(try await store.commitLibraryOpChunk(chunk))
        }
        return acknowledgements
    }

    /// `collection.create`: a set, a collection (optionally with photos) or a smart collection.
    @discardableResult
    static func create(
        _ store: GRDBCatalogStore, _ kind: CollectionKind, _ name: String, parent: CollectionID? = nil, rule: LibraryRule? = nil,
        variants: [VariantID] = [], id: CollectionID = CollectionID(), size: Int = LibraryOpLimits.maximumChunkSize
    ) async throws -> CollectionID {
        var payload = LibraryOpPayload(collection: id)
        payload.kind = kind
        payload.name = name
        payload.parent = parent
        payload.rule = try rule.map { try StrictLibraryRuleCodec().encode($0) }
        try await commit(store, LibraryOpKind.collectionCreate, payload, variants: variants, size: size, label: "Create \(name)")
        return id
    }

    static func add(_ store: GRDBCatalogStore, _ variants: [VariantID], to collection: CollectionID, quick: Bool = false, size: Int = 500) async throws
        -> [LibraryOpAcknowledgement] {
        var payload = LibraryOpPayload(collection: collection)
        if quick { payload.kind = .quick }
        return try await commit(store, LibraryOpKind.collectionAdd, payload, variants: variants, size: size, label: "Add")
    }

    static func remove(_ store: GRDBCatalogStore, _ variants: [VariantID], from collection: CollectionID) async throws -> [LibraryOpAcknowledgement] {
        try await commit(store, LibraryOpKind.collectionRemove, LibraryOpPayload(collection: collection), variants: variants, label: "Remove")
    }

    static func removeFromCatalog(_ store: GRDBCatalogStore, _ variants: [VariantID], size: Int = 500) async throws -> [LibraryOpAcknowledgement] {
        try await commit(store, LibraryOpKind.catalogRemove, variants: variants, size: size, label: "Remove from Catalog")
    }

    /// The Library undo (or redo) of the op on top of its list, planned as the controller plans
    /// it: the source's recorded photos in item order.
    static func move(_ store: GRDBCatalogStore, undo: Bool, size: Int = 500) async throws -> [LibraryOpAcknowledgement] {
        let tops = try await store.libraryUndoTops()
        guard case .op(let source)? = undo ? tops.undo : tops.redo else {
            Issue.record("no Library op on top of the \(undo ? "undo" : "redo") list")
            throw PhotoError(.invalidInput, safeDiagnostic: "no op on top")
        }
        var variants: [VariantID] = []
        if source.kind != LibraryOpKind.collectionCreate, LibraryOpKind.itemKinds.contains(source.kind) {
            variants = try await store.libraryOpItems(source.opID, from: 0, limit: 4096).map(\.variantID)
        }
        var acknowledgements: [LibraryOpAcknowledgement] = []
        for chunk in try chunks(undo ? LibraryOpKind.undo : LibraryOpKind.redo, variants: variants, size: size, source: source.opID,
                                label: (undo ? "Undo " : "Redo ") + source.label) {
            acknowledgements.append(try await store.commitLibraryOpChunk(chunk))
        }
        return acknowledgements
    }

    static func statuses(_ acknowledgements: [LibraryOpAcknowledgement]) -> [BatchItemStatus] {
        acknowledgements.flatMap { $0.result.items.map(\.status) }
    }

    static func rule(_ conditions: LibraryCondition...) -> LibraryRule {
        LibraryRule(match: .all, rules: conditions.map { .condition($0) })
    }

    /// The members of a collection as stored (dormant members of removed photos included), in
    /// position order (test-side SQL).
    static func storedMembers(_ store: GRDBCatalogStore, _ collection: CollectionID) async throws -> [(VariantID, Int64)] {
        try await store.pool.read { db in
            try Row.fetchAll(
                db, sql: "SELECT variant_id, position FROM collection_members WHERE collection_id = ? ORDER BY position",
                arguments: [Data(collection.networkOrderBytes)]
            ).map { (try VariantID(networkOrderBytes: $0["variant_id"] as Data), $0["position"] as Int64) }
        }
    }

    /// The generic Library lists as stored: `undo:batch`, `undo:op`, … in position order.
    static func lists(_ store: GRDBCatalogStore) async throws -> [String] {
        try await store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT stack, entry_kind FROM library_undo_entries ORDER BY stack DESC, position")
                .map { "\($0["stack"] as String):\($0["entry_kind"] as String)" }
        }
    }

    /// A catalog whose one root holds these relative paths (photo `i` has the facts of index `i`).
    static func catalog(_ name: String, paths: [String], root: String = "Photos") async throws -> S05.Catalog {
        let workspace = try TestWorkspace(name)
        let (package, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: package, lease: lease, id: catalogID)
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: package.manifestURL)
        let job = try await S03.startJob(store, name: root, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: paths)
        #expect(items.count == paths.count)
        var registrations: [ImportRegistration] = []
        for item in items { registrations.append(try S19a.registration(item, job: job, workspace: workspace, index: Int(item.ordinal))) }
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: registrations.map { .imported($0) })
        try await store.completeImportJob(job: job.id, generation: 0)
        return S05.Catalog(workspace: workspace, paths: package, lease: lease, store: store, photos: registrations)
    }

    // MARK: Folders

    struct FolderIntent: Encodable {
        let action: String
        let folderOp: FolderOpID
        let from: String
        let to: String
        let state: String
    }

    static func begin(
        _ store: GRDBCatalogStore, _ kind: FolderOpKind, root: SourceRootID, from: String, to: String, id: FolderOpID = FolderOpID(),
        commandID: CommandID = CommandID()
    ) async throws -> FolderCommandResult {
        try await store.beginFolderOp(FolderOpBegin(
            commandID: commandID,
            intent: try CanonicalJSON.encode(FolderIntent(action: kind.commandKind, folderOp: id, from: from, to: to, state: "pending")),
            folderOpID: id, kind: kind, rootID: root, fromPath: from, toPath: to
        ))
    }

    /// The rewrites of a completed rename or move: every location under `from`, moved to `to`,
    /// with a synthetic new key (the key rule itself is PhotoFiles' and the verifier's).
    static func rewrites(_ store: GRDBCatalogStore, root: SourceRootID, from: String, to: String) async throws -> [FolderLocationRewrite] {
        try await store.folderLocations(root: root, folder: from).enumerated().map { index, location in
            FolderLocationRewrite(
                locationID: location.locationID, relativePath: try #require(FolderPaths.rewritten(location.relativePath, from: from, to: to)),
                locationKey: S03.digest(seed: 900_000 + index + abs(to.hashValue % 1000) * 1000)
            )
        }
    }

    static func finish(
        _ store: GRDBCatalogStore, _ id: FolderOpID, _ state: FolderOpState, rewrites: [FolderLocationRewrite] = [], commandID: CommandID = CommandID()
    ) async throws -> FolderCommandResult {
        try await store.finishFolderOp(FolderOpFinish(
            commandID: commandID,
            intent: try CanonicalJSON.encode(FolderIntent(action: "folder.finish", folderOp: id, from: "", to: "\(rewrites.count)", state: state.rawValue)),
            folderOpID: id, state: state, rewrites: rewrites
        ))
    }

    /// The root and folder of photo `index` of an ``S19a/catalog(_:photos:)`` catalog.
    static func root(_ catalog: S05.Catalog, photo index: Int) -> SourceRootID {
        catalog.photos[index].locationRootID
    }

    /// Row counts that organization commands must never change (V96).
    static func historyCounts(_ store: GRDBCatalogStore) async throws -> [Int] {
        [try await S05.count(store, "revisions"), try await S05.count(store, "history_events"), try await S05.count(store, "variants"),
         try await S05.count(store, "assets")]
    }
}
