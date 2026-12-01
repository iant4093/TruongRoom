import Foundation
import PhotoDomain
import Testing

/// S20b domain values: the History panel's row states, the new command kinds and snapshot names.
@Suite("S20b domain: history rows, command kinds, snapshot names")
struct S20bDomainTests {
    @Test("Command kinds: the history move, its step, snapshot rename and update are known; none is a history action")
    func commandKinds() {
        #expect(EditCommandKind.historyMove == "edit.historyMove" && EditCommandKind.historyMoveStep == "edit.historyMove.step")
        #expect(EditCommandKind.snapshotRename == "snapshot.rename" && EditCommandKind.snapshotUpdate == "snapshot.update")
        #expect(EditCommandKind.all.isSuperset(of: ["edit.historyMove", "edit.historyMove.step", "snapshot.rename", "snapshot.update"]))
        // A history move records plain undo/redo events: no new `history_events.action`.
        #expect(Set(HistoryAction.allCases.map(\.rawValue)) == ["import", "edit", "undo", "redo", "recover", "snapshot.apply", "metadata", "variant.create"])
        #expect(HistoryLabels.importBaseline == "Import")
    }

    @Test("Row states: names, distances and equality")
    func rowStates() {
        #expect(HistoryRowState.current.name == "current" && HistoryRowState.current.distance == 0)
        #expect(HistoryRowState.undone(redoSteps: 3).name == "undone" && HistoryRowState.undone(redoSteps: 3).distance == 3)
        #expect(HistoryRowState.past(undoSteps: 4).name == "past" && HistoryRowState.past(undoSteps: 4).distance == 4)
        #expect(HistoryRowState.past(undoSteps: 1) != HistoryRowState.undone(redoSteps: 1))
    }

    @Test("A row knows its creating action; an action of a newer build is kept as text; Recovered is its own kind")
    func rows() throws {
        let digest = try SHA256Digest(bytes: Data(repeating: 7, count: 32))
        func row(_ action: String, _ label: String) throws -> HistoryRow {
            HistoryRow(revisionID: RevisionID(), parentRevisionID: nil, sequence: try CommandSequence(1), actionName: action, label: label,
                       state: .current, recipeHash: digest)
        }
        let recovered = try row("recover", HistoryLabels.recovered("Exposure"))
        let one = try row("edit", "Exposure")
        let rating = try row("metadata", "Rating 3 Stars")
        let newer = try row("develop.paste", "Paste Settings")
        #expect(recovered.isRecovered && recovered.action == .recover)
        #expect(one.action == .edit && !one.isRecovered)
        #expect(rating.action == .metadata)
        #expect(newer.action == nil && newer.actionName == "develop.paste", "an unknown action is not a failure")
        #expect(one.id == one.revisionID && one.metadata == .unmarked && one.recipe == nil)
    }

    @Test("Limits: 200 rows per page, at most 500; moves of at most 5,000 steps; small recipes only")
    func limits() {
        #expect(HistoryPanelLimits.pageSize == 200 && HistoryPanelLimits.maximumPageSize == 500)
        #expect(HistoryPanelLimits.maximumUndoneRows == 500 && HistoryPanelLimits.maximumMoveSteps == 5_000)
        #expect(HistoryPanelLimits.maximumRowRecipeBytes == 16_384)
    }

    @Test("Snapshot names: trimmed, 1…256 UTF-8 bytes; the default is the local date and time")
    func snapshotNames() throws {
        #expect(SnapshotNames.normalized("  Warm \n") == "Warm")
        #expect(SnapshotNames.normalized("") == nil && SnapshotNames.normalized(" \t\n") == nil)
        #expect(SnapshotNames.normalized(String(repeating: "a", count: 256)) != nil)
        #expect(SnapshotNames.normalized(String(repeating: "a", count: 257)) == nil)
        // 86 three-byte characters are 258 bytes: too long although only 86 characters.
        #expect(SnapshotNames.normalized(String(repeating: "日", count: 86)) == nil)
        #expect(SnapshotNames.normalized(String(repeating: "日", count: 85)) != nil)
        let utc = try #require(TimeZone(identifier: "UTC"))
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        // 2026-10-02 05:07:09 UTC.
        let date = Date(timeIntervalSince1970: 1_790_917_629)
        #expect(SnapshotNames.defaultName(at: date, timeZone: utc) == "2026-10-02 05.07.09")
        #expect(SnapshotNames.defaultName(at: date, timeZone: tokyo) == "2026-10-02 14.07.09")
        #expect(SnapshotNames.normalized(SnapshotNames.defaultName(at: date, timeZone: utc)) != nil)
    }

    @Test("Panel order: by name in natural order, case-insensitive; ties by sequence")
    func snapshotOrder() {
        struct Item: Equatable {
            let name: String
            let sequence: Int64
        }
        let items = [Item(name: "Look 10", sequence: 1), Item(name: "look 2", sequence: 2), Item(name: "Warm", sequence: 9),
                     Item(name: "Look 2", sequence: 5), Item(name: "B&W", sequence: 7), Item(name: "warm", sequence: 3)]
        let sorted = SnapshotNames.sorted(items, name: \.name, sequence: \.sequence)
        #expect(sorted.map(\.sequence) == [7, 2, 5, 1, 3, 9], "\(sorted.map(\.name))")
    }
}
