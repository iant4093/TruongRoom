import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// The intents of Library ops, encoded once as sorted-key JSON when the op is planned. A retry
/// resubmits exactly those bytes. No file name or path appears in them (collection names do:
/// they are catalog data the user typed).
enum LibraryOpIntents {
    struct Chunk: Encodable {
        let count: Int
        let index: Int
    }

    struct Item: Encodable {
        let index: Int
        let variant: VariantID
        /// S20c `variant.create`: the source and the IDs of the new copy (absent for other kinds,
        /// so their intents keep their bytes).
        var copy: VariantCopyRequest?
    }

    struct Op: Encodable {
        let action: String
        let chunk: Chunk
        let items: [Item]
        let label: String
        let op: LibraryOpID
        let payload: LibraryOpPayload
        let source: LibraryOpID?
        let targetCount: Int
    }
}

/// Runs the chunks of Library ops in order, off the main actor (S19b). Pause-only barriers
/// (UI-test launches only): L1 before a chunk's transaction, L3 after its COMMIT and before the
/// acknowledgement is reported (L2 is inside the transaction, in the store).
actor LibraryOpCommitter {
    struct Failure: Error {
        let error: PhotoError
        let acknowledged: [LibraryOpAcknowledgement]
    }

    private let store: any CollectionStore
    private let barriers: (any FaultBarrierHook)?

    init(store: any CollectionStore, barriers: (any FaultBarrierHook)?) {
        self.store = store
        self.barriers = barriers
    }

    func run(_ chunks: [LibraryOpChunk]) async -> Result<[LibraryOpAcknowledgement], Failure> {
        var acknowledged: [LibraryOpAcknowledgement] = []
        for chunk in chunks {
            barriers?.reach(.l1)
            do {
                acknowledged.append(try await store.commitLibraryOpChunk(chunk))
            } catch {
                return .failure(Failure(error: EditCommitter.typed(error, commandID: chunk.commandID), acknowledged: acknowledged))
            }
            // S20c: VC2 / ST2 just before L3 for the copy and stack commands (anchored kills).
            if let specific = FaultBarrier.afterCommit(forOpKind: chunk.header.kind) { barriers?.reach(specific) }
            barriers?.reach(.l3)
        }
        return .success(acknowledged)
    }
}

/// The result of checking what the user typed before a dialog closes: the value to store, or the
/// sentence that says why it is refused.
public enum Validated<Value: Sendable>: Sendable {
    case ok(Value)
    case refused(String)
}

/// The save state of Library organization commands (the Library footer and the UI tests read it;
/// it never says Saved before the last chunk's COMMIT returned).
public enum OrganizationSaveState: Sendable, Hashable {
    case idle
    case saving(pending: Int)
    case saved(sequence: CommandSequence, op: LibraryOpID, changed: Int)
    case failed(code: PhotoErrorCode)

    public var text: String {
        switch self {
        case .idle: ""
        case .saving: "Saving…"
        case .saved: "Saved"
        case .failed: "Not saved"
        }
    }

    /// `saved seq=<n> op=<uuid> changed=<n>`, `saving pending=<n>`, `failed code=<code>` or `idle`.
    public var accessibilityValue: String {
        switch self {
        case .idle: "idle"
        case .saving(let pending): "saving pending=\(pending)"
        case .saved(let sequence, let op, let changed): "saved seq=\(sequence.rawValue) op=\(op) changed=\(changed)"
        case .failed(let code): "failed code=\(code.rawValue)"
        }
    }
}

/// Collections, the quick and target collections, Remove from Catalog and the one Library undo
/// list, on the main actor (S19b; S19 brief sections 2.3 and 4; ADR-048).
///
/// - **Commands.** Each user command is one Library op over frozen targets, split into chunks of
///   ≤500 photos; every chunk is one command and one transaction. Nothing is predicted: the
///   panel shows counts and "+" marks only from acknowledged state.
/// - **Order.** There is one submission order for every catalog command, whatever its kind. An op
///   (its plan, every chunk's commit and the panel refresh) runs as one step of the durable edit
///   controller's serial chain (``DurableEditController/runInSubmissionOrder(_:)``): it starts
///   only after every edit, flag, rating or label command accepted before it was acknowledged,
///   and every command accepted after it is handed to its committer only after the op's last
///   chunk was acknowledged (or failed). So `3`, `B`, `P` pressed back-to-back are three
///   commands whose sequences in the command ledger are in that order, `B` pressed three times
///   is three ops in order, and each op is planned from the catalog as the earlier commands left
///   it. A halted edit queue (the save-failure banner) refuses ops until it is resolved. Without
///   an edit controller (the test host) ops run through a serial chain of their own.
/// - **Saved.** ``state`` says Saved only after the last chunk's COMMIT. A failed chunk ends its
///   op: what earlier chunks committed stays (and is one undo step); the failure is reported with
///   "applied to N of M", never hidden.
/// - **One ⌘Z list.** ``undo()`` and ``redo()`` read the top of the generic Library list after
///   every earlier command was acknowledged: a flag/rating/label batch is handed to the durable
///   edit path (S05a), an op is undone here, item by item (`reverted`, `skipped`, `conflict`).
/// - **Never files.** Removing from a collection, removing from the catalog and file operations
///   are distinct commands (WF-04); nothing here touches an original.
@MainActor
@Observable
public final class CollectionsController {
    /// Ledger events for UI-test evidence (the app writes them only under the UI-test guard).
    public enum Event: Sendable {
        case submitted(kind: String, label: String, targets: Int)
        case queued(commandIDs: [CommandID], opID: LibraryOpID, kind: String, sourceOpID: LibraryOpID?, targets: Int)
        case acknowledged(opID: LibraryOpID, kind: String, sequences: [Int64], counts: [String: Int], outcome: String?, latencySeconds: Double)
        case failed(opID: LibraryOpID?, kind: String, code: PhotoErrorCode, diagnostic: String, acknowledgedChunks: Int)
        case refused(kind: String, reason: String)
        case nothingToChange(kind: String)
    }

    /// What an accepted command will do once planned (nil from a plan: nothing to change).
    struct PlannedOp {
        var kind: String
        var payload: LibraryOpPayload
        var variants: [VariantID] = []
        var label: String
        var source: LibraryOpID?
        /// Collections whose membership or definition this op changes (views refresh).
        var touched: Set<CollectionID> = []
        /// S20c `variant.create`: one request per entry of `variants` (the new copies), same order.
        var copies: [VariantCopyRequest]?
    }

    public nonisolated static let capacity = 16

    // MARK: Observable state

    public private(set) var snapshot = CollectionsSnapshot.empty
    /// The members of the target collection (the grid's "in target collection" mark).
    public private(set) var targetMembers: Set<VariantID> = []
    public private(set) var state = OrganizationSaveState.idle
    /// A nonmodal note: a failure, or an undo that kept changed photos.
    public private(set) var notice: String?
    /// The tops of the generic Library undo/redo lists (refreshed after every op and batch).
    public private(set) var undoTops = LibraryUndoTops.empty
    public private(set) var isWritable = false
    /// The open catalog has collections (schema 8 or later; S19b's v9 renumbered).
    public private(set) var isAvailable = false
    /// A catalog is open (possibly an older schema without collections, or read-only).
    public private(set) var isCatalogOpen = false
    /// The open catalog's snapshot was read at least once (a restored source can be checked).
    public private(set) var isLoaded = false
    /// Bumped whenever the snapshot or the target members change.
    public private(set) var revision = 0

    // MARK: Callbacks (composition root)

    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    /// Membership or the definition of these collections changed (the grid re-queries when its
    /// source is one of them; "in target collection" marks refresh).
    @ObservationIgnored public var onCollectionsChanged: ((Set<CollectionID>) -> Void)?
    /// Photos were removed from the catalog or restored (the grid and the Folders tree re-query).
    @ObservationIgnored public var onCatalogContentChanged: (() -> Void)?
    /// A command found nothing to do or was refused (the UI beeps).
    @ObservationIgnored public var onNothingToChange: (() -> Void)?
    /// S20c: virtual copies or stacks changed (the grid re-queries and re-reads descriptors; a
    /// create selects the new copies).
    @ObservationIgnored public var onVariantsChanged: ((VariantsChange) -> Void)?
    /// The chunk size of ops (≤500; tests inject a small one to exercise chunking).
    @ObservationIgnored public var chunkSize = LibraryOpLimits.maximumChunkSize
    @ObservationIgnored public var now: @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    // MARK: Private state

    @ObservationIgnored private let ruleCodec: any LibraryRuleCodec
    @ObservationIgnored private let barriers: (any FaultBarrierHook)?
    @ObservationIgnored private weak var edits: DurableEditController?
    @ObservationIgnored private(set) var store: (any CollectionStore)?
    /// S20c: reads of copies and stacks (schema 11), set after ``catalogChanged(store:writable:catalogOpen:)``.
    @ObservationIgnored private(set) var variantStore: (any VariantStackStore)?
    @ObservationIgnored private var committer: LibraryOpCommitter?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var pendingOps = 0
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var lastSaved: (sequence: CommandSequence, op: LibraryOpID, changed: Int)?
    @ObservationIgnored private var lastFailure: PhotoErrorCode?
    @ObservationIgnored private var refreshScheduled = false

    public init(ruleCodec: any LibraryRuleCodec, edits: DurableEditController?, barriers: (any FaultBarrierHook)? = nil) {
        self.ruleCodec = ruleCodec
        self.edits = edits
        self.barriers = barriers
    }

    public var pendingCount: Int { pendingOps }

    // MARK: Catalog lifecycle

    /// The open catalog changed (the caller drained pending ops first).
    public func catalogChanged(store: (any CollectionStore)?, writable: Bool, catalogOpen: Bool? = nil) {
        epoch += 1
        self.store = store
        variantStore = nil
        isCatalogOpen = catalogOpen ?? (store != nil)
        isLoaded = false
        committer = store.map { LibraryOpCommitter(store: $0, barriers: barriers) }
        isAvailable = store != nil
        isWritable = writable && store != nil
        pendingOps = 0
        chain = nil
        lastSaved = nil
        lastFailure = nil
        notice = nil
        snapshot = .empty
        targetMembers = []
        undoTops = .empty
        revision += 1
        updateState()
        refresh()
    }

    /// Re-reads the panels' snapshot and the undo list tops (after an import, a saved rating that
    /// a smart collection may count, or a batch on the Library list).
    public func refresh() {
        let epoch = self.epoch
        Task { [weak self] in await self?.reload(epoch: epoch) }
    }

    /// A flag/rating/label batch changed the generic Library list (S05a path).
    public func libraryListsChanged() {
        refresh()
    }

    /// A debounced ``refresh()`` (saved edits and import chunks arrive in bursts; a smart
    /// collection's count is one filtered scan each): at most one re-read per half second.
    public func scheduleRefresh() {
        guard !refreshScheduled, store != nil else { return }
        refreshScheduled = true
        let epoch = self.epoch
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            self.refreshScheduled = false
            await self.reload(epoch: epoch)
        }
    }

    private func reload(epoch: Int) async {
        guard let store, epoch == self.epoch else { return }
        guard let read = try? await store.collectionsSnapshot() else { return }
        let members: Set<VariantID>
        if let target = read.targetID ?? read.quickCollectionID {
            members = Set((try? await store.collectionMembers(target)) ?? [])
        } else {
            members = []
        }
        let tops = (try? await store.libraryUndoTops()) ?? .empty
        guard epoch == self.epoch else { return }
        snapshot = read
        targetMembers = members
        undoTops = tops
        isLoaded = true
        revision += 1
    }

    public func dismissNotice() {
        notice = nil
    }

    /// S20c: the reads of virtual copies and stacks of the open catalog (nil before schema 11).
    public func setVariantStackStore(_ store: (any VariantStackStore)?) {
        variantStore = store
    }

    /// S20c: a refusal found while a command was planned (a stack rule), shown nonmodally.
    func report(refusal: String) {
        notice = refusal
    }

    // MARK: State

    /// Why an organization command cannot be accepted now, or nil.
    public var blockedReason: String? {
        if store == nil { return isCatalogOpen ? "This catalog needs a format upgrade for collections" : "No catalog is open" }
        if !isWritable { return "This catalog is open read-only" }
        if let edits, edits.failure != nil { return "Saving failed: choose Retry or Discard in the banner first" }
        if pendingOps >= Self.capacity { return "Saving… waiting for disk" }
        return nil
    }

    private func updateState() {
        if pendingOps > 0 {
            state = .saving(pending: pendingOps)
        } else if let lastFailure {
            state = .failed(code: lastFailure)
        } else if let lastSaved {
            state = .saved(sequence: lastSaved.sequence, op: lastSaved.op, changed: lastSaved.changed)
        } else {
            state = .idle
        }
    }

    /// Waits for every accepted op (catalog close, quit). False when the timeout passed.
    public func drain(timeout: Duration = .seconds(60)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while pendingOps > 0 {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    // MARK: Validation (dialogs check before they close; the catalog re-checks)

    /// The stored spelling of a typed name, or why it is refused among the children of `parent`.
    public func validatedName(_ raw: String, under parent: CollectionID?, excluding: CollectionID? = nil) -> Validated<String> {
        guard let name = CollectionName.normalized(raw) else {
            return .refused(raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Type a name." : "The name is too long or contains control characters.")
        }
        let key = CollectionName.key(name)
        // The quick collection is a top-level row named "Quick Collection" (created by the first
        // `B`); a live top-level sibling with that name key would make its insert fail for good.
        if parent == nil, key == CollectionName.key(CollectionName.quickCollection) {
            return .refused("“\(CollectionName.quickCollection)” is the name of the quick collection. Choose another name.")
        }
        if snapshot.collections.contains(where: { $0.parentID == parent && $0.id != excluding && CollectionName.key($0.name) == key }) {
            return .refused("“\(name)” already exists there. Choose another name.")
        }
        return .ok(name)
    }

    /// The canonical bytes of a smart collection rule, or why it cannot be stored.
    public func validatedRule(_ rule: LibraryRule) -> Validated<Data> {
        guard !rule.rules.isEmpty else { return .refused("Add at least one rule.") }
        guard let bytes = try? ruleCodec.encode(rule) else { return .refused("The rule is not valid: check the values.") }
        guard bytes.count <= LibraryOpPayload.maximumRuleBytes else { return .refused("The rule is too long to store.") }
        return .ok(bytes)
    }

    // MARK: Commands

    /// A new collection set, collection (optionally with the frozen photos in it) or smart
    /// collection. `setAsTarget` follows as its own (non-undo) command.
    @discardableResult
    public func createCollection(
        kind: CollectionKind, name rawName: String, parent: CollectionID?, rule: LibraryRule? = nil, including frozen: [VariantID] = [],
        setAsTarget: Bool = false, id: CollectionID = CollectionID()
    ) -> String? {
        guard kind != .quick else { return "The quick collection always exists." }
        let name: String
        switch validatedName(rawName, under: parent) {
        case .ok(let value): name = value
        case .refused(let reason): return reason
        }
        var ruleBytes: Data?
        if kind == .smart {
            guard let rule else { return "A smart collection needs a rule." }
            switch validatedRule(rule) {
            case .ok(let bytes): ruleBytes = bytes
            case .refused(let reason): return reason
            }
        }
        let variants = kind == .manual ? MetadataCommandPlanner.distinct(frozen) : []
        let label = LibraryOpLabels.create(kind, name: name, count: variants.count)
        let storedRule = ruleBytes
        let refusal = submit(kind: LibraryOpKind.collectionCreate, label: label, targets: variants.count) {
            var payload = LibraryOpPayload(collection: id)
            payload.kind = kind
            payload.name = name
            payload.parent = parent
            payload.rule = storedRule
            return PlannedOp(kind: LibraryOpKind.collectionCreate, payload: payload, variants: variants, label: label, touched: [id])
        }
        if refusal == nil, setAsTarget, kind == .manual { _ = setTarget(id, name: name) }
        return refusal
    }

    @discardableResult
    public func rename(_ id: CollectionID, to rawName: String) -> String? {
        guard let record = snapshot.collection(id) else { return "That collection no longer exists." }
        let name: String
        switch validatedName(rawName, under: record.parentID, excluding: id) {
        case .ok(let value): name = value
        case .refused(let reason): return reason
        }
        guard !name.utf8.elementsEqual(record.name.utf8) else { return nil }
        let label = LibraryOpLabels.rename(record.kind, from: record.name, to: name)
        return submit(kind: LibraryOpKind.collectionRename, label: label, targets: 0) { [weak self] in
            guard let current = self?.snapshot.collection(id) else { return nil }
            var payload = LibraryOpPayload(collection: id)
            payload.name = name
            payload.beforeName = current.name
            return PlannedOp(kind: LibraryOpKind.collectionRename, payload: payload, label: label, touched: [id])
        }
    }

    /// Moves a collection or set under another set (nil: the top level).
    @discardableResult
    public func move(_ id: CollectionID, under parent: CollectionID?) -> String? {
        guard let record = snapshot.collection(id) else { return "That collection no longer exists." }
        guard record.parentID != parent else { return nil }
        guard snapshot.canMove(id, under: parent) else { return "A set cannot be moved into itself, and only a set holds collections." }
        if case .refused(let reason) = validatedName(record.name, under: parent, excluding: id) { return reason }
        let label = LibraryOpLabels.move(record.kind, name: record.name)
        return submit(kind: LibraryOpKind.collectionMove, label: label, targets: 0) { [weak self] in
            guard let current = self?.snapshot.collection(id), current.parentID != parent else { return nil }
            var payload = LibraryOpPayload(collection: id)
            payload.parent = parent
            payload.beforeParent = current.parentID
            return PlannedOp(kind: LibraryOpKind.collectionMove, payload: payload, label: label, touched: [id])
        }
    }

    /// Deletes a collection, smart collection or set with everything inside it. The photos stay
    /// in the catalog and on disk; ⌘Z brings the collection back with its photos.
    @discardableResult
    public func delete(_ id: CollectionID) -> String? {
        guard let record = snapshot.collection(id) else { return "That collection no longer exists." }
        let label = LibraryOpLabels.delete(record.kind, name: record.name)
        return submit(kind: LibraryOpKind.collectionDelete, label: label, targets: 0) { [weak self] in
            guard let self, self.snapshot.collection(id) != nil else { return nil }
            let subtree = self.snapshot.subtree(of: id)
            guard subtree.count <= LibraryOpPayload.maximumDeletedCollections else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the set holds more than \(LibraryOpPayload.maximumDeletedCollections) collections")
            }
            var payload = LibraryOpPayload(collection: id)
            payload.deleted = subtree
            if let target = self.snapshot.targetID, subtree.contains(target) {
                payload.clearedTarget = true
                payload.beforeTarget = target
            }
            return PlannedOp(kind: LibraryOpKind.collectionDelete, payload: payload, label: label, touched: Set(subtree))
        }
    }

    @discardableResult
    public func setRule(_ id: CollectionID, rule: LibraryRule) -> String? {
        guard let record = snapshot.collection(id), record.kind == .smart else { return "That smart collection no longer exists." }
        let bytes: Data
        switch validatedRule(rule) {
        case .ok(let value): bytes = value
        case .refused(let reason): return reason
        }
        let label = LibraryOpLabels.setRule(name: record.name)
        let codec = ruleCodec
        return submit(kind: LibraryOpKind.collectionSetRule, label: label, targets: 0) { [weak self] in
            guard let current = self?.snapshot.collection(id), let before = current.rule, before != rule else { return nil }
            var payload = LibraryOpPayload(collection: id)
            payload.rule = bytes
            payload.beforeRule = try codec.encode(before)
            return PlannedOp(kind: LibraryOpKind.collectionSetRule, payload: payload, label: label, touched: [id])
        }
    }

    /// Makes a collection the target of `B` (nil: the quick collection). A durable setting, not
    /// an undo step.
    @discardableResult
    public func setTarget(_ id: CollectionID?, name: String? = nil) -> String? {
        if let id, name == nil {
            guard let record = snapshot.collection(id), record.kind == .manual else { return "Only a collection can be the target collection." }
        }
        let label = LibraryOpLabels.setTarget(name: name ?? id.flatMap { snapshot.collection($0)?.name } ?? CollectionName.quickCollection)
        return submit(kind: LibraryOpKind.collectionSetTarget, label: label, targets: 0) { [weak self] in
            guard let self, self.snapshot.targetID != id else { return nil }
            var payload = LibraryOpPayload(collection: id)
            payload.target = id
            payload.beforeTarget = self.snapshot.targetID
            return PlannedOp(kind: LibraryOpKind.collectionSetTarget, payload: payload, label: label, touched: Set([id, self.snapshot.targetID].compactMap { $0 }))
        }
    }

    /// Adds the frozen photos to a collection (nil: the quick collection).
    /// `onSaved` runs once the op's last chunk was acknowledged (ADR-115 area review finding 21:
    /// "Added N photos" is said only then, never when the command is merely queued).
    @discardableResult
    public func add(_ frozen: [VariantID], to id: CollectionID?, onSaved: (@MainActor () -> Void)? = nil) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard !variants.isEmpty else { return "Select photos first." }
        if let id {
            guard let record = snapshot.collection(id), record.kind == .manual else { return "Photos can be added only to a collection or the quick collection." }
        }
        let name = id.flatMap { snapshot.collection($0)?.name } ?? CollectionName.quickCollection
        let label = LibraryOpLabels.add(count: variants.count, to: name, quick: id == nil)
        return submit(kind: LibraryOpKind.collectionAdd, label: label, targets: variants.count, onSaved: onSaved) { [weak self] in
            guard let self else { return nil }
            return self.planAdd(variants, to: id, label: label)
        }
    }

    private func planAdd(_ variants: [VariantID], to id: CollectionID?, label: String) -> PlannedOp {
        // The quick collection's row is created by the first add to it.
        let collection = id ?? snapshot.quickCollectionID ?? CollectionID()
        var payload = LibraryOpPayload(collection: collection)
        if id == nil, snapshot.quickCollectionID == nil { payload.kind = .quick }
        return PlannedOp(kind: LibraryOpKind.collectionAdd, payload: payload, variants: variants, label: label, touched: [collection])
    }

    /// Removes the frozen photos from a collection (nil: the quick collection). Never from the
    /// catalog, never from disk.
    @discardableResult
    public func remove(_ frozen: [VariantID], from id: CollectionID?, onSaved: (@MainActor () -> Void)? = nil) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard !variants.isEmpty else { return "Select photos first." }
        let name = id.flatMap { snapshot.collection($0)?.name } ?? CollectionName.quickCollection
        let label = LibraryOpLabels.remove(count: variants.count, from: name, quick: id == nil)
        return submit(kind: LibraryOpKind.collectionRemove, label: label, targets: variants.count, onSaved: onSaved) { [weak self] in
            guard let self, let collection = id ?? self.snapshot.quickCollectionID else { return nil }
            return PlannedOp(kind: LibraryOpKind.collectionRemove, payload: LibraryOpPayload(collection: collection), variants: variants,
                             label: label, touched: [collection])
        }
    }

    /// `B`: adds the frozen photos to the target collection, or removes them when every one of
    /// them is already in it (Lightroom's toggle, as recalled; the keymap pass verifies it).
    @discardableResult
    public func toggleTarget(_ frozen: [VariantID]) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard !variants.isEmpty else { return "Select photos first." }
        return submit(kind: "collection.toggle", label: "Target Collection (\(MetadataLabels.photos(variants.count)))", targets: variants.count) { [weak self] in
            guard let self, let store = self.store else { return nil }
            let target = self.snapshot.targetID
            let name = self.snapshot.targetName
            var members = Set<VariantID>()
            if let collection = target ?? self.snapshot.quickCollectionID {
                members = try await store.members(among: variants, of: collection)
            }
            if members.count == variants.count, let collection = target ?? self.snapshot.quickCollectionID {
                return PlannedOp(
                    kind: LibraryOpKind.collectionRemove, payload: LibraryOpPayload(collection: collection), variants: variants,
                    label: LibraryOpLabels.remove(count: variants.count, from: name, quick: target == nil), touched: [collection]
                )
            }
            return self.planAdd(variants, to: target, label: LibraryOpLabels.add(count: variants.count, to: name, quick: target == nil))
        }
    }

    /// ⌘⇧B: removes every photo from the quick collection (one undo step).
    @discardableResult
    public func clearQuickCollection() -> String? {
        submit(kind: LibraryOpKind.collectionClear, label: "Clear Quick Collection", targets: snapshot.quickCount) { [weak self] in
            guard let self, let store = self.store, let quick = self.snapshot.quickCollectionID else { return nil }
            let members = try await store.collectionMembers(quick)
            guard !members.isEmpty else { return nil }
            return PlannedOp(kind: LibraryOpKind.collectionClear, payload: LibraryOpPayload(collection: quick), variants: members,
                             label: LibraryOpLabels.clearQuick(count: members.count), touched: [quick])
        }
    }

    /// ⌥⌘B: saves the quick collection's photos as a new collection, optionally clearing the
    /// quick collection afterwards (its own undo step).
    @discardableResult
    public func saveQuickCollection(name rawName: String, clearAfter: Bool) -> String? {
        guard snapshot.quickCount > 0 else { return "The quick collection is empty." }
        let name: String
        switch validatedName(rawName, under: nil) {
        case .ok(let value): name = value
        case .refused(let reason): return reason
        }
        let id = CollectionID()
        let refusal = submit(kind: LibraryOpKind.collectionCreate, label: LibraryOpLabels.create(.manual, name: name, count: snapshot.quickCount),
                             targets: snapshot.quickCount) { [weak self] in
            guard let self, let store = self.store, let quick = self.snapshot.quickCollectionID else { return nil }
            let members = try await store.collectionMembers(quick)
            guard !members.isEmpty else { return nil }
            var payload = LibraryOpPayload(collection: id)
            payload.kind = .manual
            payload.name = name
            return PlannedOp(kind: LibraryOpKind.collectionCreate, payload: payload, variants: members,
                             label: LibraryOpLabels.create(.manual, name: name, count: members.count), touched: [id])
        }
        if refusal == nil, clearAfter { _ = clearQuickCollection() }
        return refusal
    }

    /// Remove from Catalog: the photos leave every source and collection; the files stay on disk
    /// untouched (no Delete from Disk in Beta 1, ADR-048). ⌘Z restores them exactly.
    /// `onSaved` runs once the op's last chunk was acknowledged (ADR-115 area review finding 21).
    @discardableResult
    public func removeFromCatalog(_ frozen: [VariantID], onSaved: (@MainActor () -> Void)? = nil) -> String? {
        removeFromCatalog(frozen, label: nil, onSaved: onSaved)
    }

    /// S23c: *Remove Imported Photos…* names the Lightroom import in the undo step's label; the op
    /// is the same Remove from Catalog (one Library undo step, ADR-050.4).
    @discardableResult
    public func removeFromCatalog(_ frozen: [VariantID], label override: String?, onSaved: (@MainActor () -> Void)? = nil) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard !variants.isEmpty else { return "Select photos first." }
        let label = override.map(LibraryOpLabels.bounded) ?? LibraryOpLabels.removeFromCatalog(count: variants.count)
        return submit(kind: LibraryOpKind.catalogRemove, label: label, targets: variants.count, onSaved: onSaved) {
            PlannedOp(kind: LibraryOpKind.catalogRemove, payload: LibraryOpPayload(), variants: variants, label: label)
        }
    }

    // MARK: The one Library undo list

    /// Library ⌘Z: undoes whatever is on top of the generic Library list.
    public func undo() { moveLibrary(.undo) }
    /// Library ⇧⌘Z.
    public func redo() { moveLibrary(.redo) }

    /// ADR-129 (S20a): while a streamed batch (Auto Tone on each photo) is still adding items,
    /// nothing is pending between its chunks, yet the list's newest entry is still being written.
    /// Library ⌘Z/⇧⌘Z wait meanwhile, whatever is on top, and say for what.
    private var streamedBatchReason: String? {
        guard let edits, edits.streamedBatch != nil else { return nil }
        return "\(edits.streamedBatchName) is still running"
    }

    private func moveLibrary(_ direction: HeadMove.Direction) {
        let kind = direction == .undo ? LibraryOpKind.undo : LibraryOpKind.redo
        if let reason = blockedReason ?? streamedBatchReason {
            onEvent?(.refused(kind: kind, reason: reason))
            onNothingToChange?()
            return
        }
        pendingOps += 1
        updateState()
        let epoch = self.epoch
        enqueueStep { [weak self] in await self?.computeMove(direction, kind: kind, epoch: epoch) }
    }

    private func computeMove(_ direction: HeadMove.Direction, kind: String, epoch: Int) async {
        guard epoch == self.epoch, let store else { return }
        // The lists are read from the catalog. This step runs in submission order, so every
        // earlier flag/rating/label command is acknowledged (its batch pushed the list) unless
        // the edit queue is halted by a failure.
        if let edits, edits.failure != nil {
            finish(kind: kind, refused: "saveFailureOutstanding")
            return
        }
        // A streamed batch that began after this ⌘Z was accepted refuses it now (ADR-129).
        if let reason = streamedBatchReason {
            finish(kind: kind, refused: reason)
            return
        }
        do {
            let tops = try await store.libraryUndoTops()
            guard epoch == self.epoch else { return }
            undoTops = tops
            switch direction == .undo ? tops.undo : tops.redo {
            case nil:
                finish(kind: kind, nothing: true)
            case .batch?:
                // A flag/rating/label batch: the durable edit path undoes it (its own Saved state),
                // planned in this step's place, so a command issued after ⌘Z commits after it.
                pendingOps -= 1
                updateState()
                await edits?.moveLibraryBatchInSubmissionOrder(undo: direction == .undo)
            case .op(let source)?:
                let hasPhotos = source.kind != LibraryOpKind.collectionCreate && LibraryOpKind.itemKinds.contains(source.kind)
                var variants: [VariantID] = []
                if hasPhotos {
                    // The source's recorded photos in item order (a partial op: what it recorded).
                    while true {
                        let page = try await store.libraryOpItems(source.opID, from: variants.count, limit: 4096)
                        guard epoch == self.epoch else { return }
                        variants += page.map(\.variantID)
                        if page.count < 4096 { break }
                    }
                }
                let label = LibraryOpLabels.bounded((direction == .undo ? "Undo " : "Redo ") + source.label)
                var touched = Set<CollectionID>()
                if let collection = source.payload.collection { touched.insert(collection) }
                touched.formUnion(source.payload.deleted ?? [])
                await run(
                    PlannedOp(kind: kind, payload: LibraryOpPayload(), variants: variants, label: label, source: source.opID, touched: touched),
                    sourceKind: source.kind, startedAt: now(), epoch: epoch
                )
            }
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "Library undo planning failed")
            finish(kind: kind, failure: typed, opID: nil, acknowledged: 0)
        }
    }

    /// Edit ▸ Undo in Library: the top of the generic list, or the pending command.
    public func undoStep() -> HistoryMenuStep { menuStep(.undo) }
    public func redoStep() -> HistoryMenuStep { menuStep(.redo) }

    private func menuStep(_ direction: HeadMove.Direction) -> HistoryMenuStep {
        let verb = direction == .undo ? "Undo" : "Redo"
        // A flag/rating/label command still saving is what the list will show next.
        // So is a streamed batch still adding items (its step says "… is still running", ADR-129).
        if let edits, edits.pendingCount > 0 || edits.streamedBatch != nil {
            return direction == .undo ? edits.libraryUndoStep() : edits.libraryRedoStep()
        }
        guard blockedReason == nil else { return HistoryMenuStep(enabled: false, title: verb) }
        if pendingOps > 0 { return HistoryMenuStep(enabled: direction == .undo, title: verb) }
        switch direction == .undo ? undoTops.undo : undoTops.redo {
        case nil:
            return HistoryMenuStep(enabled: false, title: verb)
        case .batch(let batch)?:
            return HistoryMenuStep(enabled: true, title: "\(verb) \(batch.menuLabel)")
        case .op(let op)?:
            return HistoryMenuStep(enabled: true, title: "\(verb) \(op.menuLabel)")
        }
    }

    // MARK: Submission and execution

    /// Accepts a command (nil) or refuses it with the reason. The plan runs in the serial chain,
    /// after every earlier op was acknowledged; a nil plan means there is nothing to change.
    /// `onSaved` runs only when every chunk of the op was acknowledged (COMMIT returned), never for
    /// a refused, failed or partly applied op, or when there was nothing to change.
    func submit(
        kind: String, label: String, targets: Int, onSaved: (@MainActor () -> Void)? = nil,
        plan: @escaping @MainActor () async throws -> PlannedOp?
    ) -> String? {
        if let reason = blockedReason {
            onEvent?(.refused(kind: kind, reason: reason))
            return reason
        }
        guard targets <= LibraryOpLimits.maximumTargets else { return "Too many photos for one command." }
        pendingOps += 1
        updateState()
        onEvent?(.submitted(kind: kind, label: label, targets: targets))
        let epoch = self.epoch
        let started = now()
        enqueueStep { [weak self] in
            guard let self, epoch == self.epoch else { return }
            // The earlier edit commands this op waited for failed to save: nothing is planned
            // on top of a halted queue.
            if let edits = self.edits, edits.failure != nil {
                self.finish(kind: kind, refused: "saveFailureOutstanding")
                return
            }
            do {
                guard let planned = try await plan() else {
                    self.finish(kind: kind, nothing: true)
                    return
                }
                if await self.run(planned, sourceKind: nil, startedAt: started, epoch: epoch) { onSaved?() }
            } catch {
                let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "Library command planning failed")
                self.finish(kind: kind, failure: typed, opID: nil, acknowledged: 0)
            }
        }
        return nil
    }

    /// S20c: one step of the submission order that plans any number of ops (each committed and
    /// acknowledged on its own, in order). An empty plan is silent: it is a by-product of another
    /// command (the expansion of collapsed stacks before new copies), never a refusal or a beep.
    func submitEach(kind: String, plans: @escaping @MainActor () async throws -> [PlannedOp]) {
        guard blockedReason == nil else { return }
        pendingOps += 1
        updateState()
        let epoch = self.epoch
        let started = now()
        enqueueStep { [weak self] in
            guard let self, epoch == self.epoch else { return }
            if let edits = self.edits, edits.failure != nil {
                self.finish(kind: kind, refused: "saveFailureOutstanding")
                return
            }
            do {
                let planned = try await plans()
                guard epoch == self.epoch else { return }
                guard !planned.isEmpty else {
                    self.pendingOps = max(0, self.pendingOps - 1)
                    self.updateState()
                    return
                }
                // Each run settles one pending op.
                self.pendingOps += planned.count - 1
                for op in planned {
                    self.onEvent?(.submitted(kind: op.kind, label: op.label, targets: op.variants.count))
                    await self.run(op, sourceKind: nil, startedAt: started, epoch: epoch)
                    guard epoch == self.epoch else { return }
                }
            } catch {
                let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "Library command planning failed")
                self.finish(kind: kind, failure: typed, opID: nil, acknowledged: 0)
            }
        }
    }

    /// One submission order (see the class comment): with an edit controller the step joins
    /// its serial chain; without one (the test host) ops keep a chain of their own.
    private func enqueueStep(_ step: @escaping @MainActor () async -> Void) {
        if let edits {
            edits.runInSubmissionOrder(step)
            return
        }
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            await step()
        }
    }

    /// The chunks of one op: ≤`chunkSize` photos each, the same header in every chunk.
    static func chunks(_ planned: PlannedOp, opID: LibraryOpID, chunkSize: Int) throws(PhotoError) -> [LibraryOpChunk] {
        let size = min(max(1, chunkSize), LibraryOpLimits.maximumChunkSize)
        let slices = MetadataCommandPlanner.chunks(Array(planned.variants.enumerated()), size: size)
        let count = max(1, slices.count)
        var payload = planned.payload
        payload.chunks = count
        let label = LibraryOpLabels.bounded(planned.label)
        let header = LibraryOpHeader(
            opID: opID, kind: planned.kind, payload: payload, targetCount: planned.variants.count, sourceOpID: planned.source, label: label
        )
        var chunks: [LibraryOpChunk] = []
        if let copies = planned.copies, copies.count != planned.variants.count {
            throw PhotoError(.invalidInput, safeDiagnostic: "one copy request per new copy")
        }
        for index in 0..<count {
            let slice = index < slices.count ? Array(slices[index]) : []
            let copy: (Int) -> VariantCopyRequest? = { planned.copies?[$0] }
            let intent = try CanonicalJSON.encode(LibraryOpIntents.Op(
                action: LibraryOpKind.commandKind(planned.kind), chunk: .init(count: count, index: index),
                items: slice.map { LibraryOpIntents.Item(index: $0.offset, variant: $0.element, copy: copy($0.offset)) }, label: label, op: opID,
                payload: payload, source: planned.source, targetCount: planned.variants.count
            ))
            chunks.append(LibraryOpChunk(
                commandID: CommandID(), intent: intent, header: header, chunkIndex: index,
                targets: slice.map { LibraryOpTarget(itemIndex: $0.offset, variantID: $0.element, copy: copy($0.offset)) }
            ))
        }
        return chunks
    }

    /// True when every chunk of the op was acknowledged.
    @discardableResult
    private func run(_ planned: PlannedOp, sourceKind: String?, startedAt: Double, epoch: Int) async -> Bool {
        guard let committer, epoch == self.epoch else { return false }
        let opID = LibraryOpID()
        let chunks: [LibraryOpChunk]
        do {
            chunks = try Self.chunks(planned, opID: opID, chunkSize: chunkSize)
        } catch {
            let typed = ((error as Any) as? PhotoError) ?? PhotoError(.invalidInput, safeDiagnostic: "Library command could not be encoded")
            finish(kind: planned.kind, failure: typed, opID: opID, acknowledged: 0)
            return false
        }
        onEvent?(.queued(commandIDs: chunks.map(\.commandID), opID: opID, kind: planned.kind, sourceOpID: planned.source, targets: planned.variants.count))
        let result = await committer.run(chunks)
        guard epoch == self.epoch else { return false }
        let acknowledged: [LibraryOpAcknowledgement]
        var failure: PhotoError?
        switch result {
        case .success(let all): acknowledged = all
        case .failure(let failed):
            acknowledged = failed.acknowledged
            failure = failed.error
        }
        var counts: [String: Int] = [:]
        for item in acknowledged.flatMap(\.result.items) { counts[item.status.rawValue, default: 0] += 1 }
        let outcome = acknowledged.first?.result.outcome
        let changedStatuses: Set<BatchItemStatus> = [.applied, .reverted, .reapplied]
        let changed = acknowledged.flatMap(\.result.items).filter { changedStatuses.contains($0.status) }.count
            + (outcome.map { changedStatuses.contains($0) ? 1 : 0 } ?? 0)
        if let last = acknowledged.last {
            lastSaved = (last.sequence, opID, changed)
            onEvent?(.acknowledged(
                opID: opID, kind: planned.kind, sequences: acknowledged.map(\.sequence.rawValue), counts: counts, outcome: outcome?.rawValue,
                latencySeconds: now() - startedAt
            ))
        }
        await reload(epoch: epoch)
        guard epoch == self.epoch else { return false }
        if !acknowledged.isEmpty {
            let effective = sourceKind ?? planned.kind
            if effective == LibraryOpKind.catalogRemove {
                onCatalogContentChanged?()
            } else if LibraryOpKind.variantStackKinds.contains(effective) {
                // S20c: copies appear or leave (and may join a collection); stacks change the order.
                let created = planned.source == nil ? acknowledged.flatMap { $0.result.created ?? [] }.map(\.variant) : []
                onVariantsChanged?(VariantsChange(kind: effective, undoOrRedo: planned.source != nil, created: created, collections: planned.touched))
                if !planned.touched.isEmpty { onCollectionsChanged?(planned.touched) }
            } else {
                onCollectionsChanged?(planned.touched)
            }
        }
        if let failure {
            let done = acknowledged.flatMap(\.result.items).count
            finish(kind: planned.kind, failure: failure, opID: opID, acknowledged: acknowledged.count,
                   partial: planned.variants.isEmpty ? nil : (done, planned.variants.count), label: planned.label)
            return false
        }
        lastFailure = nil
        if planned.source != nil {
            // S20c: a stack or copy-name op names what changed since, not "the collection".
            let subject = LibraryOpKind.stackReplaceKinds.contains(sourceKind ?? "") ? "stack"
                : sourceKind == LibraryOpKind.variantRename ? "virtual copy's name" : "collection"
            notice = Self.moveNotice(
                undo: planned.kind == LibraryOpKind.undo, counts: counts, outcome: outcome, photos: !planned.variants.isEmpty, subject: subject
            )
            if notice != nil, changed == 0 { onNothingToChange?() }
        } else {
            notice = nil
        }
        pendingOps = max(0, pendingOps - 1)
        updateState()
        return true
    }

    /// The note after a Library undo/redo that changed less than it could (S05a's wording).
    static func moveNotice(undo: Bool, counts: [String: Int], outcome: BatchItemStatus?, photos: Bool, subject: String = "collection") -> String? {
        let verb = undo ? "Undo" : "Redo"
        if !photos {
            switch outcome {
            case .conflict: return "\(verb): the \(subject) changed since; nothing was changed"
            case .skipped: return "\(verb): nothing to change; it already shows it"
            default: return nil
            }
        }
        let conflicts = counts[BatchItemStatus.conflict.rawValue] ?? 0
        let moved = (counts[BatchItemStatus.reverted.rawValue] ?? 0) + (counts[BatchItemStatus.reapplied.rawValue] ?? 0)
        if conflicts > 0 { return conflicts == 1 ? "\(verb): 1 photo changed since; kept" : "\(verb): \(conflicts) photos changed since; kept" }
        return moved == 0 ? "\(verb): nothing to change; the photos already show it" : nil
    }

    private func finish(kind: String, nothing: Bool = false, refused: String? = nil) {
        pendingOps = max(0, pendingOps - 1)
        if nothing { onEvent?(.nothingToChange(kind: kind)) }
        if let refused { onEvent?(.refused(kind: kind, reason: refused)) }
        onNothingToChange?()
        updateState()
    }

    private func finish(
        kind: String, failure: PhotoError, opID: LibraryOpID?, acknowledged: Int, partial: (done: Int, total: Int)? = nil, label: String? = nil
    ) {
        pendingOps = max(0, pendingOps - 1)
        lastFailure = failure.code
        onEvent?(.failed(opID: opID, kind: kind, code: failure.code, diagnostic: failure.safeDiagnostic, acknowledgedChunks: acknowledged))
        let what = label ?? "The change"
        let reason = Self.failureText(failure)
        if let partial, partial.done > 0 {
            notice = "\(what) stopped after \(partial.done) of \(partial.total) photos: \(reason) What was done is saved and can be undone."
        } else {
            notice = "\(what) was not saved: \(reason)"
        }
        updateState()
    }

    static func failureText(_ error: PhotoError) -> String {
        switch error.code {
        case .diskFull: "the disk is full."
        case .permissionDenied: "the catalog is read-only."
        case .invalidInput: error.detail == .targetExists ? "that name is already used there." : "the catalog changed meanwhile; try again."
        default: "the catalog could not be written (\(error.code.rawValue))."
        }
    }
}
