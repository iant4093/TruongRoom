import Foundation

// Stacks (S20c; S20 brief section 5; ADR-051 / U20-1, U20-6). A stack groups variants of one
// folder: the variant at position 0 is the top (the cover). Stacks are catalog organization like
// collections: every change is a `library_ops` command on the one Library undo list, except
// Collapse/Expand, which is durable view state and not an undo step (recalled Lightroom).
//
// Removed photos (Remove from Catalog tombstones, and a virtual copy whose creation was undone)
// keep their member rows **dormant**, exactly as S19b keeps collection memberships: the display
// and every rule count only live members, and ⌘Z of the removal brings the photo back into its
// stack at its place. A stack with fewer than two live members is shown as ordinary photos.

public enum StackEntityKind: EntityKind { public static let kindName = "stack" }
public typealias StackID = EntityID<StackEntityKind>

/// `stacks.kind` (free text validated by the application and the verifier, V106).
public enum StackKind {
    /// Lightroom folder stacks: every member's primary location is in one folder.
    public static let folder = "folder"
    /// Reserved for Lightroom collection stacks (S23 reports them flattened until they exist).
    public static let collection = "collection"
    public static let known: Set<String> = [folder]
}

public enum StackLimits {
    /// Members of one stack (live and dormant): one Library op chunk, and a payload that holds the
    /// before and after member lists of every stack it touches within the 64 KiB column.
    public static let maximumMembers = 500
    /// Stacks one op may touch (group absorbs the stacks of its photos; unstack and remove act on
    /// every stack of the selection).
    public static let maximumStacksPerOp = 64
    /// Rows (members of every touched stack, before and after) one op may record.
    public static let maximumRecordedRows = 1000
}

/// One stack as stored, in a Library op payload: its rows in position order (live and dormant).
public struct StackState: Sendable, Hashable, Codable {
    public var stack: StackID
    public var kind: String
    public var collapsed: Bool
    public var members: [VariantID]

    public init(stack: StackID, kind: String = StackKind.folder, collapsed: Bool, members: [VariantID]) {
        self.stack = stack
        self.kind = kind
        self.collapsed = collapsed
        self.members = members
    }
}

/// A stack as the catalog holds it now: its state and which members are live.
public struct StackSnapshot: Sendable, Hashable {
    public var state: StackState
    /// Members that are not removed from the catalog.
    public var live: Set<VariantID>
    public var createdSequence: Int64

    public init(state: StackState, live: Set<VariantID>, createdSequence: Int64) {
        self.state = state
        self.live = live
        self.createdSequence = createdSequence
    }

    public var id: StackID { state.stack }
    /// Live members in stack order (the first is the top that the grid shows).
    public var liveMembers: [VariantID] { state.members.filter(live.contains) }
    /// A stack with fewer than two live members is shown as ordinary photos.
    public var isActive: Bool { liveMembers.count >= 2 }
}

/// What a descriptor says about a photo's stack (grid badges, accessibility, Select Stack).
public struct StackMembership: Sendable, Hashable {
    public let stack: StackID
    /// The index among the stack's live members (0 = the top).
    public let liveIndex: Int
    public let liveCount: Int
    public let collapsed: Bool

    public init(stack: StackID, liveIndex: Int, liveCount: Int, collapsed: Bool) {
        self.stack = stack
        self.liveIndex = liveIndex
        self.liveCount = liveCount
        self.collapsed = collapsed
    }

    public var isActive: Bool { liveCount >= 2 }
    public var isTop: Bool { liveIndex == 0 }
}

/// One live member of an active stack, as the display order needs it.
public struct StackDisplayMember: Sendable, Hashable {
    public let stack: StackID
    public let position: Int
    public let collapsed: Bool

    public init(stack: StackID, position: Int, collapsed: Bool) {
        self.stack = stack
        self.position = position
        self.collapsed = collapsed
    }
}

/// The display rule of stacks (S20 brief section 5.2; U20-6), a pure function so the catalog,
/// the tests and the independent oracle (`library_oracle.py`) state one rule:
///
/// - Only when the source is All Photographs or a folder and no filter rule is active. With a
///   filter, or in a collection, every member shows individually ("flat"), so nothing that
///   matches is hidden.
/// - The members of an active stack that are in the ordered list appear together, in stack
///   order, at the place of the stack's top member present in the list (its anchor, the lowest
///   position); a collapsed stack shows only that member.
public enum StackDisplay {
    public static func arrange(_ ordered: [VariantID], members: [VariantID: StackDisplayMember]) -> [VariantID] {
        guard !members.isEmpty else { return ordered }
        var groups: [StackID: [(position: Int, id: VariantID)]] = [:]
        for id in ordered {
            if let member = members[id] { groups[member.stack, default: []].append((member.position, id)) }
        }
        // A stack with one member present is an ordinary photo here.
        var anchors: [StackID: VariantID] = [:]
        var sortedGroups: [StackID: [VariantID]] = [:]
        for (stack, entries) in groups where entries.count >= 1 {
            let sorted = entries.sorted { $0.position < $1.position }
            anchors[stack] = sorted[0].id
            sortedGroups[stack] = sorted.map(\.id)
        }
        var result: [VariantID] = []
        result.reserveCapacity(ordered.count)
        for id in ordered {
            guard let member = members[id], let group = sortedGroups[member.stack] else {
                result.append(id)
                continue
            }
            guard anchors[member.stack] == id else { continue }
            if member.collapsed {
                result.append(id)
            } else {
                result.append(contentsOf: group)
            }
        }
        return result
    }
}

/// Why a stack command was refused before it was submitted (the sentence the footer shows).
public enum StackRefusal: Error, Sendable, Hashable {
    case needsTwoPhotos
    case tooManyPhotos
    case differentFolders
    case notStacked
    case alreadyTop
    case atEnd

    public var message: String {
        switch self {
        case .needsTwoPhotos: "Select at least two photos to group into a stack."
        case .tooManyPhotos: "A stack holds at most \(StackLimits.maximumMembers) photos."
        case .differentFolders: "Only photos of one folder can be stacked together."
        case .notStacked: "The photo is not in a stack."
        case .alreadyTop: "The photo is already the top of its stack."
        case .atEnd: "The photo cannot move further in its stack."
        }
    }
}

/// The before and after states a stack command records (the controller plans them from a fresh
/// read in submission order; the catalog re-checks that the stacks are still exactly `before`).
public struct StackChange: Sendable, Hashable {
    public var before: [StackState]
    public var after: [StackState]

    public init(before: [StackState], after: [StackState]) {
        self.before = before
        self.after = after
    }

    public var rowCount: Int { (before + after).reduce(0) { $0 + $1.members.count } }
}

/// Pure planning of stack commands from the stacks the selection is in now.
public enum StackPlanner {
    /// Group into Stack: the selected photos and every live member of the stacks they are in
    /// become one new stack (the stacks are absorbed). The top is `top` when it is selected, else
    /// the first selected photo; then the other selected photos in displayed order, then the
    /// absorbed stacks' other live members in their stack order; dormant rows of absorbed stacks
    /// follow at the end (so ⌘Z of their removal brings them back into the stack). New stacks are
    /// collapsed (the DDL default; Lightroom's behavior is recalled, not verified).
    public static func group(
        selected: [VariantID], top: VariantID?, existing: [StackSnapshot], newStack: StackID
    ) throws(StackRefusal) -> StackChange {
        var seen = Set<VariantID>()
        let picked = selected.filter { seen.insert($0).inserted }
        let absorbed = existing.filter { snapshot in snapshot.state.members.contains { seen.contains($0) } }
        let head = top.flatMap { picked.contains($0) ? $0 : nil } ?? picked.first
        var members: [VariantID] = []
        if let head { members.append(head) }
        for id in picked where id != head { members.append(id) }
        var included = Set(members)
        for snapshot in absorbed {
            for id in snapshot.liveMembers where included.insert(id).inserted { members.append(id) }
        }
        let liveCount = members.count
        for snapshot in absorbed {
            for id in snapshot.state.members where !snapshot.live.contains(id) && included.insert(id).inserted { members.append(id) }
        }
        guard liveCount >= 2 else { throw .needsTwoPhotos }
        guard members.count <= StackLimits.maximumMembers else { throw .tooManyPhotos }
        let change = StackChange(
            before: absorbed.map(\.state), after: [StackState(stack: newStack, collapsed: true, members: members)]
        )
        guard change.rowCount <= StackLimits.maximumRecordedRows, absorbed.count <= StackLimits.maximumStacksPerOp else {
            throw .tooManyPhotos
        }
        return change
    }

    /// Unstack: every stack of the selection is dissolved (all its rows).
    public static func unstack(selected: [VariantID], existing: [StackSnapshot]) throws(StackRefusal) -> StackChange {
        let chosen = Set(selected)
        let stacks = existing.filter { $0.state.members.contains(where: chosen.contains) }
        guard !stacks.isEmpty else { throw .notStacked }
        let change = StackChange(before: stacks.map(\.state), after: [])
        guard change.rowCount <= StackLimits.maximumRecordedRows, stacks.count <= StackLimits.maximumStacksPerOp else { throw .tooManyPhotos }
        return change
    }

    /// Remove from Stack: the selected photos leave their stacks; a stack left with fewer than two
    /// live members is dissolved.
    public static func remove(selected: [VariantID], existing: [StackSnapshot]) throws(StackRefusal) -> StackChange {
        let chosen = Set(selected)
        let stacks = existing.filter { $0.state.members.contains(where: chosen.contains) }
        guard !stacks.isEmpty else { throw .notStacked }
        var after: [StackState] = []
        for snapshot in stacks {
            var state = snapshot.state
            state.members.removeAll(where: chosen.contains)
            if state.members.filter(snapshot.live.contains).count >= 2 { after.append(state) }
        }
        let change = StackChange(before: stacks.map(\.state), after: after)
        guard change.rowCount <= StackLimits.maximumRecordedRows, stacks.count <= StackLimits.maximumStacksPerOp else { throw .tooManyPhotos }
        return change
    }

    /// Move to Top of Stack (⇧S): the photo becomes position 0.
    public static func moveToTop(_ id: VariantID, existing: [StackSnapshot]) throws(StackRefusal) -> StackChange {
        guard let snapshot = existing.first(where: { $0.state.members.contains(id) }), snapshot.isActive else { throw .notStacked }
        guard snapshot.liveMembers.first != id else { throw .alreadyTop }
        var state = snapshot.state
        state.members.removeAll { $0 == id }
        state.members.insert(id, at: 0)
        return StackChange(before: [snapshot.state], after: [state])
    }

    /// Move Up / Down in Stack (⇧[ / ⇧]): the photo swaps places with the neighboring live member.
    public static func move(_ id: VariantID, by delta: Int, existing: [StackSnapshot]) throws(StackRefusal) -> StackChange {
        guard let snapshot = existing.first(where: { $0.state.members.contains(id) }), snapshot.isActive, delta == 1 || delta == -1 else {
            throw .notStacked
        }
        let live = snapshot.liveMembers
        guard let index = live.firstIndex(of: id), live.indices.contains(index + delta) else { throw .atEnd }
        let other = live[index + delta]
        var state = snapshot.state
        guard let a = state.members.firstIndex(of: id), let b = state.members.firstIndex(of: other) else { throw .notStacked }
        state.members.swapAt(a, b)
        return StackChange(before: [snapshot.state], after: [state])
    }
}

/// Labels of stack commands (Edit ▸ Undo titles and the footer feedback; immutable counts).
public enum StackLabels {
    public static func group(count: Int) -> String { "Group into Stack (\(MetadataLabels.photos(count)))" }
    public static func unstack(count: Int) -> String { "Unstack (\(MetadataLabels.photos(count)))" }
    public static func remove(count: Int) -> String { "Remove from Stack (\(MetadataLabels.photos(count)))" }
    public static let moveToTop = "Move to Top of Stack"
    public static func move(up: Bool) -> String { up ? "Move Up in Stack" : "Move Down in Stack" }
    public static func collapse(_ collapsed: Bool) -> String { collapsed ? "Collapse Stack" : "Expand Stack" }
}
