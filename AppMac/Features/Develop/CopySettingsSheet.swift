import Observation
import PhotoApplication
import PhotoDomain
import SwiftUI

/// The state of the settings checklist sheet (S20 brief section 2.4; ADR-051 item 5): Copy
/// Settings (⌘⇧C), Synchronize Settings (⌘⇧S) and Reset Selected Settings…. The rows come from
/// the running build's settings registry: a checkable row exists only when its operation exists
/// (no placeholder rows, document 02); a row Lightroom lists that this build cannot render would be
/// shown disabled with its reason (none since ADR-130 made Dehaze available). A group of one row (Clarity, Texture, Tone Curve…) is one
/// checkbox, as in Lightroom. The checklist defaults to everything except Crop and is remembered
/// per catalog as a UI preference.
@MainActor
@Observable
final class SettingsChecklistModel {
    enum Mode: Equatable {
        /// ⌘⇧C: the checked rows of this photo's saved settings go to the settings clipboard.
        case copy(sourceName: String)
        /// ⌘⇧S: the checked rows of the source's saved settings are assigned to `targets` photos.
        case sync(sourceName: String, targets: Int)
        /// Reset Selected Settings…: the checked rows return to each photo's import baseline.
        case reset(targets: Int)
    }

    let mode: Mode
    private(set) var checklist: SettingsChecklist
    @ObservationIgnored var onConfirm: ((Set<SettingsItemID>, SettingsChecklistMemory) -> Void)?
    @ObservationIgnored var onCancel: (() -> Void)?

    init(mode: Mode, checklist: SettingsChecklist) {
        self.mode = mode
        self.checklist = checklist
    }

    var groups: [SettingsGroup] { checklist.registry.groups }

    var title: String {
        switch mode {
        case .copy: "Copy Settings"
        case .sync: "Synchronize Settings"
        case .reset: "Reset Selected Settings"
        }
    }

    /// What the command will do, in one sentence that names its scope.
    var explanation: String {
        switch mode {
        case .copy(let name):
            "Copies the checked settings of \(name) as they are saved now. Paste Settings (⇧⌘V) assigns them; unchecked settings of the destination stay as they are."
        case .sync(let name, let targets):
            "Assigns the checked settings of \(name) to the other \(targets == 1 ? "selected photo" : "\(targets) selected photos"). "
                + "Unchecked settings stay as they are. Flags, ratings and labels are not changed. Undo in Library (⌘Z) reverts the whole sync."
        case .reset(let targets):
            "Returns the checked settings of \(targets == 1 ? "1 photo" : "\(targets) photos") to their import values. Unchecked settings stay as they are."
        }
    }

    /// "Copy" / "Synchronize 50 photos" (document 02: the scope and count on the button).
    var confirmTitle: String {
        switch mode {
        case .copy: "Copy"
        case .sync(_, let targets): targets == 1 ? "Synchronize 1 photo" : "Synchronize \(targets) photos"
        case .reset(let targets): targets == 1 ? "Reset 1 photo" : "Reset \(targets) photos"
        }
    }

    var canConfirm: Bool { !checklist.checked.isEmpty }
    var summary: String { checklist.summary + " checked" }

    func isChecked(_ id: SettingsItemID) -> Bool { checklist.isChecked(id) }
    func state(of group: SettingsGroupID) -> SettingsChecklist.GroupState { checklist.state(of: group) }
    func toggle(_ id: SettingsItemID) { checklist.toggle(id) }
    func toggle(group: SettingsGroupID) { checklist.toggle(group: group) }
    func checkAll() { checklist.checkAll() }
    func checkNone() { checklist.checkNone() }

    func confirm() {
        guard canConfirm else { return }
        onConfirm?(checklist.checked, checklist.memory)
    }

    func cancel() {
        onCancel?()
    }
}

/// The checklist sheet: grouped checkboxes with group tri-state, Check All / Check None, and a
/// confirm button that names what it does. Each control has text and a spoken state; nothing is
/// shown by color alone.
struct CopySettingsSheet: View {
    let model: SettingsChecklistModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.title)
                .font(.headline)
                .accessibilityIdentifier("settings.sheet.title")
            Text(model.explanation)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.sheet.explanation")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.groups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            if group.isSingleRow, let item = group.items.first {
                                // Lightroom shows Clarity, Texture, Tone Curve… as one checkbox.
                                SettingsCheckbox(
                                    title: item.title, state: model.isChecked(item.id) ? .on : .off,
                                    identifier: "settings.item.\(item.id.rawValue)", emphasized: true
                                ) { model.toggle(item.id) }
                            } else if group.isSingleRow, let row = group.unavailable.first {
                                SettingsUnavailableCheckbox(row: row, emphasized: true)
                            } else {
                                SettingsCheckbox(
                                    title: group.title, state: model.state(of: group.id), identifier: "settings.group.\(group.id.rawValue)",
                                    emphasized: true
                                ) { model.toggle(group: group.id) }
                                ForEach(group.items) { item in
                                    SettingsCheckbox(
                                        title: item.title, state: model.isChecked(item.id) ? .on : .off,
                                        identifier: "settings.item.\(item.id.rawValue)", emphasized: false
                                    ) { model.toggle(item.id) }
                                    .padding(.leading, 20)
                                }
                                ForEach(group.unavailable) { row in
                                    SettingsUnavailableCheckbox(row: row, emphasized: false)
                                        .padding(.leading, 20)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .frame(minHeight: 80, maxHeight: 420)
            .accessibilityIdentifier("settings.sheet.list")
            HStack(spacing: 8) {
                Button("Check All") { model.checkAll() }
                    .accessibilityIdentifier("settings.checkAll")
                Button("Check None") { model.checkNone() }
                    .accessibilityIdentifier("settings.checkNone")
                Text(model.summary)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.summary")
                    .accessibilityValue(model.summary)
                Spacer(minLength: 12)
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.cancel")
                Button(model.confirmTitle) { model.confirm() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canConfirm)
                    .help(model.canConfirm ? "" : "Check at least one setting")
                    .accessibilityIdentifier("settings.confirm")
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

/// A row Lightroom's checklist has whose operation this build cannot render (none in this build): shown
/// visibly disabled, never checked, with its reason as help and spoken text (UI honesty).
struct SettingsUnavailableCheckbox: View {
    let row: SettingsUnavailableRow
    let emphasized: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.dashed")
                .foregroundStyle(.tertiary)
            Text(row.title)
                .font(emphasized ? Theme.bodyFont.weight(.semibold) : Theme.bodyFont)
                .foregroundStyle(.tertiary)
            Text("Not available")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .help(row.reason)
        .accessibilityElement(children: .ignore)
        // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("settings.unavailable.\(row.id.rawValue)")
        .accessibilityLabel("\(row.title), not available: \(row.reason)")
        .accessibilityValue("unavailable")
    }
}

/// A checkbox with an explicit three-state glyph and a spoken value (`on`, `off`, `mixed`).
struct SettingsCheckbox: View {
    let title: String
    let state: SettingsChecklist.GroupState
    let identifier: String
    let emphasized: Bool
    let action: () -> Void

    private var glyph: String {
        switch state {
        case .on: "checkmark.square.fill"
        case .off: "square"
        case .mixed: "minus.square.fill"
        }
    }

    private var spoken: String {
        switch state {
        case .on: "checked"
        case .off: "not checked"
        case .mixed: "partly checked"
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: glyph)
                    .foregroundStyle(state == .off ? Color.secondary : Color.accentColor)
                Text(title)
                    .font(emphasized ? Theme.bodyFont.weight(.semibold) : Theme.bodyFont)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel("\(title), \(spoken)")
        .accessibilityValue(state.rawValue)
        .accessibilityAddTraits(state == .on ? [.isSelected] : [])
    }
}
