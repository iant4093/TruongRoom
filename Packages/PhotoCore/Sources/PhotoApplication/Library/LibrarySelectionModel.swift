import Foundation
import PhotoDomain

/// Library selection state (S03 brief section 5; documents 26/33; WF-03), held as variant
/// IDs only. Displayed index paths are derived from IDs after every snapshot, never the
/// source of truth, so live inserts, re-sorts and filters cannot change which photos are
/// selected (C-4: VariantID selection; asset sets are derived).
///
/// Invariant: `focused ∈ selected` whenever `selected` is non-empty.
public struct LibrarySelectionModel: Sendable, Hashable {
    /// The keyboard/"most selected" item.
    public private(set) var focused: VariantID?
    /// Selected IDs in the order they were selected (displayed order comes from `snapshot`).
    public private(set) var selected: [VariantID] = []
    /// Shift-range anchor.
    public private(set) var anchor: VariantID?
    /// The variant open in Develop.
    public private(set) var active: VariantID?

    private var selectedSet: Set<VariantID> = []

    public init() {}

    public func isSelected(_ id: VariantID) -> Bool { selectedSet.contains(id) }
    public var selectedCount: Int { selected.count }

    // MARK: Mouse

    /// Plain click: select only this item and focus it. A click on an item that is already
    /// part of a multi-item selection instead makes it the focused ("most selected") item
    /// and keeps the selection, as Lightroom Classic's grid does; so a double-click opens
    /// one photo of a selection in Develop and G returns to the same selection (document 33;
    /// S03 RU-5 finding: the double-click's first click had collapsed a ⌘A selection).
    public mutating func click(_ id: VariantID) {
        if selectedSet.contains(id), selected.count > 1 {
            focused = id
            anchor = id
            return
        }
        selectOnly(id)
    }

    /// Select only this item, focus it and make it the anchor (keyboard moves, and a click
    /// outside the selection).
    private mutating func selectOnly(_ id: VariantID) {
        setSelection([id])
        focused = id
        anchor = id
    }

    /// ⌘-click: toggle membership. Adding focuses it; removing the focused item moves focus
    /// to the nearest remaining selected item in displayed order.
    public mutating func commandClick(_ id: VariantID, displayed: DisplayedOrder) {
        if selectedSet.contains(id) {
            selected.removeAll { $0 == id }
            selectedSet.remove(id)
            if focused == id {
                focused = displayed.nearest(to: id, among: selectedSet)
            }
            anchor = focused
        } else {
            selected.append(id)
            selectedSet.insert(id)
            focused = id
            anchor = id
        }
    }

    /// Shift-click: select the range from the anchor to `id` in **current displayed order**;
    /// the anchor stays, `id` becomes focused.
    public mutating func shiftClick(_ id: VariantID, displayed: DisplayedOrder) {
        guard let from = anchor ?? focused, displayed.index(of: from) != nil else {
            selectOnly(id)
            return
        }
        setSelection(displayed.range(from: from, to: id))
        focused = id
    }

    // MARK: Keyboard

    public enum Move: Sendable, Hashable {
        case left, right, up, down, pageUp, pageDown, home, end
    }

    /// Arrows, Page Up/Down, Home/End. Without `extend` the new focus is selected alone and
    /// becomes the anchor; with `extend` (Shift) the range anchor→focus is selected.
    public mutating func move(_ move: Move, extend: Bool, columns: Int, visibleRows: Int, displayed: DisplayedOrder) {
        guard displayed.count > 0 else { return }
        let columns = max(1, columns)
        let page = max(1, visibleRows) * columns
        let current = focused.flatMap { displayed.index(of: $0) }
        let target: Int
        if let current {
            switch move {
            case .left: target = current - 1
            case .right: target = current + 1
            case .up: target = current - columns
            case .down: target = current + columns
            case .pageUp: target = current - page
            case .pageDown: target = current + page
            case .home: target = 0
            case .end: target = displayed.count - 1
            }
        } else {
            target = move == .end ? displayed.count - 1 : 0
        }
        let clamped = min(max(target, 0), displayed.count - 1)
        let id = displayed.ids[clamped]
        if extend, let from = anchor ?? focused, displayed.index(of: from) != nil {
            setSelection(displayed.range(from: from, to: id))
            focused = id
        } else {
            // Never `click`: a plain arrow always collapses to the new focus, even from
            // inside a multi-selection (S03 RU-5 screenshots at eeb631f).
            selectOnly(id)
        }
    }

    /// ⌘A: every displayed item; focus is kept (or the first item when there was none).
    public mutating func selectAll(displayed: DisplayedOrder) {
        setSelection(displayed.ids)
        let focusSurvives = focused.map { selectedSet.contains($0) } ?? false
        if !focusSurvives {
            focused = displayed.ids.first
        }
        if anchor == nil { anchor = focused }
    }

    /// ⌘D in Library (keymap pass, ADR-090.3: Lightroom Classic's Select None): nothing is selected
    /// or focused; the photo open in Develop stays active. The next arrow key starts from the first photo.
    public mutating func deselectAll() {
        setSelection([])
        focused = nil
        anchor = nil
    }

    /// ⌘D in Develop: only the active photo stays selected (the filmstrip's other photos are
    /// deselected; Develop always has its active photo). Without an active photo, as ``deselectAll()``.
    public mutating func selectOnlyActive(displayed: DisplayedOrder) {
        guard let active, displayed.index(of: active) != nil else { return deselectAll() }
        select([active], focus: active, activate: true, displayed: displayed)
    }

    /// ⌥⌘A (Select Flagged, ADR-090.3): exactly the displayed photos that are in `flagged`, in
    /// displayed order. The focus is kept when it is one of them, else the first one is focused;
    /// nothing is selected when none is displayed. Returns how many are selected.
    @discardableResult
    public mutating func selectFlagged(_ flagged: Set<VariantID>, displayed: DisplayedOrder) -> Int {
        var seen = Set<VariantID>()
        let shown = displayed.ids.filter { flagged.contains($0) && seen.insert($0).inserted }
        guard let first = shown.first else {
            deselectAll()
            return 0
        }
        setSelection(shown)
        let keep = focused.map { flagged.contains($0) && displayed.index(of: $0) != nil } ?? false
        if !keep { focused = first }
        anchor = focused
        return shown.count
    }

    /// Double-click or Return: the focused item becomes active (opens in Develop).
    @discardableResult
    public mutating func activateFocused() -> VariantID? {
        guard let focused else { return nil }
        active = focused
        return focused
    }

    /// Opens a specific item (double-click): focused and active; an item outside the
    /// selection becomes the only selection, one inside it keeps the selection.
    public mutating func open(_ id: VariantID) {
        if !selectedSet.contains(id) { click(id) } else { focused = id; anchor = id }
        active = id
    }

    /// S20c: selects exactly `ids` (those displayed), focusing `focus` (else the first) and, with
    /// `activate`, making it active: new virtual copies after ⌘', the members after Select Stack.
    public mutating func select(_ ids: [VariantID], focus: VariantID?, activate: Bool, displayed: DisplayedOrder) {
        let shown = ids.filter { displayed.index(of: $0) != nil }
        guard let first = shown.first else { return }
        setSelection(shown)
        let target = focus.flatMap { shown.contains($0) ? $0 : nil } ?? first
        focused = target
        anchor = target
        if activate { active = target }
    }

    // MARK: Snapshots

    /// Reconciles with a new displayed order. IDs that disappeared leave the selection; a
    /// focused item that disappeared passes focus to its next displayed neighbour (in the
    /// previous order), otherwise the previous one (WF-03).
    public mutating func reconcile(previous: DisplayedOrder, current: DisplayedOrder) {
        let gone = Set(selected.filter { current.index(of: $0) == nil })
        if !gone.isEmpty {
            selected.removeAll { gone.contains($0) }
            selectedSet.subtract(gone)
        }
        if let focusedID = focused, current.index(of: focusedID) == nil {
            // Prefer a surviving selected neighbour; with nothing selected left, the
            // neighbour becomes the (single) selection so there is still an active item.
            let replacement = Self.neighbour(of: focusedID, previous: previous, current: current, preferring: selectedSet)
            focused = replacement
            if selected.isEmpty, let replacement { setSelection([replacement]) }
        }
        if let anchorID = anchor, current.index(of: anchorID) == nil { anchor = focused }
        if let activeID = active, current.index(of: activeID) == nil { active = nil }
    }

    /// The immutable selection a command receives: selected IDs in displayed order.
    public func snapshot(displayed: DisplayedOrder) -> SelectionSnapshot {
        let ordered = selected.sorted { (displayed.index(of: $0) ?? Int.max) < (displayed.index(of: $1) ?? Int.max) }
        return SelectionSnapshot(variantIDs: ordered, focused: focused, displayGeneration: displayed.generation)
    }

    public mutating func clear() {
        selected = []
        selectedSet = []
        focused = nil
        anchor = nil
        active = nil
    }

    private mutating func setSelection(_ ids: [VariantID]) {
        selected = ids
        selectedSet = Set(ids)
    }

    static func neighbour(of id: VariantID, previous: DisplayedOrder, current: DisplayedOrder, preferring: Set<VariantID>) -> VariantID? {
        guard let oldIndex = previous.index(of: id) else { return current.ids.first }
        // Prefer a surviving selected item, then any surviving item: next first, then previous.
        for pool in [preferring, nil] as [Set<VariantID>?] {
            var index = oldIndex + 1
            while index < previous.count {
                let candidate = previous.ids[index]
                if current.index(of: candidate) != nil, pool?.contains(candidate) ?? true { return candidate }
                index += 1
            }
            index = oldIndex - 1
            while index >= 0 {
                let candidate = previous.ids[index]
                if current.index(of: candidate) != nil, pool?.contains(candidate) ?? true { return candidate }
                index -= 1
            }
        }
        return current.ids.first
    }
}

/// An ordered list of displayed variant IDs with O(1) index lookup and a generation that
/// changes whenever the order is replaced.
public struct DisplayedOrder: Sendable, Hashable {
    public let ids: [VariantID]
    public let generation: Int64
    private let positions: [VariantID: Int]

    public init(ids: [VariantID], generation: Int64) {
        self.ids = ids
        self.generation = generation
        var positions: [VariantID: Int] = [:]
        positions.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() where positions[id] == nil { positions[id] = index }
        self.positions = positions
    }

    public static let empty = DisplayedOrder(ids: [], generation: 0)

    public var count: Int { ids.count }
    public func index(of id: VariantID) -> Int? { positions[id] }

    /// IDs from `from` to `to` inclusive, in displayed order (either direction).
    public func range(from: VariantID, to: VariantID) -> [VariantID] {
        guard let a = positions[from], let b = positions[to] else { return [to] }
        return Array(ids[min(a, b)...max(a, b)])
    }

    /// The member of `set` nearest to `id`'s position (after first, then before).
    public func nearest(to id: VariantID, among set: Set<VariantID>) -> VariantID? {
        guard !set.isEmpty else { return nil }
        guard let start = positions[id] else { return ids.first(where: set.contains) }
        var distance = 1
        while start + distance < ids.count || start - distance >= 0 {
            if start + distance < ids.count, set.contains(ids[start + distance]) { return ids[start + distance] }
            if start - distance >= 0, set.contains(ids[start - distance]) { return ids[start - distance] }
            distance += 1
        }
        return set.contains(id) ? id : nil
    }
}
