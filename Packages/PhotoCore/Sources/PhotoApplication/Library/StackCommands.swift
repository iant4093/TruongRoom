import Foundation
import PhotoContracts
import PhotoDomain

/// Stack commands (S20c; S20 brief section 5; ADR-051 / U20-1, U20-6). Each is planned in the one
/// submission order from a fresh read of the stacks the photos are in (``StackPlanner``), so the
/// recorded `beforeStacks` are what the catalog holds when the op commits; the catalog re-checks
/// them and the result's rules. Group, Unstack, Remove from Stack and the moves are Library undo
/// steps; Collapse/Expand is durable view state and not.
///
/// Scope (U20-6): commands act on the frozen photos only. A collapsed stack shows its top alone, so
/// a rating or an export of it affects the top only, unless the stack is expanded or Select Stack
/// is used.
extension CollectionsController {
    /// ⌘G Group into Stack: `top` (the active photo) becomes the cover.
    @discardableResult
    public func groupIntoStack(_ frozen: [VariantID], top: VariantID?) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard variants.count >= 2 else { return StackRefusal.needsTwoPhotos.message }
        return submitStack(kind: LibraryOpKind.stackGroup, targets: variants) { existing in
            let change = try StackPlanner.group(selected: variants, top: top, existing: existing, newStack: StackID())
            let live = change.after.first.map { state in
                state.members.filter { id in variants.contains(id) || existing.contains { $0.live.contains(id) } }.count
            } ?? variants.count
            return (change, StackLabels.group(count: live))
        }
    }

    /// ⌘⇧G Unstack: every stack of the frozen photos is dissolved.
    @discardableResult
    public func unstack(_ frozen: [VariantID]) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard !variants.isEmpty else { return "Select photos first." }
        return submitStack(kind: LibraryOpKind.stackUnstack, targets: variants) { existing in
            let change = try StackPlanner.unstack(selected: variants, existing: existing)
            let live = existing.filter { snapshot in change.before.contains { $0.stack == snapshot.id } }.reduce(0) { $0 + $1.liveMembers.count }
            return (change, StackLabels.unstack(count: live))
        }
    }

    /// Remove from Stack: the frozen photos leave their stacks (a stack left with one photo dissolves).
    @discardableResult
    public func removeFromStack(_ frozen: [VariantID]) -> String? {
        let variants = MetadataCommandPlanner.distinct(frozen)
        guard !variants.isEmpty else { return "Select photos first." }
        return submitStack(kind: LibraryOpKind.stackRemove, targets: variants) { existing in
            (try StackPlanner.remove(selected: variants, existing: existing), StackLabels.remove(count: variants.count))
        }
    }

    /// ⇧S Move to Top of Stack.
    @discardableResult
    public func moveToTopOfStack(_ id: VariantID) -> String? {
        submitStack(kind: LibraryOpKind.stackMoveToTop, targets: [id]) { existing in
            (try StackPlanner.moveToTop(id, existing: existing), StackLabels.moveToTop)
        }
    }

    /// ⇧[ / ⇧] Move Up / Down in Stack.
    @discardableResult
    public func moveInStack(_ id: VariantID, by delta: Int) -> String? {
        submitStack(kind: LibraryOpKind.stackMove, targets: [id]) { existing in
            (try StackPlanner.move(id, by: delta, existing: existing), StackLabels.move(up: delta < 0))
        }
    }

    /// `S` Collapse/Expand the stack of `id` (nil `collapsed`: toggle). Not an undo step.
    @discardableResult
    public func setStackCollapsed(of id: VariantID, collapsed: Bool?) -> String? {
        if let reason = variantsBlockedReason { return reason }
        return submit(kind: LibraryOpKind.stackSetCollapsed, label: "Collapse or Expand Stack", targets: 0) { [weak self] in
            guard let store = self?.variantStore, let snapshot = try await store.stacks(containing: [id]).first, snapshot.isActive else {
                self?.report(refusal: StackRefusal.notStacked.message)
                return nil
            }
            let target = collapsed ?? !snapshot.state.collapsed
            guard target != snapshot.state.collapsed else { return nil }
            var payload = LibraryOpPayload()
            payload.stack = snapshot.id
            payload.collapsed = target
            return PlannedOp(kind: LibraryOpKind.stackSetCollapsed, payload: payload, label: StackLabels.collapse(target))
        }
    }

    /// The live members of the stack of `id`, in stack order (Select Stack), or nil when it is not
    /// in an active stack.
    public func stackMembers(of id: VariantID) async -> (members: [VariantID], collapsed: Bool)? {
        guard let store = variantStore, let snapshot = try? await store.stacks(containing: [id]).first, snapshot.isActive else { return nil }
        return (snapshot.liveMembers, snapshot.state.collapsed)
    }

    /// Plans a stack replacement in submission order: reads the stacks of `targets` now, asks the
    /// planner, and records before/after. A planner refusal is shown and nothing is submitted.
    private func submitStack(
        kind: String, targets: [VariantID], plan: @escaping @MainActor ([StackSnapshot]) throws -> (StackChange, String)
    ) -> String? {
        if let reason = variantsBlockedReason { return reason }
        return submit(kind: kind, label: "Stack", targets: 0) { [weak self] in
            guard let self, let store = self.variantStore else { return nil }
            let existing = try await store.stacks(containing: targets)
            let planned: (change: StackChange, label: String)
            do {
                planned = try plan(existing)
            } catch let refusal as StackRefusal {
                self.report(refusal: refusal.message)
                return nil
            }
            let change = planned.change
            let label = planned.label
            var payload = LibraryOpPayload()
            payload.beforeStacks = change.before
            payload.stacks = change.after
            return PlannedOp(kind: kind, payload: payload, label: label)
        }
    }
}
