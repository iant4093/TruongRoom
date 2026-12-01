import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

// The sheets of the sources panel (S19b; S19 brief section 4): Create Collection / Collection
// Set, Rename, Save Quick Collection, folder Rename / New Subfolder / Move, and the result of
// Locate Missing Folder. Each sheet checks what was typed before it closes and shows the reason
// in words when something is refused; the catalog re-checks every command.

/// Create Collection…, Create Collection Set…, Rename… and Save Quick Collection….
struct CollectionNameSheet: View {
    enum Mode {
        case create(CollectionKind, parent: CollectionID?, selection: [VariantID])
        case rename(CollectionRecord)
        case saveQuick(count: Int)
    }

    let sources: SourcesPanelController
    let mode: Mode
    @State private var name: String
    @State private var parent: CollectionID?
    @State private var includeSelection = true
    @State private var setAsTarget = false
    @State private var clearQuick = false
    /// S20c: make new virtual copies of the selected photos for the collection.
    @State private var makeCopies = false
    @State private var problem: String?
    @FocusState private var nameFocused: Bool

    init(sources: SourcesPanelController, mode: Mode) {
        self.sources = sources
        self.mode = mode
        switch mode {
        case .create(_, let parent, _):
            _name = State(initialValue: "")
            _parent = State(initialValue: parent)
        case .rename(let record):
            _name = State(initialValue: record.name)
            _parent = State(initialValue: record.parentID)
        case .saveQuick:
            _name = State(initialValue: "")
            _parent = State(initialValue: nil)
        }
    }

    private var confirmTitle: String {
        switch mode {
        case .create: "Create"
        case .rename: "Rename"
        case .saveQuick: "Save"
        }
    }

    private var sets: [CollectionRecord] {
        sources.collections.snapshot.collections.filter { $0.kind == .set }.sorted(by: CollectionsSnapshot.nameOrder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .focused($nameFocused)
                .writingToolsBehavior(.disabled)
                .onSubmit(commit)
                .accessibilityIdentifier("collectionSheet.name")
                .accessibilityLabel("Name")
            options
            if let problem {
                Text(problem)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("collectionSheet.problem")
                    .accessibilityValue(problem)
            }
            HStack {
                Spacer()
                Button("Cancel") { sources.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("collectionSheet.cancel")
                Button(confirmTitle, action: commit)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("collectionSheet.confirm")
            }
        }
        .padding(16)
        .frame(width: 352)
        .onAppear { nameFocused = true }
    }

    @ViewBuilder
    private var options: some View {
        switch mode {
        case .create(let kind, _, let selection):
            Picker("Inside a collection set", selection: $parent) {
                Text("None (top level)").tag(CollectionID?.none)
                ForEach(sets) { record in
                    Text(record.name).tag(CollectionID?.some(record.id))
                }
            }
            .accessibilityIdentifier("collectionSheet.parent")
            if kind == .manual {
                Toggle("Include selected photos (\(selection.count))", isOn: $includeSelection)
                    .disabled(selection.isEmpty)
                    .accessibilityIdentifier("collectionSheet.includeSelection")
                Toggle("Set as target collection (B adds photos to it)", isOn: $setAsTarget)
                    .accessibilityIdentifier("collectionSheet.setAsTarget")
                // S20c: the collection holds new virtual copies of the selected photos instead of them.
                Toggle("Make new virtual copies", isOn: $makeCopies)
                    .disabled(selection.isEmpty || !includeSelection || sources.collections.variantsBlockedReason != nil)
                    .help("The collection gets a new virtual copy of each selected photo; the originals stay where they are")
                    .accessibilityIdentifier("collectionSheet.virtualCopies")
            }
        case .rename:
            EmptyView()
        case .saveQuick(let count):
            Text("Saves the \(count == 1 ? "1 photo" : "\(count) photos") of the quick collection as a new collection.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Clear the quick collection after saving", isOn: $clearQuick)
                .accessibilityIdentifier("collectionSheet.clearQuick")
        }
    }

    private func commit() {
        let refusal: String?
        let done: String
        switch mode {
        case .create(let kind, _, let selection):
            let included = kind == .manual && includeSelection ? selection : []
            if makeCopies, !included.isEmpty {
                refusal = sources.collections.createCollectionWithVirtualCopies(name: name, parent: parent, of: included, setAsTarget: setAsTarget)
            } else {
                refusal = sources.collections.createCollection(kind: kind, name: name, parent: parent, including: included, setAsTarget: setAsTarget)
            }
            done = "Created the \(kind.displayName.lowercased())."
        case .rename(let record):
            refusal = sources.collections.rename(record.id, to: name)
            done = "Renamed."
        case .saveQuick:
            refusal = sources.collections.saveQuickCollection(name: name, clearAfter: clearQuick)
            done = "Saved the quick collection as a collection."
        }
        if let refusal {
            problem = refusal
            NSSound.beep()
        } else {
            sources.library.showFeedback(done)
            sources.dismissSheet()
        }
    }
}

/// Folder ▸ Rename… and New Subfolder…. The command runs while the sheet is open: a refusal is
/// shown in the sheet, and the sheet closes only when disk and catalog both name the new folder.
struct FolderNameSheet: View {
    enum Mode {
        case rename(root: SourceRootID, path: String)
        case newSubfolder(root: SourceRootID, parent: String)
    }

    let sources: SourcesPanelController
    let mode: Mode
    @State private var name: String
    @State private var problem: String?
    @State private var working = false
    @FocusState private var nameFocused: Bool

    init(sources: SourcesPanelController, mode: Mode) {
        self.sources = sources
        self.mode = mode
        switch mode {
        case .rename(_, let path): _name = State(initialValue: FolderPaths.lastComponent(of: path))
        case .newSubfolder: _name = State(initialValue: "")
        }
    }

    private var explanation: String {
        switch mode {
        case .rename: "The folder is renamed on disk and in the catalog together. Photos keep their edits and collections."
        case .newSubfolder: "A new, empty folder is created on disk and shown here."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Folder name", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .focused($nameFocused)
                .writingToolsBehavior(.disabled)
                .disabled(working)
                .onSubmit(commit)
                .accessibilityIdentifier("folderSheet.name")
                .accessibilityLabel("Folder name")
            Text(explanation)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("folderSheet.problem")
                    .accessibilityValue(problem)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { sources.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                    .accessibilityIdentifier("folderSheet.cancel")
                Button(confirmTitle, action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
                    .accessibilityIdentifier("folderSheet.confirm")
            }
        }
        .padding(16)
        .frame(width: 352)
        .onAppear { nameFocused = true }
    }

    private var confirmTitle: String {
        switch mode {
        case .rename: "Rename"
        case .newSubfolder: "Create"
        }
    }

    private func commit() {
        guard !working else { return }
        working = true
        problem = nil
        let typed = name
        Task {
            let refusal: String?
            switch mode {
            case .rename(let root, let path):
                refusal = await sources.runFolderCommand({ await sources.folders.rename(root: root, path: path, to: typed) }, root: root)
            case .newSubfolder(let root, let parent):
                refusal = await sources.runFolderCommand({ await sources.folders.newSubfolder(root: root, parent: parent, name: typed) }, root: root)
            }
            working = false
            if let refusal {
                problem = refusal
                NSSound.beep()
            } else {
                sources.dismissSheet()
            }
        }
    }
}

/// Folder ▸ Move…: the destination is another folder of the same root (moving across roots or
/// volumes is refused, S19 brief section 5.2).
struct FolderMoveSheet: View {
    let sources: SourcesPanelController
    let root: SourceRootID
    let path: String
    let tree: FolderNode
    @State private var destination: String?
    @State private var problem: String?
    @State private var working = false

    /// Every folder of the root except the folder itself, what is inside it, and where it is now.
    private var destinations: [FolderNode] {
        let current = FolderPaths.parent(of: path)
        var result: [FolderNode] = []
        func visit(_ node: FolderNode) {
            guard !FolderPaths.isSameOrInside(node.path, folder: path) else { return }
            if !node.path.utf8.elementsEqual(current.utf8) { result.append(node) }
            node.children.forEach(visit)
        }
        visit(tree)
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Move “\(FolderPaths.lastComponent(of: path))” into:")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(destinations) { node in
                        let selected = destination.map { $0.utf8.elementsEqual(node.path.utf8) } ?? false
                        HStack(spacing: 6) {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            Text(node.path.isEmpty ? "\(node.name) (the root folder)" : node.path)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer(minLength: 0)
                        }
                        .font(Theme.secondaryFont)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .onTapGesture { destination = node.path }
                        .accessibilityElement(children: .ignore)
                        .accessibilityIdentifier("folderMoveSheet.destination.\(node.path.isEmpty ? "(root)" : node.path)")
                        .accessibilityLabel(node.path.isEmpty ? "The root folder" : node.path)
                        .accessibilityValue(selected ? "selected" : "not selected")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { destination = node.path }
                    }
                }
            }
            .frame(width: 360, height: 180)
            if destinations.isEmpty {
                Text("This root has no other folder to move it into. Create a subfolder first.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
            }
            if let problem {
                Text(problem)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("folderMoveSheet.problem")
                    .accessibilityValue(problem)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { sources.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                    .accessibilityIdentifier("folderMoveSheet.cancel")
                Button("Move", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || destination == nil)
                    .accessibilityIdentifier("folderMoveSheet.confirm")
            }
        }
        .padding(16)
    }

    private func commit() {
        guard !working, let destination else { return }
        working = true
        problem = nil
        Task {
            let refusal = await sources.runFolderCommand({ await sources.folders.move(root: root, path: path, toParent: destination) }, root: root)
            working = false
            if let refusal {
                problem = refusal
                NSSound.beep()
            } else {
                sources.dismissSheet()
            }
        }
    }
}

/// Locate Missing Folder…: progress while every catalogued file is checked at the chosen place
/// (size and SHA-256), then what was found. Nothing changes until "Update Catalog".
struct RelocationSheet: View {
    let sources: SourcesPanelController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let plan = sources.relocationPlan {
                result(plan)
            } else {
                checking
            }
        }
        .padding(16)
        .frame(width: 420)
    }

    @ViewBuilder
    private var checking: some View {
        let progress = sources.folders.relocationProgress
        Text("Checking that the photos there are the catalogued ones…")
        if let progress, progress.total > 0 {
            ProgressView(value: Double(progress.checked), total: Double(progress.total))
            Text("\(progress.checked) of \(progress.total) photos")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("relocationSheet.progress")
                .accessibilityValue("\(progress.checked)/\(progress.total)")
        } else {
            ProgressView()
        }
        Text("Each file is compared by size and content. Nothing is changed while checking.")
            .font(Theme.secondaryFont)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Cancel") { sources.cancelRelocation() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("relocationSheet.cancel")
        }
    }

    @ViewBuilder
    private func result(_ plan: RelocationPlan) -> some View {
        Text("Found \(plan.matched) of \(plan.total) photos in “\(plan.chosenName)” with the same content.")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("relocationSheet.summary")
            .accessibilityValue("matched=\(plan.matched) total=\(plan.total) missing=\(plan.missingCount) different=\(plan.differentCount)")
        if plan.missingCount > 0 {
            Text("Not found there (\(plan.missingCount)): " + plan.missingExamples.joined(separator: ", ") + (plan.missingCount > plan.missingExamples.count ? ", …" : ""))
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
        }
        if plan.differentCount > 0 {
            Text("Different content (\(plan.differentCount)): " + plan.differentExamples.joined(separator: ", ") + (plan.differentCount > plan.differentExamples.count ? ", …" : ""))
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(plan.isComplete
            ? "Update Catalog points the catalog at this folder. No file is changed."
            : "Update Catalog points the \(plan.matched) found photos at this folder; the others stay marked missing. No file is changed.")
            .font(Theme.secondaryFont)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Cancel") { sources.cancelRelocation() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("relocationSheet.cancel")
            Button("Update Catalog") { sources.confirmRelocation() }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("relocationSheet.confirm")
        }
    }
}
