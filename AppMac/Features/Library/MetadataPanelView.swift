import PhotoApplication
import PhotoDomain
import SwiftUI

/// Metadata (S19c; S19 brief section 4): a template popup, then Title, Caption, Creator,
/// Copyright, Sublocation, City, State and Country for the selection.
///
/// - A field shows the one value every selected photo has, or the placeholder "‹mixed›".
/// - A value the catalog has not set is the file's own, shown in secondary color with "from
///   file"; typing replaces it in the catalog only (the original file is never changed).
/// - Return, or leaving the field, commits one step for the photos that were selected when
///   editing began ("Caption (20 Photos)" in Edit ▸ Undo); Escape drops the typed text.
/// - While a field has focus, plain keys type text and never rate, flag or switch workspaces.
///
/// The camera's facts (file, capture time, camera, lens, size) are the Quick Info rows above;
/// they are read-only and not repeated here.
struct MetadataPanelView: View {
    let panel: MetadataPanelController
    /// The save state: a change of it ends a field's "Saving…".
    let edits: DurableEditController
    @FocusState private var focusedField: DescriptiveField?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Metadata")
            VStack(alignment: .leading, spacing: 8) {
                if let reason = panel.blockedReason {
                    Text(reason)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("metadata.blocked")
                        .accessibilityValue(reason)
                } else if panel.selectionCount == 0 {
                    Text("No photo selected")
                        .foregroundStyle(.secondary)
                } else if panel.selectionCount > 1 {
                    Text("Changes apply to all \(panel.selectionCount) selected photos")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("metadata.scope")
                        .accessibilityValue("\(panel.selectionCount)")
                }
                templateRow
                ForEach(panel.rows) { row in
                    MetadataFieldRowView(panel: panel, row: row, focus: $focusedField)
                }
            }
            .font(Theme.secondaryFont)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            // The panel's state for UI tests and VoiceOver, without visible text.
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("metadata.summary")
                .accessibilityLabel("Metadata panel state")
                .accessibilityValue(panel.accessibilitySummary)
            Divider()
        }
        .onChange(of: focusedField) { old, new in
            if let old { panel.commit(old) }
            if let new { panel.beginEditing(new) }
        }
        .onChange(of: edits.saveState) { _, _ in
            panel.saveStateChanged()
        }
        .sheet(isPresented: Binding(get: { panel.templateSheetShown }, set: { panel.templateSheetShown = $0 })) {
            MetadataTemplateSheet(panel: panel)
        }
    }

    private var templateRow: some View {
        HStack(spacing: 6) {
            Picker("Template", selection: Binding(get: { panel.selectedTemplateID }, set: { panel.selectedTemplateID = $0 })) {
                Text(panel.templates.isEmpty ? "No templates" : "Choose a template").tag(nil as MetadataTemplateID?)
                ForEach(panel.templates) { template in
                    Text(template.name).tag(Optional(template.id))
                }
            }
            .labelsHidden()
            .disabled(panel.templates.isEmpty)
            .accessibilityIdentifier("metadata.template.popup")
            .accessibilityLabel("Metadata template")
            Button("Apply") { panel.applySelectedTemplate() }
                .disabled(!panel.canEdit || panel.selectedTemplate == nil)
                .help("Set the template's fields and add its keywords on the selected photos (one step)")
                .accessibilityIdentifier("metadata.template.apply")
            Button("Edit…") { panel.templateSheetShown = true }
                .disabled(panel.blockedReason != nil)
                .accessibilityIdentifier("metadata.template.edit")
        }
    }
}

struct MetadataFieldRowView: View {
    let panel: MetadataPanelController
    let row: MetadataPanelModel.FieldRow
    var focus: FocusState<DescriptiveField?>.Binding

    var body: some View {
        let field = row.field
        let edited = panel.drafts[field] != nil
        let saving = panel.savingFields.contains(field)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(field.displayName).foregroundStyle(.secondary)
                if row.isFromFile, !edited {
                    Text("from file").foregroundStyle(.tertiary)
                }
                if saving {
                    Text("Saving…").foregroundStyle(.tertiary)
                }
            }
            // Lease 12 / ADR-129: the field's own menu is on its label row only. A right-click in an editable text field
            // shows the system text menu (Cut/Copy/Paste…) on macOS, so a menu on the TextField would never open.
            .contentShape(Rectangle())
            .contextMenu { MetadataFieldMenu(panel: panel, field: field) }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("metadata.label.\(field.rawValue)")
            MetadataFieldEditor(
                field: field,
                text: Binding(get: { panel.shownText(row) }, set: { panel.setDraft(field, $0) }),
                prompt: row.placeholder,
                dimmed: row.isFromFile && !edited,
                enabled: panel.canEdit,
                focus: focus,
                onSubmit: { panel.commit(field) },
                onCancel: { panel.cancelEditing(field) }
            )
            // What the field stands for, never by color alone: "mixed", "from file: …", the text
            // or "empty", with "(saving)" until the change is acknowledged.
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("metadata.state.\(field.rawValue)")
                .accessibilityLabel("\(field.displayName) state")
                .accessibilityValue(row.accessibilityValue + (saving ? " (saving)" : ""))
        }
    }
}

/// A metadata field's text editor (`metadata.field.<name>`). Separate from its row so the hosted
/// check (S19cMetadataIntegrationTests) clicks this exact view enabled, without a catalog.
struct MetadataFieldEditor: View {
    let field: DescriptiveField
    let text: Binding<String>
    let prompt: String
    /// The file's own value, not the catalog's: secondary color (the row also says "from file").
    let dimmed: Bool
    let enabled: Bool
    var focus: FocusState<DescriptiveField?>.Binding
    let onSubmit: () -> Void
    let onCancel: () -> Void

    var body: some View {
        textField
            .textFieldStyle(.roundedBorder)
            .foregroundStyle(dimmed ? .secondary : .primary)
            .focused(focus, equals: field)
            .writingToolsBehavior(.disabled)
            .disabled(!enabled)
            .onSubmit(onSubmit)
            .onExitCommand {
                onCancel()
                focus.wrappedValue = nil
            }
            // ADR-129 (campaign S19c: a click never gave the Title field the keyboard): the field's menu is on its
            // label row only (a right-click in an editable field shows the system text menu anyway), so the field is
            // configured exactly as the Keywording field, which takes focus on click.
            .accessibilityIdentifier("metadata.field.\(field.rawValue)")
            .accessibilityLabel(field.displayName)
    }

    /// Lightroom's Title and the other fields are single-line: the plain initializer, as the Keywording field. Only
    /// the Caption takes line breaks and grows to four lines.
    @ViewBuilder private var textField: some View {
        if field.allowsLineBreaks {
            TextField(field.displayName, text: text, prompt: Text(prompt), axis: .vertical)
                .lineLimit(1...4)
        } else {
            TextField(field.displayName, text: text, prompt: Text(prompt))
        }
    }
}

/// A metadata field's menu: Clear (explicitly empty) and Use the File's Value (the catalog holds none again).
struct MetadataFieldMenu: View {
    let panel: MetadataPanelController
    let field: DescriptiveField

    var body: some View {
        Button("Clear \(field.displayName)") { panel.clear(field) }
        Button("Use the File's Value") { panel.revertToFile(field) }
    }
}

/// Metadata Templates (S19c; S19 brief section 4): create, change and delete templates. A
/// template sets the checked fields (a checked field left empty sets that field explicitly
/// empty) and adds its keywords; fields that are not checked are left alone on the photos.
/// Saving or deleting a template changes no photo; applying one is done from the panel.
struct MetadataTemplateSheet: View {
    let panel: MetadataPanelController
    @State private var selected: MetadataTemplateID?
    @State private var name = ""
    @State private var included: Set<DescriptiveField> = []
    @State private var values: [DescriptiveField: String] = [:]
    @State private var keywordText = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Metadata Templates").font(Theme.bodyFont.weight(.semibold))
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    List(selection: Binding(get: { selected }, set: { select($0) })) {
                        ForEach(panel.templates) { template in
                            Text(template.name)
                                .tag(Optional(template.id))
                                .accessibilityIdentifier("templates.list.\(template.name)")
                        }
                    }
                    .frame(width: 170, height: 260)
                    .accessibilityIdentifier("templates.list")
                    Button("New Template") { select(nil) }
                        .accessibilityIdentifier("templates.new")
                }
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Name", text: $name, prompt: Text("Template name"))
                        .textFieldStyle(.roundedBorder)
                        .writingToolsBehavior(.disabled)
                        .accessibilityIdentifier("templates.name")
                        .accessibilityLabel("Template name")
                    ForEach(DescriptiveField.panelOrder, id: \.self) { field in
                        HStack(spacing: 6) {
                            Toggle(field.displayName, isOn: Binding(
                                get: { included.contains(field) },
                                set: { if $0 { included.insert(field) } else { included.remove(field) } }
                            ))
                            .frame(width: 130, alignment: .leading)
                            .accessibilityIdentifier("templates.include.\(field.rawValue)")
                            TextField(field.displayName, text: Binding(get: { values[field] ?? "" }, set: { values[field] = $0 }),
                                      prompt: Text(included.contains(field) ? "Sets it empty" : "Not changed"))
                                .textFieldStyle(.roundedBorder)
                                .writingToolsBehavior(.disabled)
                                .disabled(!included.contains(field))
                                .accessibilityIdentifier("templates.value.\(field.rawValue)")
                                .accessibilityLabel("\(field.displayName) value")
                        }
                    }
                    TextField("Keywords", text: $keywordText, prompt: Text("Keywords to add (existing keywords, separated by commas)"))
                        .textFieldStyle(.roundedBorder)
                        .writingToolsBehavior(.disabled)
                        .accessibilityIdentifier("templates.keywords")
                        .accessibilityLabel("Template keywords")
                }
                .frame(width: 430)
            }
            if let message {
                Text(message)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("templates.message")
                    .accessibilityValue(message)
            }
            HStack {
                Button("Delete Template") { delete() }
                    .disabled(selected == nil || busy)
                    .accessibilityIdentifier("templates.delete")
                Spacer()
                Button("Done") { panel.templateSheetShown = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("templates.done")
                Button(selected == nil ? "Create Template" : "Save Changes") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || MetadataTemplate.normalizedName(name) == nil)
                    .accessibilityIdentifier("templates.save")
            }
        }
        .font(Theme.secondaryFont)
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("templates.sheet")
        .accessibilityLabel("Metadata Templates")
        .onAppear { select(panel.selectedTemplateID) }
    }

    private func select(_ id: MetadataTemplateID?) {
        selected = id
        message = nil
        guard let template = panel.templates.first(where: { $0.id == id }) else {
            selected = nil
            name = ""
            included = []
            values = [:]
            keywordText = ""
            return
        }
        name = template.name
        included = Set(template.body.fields.keys)
        values = template.body.fields
        keywordText = template.body.keywords.map { panel.tree.displayPath(of: $0) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func save() {
        busy = true
        var fields: [DescriptiveField: String] = [:]
        for field in included { fields[field] = values[field] ?? "" }
        let id = selected
        Task {
            let failure = await panel.saveTemplate(id: id, name: name, fields: fields, keywordText: keywordText)
            busy = false
            message = failure ?? "Saved “\(MetadataTemplate.normalizedName(name) ?? name)”"
            if failure == nil { selected = panel.selectedTemplateID }
        }
    }

    private func delete() {
        guard let template = panel.templates.first(where: { $0.id == selected }) else { return }
        busy = true
        Task {
            let failure = await panel.deleteTemplate(template)
            busy = false
            if let failure {
                message = failure
            } else {
                select(nil)
                message = "Deleted “\(template.name)”"
            }
        }
    }
}
