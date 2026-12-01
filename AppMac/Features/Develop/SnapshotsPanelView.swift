import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The Snapshots panel of Develop's left column (documents 02/33; S20 brief section 3.2), above
/// History. A snapshot is a named pin of one set of develop settings of the photo.
///
/// - **Create:** the "+" button or ⌘N (a sheet asks for the name; the default is the date and time).
/// - **Apply:** a click, Return on the focused row, or the context menu. It adds one history
///   step, "Apply Snapshot X", which ⌘Z undoes; the flag, rating and label are not changed.
/// - **Rename:** a double-click, or the context menu; Return commits, Escape or leaving the field cancels.
/// - **Update with Current Settings** and **Delete…** in the context menu; Delete (⌫ on the
///   focused row too) asks first, because snapshot commands are on no undo list. Deleting a
///   snapshot never deletes history.
///
/// Rows are sorted by name in natural order. Every action is also an accessibility action of
/// its row, and nothing is shown by color alone.
struct SnapshotsPanelView: View {
    let develop: DevelopController
    @State private var renaming: SnapshotID?
    @State private var draft = ""
    @FocusState private var renameFocused: Bool

    var body: some View {
        let panel = develop.historyPanel
        // The save state is read so the panel re-evaluates what is allowed after every command.
        let _ = develop.saveStateValue
        let blocked = develop.historyBlockedReason
        VStack(alignment: .leading, spacing: 0) {
            header(blocked: blocked)
            if develop.activeVariant == nil {
                PanelNote(text: "Open a photo to see its snapshots", identifier: "develop.snapshots.note")
            } else if let error = panel.snapshotsError {
                PanelNote(text: error, identifier: "develop.snapshots.note")
            } else if panel.snapshots.isEmpty {
                PanelNote(text: "No snapshots. ⌘N saves the current settings under a name.", identifier: "develop.snapshots.note")
            } else {
                ForEach(Array(panel.snapshots.enumerated()), id: \.element.snapshotID) { index, snapshot in
                    if renaming == snapshot.snapshotID {
                        renameField(snapshot)
                    } else {
                        row(snapshot, index: index, blocked: blocked)
                    }
                }
                .padding(.bottom, 4)
            }
            Divider()
        }
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("develop.snapshots")
                .accessibilityLabel("Snapshots")
                .accessibilityValue(panel.snapshotsAccessibilityValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.snapshots.group")
        .accessibilityLabel("Snapshots")
    }

    private func header(blocked: String?) -> some View {
        HStack {
            Text("Snapshots")
                .font(Theme.sectionHeaderFont)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("develop.snapshots.status")
                .accessibilityValue(develop.historyPanel.snapshotsAccessibilityValue)
            Spacer(minLength: 0)
            Button {
                develop.newSnapshot()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(!develop.canCreateSnapshot)
            .help(develop.canCreateSnapshot ? "New Snapshot… (⌘N)" : (blocked ?? "The photo is still opening"))
            .accessibilityIdentifier("develop.snapshots.add")
            .accessibilityLabel("New Snapshot")
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
    }

    private func row(_ snapshot: SnapshotRecord, index: Int, blocked: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "camera")
                .frame(width: 16)
            Text(snapshot.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(Theme.secondaryFont)
        .padding(.horizontal, 12)
        .frame(height: 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // A double-click renames and must not apply first: the single click waits for it to fail.
        .gesture(
            TapGesture(count: 2).onEnded { beginRename(snapshot) }
                .exclusively(before: TapGesture(count: 1).onEnded { develop.applySnapshot(snapshot) })
        )
        .contextMenu {
            Button("Apply") { develop.applySnapshot(snapshot) }
            Button("Rename…") { beginRename(snapshot) }
            Button("Update with Current Settings") { develop.updateSnapshot(snapshot) }
            // S20d: compare with this snapshot (session UI state; no history, no edit).
            Button("Set as Before") {
                develop.beforeAfter.setBefore(.snapshot(revision: snapshot.revisionID, name: snapshot.name), for: snapshot.variantID,
                                              source: "snapshotMenu")
            }
            // Batch B1-H: disabled while the crop tool is open (its help says why).
            .disabled(develop.beforeAfter.setAsBeforeBlockedReason != nil)
            .help(develop.beforeAfter.setAsBeforeBlockedReason ?? "Compare the photo with this snapshot")
            Divider()
            Button("Delete…", role: .destructive) { develop.requestDeleteSnapshot(snapshot) }
        }
        .focusable()
        .onKeyPress(.return) {
            develop.applySnapshot(snapshot)
            return .handled
        }
        .onDeleteCommand { develop.requestDeleteSnapshot(snapshot) }
        .disabled(blocked != nil)
        .help(blocked ?? "Click to apply “\(snapshot.name)” as a new history step (⌘Z undoes it). Double-click to rename.")
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("develop.snapshots.row.\(index)")
        .accessibilityLabel("Snapshot \(snapshot.name)")
        .accessibilityValue("snapshot=\(snapshot.snapshotID) rev=\(snapshot.revisionID)" as String)
        .accessibilityHint(blocked ?? "Applies this snapshot's settings as a new history step")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { develop.applySnapshot(snapshot) }
        .accessibilityAction(named: "Rename") { beginRename(snapshot) }
        .accessibilityAction(named: "Update with Current Settings") { develop.updateSnapshot(snapshot) }
        .accessibilityAction(named: "Delete") { develop.requestDeleteSnapshot(snapshot) }
    }

    private func renameField(_ snapshot: SnapshotRecord) -> some View {
        TextField("Snapshot name", text: $draft)
            .textFieldStyle(.roundedBorder)
            .font(Theme.secondaryFont)
            .focused($renameFocused)
            .onSubmit { commitRename(snapshot) }
            .onExitCommand { renaming = nil }
            .onChange(of: renameFocused) { _, focused in
                // Leaving the field without Return cancels (nothing is renamed by accident).
                if !focused { renaming = nil }
            }
            .padding(.horizontal, 12)
            .frame(height: 24)
            .onAppear { renameFocused = true }
            .accessibilityIdentifier("develop.snapshots.renameField")
            .accessibilityLabel("Snapshot name")
    }

    private func beginRename(_ snapshot: SnapshotRecord) {
        guard develop.historyBlockedReason == nil else { return }
        draft = snapshot.name
        renaming = snapshot.snapshotID
    }

    private func commitRename(_ snapshot: SnapshotRecord) {
        // An invalid name (empty, or longer than 256 bytes) keeps the field open.
        guard SnapshotNames.normalized(draft) != nil else { return NSSound.beep() }
        develop.renameSnapshot(snapshot, to: draft)
        renaming = nil
    }
}
