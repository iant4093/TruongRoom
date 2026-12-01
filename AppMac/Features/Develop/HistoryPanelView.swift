import PhotoApplication
import PhotoDomain
import SwiftUI

/// The History panel of Develop's left column (documents 02/33; S20 brief section 3.1; ADR-051
/// item 2). It lists the active photo's **persisted** history, newest at the top: the undone
/// steps (dimmed, with their own marker), the current step, then the older steps of the head's
/// path down to the import. A click on a step moves the photo there as repeated ⌘Z or ⇧⌘Z would
/// (one command). Each row has a glyph for what it is and says so in its accessibility label:
/// nothing is told by color or brightness alone. A step restored after a crash is labeled
/// "Recovered …" with its own glyph.
///
/// Rows load 200 at a time; the next page loads when the last row appears. Abandoned branches
/// are kept in the catalog but not listed here (a snapshot keeps them reachable).
struct HistoryPanelView: View {
    let develop: DevelopController

    var body: some View {
        let panel = develop.historyPanel
        // The save state is read so the panel re-evaluates what is allowed after every command.
        let _ = develop.saveStateValue
        let blocked = develop.historyBlockedReason
        VStack(alignment: .leading, spacing: 0) {
            // The header carries the panel's state as its accessibility value
            // (`variant=… gen=… head=… rows=… undone=… hidden=… more=… loading=…`).
            PanelSectionHeader(title: "History")
                .accessibilityIdentifier("develop.history.status")
                .accessibilityValue(panel.accessibilityValue)
            if develop.activeVariant == nil {
                PanelNote(text: "Open a photo to see its history", identifier: "develop.history.note")
            } else if let error = panel.loadError {
                PanelNote(text: error, identifier: "develop.history.note")
            } else if panel.rows.isEmpty {
                PanelNote(text: panel.isLoading ? "Reading this photo's history…" : "This photo has no history to show",
                          identifier: "develop.history.note")
            } else {
                if panel.hiddenUndoneCount > 0 {
                    PanelNote(text: "\(panel.hiddenUndoneCount) more undone steps are not listed; ⇧⌘Z reaches them",
                              identifier: "develop.history.hiddenUndone")
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(panel.rows.enumerated()), id: \.element.id) { index, row in
                        HistoryRowView(row: row, index: index, blockedReason: blocked) {
                            develop.moveHistory(to: row)
                        }
                        .contextMenu {
                            Button("Create Snapshot from This Step…") { develop.newSnapshot(pinning: row.revisionID) }
                                .disabled(!develop.canCreateSnapshot)
                            // S20a: that step's settings go to the settings clipboard (Paste Settings ⇧⌘V assigns them).
                            Button("Copy Step Settings") { develop.syncSettings?.copyStepSettings(revision: row.revisionID) }
                                .disabled(develop.syncSettings == nil || develop.activeVariant == nil)
                            // S20d: compare with this step (session UI state; no history, no edit).
                            Button("Set as Before") {
                                if let variant = develop.activeVariant {
                                    develop.beforeAfter.setBefore(.historyStep(revision: row.revisionID, label: row.label), for: variant,
                                                                  source: "historyMenu")
                                }
                            }
                            // Batch B1-H: disabled while the crop tool is open (its help says why).
                            .disabled(develop.beforeAfter.setAsBeforeBlockedReason != nil)
                            .help(develop.beforeAfter.setAsBeforeBlockedReason ?? "Compare the photo with this step")
                        }
                        .onAppear {
                            if index == panel.rows.count - 1 { panel.loadMore() }
                        }
                    }
                }
                if panel.hasMore {
                    PanelNote(text: "Loading older steps…", identifier: "develop.history.more")
                }
            }
            // S23b: under the "Imported from Lightroom" step, the read-only Lightroom steps.
            if let lightroom = develop.lightroomHistory, develop.activeVariant != nil {
                LightroomHistoryGroupView(model: lightroom)
            }
            Divider()
        }
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("develop.history")
                .accessibilityLabel("History")
                .accessibilityValue(panel.accessibilityValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.history.group")
        .accessibilityLabel("History")
    }
}

/// One history step: marker (current or undone), kind glyph, label, value.
struct HistoryRowView: View {
    /// SF Symbols of the two markers (the hosted tests check that every symbol exists).
    static let currentMarker = "arrowtriangle.right.fill"
    static let undoneMarker = "circle.dotted"

    let row: HistoryPanelRow
    let index: Int
    let blockedReason: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                marker
                    .frame(width: 10)
                Image(systemName: Self.glyph(row.kind))
                    .frame(width: 16)
                Text(row.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !row.valueText.isEmpty {
                    Text(row.valueText)
                        .monospacedDigit()
                }
            }
            .font(Theme.secondaryFont)
            .opacity(row.isUndone ? 0.5 : 1)
            .padding(.horizontal, 12)
            .frame(height: 22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(row.isCurrent ? Color.accentColor.opacity(0.25) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(blockedReason != nil)
        .help(blockedReason ?? helpText)
        .accessibilityIdentifier("develop.history.row.\(index)")
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.accessibilityValue)
        .accessibilityHint(blockedReason ?? row.actionHint)
        .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
    }

    /// The current step has a filled pointer; an undone step a dotted ring (in addition to
    /// being dimmed); an older step nothing.
    @ViewBuilder private var marker: some View {
        if row.isCurrent {
            Image(systemName: Self.currentMarker)
                .font(.system(size: 8))
        } else if row.isUndone {
            Image(systemName: Self.undoneMarker)
                .font(.system(size: 9))
        } else {
            Color.clear
        }
    }

    private var helpText: String {
        row.kind == .recovered
            ? "Restored after TruongRoom quit unexpectedly; ⌘Z removes it. \(row.actionHint)"
            : row.actionHint
    }

    static func glyph(_ kind: HistoryRowKind) -> String {
        switch kind {
        case .importBaseline: "square.and.arrow.down"
        case .edit: "slider.horizontal.3"
        case .metadata: "tag"
        case .snapshotApply: "camera"
        case .recovered: "arrow.uturn.backward.circle"
        case .virtualCopy: "plus.square.on.square"
        case .other: "circle"
        }
    }
}

/// A secondary line inside a panel section (an empty state or a note).
struct PanelNote: View {
    let text: String
    let identifier: String

    var body: some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}
