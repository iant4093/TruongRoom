import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// S22c: the sheets of New Preset… / Update with Current Settings… and Export… (attached by the
/// Presets section). Every limit of this build is said in words: which settings a preset can hold
/// and which an exported file cannot contain (the Transform today), what an export leaves out and why,
/// and that Lightroom's reading of the file is untested (ADR-049.5).
struct PresetDialogsHost: View {
    @Bindable var dialogs: PresetDialogsController

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(isPresented: editorShown) {
                PresetEditorSheet(authoring: dialogs.authoring, commit: { dialogs.commitEditor() }, cancel: { dialogs.cancelEditor() })
            }
            .sheet(item: $dialogs.exportBlocked) { blocked in
                PresetExportBlockedSheet(
                    blocked: blocked, exportSupportedOnly: { dialogs.exportSupportedOnly(blocked) }, cancel: { dialogs.cancelBlocked() }
                )
            }
            .sheet(item: $dialogs.exportDone) { done in
                PresetExportReportSheet(done: done) { dialogs.exportDone = nil }
            }
    }

    private var editorShown: Binding<Bool> {
        Binding(
            get: { dialogs.authoring.mode != nil },
            set: { shown in if !shown, dialogs.authoring.mode != nil { dialogs.cancelEditor() } }
        )
    }
}

/// New Preset… and Update with Current Settings…: name, group and the settings checklist.
struct PresetEditorSheet: View {
    @Bindable var authoring: PresetAuthoringCoordinator
    let commit: () -> Void
    let cancel: () -> Void

    private var isUpdate: Bool {
        if case .update = authoring.mode { return true }
        return false
    }

    private var groups: [(title: String, items: [PresetChecklistItem])] {
        var order: [String] = []
        var members: [String: [PresetChecklistItem]] = [:]
        for item in authoring.items {
            if members[item.groupTitle] == nil { order.append(item.groupTitle) }
            members[item.groupTitle, default: []].append(item)
        }
        return order.map { ($0, members[$0] ?? []) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isUpdate ? "Update Preset with Current Settings" : "New Develop Preset")
                .font(.headline)
                .accessibilityIdentifier("presetEditor.title")
            if case .update(let preset) = authoring.mode {
                Text("“\(preset.name)” will hold the checked settings of the open photo. Its current version is kept as an earlier version.")
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("presetEditor.updateNote")
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("Name")
                        TextField("Preset name", text: $authoring.name)
                            .accessibilityIdentifier("presetEditor.name")
                    }
                    GridRow {
                        Text("Group")
                        TextField("User Presets", text: $authoring.group)
                            .accessibilityIdentifier("presetEditor.group")
                    }
                }
                .font(Theme.secondaryFont)
            }
            HStack {
                Text("Settings")
                    .font(Theme.secondaryFont.weight(.medium))
                Spacer()
                Button("Check All") { authoring.checkAll() }
                    .accessibilityIdentifier("presetEditor.checkAll")
                Button("Check None") { authoring.checkNone() }
                    .accessibilityIdentifier("presetEditor.checkNone")
            }
            .buttonStyle(.link)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(groups, id: \.title) { group in
                        Text(group.title)
                            .font(Theme.secondaryFont)
                            .foregroundStyle(.secondary)
                        ForEach(group.items) { item in
                            Toggle(item.title, isOn: binding(item.id))
                                .toggleStyle(.checkbox)
                                .padding(.leading, 12)
                                .accessibilityIdentifier("presetEditor.item." + item.id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 80, maxHeight: 320)
            .accessibilityIdentifier("presetEditor.list")
            Text(note)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetEditor.note")
                .accessibilityValue(note)
            if let error = authoring.draftError {
                Text(error)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("presetEditor.error")
                    .accessibilityValue(error)
            }
            HStack {
                if authoring.isCommitting {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(authoring.isCommitting)
                    .accessibilityIdentifier("presetEditor.cancel")
                Button(isUpdate ? "Update" : "Create", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(authoring.commitBlockedReason != nil)
                    .help(authoring.commitBlockedReason ?? "")
                    .accessibilityIdentifier("presetEditor.commit")
                    .accessibilityValue(authoring.commitBlockedReason ?? "ready")
            }
        }
        .padding(16)
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetEditor.sheet")
    }

    /// The honest limits of this build, in words (INT-3: every row but Crop can be saved; the rows an
    /// export cannot write are named).
    private var note: String {
        let lead = "Taken from the open photo's current settings. A preset can hold the settings listed above "
            + "(Lightroom presets have no crop); other tools' settings appear here when those tools arrive."
        let unexportable = authoring.unexportableItemTitles
        if authoring.exportableSettingTitles.isEmpty {
            return lead + " An exported Lightroom-format file cannot contain any of them in this build."
        }
        if unexportable.isEmpty { return lead + " An exported Lightroom-format file can contain all of them." }
        return lead + " An exported Lightroom-format file can contain all of them except: \(unexportable.joined(separator: ", "))."
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { authoring.checked.contains(id) },
            set: { on in
                if on { authoring.checked.insert(id) } else { authoring.checked.remove(id) }
            }
        )
    }
}

/// The default export stopped: what would be left out, by name and reason (document 32).
struct PresetExportBlockedSheet: View {
    let blocked: PresetDialogsController.ExportBlocked
    let exportSupportedOnly: () -> Void
    let cancel: () -> Void

    private var report: PresetExportReport { blocked.report }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("“\(blocked.preset.name)” can't be exported completely")
                .font(.headline)
            Text(report.written.isEmpty
                ? "Nothing in this preset can be written in Lightroom's format by this build, so it can't be exported."
                : "These settings can't be written in Lightroom's format by this build, so the export stopped. Nothing was saved.")
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetExportBlocked.summary")
                .accessibilityValue("written=\(report.written.count) omitted=\(report.omitted.count)")
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.omitted) { omission in
                        Text("\(omission.setting): \(omission.reason)")
                            .accessibilityIdentifier("presetExportBlocked.omitted." + omission.path)
                    }
                    ForEach(report.notes, id: \.self) { note in Text(note) }
                }
                .font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 80, maxHeight: 240)
            if !report.written.isEmpty {
                Text("Export Supported Settings Only writes: " + report.written.map(\.setting).joined(separator: ", ") + ".")
                    .font(Theme.secondaryFont)
                    .accessibilityIdentifier("presetExportBlocked.writable")
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("presetExportBlocked.cancel")
                Button("Export Supported Settings Only…", action: exportSupportedOnly)
                    .disabled(report.written.isEmpty)
                    .accessibilityIdentifier("presetExportBlocked.supportedOnly")
            }
        }
        .padding(16)
        .frame(width: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetExportBlocked.sheet")
    }
}

/// The export report: the file, what was written, what was left out, and the limits.
struct PresetExportReportSheet: View {
    let done: PresetDialogsController.ExportDone
    let close: () -> Void

    private var report: PresetExportReport { done.report }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(report.headline)
                .font(.headline)
                .accessibilityIdentifier("presetExportReport.headline")
                .accessibilityValue(report.headline)
            Text("“\(done.preset.name)” saved as \(done.fileName)")
                .font(Theme.secondaryFont)
                .accessibilityIdentifier("presetExportReport.file")
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.written) { field in
                        Text("Written: \(field.name) = \(field.lexical) (\(field.setting))")
                            .accessibilityIdentifier("presetExportReport.written." + field.rowID)
                    }
                    ForEach(report.omitted) { omission in
                        Text("Left out: \(omission.setting): \(omission.reason)")
                            .accessibilityIdentifier("presetExportReport.omitted." + omission.path)
                    }
                    ForEach(report.notes, id: \.self) { note in Text(note) }
                }
                .font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 60, maxHeight: 220)
            Text("The file uses Lightroom's preset format and holds only settings TruongRoom maps. Whether Lightroom reads it the same way "
                + "has not been tested (no Lightroom runs for presets).")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetExportReport.disclaimer")
            HStack {
                Spacer()
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("presetExportReport.done")
            }
        }
        .padding(16)
        .frame(width: 520)
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("presetExportReport.sheet")
                .accessibilityValue(
                    "verbatim=\(report.verbatim) mode=\(report.mode.rawValue) written=\(report.written.map(\.rowID).joined(separator: ",")) "
                        + "omitted=\(report.omitted.count)"
                )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetExportReport.sheet.group")
    }
}
