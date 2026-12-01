import Foundation

// Collections, collection sets, smart collections, the quick collection and the target
// collection (S19b; S19 brief sections 2.2–2.3 and 4; documents 02/15 WF-04; ADR-048). These are
// *organization*: catalog-level commands recorded in `library_ops`, never revisions. Membership is
// per variant (ADR-041 item 5; C19-2).

public enum CollectionEntityKind: EntityKind { public static let kindName = "collection" }
public enum LibraryOpEntityKind: EntityKind { public static let kindName = "library operation" }

/// A collection, collection set, smart collection or the quick collection (`collections`).
public typealias CollectionID = EntityID<CollectionEntityKind>
/// One non-revision Library command (`library_ops`): a collection, membership or Remove from
/// Catalog command, or the Library undo/redo of one.
public typealias LibraryOpID = EntityID<LibraryOpEntityKind>

/// `collections.kind`: Lightroom's four kinds (a fixed set).
public enum CollectionKind: String, Sendable, Hashable, CaseIterable, Codable {
    /// A collection set: holds collections and sets, never photos of its own. As a source it
    /// shows the union of the photos of everything inside it.
    case set
    /// An ordinary collection: photos are added and removed by hand.
    case manual
    /// A smart collection: its photos are whatever its stored rule matches now.
    case smart
    /// The one quick collection of the catalog (`B`).
    case quick

    /// True for kinds that hold membership rows (`collection_members`).
    public var holdsMembers: Bool { self == .manual || self == .quick }

    public var displayName: String {
        switch self {
        case .set: "Collection Set"
        case .manual: "Collection"
        case .smart: "Smart Collection"
        case .quick: "Quick Collection"
        }
    }
}

/// Collection names (S19 brief section 2.3): the display spelling is NFC, 1…256 Unicode scalars
/// without control characters; siblings are unique by ``key(_:)``, the same NFC + case folding
/// rule as Copy destinations (``ImportPaths/destinationKey(_:)``), so "Best" and "best" are one
/// name.
public enum CollectionName {
    public static let maximumScalars = 256
    public static let quickCollection = "Quick Collection"

    /// The stored spelling of what the user typed (surrounding whitespace removed, NFC), or nil
    /// when it is empty, too long or holds a control character.
    public static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        var count = 0
        for scalar in trimmed.unicodeScalars {
            count += 1
            if count > maximumScalars || scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        }
        return count >= 1 ? trimmed : nil
    }

    /// The sibling-uniqueness key (`collections.name_key`).
    public static func key(_ name: String) -> String {
        ImportPaths.destinationKey(name)
    }
}

/// Whether a smart collection's stored rule can be evaluated by this build.
public enum SmartRuleState: String, Sendable, Hashable, Codable {
    /// Not a smart collection.
    case none
    case readable
    /// Written by a newer TruongRoom (an unknown version, field or operator): shown with no
    /// photos and "needs a newer TruongRoom", never partly evaluated (brief section 2.6).
    case needsNewerBuild
    /// The stored bytes are not a rule (damaged): shown with no photos, and reported.
    case damaged
}

/// One live collection as the Collections panel shows it.
public struct CollectionRecord: Sendable, Hashable, Identifiable {
    public let id: CollectionID
    public let kind: CollectionKind
    public let parentID: CollectionID?
    public let name: String
    /// Photos it shows now (members that are not removed from the catalog; a smart collection:
    /// what its rule matches; a set: the distinct photos of every collection and smart collection
    /// inside it). nil for a smart collection that cannot be evaluated, and for sets and smart
    /// collections beyond the number counted per snapshot.
    public let photoCount: Int?
    public let rule: LibraryRule?
    public let ruleState: SmartRuleState
    public let createdSequence: Int64

    public init(
        id: CollectionID, kind: CollectionKind, parentID: CollectionID?, name: String, photoCount: Int?, rule: LibraryRule? = nil,
        ruleState: SmartRuleState = .none, createdSequence: Int64
    ) {
        self.id = id
        self.kind = kind
        self.parentID = parentID
        self.name = name
        self.photoCount = photoCount
        self.rule = rule
        self.ruleState = ruleState
        self.createdSequence = createdSequence
    }
}

/// Everything the Catalog and Collections panels show, read in one snapshot.
public struct CollectionsSnapshot: Sendable, Hashable {
    /// Live collections of every kind except `quick`, in no particular order.
    public let collections: [CollectionRecord]
    /// The quick collection's row, once the first photo was added to it.
    public let quickCollectionID: CollectionID?
    public let quickCount: Int
    /// The target collection of `B`; nil = the quick collection (`library_settings`).
    public let targetID: CollectionID?
    public let allPhotographsCount: Int
    public let previousImportCount: Int

    public init(
        collections: [CollectionRecord], quickCollectionID: CollectionID?, quickCount: Int, targetID: CollectionID?, allPhotographsCount: Int,
        previousImportCount: Int
    ) {
        self.collections = collections
        self.quickCollectionID = quickCollectionID
        self.quickCount = quickCount
        self.targetID = targetID
        self.allPhotographsCount = allPhotographsCount
        self.previousImportCount = previousImportCount
    }

    public static let empty = CollectionsSnapshot(
        collections: [], quickCollectionID: nil, quickCount: 0, targetID: nil, allPhotographsCount: 0, previousImportCount: 0
    )

    public func collection(_ id: CollectionID) -> CollectionRecord? {
        collections.first { $0.id == id }
    }

    /// The children of a set (nil: the top level), sorted by name: the folded key, then the exact
    /// spelling, then the ID bytes, so the order is total and stable (document 17).
    public func children(of parent: CollectionID?) -> [CollectionRecord] {
        collections.filter { $0.parentID == parent }.sorted(by: Self.nameOrder)
    }

    public static func nameOrder(_ a: CollectionRecord, _ b: CollectionRecord) -> Bool {
        let keyA = CollectionName.key(a.name)
        let keyB = CollectionName.key(b.name)
        if keyA != keyB { return keyA < keyB }
        if a.name != b.name { return a.name < b.name }
        return a.id.networkOrderBytes.lexicographicallyPrecedes(b.id.networkOrderBytes)
    }

    /// `id` and every set above it, nearest first (bounded by the collection count).
    public func ancestors(of id: CollectionID) -> [CollectionID] {
        var result: [CollectionID] = []
        var current = collection(id)?.parentID
        while let parent = current, !result.contains(parent), result.count <= collections.count {
            result.append(parent)
            current = collection(parent)?.parentID
        }
        return result
    }

    /// `id` and everything inside it, parents before children.
    public func subtree(of id: CollectionID) -> [CollectionID] {
        var result = [id]
        var index = 0
        while index < result.count, result.count <= collections.count {
            let parent = result[index]
            index += 1
            for child in collections where child.parentID == parent && !result.contains(child.id) { result.append(child.id) }
        }
        return result
    }

    /// ADR-115 area review finding 10b: the state of the smart collections inside a set (at any
    /// depth) whose rule this build cannot evaluate, or nil when every one is readable. Such a
    /// collection adds nothing to the set's union and count, so the set is only partly shown;
    /// `needsNewerBuild` wins over `damaged` (it is the one the user can fix by updating).
    public func unreadableSmart(inside id: CollectionID) -> SmartRuleState? {
        let states = subtree(of: id).dropFirst().compactMap { collection($0) }
            .filter { $0.kind == .smart && $0.ruleState != .readable }.map(\.ruleState)
        if states.contains(.needsNewerBuild) { return .needsNewerBuild }
        return states.isEmpty ? nil : .damaged
    }

    /// True when `id` may move under `parent` (nil: the top level): the parent is a live set that
    /// is neither `id` nor inside it (sets stay acyclic; the catalog re-checks).
    public func canMove(_ id: CollectionID, under parent: CollectionID?) -> Bool {
        guard let record = collection(id), record.kind != .quick else { return false }
        guard let parent else { return true }
        guard let target = collection(parent), target.kind == .set else { return false }
        return !subtree(of: id).contains(parent)
    }

    /// The display name of the target collection.
    public var targetName: String {
        targetID.flatMap { collection($0)?.name } ?? CollectionName.quickCollection
    }
}

/// `library_ops.kind` (free text validated by the application and the verifier, V87; no
/// enumerated CHECK, so later slices add keyword and template kinds without a table rebuild).
public enum LibraryOpKind {
    public static let collectionCreate = "collection.create"
    public static let collectionRename = "collection.rename"
    public static let collectionMove = "collection.move"
    public static let collectionDelete = "collection.delete"
    public static let collectionSetRule = "collection.setRule"
    public static let collectionSetTarget = "collection.setTarget"
    public static let collectionAdd = "collection.add"
    public static let collectionRemove = "collection.remove"
    public static let collectionClear = "collection.clear"
    public static let catalogRemove = "catalog.remove"
    public static let undo = "undo"
    public static let redo = "redo"
    /// S20c (ADR-051): create virtual copies (items are the new copies; command kind
    /// `variant.createCopy`) and rename one.
    public static let variantCreate = "variant.create"
    public static let variantRename = "variant.rename"
    /// S20c stacks: each replaces the stacks it touches (`beforeStacks` → `stacks` in its payload).
    public static let stackGroup = "stack.group"
    public static let stackUnstack = "stack.unstack"
    public static let stackRemove = "stack.remove"
    public static let stackMoveToTop = "stack.moveToTop"
    public static let stackMove = "stack.move"
    /// Collapse/Expand: durable view state, not an undo step (recalled Lightroom).
    public static let stackSetCollapsed = "stack.setCollapsed"
    /// S19d Synchronize Folder (S19 brief 5.1 step 4): marks catalogued files `missing`, `changed`
    /// or `available` again. Its items are the assets' master variants; the marks themselves are
    /// in each chunk's intent. It changes `availability` only (V91) and is not an undo step (the
    /// disk is what it is; the next synchronization marks again).
    public static let folderSyncMark = "folder.syncMark"
    /// S23c (ADR-050.3, C23-13; proposed ADR-074): the tombstones a relink writes when an offline
    /// Lightroom original turns out byte-identical to a catalogued photo and its variants are
    /// re-created there. Written by the relink transaction itself, never through
    /// ``LibraryOpTransactions``; not on the undo list (relinking, like Locate Missing Folder, is not
    /// an undo step) and therefore not in ``all``.
    public static let lightroomRelinkMerge = "lightroom.relinkMerge"

    /// S20c kinds that replace stacks (the generic stack plan and its undo/redo).
    public static let stackReplaceKinds: Set<String> = [stackGroup, stackUnstack, stackRemove, stackMoveToTop, stackMove]
    /// Every S20c kind.
    public static let variantStackKinds: Set<String> = stackReplaceKinds.union([variantCreate, variantRename, stackSetCollapsed])

    /// Kinds that join the Library undo list when applied (ADR-048 item 1; S20c: copies and
    /// stacking, ADR-051 / U20-1). Setting the target collection and collapsing a stack are durable
    /// settings, not undo steps.
    public static let undoable: Set<String> = Set([
        collectionCreate, collectionRename, collectionMove, collectionDelete, collectionSetRule, collectionAdd, collectionRemove,
        collectionClear, catalogRemove,
    ]).union(stackReplaceKinds).union([variantCreate, variantRename])

    /// Kinds whose items are photos (`library_op_items`), processed in chunks of ≤500.
    public static let itemKinds: Set<String> = [collectionCreate, collectionAdd, collectionRemove, collectionClear, catalogRemove, variantCreate, folderSyncMark]

    public static let all: Set<String> = undoable.union([collectionSetTarget, stackSetCollapsed, folderSyncMark, undo, redo])

    /// The `commands.kind` of a chunk of this op: the op's own kind, `variant.createCopy` for a
    /// chunk of new virtual copies (S20 brief section 4.2), or `library.undo` / `library.redo` for
    /// the Library undo/redo of an op.
    public static func commandKind(_ kind: String) -> String {
        switch kind {
        case undo: "library.undo"
        case redo: "library.redo"
        case variantCreate: "variant.createCopy"
        default: kind
        }
    }

    public static let commandKinds: Set<String> = Set(all.map(commandKind))
}

/// `library_ops.payload`: the before/after values an undo needs, as sorted-key JSON. Which
/// fields are present depends on the op's kind; absent means "none" (for a parent: the top level).
public struct LibraryOpPayload: Sendable, Hashable, Codable {
    public static let currentVersion = 1
    /// A smart rule stored in a payload (before and after, base64) must leave room for both in
    /// the 64 KiB payload column, so stored smart rules are at most this long.
    public static let maximumRuleBytes = 16 * 1024
    /// `collection.delete` names every collection it tombstones in its payload.
    public static let maximumDeletedCollections = 1000

    public var v: Int
    /// How many chunks (commands) the op has.
    public var chunks: Int
    /// The collection acted on.
    public var collection: CollectionID?
    /// create: the new collection's kind. add: `quick` when the op creates the quick collection.
    public var kind: CollectionKind?
    /// create: the name; rename: the new name.
    public var name: String?
    /// rename: the old name.
    public var beforeName: String?
    /// create: the parent set; move: the new parent.
    public var parent: CollectionID?
    /// move: the old parent.
    public var beforeParent: CollectionID?
    /// create (smart) and setRule: the canonical rule bytes.
    public var rule: Data?
    /// setRule: the rule before.
    public var beforeRule: Data?
    /// delete: every collection tombstoned (the collection itself first).
    public var deleted: [CollectionID]?
    /// setTarget: the new target (absent: the quick collection). delete: absent.
    public var target: CollectionID?
    /// setTarget, and delete when it reset the target: the target before.
    public var beforeTarget: CollectionID?
    /// delete: true when the target collection was among the deleted ones (reset to quick).
    public var clearedTarget: Bool?
    /// undo/redo of a collection definition op: `reverted`, `reapplied`, `skipped` or `conflict`.
    public var outcome: BatchItemStatus?
    /// S20c `variant.rename` (and `variant.create` of one photo): the variant acted on. Rename
    /// stores the names in `name` / `beforeName`.
    public var variant: VariantID?
    /// S20c stack ops: every touched stack after the op (absent: dissolved) and before it.
    public var stacks: [StackState]?
    public var beforeStacks: [StackState]?
    /// S20c `stack.setCollapsed`: the stack and its new state.
    public var stack: StackID?
    public var collapsed: Bool?

    /// The op's `library_ops.subject_id`: the collection, else the variant, else the stack.
    public var subjectBytes: [UInt8]? {
        if let collection { return collection.networkOrderBytes }
        if let variant { return variant.networkOrderBytes }
        if let stack { return stack.networkOrderBytes }
        return nil
    }

    public init(chunks: Int = 1, collection: CollectionID? = nil) {
        v = Self.currentVersion
        self.chunks = chunks
        self.collection = collection
    }
}

/// The recorded outcome of one photo of an op (`library_op_items`).
public struct LibraryOpItemOutcome: Sendable, Hashable, Codable {
    public let itemIndex: Int
    public let variantID: VariantID
    public let status: BatchItemStatus

    public init(itemIndex: Int, variantID: VariantID, status: BatchItemStatus) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.status = status
    }
}

/// The JSON recorded in `commands.result` of one chunk of a Library op.
public struct LibraryOpChunkResult: Sendable, Hashable, Codable {
    public let opID: LibraryOpID
    public let chunkIndex: Int
    public let sequence: Int64
    /// Collection definition ops and their undo/redo: what happened. nil for photo chunks.
    public let outcome: BatchItemStatus?
    public let items: [LibraryOpItemOutcome]
    /// S20c `variant.create` chunks (and their redo): what each new copy got. Absent otherwise,
    /// so the results of earlier kinds keep their bytes.
    public let created: [CreatedCopy]?

    public init(
        opID: LibraryOpID, chunkIndex: Int, sequence: Int64, outcome: BatchItemStatus?, items: [LibraryOpItemOutcome], created: [CreatedCopy]? = nil
    ) {
        self.opID = opID
        self.chunkIndex = chunkIndex
        self.sequence = sequence
        self.outcome = outcome
        self.items = items
        self.created = created
    }
}

/// Labels of Library ops: the Edit ▸ Undo titles and the footer feedback, with immutable counts
/// (documents 02/15; the same style as ``MetadataLabels``).
public enum LibraryOpLabels {
    public static func quoted(_ name: String) -> String { "“\(name)”" }

    public static func add(count: Int, to name: String, quick: Bool) -> String {
        "Add to \(quick ? CollectionName.quickCollection : "Collection \(quoted(name))") (\(MetadataLabels.photos(count)))"
    }

    public static func remove(count: Int, from name: String, quick: Bool) -> String {
        "Remove from \(quick ? CollectionName.quickCollection : "Collection \(quoted(name))") (\(MetadataLabels.photos(count)))"
    }

    public static func clearQuick(count: Int) -> String {
        "Clear Quick Collection (\(MetadataLabels.photos(count)))"
    }

    public static func removeFromCatalog(count: Int) -> String {
        "Remove from Catalog (\(MetadataLabels.photos(count)))"
    }

    public static func create(_ kind: CollectionKind, name: String, count: Int) -> String {
        count > 0 ? "Create \(kind.displayName) \(quoted(name)) (\(MetadataLabels.photos(count)))" : "Create \(kind.displayName) \(quoted(name))"
    }

    public static func rename(_ kind: CollectionKind, from: String, to: String) -> String {
        "Rename \(kind.displayName) \(quoted(from)) to \(quoted(to))"
    }

    public static func move(_ kind: CollectionKind, name: String) -> String { "Move \(kind.displayName) \(quoted(name))" }
    public static func delete(_ kind: CollectionKind, name: String) -> String { "Delete \(kind.displayName) \(quoted(name))" }
    public static func setRule(name: String) -> String { "Edit Smart Collection \(quoted(name))" }
    public static func setTarget(name: String) -> String { "Set Target Collection \(quoted(name))" }

    /// A label within the 1…256-character column bound (the name in it is shortened, never the
    /// count at the end).
    public static func bounded(_ label: String) -> String {
        let scalars = Array(label.unicodeScalars)
        guard scalars.count > 256 else { return label.isEmpty ? "Library change" : label }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars.prefix(255))
        return String(view) + "…"
    }
}

/// Bounds of a Library op (document 21: bounded small-chunk transactions; the same chunk size as
/// S05a batches).
public enum LibraryOpLimits {
    public static let maximumChunkSize = 500
    public static let maximumTargets = 1_000_000
    /// Collection sets nest at most this deep (the acyclicity walk is bounded by it).
    public static let maximumDepth = 32
}
