import PhotoApplication
import PhotoDomain
import SwiftUI

/// Left column, below the draft (S21 brief 5.6; Lightroom keeps export presets on the left of
/// its dialog): a collapsible **Export Presets** list with a checkbox per preset. Checked presets
/// are exported together, one configuration each; clicking a name loads it into the panel. The
/// context menu has Update with Current Settings, Rename…, Duplicate, Delete… and Reveal in
/// Finder. A file that couldn't be read is shown as such, with Reveal in Finder only (it is never
/// deleted or rewritten).
struct ExportPresetList: View {
    @Bindable var export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Button {
                export.presetsExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: export.presetsExpanded ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    Text("Export Presets").font(Theme.sectionHeaderFont)
                    Spacer(minLength: 0)
                    if !export.checkedPresets.isEmpty {
                        Text("\(export.checkedPresets.count) checked").font(Theme.secondaryFont).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .frame(height: LayoutMetrics.sectionHeaderHeight)
            .accessibilityIdentifier("export.presets.header")
            .accessibilityValue("expanded=\(String(export.presetsExpanded)) checked=\(export.checkedPresets.count) count=\(export.presetEntries.count)")
            if export.presetsExpanded {
                if export.presetLibrary == nil {
                    Text("Presets are not available in this launch.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 8)
                } else if export.presetEntries.isEmpty {
                    Text("No presets yet. Choose settings, then Save as Preset… at the bottom of the panel.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.bottom, 8)
                        .accessibilityIdentifier("export.presets.empty")
                } else {
                    ScrollView {
                        // A plain VStack: every row exists (and is reachable by VoiceOver and the
                        // UI tests) even when the list scrolls; the preset count is bounded.
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(export.presetEntries.enumerated()), id: \.element.id) { index, entry in
                                ExportPresetRow(export: export, entry: entry, index: index)
                            }
                        }
                    }
                    .frame(maxHeight: 280)
                    .accessibilityIdentifier("export.presets.list")
                }
                if let message = export.presetMessage {
                    Text(message)
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .accessibilityIdentifier("export.presets.message")
                        .accessibilityValue(message)
                }
            }
        }
        .confirmationDialog(
            "Delete the preset “\(export.presetDeletion?.preset?.name ?? "")”?",
            isPresented: Binding(get: { export.presetDeletion != nil }, set: { if !$0 { export.presetDeletion = nil } })
        ) {
            Button("Delete", role: .destructive) { export.confirmDeletePreset() }
                .accessibilityIdentifier("export.presetDelete.confirm")
            Button("Cancel", role: .cancel) { export.presetDeletion = nil }
                .accessibilityIdentifier("export.presetDelete.cancel")
        } message: {
            Text("The preset file is removed. Exports already queued or finished with it are not changed.")
        }
    }
}

private struct ExportPresetRow: View {
    let export: ExportController
    let entry: ExportPresetEntry
    let index: Int

    var body: some View {
        HStack(spacing: 6) {
            switch entry {
            case .preset(let preset, _):
                Toggle("", isOn: Binding(get: { export.isChecked(preset.id) }, set: { export.setChecked(preset.id, $0) }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .help("Export with this preset too")
                    .accessibilityLabel("Export with \(preset.name)")
                    .accessibilityIdentifier("export.preset.\(index).check")
                Button {
                    export.loadPreset(preset)
                } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(preset.name).font(Theme.bodyFont).lineLimit(1).truncationMode(.middle)
                        Text(subtitle(preset)).font(Theme.secondaryFont).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Load into the panel")
                .accessibilityIdentifier("export.preset.\(index).load")
                .contextMenu {
                    Button("Update with Current Settings") { export.updatePreset(preset) }
                        .accessibilityIdentifier("export.preset.\(index).update")
                    Button("Rename…") { export.beginRename(preset) }
                        .accessibilityIdentifier("export.preset.\(index).rename")
                    Button("Duplicate") { export.duplicatePreset(preset) }
                        .accessibilityIdentifier("export.preset.\(index).duplicate")
                    Button("Delete…") { export.presetDeletion = entry }
                        .accessibilityIdentifier("export.preset.\(index).delete")
                    Divider()
                    Button("Reveal in Finder") { export.revealPreset(entry) }
                        .accessibilityIdentifier("export.preset.\(index).reveal")
                }
            case .unreadable(let fileName, let reason, _):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(fileName).font(Theme.bodyFont).lineLimit(1).truncationMode(.middle)
                    Text("Couldn't be read: \(reason)").font(Theme.secondaryFont).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("Reveal") { export.revealPreset(entry) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("export.preset.\(index).reveal")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(export.loadedPresetID != nil && export.loadedPresetID == entry.preset?.id ? Color.accentColor.opacity(0.12) : .clear)
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("export.preset.\(index)")
                .accessibilityValue(export.accessibilityValue(entry))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.preset.\(index).group")
    }

    private func subtitle(_ preset: ExportPreset) -> String {
        var parts: [String] = []
        if let group = preset.group { parts.append(group) }
        parts.append("\(preset.settings.format.title) \(preset.settings.bitDepth)-bit")
        parts.append(preset.destination.mode == .specific ? (preset.destination.folder?.displayName ?? "no folder") : preset.destination.mode.title)
        return parts.joined(separator: " · ")
    }
}

/// Save as Preset… and Rename…: a name (unique after NFC and case folding) and an optional group.
struct ExportPresetSheet: View {
    let export: ExportController
    let request: ExportPresetSheetRequest
    @State private var name = ""
    @State private var group = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.kind == .saveAs ? "Save as Preset" : "Rename Preset").font(Theme.bodyFont.weight(.semibold))
            if request.kind == .saveAs {
                Text("Saves the current destination, naming, format, size, sharpening and metadata choices. Presets are shared by every catalog.")
                    .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Preset name", text: $name)
                .accessibilityIdentifier("export.presetSheet.name")
            if request.kind == .saveAs {
                TextField("Group (optional)", text: $group)
                    .accessibilityIdentifier("export.presetSheet.group")
            }
            HStack {
                Button("Cancel") { export.presetSheet = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("export.presetSheet.cancel")
                Spacer()
                Button(request.kind == .saveAs ? "Save" : "Rename") { export.finishPresetSheet(name: name, group: group) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("export.presetSheet.save")
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            name = request.initialName
            group = request.initialGroup
        }
        // As every sheet root: contain the children first, or SwiftUI gives every child the root's identifier and
        // the sheet's controls cannot be found (S21d campaign; the watermark sheet's aaa9b243).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.presetSheet")
    }
}
