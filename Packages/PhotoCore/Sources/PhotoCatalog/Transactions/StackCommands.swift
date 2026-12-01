import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// `stacks` / `stack_members` reads and writes inside the caller's transaction (S20c; migration
/// v11). Folder stacks use the empty scope key; a stack's rows are rewritten whole (≤500 rows), so
/// positions stay contiguous from 0 without a temporary that UNIQUE(stack_id, position) would refuse.
enum StackRows {
    static let folderScope = Data()

    struct Stored: Equatable {
        let state: StackState
        let createdSequence: Int64
    }

    static func fetch(_ db: Database, _ id: StackID) throws -> Stored? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT kind, collapsed, created_sequence FROM stacks WHERE stack_id = ?", arguments: [StoredValues.blob(id)]
        ) else { return nil }
        let members: [VariantID] = try DatabaseValue.fetchAll(
            db, sql: "SELECT variant_id FROM stack_members WHERE stack_id = ? ORDER BY position", arguments: [StoredValues.blob(id)]
        ).map { try StoredValues.entityID($0, column: "variant_id") }
        return Stored(
            state: StackState(stack: id, kind: row["kind"], collapsed: (row["collapsed"] as Int64) == 1, members: members),
            createdSequence: try StoredValues.integer(row["created_sequence"], column: "created_sequence")
        )
    }

    /// The folder stack a variant is in (live or dormant row), if any.
    static func stackOf(_ db: Database, _ variant: VariantID) throws -> StackID? {
        try DatabaseValue.fetchOne(
            db, sql: "SELECT stack_id FROM stack_members WHERE variant_id = ? AND scope_key = x''", arguments: [StoredValues.blob(variant)]
        ).map { try StoredValues.entityID($0, column: "stack_id") }
    }

    static func live(_ db: Database, _ members: [VariantID]) throws -> Set<VariantID> {
        var result = Set<VariantID>()
        for member in members where try !VariantRows.isRemoved(db, member) { result.insert(member) }
        return result
    }

    static func delete(_ db: Database, _ id: StackID) throws {
        try db.execute(sql: "DELETE FROM stack_members WHERE stack_id = ?", arguments: [StoredValues.blob(id)])
        try db.execute(sql: "DELETE FROM stacks WHERE stack_id = ?", arguments: [StoredValues.blob(id)])
    }

    /// Writes a stack whole: its row (created at `createdSequence`) and its members at 0…n−1.
    static func write(_ db: Database, _ state: StackState, createdSequence: Int64) throws {
        try delete(db, state.stack)
        try db.execute(
            sql: "INSERT INTO stacks(stack_id, kind, scope_key, collapsed, created_sequence) VALUES(?, ?, x'', ?, ?)",
            arguments: [StoredValues.blob(state.stack), state.kind, state.collapsed ? 1 : 0, createdSequence]
        )
        for (position, member) in state.members.enumerated() {
            try db.execute(
                sql: "INSERT INTO stack_members(stack_id, scope_key, variant_id, position) VALUES(?, x'', ?, ?)",
                arguments: [StoredValues.blob(state.stack), StoredValues.blob(member), Int64(position)]
            )
        }
    }

    /// The (root, parent folder) of a variant's primary location: the folder-stack scope.
    static func folder(_ db: Database, _ variant: VariantID) throws -> String? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT l.root_id, l.relative_path FROM variants v
                JOIN asset_locations l ON l.asset_id = v.asset_id AND l.is_primary = 1 WHERE v.variant_id = ?
                """,
            arguments: [StoredValues.blob(variant)]
        ) else { return nil }
        let root: SourceRootID = try StoredValues.entityID(row["root_id"], column: "root_id")
        let path: String = row["relative_path"]
        return root.description + "/" + FolderPaths.parent(of: path)
    }
}

/// The stack changes of one `variant.create` chunk, simulated in memory while it is planned and
/// written whole afterwards (several copies may join one stack).
struct StackSimulation {
    private var states: [StackID: StackRows.Stored] = [:]
    private var created: Set<StackID> = []
    private var order: [StackID] = []

    /// Puts `copy` right after `source` in the source's stack, or in a new expanded stack of the two.
    mutating func insert(_ db: Database, copy: VariantID, after source: VariantID, newStack: StackID) throws -> (stack: StackID, index: Int) {
        var stackID = states.first(where: { $0.value.state.members.contains(source) })?.key
        if stackID == nil, let stored = try StackRows.stackOf(db, source) {
            guard let fetched = try StackRows.fetch(db, stored) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a stack member names a missing stack")
            }
            states[stored] = fetched
            order.append(stored)
            stackID = stored
        }
        if let id = stackID, var stored = states[id] {
            var state = stored.state
            guard let index = state.members.firstIndex(of: source), state.members.count < StackLimits.maximumMembers else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the source's stack is full")
            }
            state.members.insert(copy, at: index + 1)
            stored = StackRows.Stored(state: state, createdSequence: stored.createdSequence)
            states[id] = stored
            return (id, index + 1)
        }
        guard try StackRows.fetch(db, newStack) == nil, states[newStack] == nil else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the new stack ID already exists")
        }
        // New stacks made by a copy are expanded, so the copy is seen next to its source.
        states[newStack] = StackRows.Stored(state: StackState(stack: newStack, collapsed: false, members: [source, copy]), createdSequence: 0)
        created.insert(newStack)
        order.append(newStack)
        return (newStack, 1)
    }

    func write(_ db: Database, sequence: CommandSequence, commandID: CommandID) throws {
        for id in order {
            guard let stored = states[id] else { continue }
            var state = stored.state
            if !created.contains(id), let current = try StackRows.fetch(db, id) {
                // Keep the collapse state the user has now.
                state.collapsed = current.state.collapsed
            }
            try StackRows.write(db, state, createdSequence: created.contains(id) ? sequence.rawValue : stored.createdSequence)
        }
    }
}

/// The plans of stack commands and of their Library undo/redo (S20 brief section 5; ADR-051).
///
/// Every stack command except Collapse/Expand is one **replacement**: the payload names the stacks
/// it touches as they were (`beforeStacks`, read by the application in submission order) and as
/// they become (`stacks`; a dissolved stack is absent). The transaction refuses the op when any
/// touched stack is no longer exactly `before`, checks the rules of the result (≥2 rows and ≥2 live
/// members, ≤500 rows, distinct variants not in another stack, every row's photo in one folder),
/// then rewrites the stacks. Undo and redo compare the live members of every touched stack with
/// what the op left (or found): equal → `reverted` / `reapplied`; already the target state →
/// `skipped`; anything else changed since → `conflict` (kept and reported, ADR-041/048).
enum StackCommands {
    typealias Plan = LibraryOpTransactions.Plan

    static func invalid(_ chunk: LibraryOpChunk, _ diagnostic: String) -> PhotoError {
        PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: diagnostic)
    }

    static func planReplace(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        let kind = chunk.header.kind
        guard try db.tableExists("stack_members") else { throw invalid(chunk, "stacks need catalog schema \(V10VariantsStacksSchema.version)") }
        guard let before = payload.beforeStacks, let after = payload.stacks else { throw invalid(chunk, "a stack op names its stacks before and after") }
        let beforeIDs = before.map(\.stack)
        let afterIDs = after.map(\.stack)
        guard Set(beforeIDs).count == before.count, Set(afterIDs).count == after.count, before.count + after.count >= 1,
              before.count <= StackLimits.maximumStacksPerOp, after.count <= StackLimits.maximumStacksPerOp
        else { throw invalid(chunk, "a stack op names each stack once") }
        switch kind {
        case LibraryOpKind.stackGroup:
            guard after.count == 1, !beforeIDs.contains(after[0].stack) else { throw invalid(chunk, "a group makes exactly one new stack") }
        case LibraryOpKind.stackUnstack:
            guard after.isEmpty, !before.isEmpty else { throw invalid(chunk, "unstack dissolves the stacks it names") }
        case LibraryOpKind.stackRemove:
            guard !before.isEmpty, Set(afterIDs).isSubset(of: Set(beforeIDs)) else { throw invalid(chunk, "remove from stack keeps or dissolves its stacks") }
        case LibraryOpKind.stackMoveToTop, LibraryOpKind.stackMove:
            guard before.count == 1, after.count == 1, before[0].stack == after[0].stack, Set(before[0].members) == Set(after[0].members),
                  before[0].members.count == after[0].members.count
            else { throw invalid(chunk, "a move reorders one stack") }
        default:
            throw invalid(chunk, "unknown stack op")
        }
        var createdSequences: [StackID: Int64] = [:]
        var collapsed: [StackID: Bool] = [:]
        for state in before {
            guard let current = try StackRows.fetch(db, state.stack), current.state.members == state.members, current.state.kind == state.kind else {
                throw invalid(chunk, "the stacks changed since the command was planned")
            }
            createdSequences[state.stack] = current.createdSequence
            collapsed[state.stack] = current.state.collapsed
        }
        for state in after where !beforeIDs.contains(state.stack) {
            guard try StackRows.fetch(db, state.stack) == nil else { throw invalid(chunk, "the new stack ID already exists") }
        }
        try validate(db, after, freed: Set(before.flatMap(\.members)), chunk: chunk)
        return Plan(outcome: .applied, payload: payload) { db, sequence in
            for state in before { try StackRows.delete(db, state.stack) }
            for var state in after {
                if let current = collapsed[state.stack] { state.collapsed = current }
                try StackRows.write(db, state, createdSequence: createdSequences[state.stack] ?? sequence.rawValue)
            }
        }
    }

    /// The rules of resulting stacks. `freed`: variants whose current stack the op replaces.
    static func validate(_ db: Database, _ states: [StackState], freed: Set<VariantID>, chunk: LibraryOpChunk) throws {
        var seen = Set<VariantID>()
        for state in states {
            guard StackKind.known.contains(state.kind) else { throw invalid(chunk, "unknown stack kind") }
            guard (2...StackLimits.maximumMembers).contains(state.members.count) else { throw invalid(chunk, "a stack holds 2…\(StackLimits.maximumMembers) photos") }
            var folder: String?
            for member in state.members {
                guard seen.insert(member).inserted else { throw invalid(chunk, "a photo is in two stacks") }
                guard try VariantRows.fetch(db, member) != nil else { throw invalid(chunk, "a stacked photo is not in the catalog") }
                if try StackRows.stackOf(db, member) != nil, !freed.contains(member) {
                    throw invalid(chunk, "a photo is already in another stack")
                }
                guard let here = try StackRows.folder(db, member) else { throw invalid(chunk, "a stacked photo has no primary location") }
                if let folder, folder != here { throw invalid(chunk, "a folder stack holds photos of one folder only") }
                folder = here
            }
            guard try StackRows.live(db, state.members).count >= 2 else { throw invalid(chunk, "a stack has at least two photos in the catalog") }
        }
    }

    /// Library ⌘Z / ⇧⌘Z of a stack replacement.
    static func planReplaceMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let before = source.payload.beforeStacks, let after = source.payload.stacks else {
            throw invalid(chunk, "the source stack op is incomplete")
        }
        let from = undo ? after : before
        let to = undo ? before : after
        let done: BatchItemStatus = undo ? .reverted : .reapplied
        var payload = chunk.header.payload
        func moved(_ outcome: BatchItemStatus) -> LibraryOpPayload {
            var copy = payload
            copy.outcome = outcome
            return copy
        }
        payload.beforeStacks = nil
        payload.stacks = nil
        var touched: [StackID] = []
        for id in (before + after).map(\.stack) where !touched.contains(id) { touched.append(id) }
        var current: [StackID: StackRows.Stored] = [:]
        for id in touched { current[id] = try StackRows.fetch(db, id) }
        /// The live members of a stack now, or of a recorded state (members live now), in order.
        func liveNow(_ members: [VariantID]) throws -> [VariantID] {
            let live = try StackRows.live(db, members)
            return members.filter(live.contains)
        }
        func matches(_ states: [StackState]) throws -> Bool {
            for id in touched {
                let recorded = states.first { $0.stack == id }
                let now = current[id]
                switch (recorded, now) {
                case (nil, nil): continue
                case (let recorded?, let now?):
                    guard try liveNow(now.state.members) == liveNow(recorded.members) else { return false }
                case (let recorded?, nil):
                    // A recorded stack whose live members are fewer than two looks like no stack.
                    guard try liveNow(recorded.members).count < 2 else { return false }
                case (nil, let now?):
                    guard try liveNow(now.state.members).count < 2 else { return false }
                }
            }
            return true
        }
        if try matches(to) { return Plan(outcome: .skipped, payload: moved(.skipped)) }
        guard try matches(from) else { return Plan(outcome: .conflict, payload: moved(.conflict)) }
        // Restoring must not take a photo out of a stack this op did not touch.
        let freed = Set(touched.compactMap { current[$0] }.flatMap(\.state.members))
        for state in to {
            for member in state.members {
                if let stack = try StackRows.stackOf(db, member), !touched.contains(stack), !freed.contains(member) {
                    return Plan(outcome: .conflict, payload: moved(.conflict))
                }
            }
        }
        let currentSnapshot = current
        return Plan(outcome: done, payload: moved(done)) { db, sequence in
            for id in touched where currentSnapshot[id] != nil { try StackRows.delete(db, id) }
            for var state in to {
                if let now = currentSnapshot[state.stack] { state.collapsed = now.state.collapsed }
                try StackRows.write(db, state, createdSequence: currentSnapshot[state.stack]?.createdSequence ?? sequence.rawValue)
            }
        }
    }

    /// Collapse/Expand: durable view state, one command, never on the Library undo list.
    static func planSetCollapsed(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.stack, let collapsed = payload.collapsed, let stored = try StackRows.fetch(db, id) else {
            throw invalid(chunk, "stack.setCollapsed names a stack and its state")
        }
        guard stored.state.collapsed != collapsed else { return Plan(outcome: .unchanged, payload: payload) }
        return Plan(outcome: .applied, payload: payload) { db, _ in
            try db.execute(sql: "UPDATE stacks SET collapsed = ? WHERE stack_id = ?", arguments: [collapsed ? 1 : 0, StoredValues.blob(id)])
        }
    }
}
