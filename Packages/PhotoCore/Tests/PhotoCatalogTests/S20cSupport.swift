import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S20c store tests: `variant.create` chunks shaped as the main actor builds them
/// (sorted new IDs, one copy request per item, sorted-key intents), stack replacements planned from
/// a fresh read with ``StackPlanner``, and test-side SQL reads, on real schema 11 catalogs created by
/// the production factory and filled through the production import path.
enum S20c {
    struct Intent: Encodable {
        let chunk: Int
        let command: String
        let items: [String]
        let op: LibraryOpID
    }

    /// The chunks of one `variant.create` op: one copy of each source (item order = sorted ID order).
    static func copyChunks(
        _ sources: [VariantID], collection: CollectionID? = nil, size: Int = LibraryOpLimits.maximumChunkSize, opID: LibraryOpID = LibraryOpID()
    ) throws -> (copies: [VariantID], chunks: [LibraryOpChunk]) {
        let copies = (0..<sources.count).map { _ in VariantID() }.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
        let requests = sources.map { VariantCopyRequest(source: $0) }
        let slices = stride(from: 0, to: copies.count, by: size).map { Array($0..<min($0 + size, copies.count)) }
        var payload = LibraryOpPayload(chunks: max(1, slices.count), collection: collection)
        if copies.count == 1 { payload.variant = copies[0] }
        let header = LibraryOpHeader(opID: opID, kind: LibraryOpKind.variantCreate, payload: payload, targetCount: copies.count, sourceOpID: nil,
                                     label: VirtualCopyLabels.create(count: copies.count))
        var chunks: [LibraryOpChunk] = []
        for (index, slice) in slices.enumerated() {
            let targets = slice.map { LibraryOpTarget(itemIndex: $0, variantID: copies[$0], copy: requests[$0]) }
            chunks.append(LibraryOpChunk(
                commandID: CommandID(),
                intent: try CanonicalJSON.encode(Intent(chunk: index, command: "variant.createCopy",
                                                        items: targets.map { "\($0.itemIndex):\($0.variantID):\($0.copy!.source)" }, op: opID)),
                header: header, chunkIndex: index, targets: targets
            ))
        }
        return (copies, chunks)
    }

    /// Commits copies of `sources`; returns the new copies and the acknowledgements.
    @discardableResult
    static func copy(
        _ store: GRDBCatalogStore, _ sources: [VariantID], collection: CollectionID? = nil, size: Int = 500
    ) async throws -> (copies: [VariantID], acknowledgements: [LibraryOpAcknowledgement]) {
        let planned = try copyChunks(sources, collection: collection, size: size)
        var acknowledgements: [LibraryOpAcknowledgement] = []
        for chunk in planned.chunks { acknowledgements.append(try await store.commitLibraryOpChunk(chunk)) }
        return (planned.copies, acknowledgements)
    }

    /// A stack replacement op (group, unstack, remove, moves) planned from the catalog now.
    @discardableResult
    static func stack(
        _ store: GRDBCatalogStore, _ kind: String, _ plan: ([StackSnapshot]) throws -> StackChange, touching variants: [VariantID]
    ) async throws -> LibraryOpAcknowledgement {
        let existing = try await store.stacks(containing: variants)
        let change = try plan(existing)
        var payload = LibraryOpPayload()
        payload.beforeStacks = change.before
        payload.stacks = change.after
        return try #require(try await S19b.commit(store, kind, payload, label: kind).first)
    }

    @discardableResult
    static func group(_ store: GRDBCatalogStore, _ variants: [VariantID], top: VariantID? = nil, stack: StackID = StackID()) async throws
        -> LibraryOpAcknowledgement {
        try await self.stack(store, LibraryOpKind.stackGroup, { try StackPlanner.group(selected: variants, top: top ?? variants.first, existing: $0, newStack: stack) },
                             touching: variants)
    }

    @discardableResult
    static func setCollapsed(_ store: GRDBCatalogStore, _ stack: StackID, _ collapsed: Bool) async throws -> LibraryOpAcknowledgement {
        var payload = LibraryOpPayload()
        payload.stack = stack
        payload.collapsed = collapsed
        return try #require(try await S19b.commit(store, LibraryOpKind.stackSetCollapsed, payload, label: "Collapse").first)
    }

    @discardableResult
    static func rename(_ store: GRDBCatalogStore, _ variant: VariantID, from: String, to: String) async throws -> LibraryOpAcknowledgement {
        var payload = LibraryOpPayload()
        payload.variant = variant
        payload.name = to
        payload.beforeName = from
        return try #require(try await S19b.commit(store, LibraryOpKind.variantRename, payload, label: "Rename").first)
    }

    struct VariantRow: Equatable {
        let label: String
        let created: Int64
        let copyOf: VariantID?
        let copyRevision: RevisionID?
        let baseline: RevisionID?
        let head: RevisionID
    }

    static func variant(_ store: GRDBCatalogStore, _ id: VariantID) async throws -> VariantRow {
        try await store.pool.read { db in
            let row = try #require(try Row.fetchOne(
                db, sql: "SELECT label, created_sequence, copy_of_variant, copy_of_revision, baseline_revision, head_revision FROM variants WHERE variant_id = ?",
                arguments: [Data(id.networkOrderBytes)]
            ))
            return VariantRow(
                label: row["label"], created: row["created_sequence"],
                copyOf: (row["copy_of_variant"] as Data?).map { try! VariantID(networkOrderBytes: $0) },
                copyRevision: (row["copy_of_revision"] as Data?).map { try! RevisionID(networkOrderBytes: $0) },
                baseline: (row["baseline_revision"] as Data?).map { try! RevisionID(networkOrderBytes: $0) },
                head: try RevisionID(networkOrderBytes: row["head_revision"] as Data)
            )
        }
    }

    /// (recipe bytes, recipe hash, pick, rating, label, artifact rows) of a revision.
    static func revision(_ store: GRDBCatalogStore, _ id: RevisionID) async throws -> (Data, Data, Int64, Int64, String, Int) {
        try await store.pool.read { db in
            let row = try #require(try Row.fetchOne(
                db, sql: "SELECT recipe, recipe_hash, pick, rating, color_label FROM revisions WHERE revision_id = ?", arguments: [Data(id.networkOrderBytes)]
            ))
            let artifacts = try Int.fetchOne(db, sql: "SELECT count(*) FROM revision_artifacts WHERE revision_id = ?", arguments: [Data(id.networkOrderBytes)]) ?? 0
            return (row["recipe"], row["recipe_hash"], row["pick"], row["rating"], row["color_label"], artifacts)
        }
    }

    /// Every stack as stored: its members in position order and its collapse state.
    static func stacks(_ store: GRDBCatalogStore) async throws -> [StackID: (members: [VariantID], collapsed: Bool)] {
        try await store.pool.read { db in
            var result: [StackID: (members: [VariantID], collapsed: Bool)] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT stack_id, collapsed FROM stacks") {
                let id = try StackID(networkOrderBytes: row["stack_id"] as Data)
                let members = try Row.fetchAll(db, sql: "SELECT variant_id FROM stack_members WHERE stack_id = ? ORDER BY position",
                                               arguments: [row["stack_id"] as Data]).map { try VariantID(networkOrderBytes: $0["variant_id"] as Data) }
                result[id] = (members, (row["collapsed"] as Int64) == 1)
            }
            return result
        }
    }

    static func copiesRule(_ copies: Bool) -> LibraryRule {
        LibraryRule(match: .all, rules: [.condition(.virtualCopy(copies))])
    }
}

/// A recording double of S19c's descriptive inheritance: what the copy path asked for.
final class RecordingDescriptiveInheritance: DescriptiveInheritance, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    var recorded: [String] { lock.withLock { calls } }

    func revisionColumns(_ db: Database, source: RevisionID) throws -> [(name: String, value: DatabaseValue)] {
        lock.withLock { calls.append("columns \(source)") }
        return []
    }

    func didCreate(_ db: Database, copy: VariantID, source: VariantID) throws -> Bool {
        lock.withLock { calls.append("created \(copy) from \(source)") }
        return false
    }
}
