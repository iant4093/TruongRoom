import Foundation
import PhotoContracts
import PhotoDomain

/// What changed after an S20c command (copies or stacks) was acknowledged.
public struct VariantsChange: Sendable, Hashable {
    /// The op kind (for an undo or redo: the kind of the op it acted on).
    public let kind: String
    public let undoOrRedo: Bool
    /// The new copies a create made, in item order (empty for undo/redo and stack commands).
    public let created: [VariantID]
    /// Collections whose members changed (a copy joined the collection being viewed).
    public let collections: Set<CollectionID>
}

/// Virtual copy commands (S20c; S20 brief section 4; ADR-051). They are Library ops on the one
/// Library undo list, submitted in the durable edit controller's order (``CollectionsController``):
/// each plans after every earlier edit, flag, rating, label and Library op was acknowledged, so a
/// copy is made from the Saved head that includes them.
extension CollectionsController {
    /// Why S20c commands cannot run now (an older catalog), or the general Library reason.
    public var variantsBlockedReason: String? {
        if let reason = blockedReason { return reason }
        return variantStore == nil ? "This catalog needs a format upgrade for virtual copies and stacks" : nil
    }

    /// ⌘' (Photo ▸ Create Virtual Copy): one new copy of each frozen photo. The copies join the
    /// source's stack and `collection` (the collection or quick collection being viewed, if any).
    /// New copy IDs are sorted so copies made by one command keep their item order in the grid.
    @discardableResult
    public func createVirtualCopies(_ frozen: [VariantID], joining collection: CollectionID?) -> String? {
        let sources = MetadataCommandPlanner.distinct(frozen)
        guard !sources.isEmpty else { return "Select photos first." }
        if let reason = variantsBlockedReason { return reason }
        guard sources.count <= LibraryOpLimits.maximumTargets else { return "Too many photos for one command." }
        let label = VirtualCopyLabels.create(count: sources.count)
        expandCollapsedStacks(of: sources)
        return submit(kind: LibraryOpKind.variantCreate, label: label, targets: sources.count) { [weak self] in
            guard let self else { return nil }
            var joined = collection
            if let id = collection {
                let viewable = self.snapshot.collection(id)?.kind == .manual || self.snapshot.quickCollectionID == id
                if !viewable { joined = nil }
            }
            return Self.planCopies(sources, joining: joined, label: label)
        }
    }

    /// Brief section 4.2 (orchestrator ruling 2026-10-02): a copy of a photo in a collapsed stack
    /// expands that stack first, so the new copy is visible (and can become the selected and active
    /// photo). Each expansion is the recorded Collapse/Expand command (`stack.setCollapsed`), not a
    /// Library undo step; it is planned in submission order from a fresh read of the stacks.
    func expandCollapsedStacks(of sources: [VariantID]) {
        submitEach(kind: LibraryOpKind.stackSetCollapsed) { [weak self] in
            guard let store = self?.variantStore else { return [] }
            return try await store.stacks(containing: sources).filter { $0.isActive && $0.state.collapsed }.map { snapshot in
                var payload = LibraryOpPayload()
                payload.stack = snapshot.id
                payload.collapsed = false
                return PlannedOp(kind: LibraryOpKind.stackSetCollapsed, payload: payload, label: StackLabels.collapse(false))
            }
        }
    }

    /// The op of new copies: sorted new IDs (item order = ID order, so ties in creation order break
    /// as the user selected), one request per copy.
    static func planCopies(_ sources: [VariantID], joining collection: CollectionID?, label: String) -> PlannedOp {
        let copies = sources.map { VariantCopyRequest(source: $0) }
        let ids = (0..<sources.count).map { _ in VariantID() }.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
        var payload = LibraryOpPayload(collection: collection)
        if ids.count == 1 { payload.variant = ids[0] }
        return PlannedOp(
            kind: LibraryOpKind.variantCreate, payload: payload, variants: ids, label: label, touched: collection.map { [$0] } ?? [], copies: copies
        )
    }

    /// Create Collection with "Make new virtual copies": the collection (no photos), then copies of
    /// the frozen photos that join it. Two Library undo steps (the collection, the copies).
    @discardableResult
    public func createCollectionWithVirtualCopies(
        name: String, parent: CollectionID?, of frozen: [VariantID], setAsTarget: Bool
    ) -> String? {
        let sources = MetadataCommandPlanner.distinct(frozen)
        guard !sources.isEmpty else { return "Select photos first." }
        if let reason = variantsBlockedReason { return reason }
        guard sources.count <= LibraryOpLimits.maximumTargets else { return "Too many photos for one command." }
        let id = CollectionID()
        if let refusal = createCollection(kind: .manual, name: name, parent: parent, including: [], setAsTarget: setAsTarget, id: id) {
            return refusal
        }
        expandCollapsedStacks(of: sources)
        let label = VirtualCopyLabels.create(count: sources.count)
        return submit(kind: LibraryOpKind.variantCreate, label: label, targets: sources.count) { [weak self] in
            // The collection's create ran first (one submission order) and the snapshot was re-read.
            guard let self, self.snapshot.collection(id)?.kind == .manual else { return nil }
            return Self.planCopies(sources, joining: id, label: label)
        }
    }

    /// Photo ▸ Rename Virtual Copy…: names are unique among the photo's variants; a master keeps
    /// no name.
    @discardableResult
    public func renameVirtualCopy(_ id: VariantID, to raw: String) -> String? {
        guard let name = VirtualCopyNames.normalized(raw) else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Type a name." : "The name is too long or contains control characters."
        }
        if let reason = variantsBlockedReason { return reason }
        return submit(kind: LibraryOpKind.variantRename, label: "Rename Virtual Copy", targets: 0) { [weak self] in
            guard let store = self?.variantStore, let record = try await store.variantRecords([id]).first else { return nil }
            guard record.isVirtualCopy, !record.removed else {
                self?.report(refusal: "Only a virtual copy can be renamed.")
                return nil
            }
            guard !record.label.utf8.elementsEqual(name.utf8) else { return nil }
            var payload = LibraryOpPayload()
            payload.variant = id
            payload.name = name
            payload.beforeName = record.label
            return PlannedOp(kind: LibraryOpKind.variantRename, payload: payload, label: VirtualCopyLabels.rename(from: record.label, to: name))
        }
    }

    /// Remove from Catalog of masters removes their live copies too, in the same op (U20-7). The
    /// frozen list with the copies added, and how many copies were added (for the one dialog).
    public func removalTargets(_ frozen: [VariantID]) async -> (variants: [VariantID], copies: Int, fileName: String?) {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard let store = variantStore, !variants.isEmpty else { return (variants, 0, nil) }
        let copies = (try? await store.liveCopies(ofMasters: variants)) ?? []
        let name = variants.count == 1 ? (try? await store.variantRecords(variants))?.first?.fileName : nil
        return (variants + copies, copies.count, name)
    }

    /// The variant records of the given photos (badges, rename sheet), empty before schema 11.
    public func variantRecords(_ ids: [VariantID]) async -> [VariantRecord] {
        guard let store = variantStore else { return [] }
        return (try? await store.variantRecords(ids)) ?? []
    }
}
