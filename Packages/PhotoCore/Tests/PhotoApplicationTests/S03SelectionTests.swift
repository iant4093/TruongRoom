import Foundation
import Testing
import PhotoApplication
import PhotoDomain

/// I12 (S03 brief section 6): the ID-based Library selection. Ranges follow the current
/// displayed order; inserts/re-sorts keep the selected IDs; a vanished focus passes to its
/// neighbour; the snapshot a command receives is frozen.
@Suite("S03 Library selection model")
struct S03SelectionTests {
    let ids = (0..<20).map { _ in VariantID() }
    var order: DisplayedOrder { DisplayedOrder(ids: ids, generation: 1) }

    @Test("Click, ⌘-click and Shift-click by displayed order; focus stays inside the selection")
    func mouse() {
        var s = LibrarySelectionModel()
        s.click(ids[2])
        #expect(s.selected == [ids[2]] && s.focused == ids[2] && s.anchor == ids[2])
        s.commandClick(ids[5], displayed: order)
        s.commandClick(ids[9], displayed: order)
        #expect(Set(s.selected) == [ids[2], ids[5], ids[9]] && s.focused == ids[9])
        s.commandClick(ids[9], displayed: order) // toggle off the focused one
        #expect(Set(s.selected) == [ids[2], ids[5]])
        #expect(s.focused.map { s.isSelected($0) } == true, "focus moved to a selected neighbour")
        s.click(ids[3])
        s.shiftClick(ids[7], displayed: order)
        #expect(s.selected == Array(ids[3...7]) && s.focused == ids[7] && s.anchor == ids[3])
        s.shiftClick(ids[1], displayed: order) // other direction from the same anchor
        #expect(Set(s.selected) == Set(ids[1...3]))
    }

    @Test("Frozen IDs: live inserts and re-sorts never change which photos are selected; ranges use the new order")
    func frozenAcrossInserts() {
        var s = LibrarySelectionModel()
        s.click(ids[4])
        s.commandClick(ids[10], displayed: order)
        s.commandClick(ids[15], displayed: order)
        let before = s.snapshot(displayed: order)
        #expect(before.variantIDs == [ids[4], ids[10], ids[15]] && before.count == 3)

        // A live import inserts new IDs between them and the order is re-sorted.
        let inserted = (0..<30).map { _ in VariantID() }
        var mixed: [VariantID] = []
        for (index, id) in ids.enumerated() {
            mixed.append(id)
            if index % 2 == 0 { mixed.append(inserted[index]) }
        }
        let live = DisplayedOrder(ids: mixed.reversed(), generation: 2)
        s.reconcile(previous: order, current: live)
        #expect(Set(s.selected) == [ids[4], ids[10], ids[15]], "same IDs selected")
        #expect(s.focused == ids[15])
        let after = s.snapshot(displayed: live)
        #expect(after.variantIDs == [ids[15], ids[10], ids[4]], "snapshot in the new displayed order")
        #expect(before.variantIDs == [ids[4], ids[10], ids[15]], "the earlier snapshot is immutable")
        #expect(after.displayGeneration == 2)

        // Shift range uses the current (reversed, interleaved) order from the anchor.
        s.shiftClick(ids[13], displayed: live)
        let range = live.range(from: ids[15], to: ids[13])
        #expect(s.selected == range && range.count == 4, "15, inserted, 14, 13 in the live order")
    }

    @Test("A click inside a multi-selection focuses that item and keeps the selection; elsewhere it selects only the item")
    func clickInsideSelection() {
        var s = LibrarySelectionModel()
        s.selectAll(displayed: order)
        s.click(ids[7])
        #expect(s.selectedCount == ids.count && s.focused == ids[7] && s.anchor == ids[7], "the selection is kept")
        s.open(ids[7])
        #expect(s.selectedCount == ids.count && s.active == ids[7], "a double-click opens it with the selection intact")
        s.commandClick(ids[3], displayed: order)
        s.click(ids[3])
        #expect(s.selected == [ids[3]], "a click on an unselected item selects only it")
        s.click(ids[3])
        #expect(s.selected == [ids[3]] && s.focused == ids[3])

        // Keyboard moves always collapse to the new focus, even inside a multi-selection.
        s.selectAll(displayed: order)
        s.click(ids[0])
        s.move(.home, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.selected == [ids[0]], "Home after ⌘A selects only the first item")
        s.move(.down, extend: true, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.selectedCount == 6)
        s.move(.left, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.selected == [ids[4]] && s.focused == ids[4], "a plain arrow collapses a Shift range")
    }

    @Test("A focused item that disappears passes focus to its next displayed neighbour, else the previous one")
    func vanishedFocus() {
        var s = LibrarySelectionModel()
        s.click(ids[5])
        let without5 = DisplayedOrder(ids: ids.filter { $0 != ids[5] }, generation: 2)
        s.reconcile(previous: order, current: without5)
        #expect(s.focused == ids[6] && s.selected == [ids[6]])

        var last = LibrarySelectionModel()
        last.click(ids[19])
        last.reconcile(previous: order, current: DisplayedOrder(ids: Array(ids[0..<19]), generation: 2))
        #expect(last.focused == ids[18])

        var multi = LibrarySelectionModel()
        multi.click(ids[2])
        multi.commandClick(ids[8], displayed: order)
        multi.commandClick(ids[5], displayed: order)
        multi.reconcile(previous: order, current: DisplayedOrder(ids: ids.filter { $0 != ids[5] }, generation: 3))
        #expect(Set(multi.selected) == [ids[2], ids[8]] && multi.focused == ids[8], "prefers a surviving selected item")
    }

    @Test("Keyboard: arrows, Shift-arrows, Page Up/Down and Home/End over a 5-column grid")
    func keyboard() {
        var s = LibrarySelectionModel()
        s.move(.right, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[0], "first key press focuses the first item")
        s.move(.right, extend: false, columns: 5, visibleRows: 2, displayed: order)
        s.move(.down, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[6] && s.selected == [ids[6]])
        s.move(.right, extend: true, columns: 5, visibleRows: 2, displayed: order)
        s.move(.down, extend: true, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[12] && s.selected == Array(ids[6...12]) && s.anchor == ids[6])
        s.move(.pageDown, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[19], "clamped to the last item")
        s.move(.pageUp, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[9])
        s.move(.home, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[0])
        s.move(.up, extend: false, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.focused == ids[0], "clamped at the top")
        s.move(.end, extend: true, columns: 5, visibleRows: 2, displayed: order)
        #expect(s.selectedCount == 20)
    }

    @Test("⌘A selects every displayed item and keeps focus; open makes the item active")
    func selectAllAndOpen() {
        var s = LibrarySelectionModel()
        s.click(ids[3])
        s.selectAll(displayed: order)
        #expect(s.selectedCount == 20 && s.focused == ids[3])
        #expect(s.activateFocused() == ids[3] && s.active == ids[3])
        s.open(ids[7])
        #expect(s.active == ids[7] && s.focused == ids[7])
        s.reconcile(previous: order, current: DisplayedOrder(ids: ids.filter { $0 != ids[7] }, generation: 2))
        #expect(s.active == nil, "an active item that vanished is no longer active")
    }
}
