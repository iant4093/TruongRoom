import PhotoApplication
import PhotoDomain
import SwiftUI

/// Keyword List (S19c; S19 brief section 4): every keyword as a tree with its photo count, a
/// checkbox for the selection (on all, on some, off), a field that narrows the list and an arrow
/// that filters the grid to the keyword's photos. The context menu creates, renames, edits,
/// moves and deletes keywords; each of them is one step of Library ⌘Z.
///
/// Counts are of **Saved** photos: a photo counts for a keyword when it carries that keyword or
/// a keyword inside it (so "Japan" counts the photos tagged "Kyoto"); the row's accessibility
/// value also says how many carry it directly. Nothing is color-only: the checkbox is a square,
/// a check or a dash and says its state.
struct KeywordListView: View {
    let panel: MetadataPanelController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Keyword List")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    TextField("Filter keywords", text: Binding(get: { panel.listFilter }, set: { panel.listFilter = $0 }), prompt: Text("Filter keywords"))
                        .textFieldStyle(.roundedBorder)
                        .writingToolsBehavior(.disabled)
                        .accessibilityIdentifier("keywordList.filterField")
                        .accessibilityLabel("Filter the keyword list")
                    Button {
                        panel.keywordSheet = KeywordSheetState(mode: .new(parent: nil))
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(panel.blockedReason != nil)
                    .help("New keyword")
                    .accessibilityIdentifier("keywordList.new")
                    .accessibilityLabel("New keyword")
                }
                if panel.tree.isEmpty {
                    Text(panel.isLoaded ? "No keywords yet" : "Reading keywords…")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("keywordList.empty")
                } else if panel.listRows.isEmpty {
                    Text("No keyword matches “\(panel.listFilter)”")
                        .foregroundStyle(.secondary)
                } else {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(panel.listRows) { row in
                            KeywordRowView(panel: panel, row: row)
                        }
                    }
                }
            }
            .font(Theme.secondaryFont)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
            // a static-text fact behind the group, under the group's identifier.
            .background {
                Color.clear
                    .accessibilityElement()
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("keywordList")
                    .accessibilityLabel("Keyword list")
                    .accessibilityValue("\(panel.tree.count) keywords")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("keywordList.group")
            .accessibilityLabel("Keyword list")
            Divider()
        }
        .sheet(item: Binding(get: { panel.keywordSheet }, set: { panel.keywordSheet = $0 })) { state in
            KeywordSheetView(panel: panel, state: state)
        }
    }
}

struct KeywordRowView: View {
    let panel: MetadataPanelController
    let row: KeywordTree.Row

    var body: some View {
        let keyword = row.entry.keyword
        let path = panel.tree.displayPath(of: keyword.id)
        let check = panel.check(keyword.id)
        let filtering = panel.isFiltering(by: keyword.id)
        HStack(spacing: 4) {
            Button {
                panel.toggle(keyword.id)
            } label: {
                Image(systemName: check == .on ? "checkmark.square" : (check == .mixed ? "minus.square" : "square"))
            }
            .buttonStyle(.plain)
            .disabled(!panel.canEdit)
            .help(check == .off ? "Add this keyword to the selected photos" : "Change this keyword on the selected photos")
            .accessibilityIdentifier("keywordList.check.\(path)")
            .accessibilityLabel("Keyword \(keyword.name)")
            .accessibilityValue(check.accessibilityValue)
            // The row's machine-readable value sits on its name: a `.contain` group (AXGroup) drops its accessibility
            // value on macOS (B2-A lease 9); a static text keeps it, and a right-click on it opens the row's menu.
            Text(keyword.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("keywordList.row.\(path)")
                .accessibilityLabel(keyword.name)
                .accessibilityValue("\(row.entry.inclusiveCount) photos, \(row.entry.directCount) directly, \(check.accessibilityValue)")
            Spacer(minLength: 4)
            Text("\(row.entry.inclusiveCount)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityIdentifier("keywordList.count.\(path)")
                .accessibilityLabel("Photos with \(keyword.name)")
                .accessibilityValue("\(row.entry.inclusiveCount)")
            Button {
                panel.filterGrid(by: keyword.id)
            } label: {
                Image(systemName: filtering ? "arrow.right.circle.fill" : "arrow.right.circle")
            }
            .buttonStyle(.plain)
            .help(filtering ? "Stop filtering the grid by this keyword" : "Show only the photos with this keyword")
            .accessibilityIdentifier("keywordList.filter.\(path)")
            .accessibilityLabel("Filter the grid by \(keyword.name)")
            .accessibilityValue(filtering ? "on" : "off")
        }
        .padding(.leading, CGFloat(row.depth) * 14)
        .frame(minHeight: 20)
        .contentShape(Rectangle())
        .contextMenu {
            Button("New Keyword Inside “\(keyword.name)”…") { panel.keywordSheet = KeywordSheetState(mode: .new(parent: keyword.id)) }
            Button("Rename…") { panel.keywordSheet = KeywordSheetState(mode: .rename(keyword.id)) }
            Button("Edit Keyword…") { panel.keywordSheet = KeywordSheetState(mode: .edit(keyword.id)) }
            Button("Move…") { panel.keywordSheet = KeywordSheetState(mode: .move(keyword.id)) }
            Divider()
            // Undoable (Edit ▸ Undo), so no confirmation; the photos lose the keyword too.
            Button(row.hasChildren ? "Delete “\(keyword.name)” and the Keywords Inside It" : "Delete “\(keyword.name)”") {
                panel.request(.delete(keyword.id), source: "contextMenu")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keywordList.row.\(path).group")
        .accessibilityLabel(keyword.name)
    }
}

/// New Keyword, Rename, Edit Keyword and Move (one sheet, four forms).
struct KeywordSheetView: View {
    let panel: MetadataPanelController
    let state: KeywordSheetState
    @State private var name = ""
    @State private var synonyms = ""
    @State private var includeOnExport = true
    @State private var exportParents = true
    @State private var exportSynonyms = true
    @State private var isPerson = false
    @State private var destination: KeywordID?
    @State private var loaded = false

    private var subject: Keyword? {
        switch state.mode {
        case .new: nil
        case .rename(let id), .edit(let id), .move(let id): panel.tree.keyword(id)
        }
    }

    private var title: String {
        switch state.mode {
        case .new(let parent): parent.map { "New Keyword Inside “\(panel.tree.displayPath(of: $0))”" } ?? "New Keyword"
        case .rename: "Rename Keyword"
        case .edit: "Edit Keyword"
        case .move: "Move Keyword"
        }
    }

    /// Where a keyword may move: the top level and every keyword outside its own subtree.
    private var destinations: [KeywordTree.Row] {
        guard case .move(let id) = state.mode else { return [] }
        return panel.tree.rows.filter { !panel.tree.isAncestor(id, of: $0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Theme.bodyFont.weight(.semibold))
            switch state.mode {
            case .new, .rename:
                nameField
            case .edit:
                nameField
                TextField("Synonyms", text: $synonyms, prompt: Text("Synonyms, separated by commas"))
                    .textFieldStyle(.roundedBorder)
                    .writingToolsBehavior(.disabled)
                    .accessibilityIdentifier("keywordSheet.synonyms")
                Toggle("Include on export", isOn: $includeOnExport).accessibilityIdentifier("keywordSheet.includeOnExport")
                Toggle("Export containing keywords", isOn: $exportParents).accessibilityIdentifier("keywordSheet.exportParents")
                Toggle("Export synonyms", isOn: $exportSynonyms).accessibilityIdentifier("keywordSheet.exportSynonyms")
                Toggle("Person", isOn: $isPerson).accessibilityIdentifier("keywordSheet.person")
                Text("These settings are stored with the keyword. Writing keywords into exported files arrives with the export metadata options.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .move:
                Picker("Move “\(subject?.name ?? "")” into", selection: $destination) {
                    Text("Top level").tag(nil as KeywordID?)
                    ForEach(destinations) { row in
                        Text(panel.tree.displayPath(of: row.id)).tag(Optional(row.id))
                    }
                }
                .accessibilityIdentifier("keywordSheet.destination")
            }
            HStack {
                Spacer()
                Button("Cancel") { panel.keywordSheet = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("keywordSheet.cancel")
                Button(saveTitle) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .accessibilityIdentifier("keywordSheet.save")
            }
        }
        .padding(16)
        .frame(width: 380)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keywordSheet")
        .accessibilityLabel(title)
        .onAppear(perform: load)
    }

    private var nameField: some View {
        TextField("Name", text: $name, prompt: Text("Keyword name"))
            .textFieldStyle(.roundedBorder)
            .writingToolsBehavior(.disabled)
            .onSubmit { if canSave { save() } }
            .accessibilityIdentifier("keywordSheet.name")
            .accessibilityLabel("Keyword name")
    }

    private var saveTitle: String {
        switch state.mode {
        case .new: "Create"
        case .rename: "Rename"
        case .edit: "Save"
        case .move: "Move"
        }
    }

    private var canSave: Bool {
        switch state.mode {
        case .new: KeywordName.normalized(name) != nil
        case .rename: KeywordName.normalized(name) != nil && KeywordName.normalized(name) != subject?.name
        case .edit: KeywordName.normalized(name) != nil && subject != nil
        case .move: subject != nil && destination != subject?.parentID
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let subject else { return }
        name = subject.name
        synonyms = subject.attributes.synonyms.joined(separator: ", ")
        includeOnExport = subject.attributes.includeOnExport
        exportParents = subject.attributes.exportParents
        exportSynonyms = subject.attributes.exportSynonyms
        isPerson = subject.attributes.isPerson
        destination = subject.parentID
    }

    private func save() {
        switch state.mode {
        case .new(let parent):
            panel.request(.create(name: name, parent: parent), source: "sheet")
        case .rename(let id):
            panel.request(.rename(id, to: name), source: "sheet")
        case .edit(let id):
            let list = synonyms.split(separator: ",").map { String($0) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            panel.request(.edit(id, KeywordAttributes(
                name: name, synonyms: list, includeOnExport: includeOnExport, exportParents: exportParents, exportSynonyms: exportSynonyms,
                isPerson: isPerson
            )), source: "sheet")
        case .move(let id):
            panel.request(.move(id, to: destination), source: "sheet")
        }
        panel.keywordSheet = nil
    }
}
