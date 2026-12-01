import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Virtual copies and stacks in the Photo menu, and the plain stack keys (S20c; S20 brief sections
/// 4 and 5; ADR-051). The menu bar is built before the composition root exists, so the items name
/// this shared target and the composition root attaches the controllers once (as
/// ``SourcesPanelMenu`` does for the Library menu).
///
/// Keys (Lightroom defaults as recalled; the keymap pass verifies them, C20-16):
/// - ⌘' Create Virtual Copy (Library and Develop); ⌘G Group into Stack, ⌘⇧G Unstack (Library);
/// - plain `S` Collapse/Expand, ⇧S Move to Top of Stack, ⇧[ / ⇧] Move Up / Down in Stack (Library
///   only; Develop keeps ⇧[ ⇧] for brush feather, document 02). Plain keys cannot be key
///   equivalents (they would fire while typing), so their titles carry them and the key router
///   owns them; none of them acts while a text editor has focus.
/// - Select Stack: ⌥-click a stacked photo, or this menu item (it expands a collapsed stack first).
///
/// Scope (U20-6): every command acts on the frozen photos only. A collapsed stack shows its top
/// alone, so flags, ratings and exports of it change the top only.
@MainActor
final class VariantsStacksMenu: NSObject, NSMenuItemValidation {
    static let shared = VariantsStacksMenu()

    static let createCopyIdentifier = "menu.photo.createVirtualCopy"
    static let renameCopyIdentifier = "menu.photo.renameVirtualCopy"
    static let stackingIdentifier = "menu.photo.stacking"
    static let groupIdentifier = "menu.photo.stacking.group"
    static let unstackIdentifier = "menu.photo.stacking.unstack"
    static let removeFromStackIdentifier = "menu.photo.stacking.remove"
    static let collapseIdentifier = "menu.photo.stacking.collapse"
    static let moveToTopIdentifier = "menu.photo.stacking.moveToTop"
    static let moveUpIdentifier = "menu.photo.stacking.moveUp"
    static let moveDownIdentifier = "menu.photo.stacking.moveDown"
    static let selectStackIdentifier = "menu.photo.stacking.selectStack"

    private weak var sources: SourcesPanelController?
    private weak var workspaces: WorkspaceController?
    private weak var develop: DevelopController?

    func attach(sources: SourcesPanelController, workspaces: WorkspaceController, develop: DevelopController?) {
        self.sources = sources
        self.workspaces = workspaces
        self.develop = develop
    }

    // MARK: Menu

    func menuItems() -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, _ identifier: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.target = self
            return item
        }
        let create = item("Create Virtual Copy", #selector(createVirtualCopy(_:)), Self.createCopyIdentifier, key: "'")
        create.toolTip = "A new version of the photo with its own settings; the original file is shared and never changed"
        let rename = item("Rename Virtual Copy…", #selector(renameVirtualCopy(_:)), Self.renameCopyIdentifier)
        let stacking = NSMenu(title: "Stacking")
        stacking.autoenablesItems = true
        stacking.addItem(item("Group into Stack", #selector(groupIntoStack(_:)), Self.groupIdentifier, key: "g"))
        stacking.addItem(item("Unstack", #selector(unstack(_:)), Self.unstackIdentifier, key: "g", modifiers: [.command, .shift]))
        stacking.addItem(item("Remove from Stack", #selector(removeFromStack(_:)), Self.removeFromStackIdentifier))
        stacking.addItem(.separator())
        stacking.addItem(item("Collapse Stack (S)", #selector(toggleCollapse(_:)), Self.collapseIdentifier))
        stacking.addItem(item("Select Stack (⌥-click)", #selector(selectStack(_:)), Self.selectStackIdentifier))
        stacking.addItem(.separator())
        stacking.addItem(item("Move to Top of Stack (⇧S)", #selector(moveToTop(_:)), Self.moveToTopIdentifier))
        stacking.addItem(item("Move Up in Stack (⇧[)", #selector(moveUp(_:)), Self.moveUpIdentifier))
        stacking.addItem(item("Move Down in Stack (⇧])", #selector(moveDown(_:)), Self.moveDownIdentifier))
        let stackingItem = NSMenuItem(title: "Stacking", action: nil, keyEquivalent: "")
        stackingItem.identifier = NSUserInterfaceItemIdentifier(Self.stackingIdentifier)
        stackingItem.submenu = stacking
        return [create, rename, stackingItem]
    }

    // MARK: Availability

    private var collections: CollectionsController? { sources?.collections }
    private var library: LibraryController? { sources?.library }
    private var inLibrary: Bool { workspaces?.active == .library }
    private var noSheet: Bool { NSApp.mainWindow?.attachedSheet == nil }
    private var notTyping: Bool { !WorkspaceKeyRouter.isTextEditing(NSApp.mainWindow?.firstResponder) }
    private var writable: Bool { collections?.variantsBlockedReason == nil && noSheet && notTyping }

    /// The focused photo of the Library, or Develop's active photo.
    private var focusedPhoto: VariantID? {
        switch workspaces?.active {
        case .library?: library?.selection.focused
        case .develop?: develop?.activeVariant
        default: nil
        }
    }

    private func report(_ refusal: String?, done: String? = nil) {
        if let refusal {
            library?.showFeedback(refusal)
            NSSound.beep()
        } else if let done {
            library?.showFeedback(done)
        }
    }

    private func ledger(_ command: String, _ targets: [VariantID], source: String) {
        sources?.ledger?.record("variantStackCommand", ["command": command, "source": source, "count": targets.count,
                                                        "targets": targets.prefix(64).map(\.description),
                                                        "workspace": workspaces?.active.rawValue ?? ""])
    }

    // MARK: Actions: virtual copies

    @objc func createVirtualCopy(_ sender: Any?) {
        guard let sources, let collections, writable, workspaces?.active != .export else { return NSSound.beep() }
        if workspaces?.active == .develop { develop?.endInteractionWithCommit() }
        let targets = sources.frozenTargets()
        guard !targets.isEmpty else { return NSSound.beep() }
        ledger("createVirtualCopy", targets, source: sender is NSMenuItem ? "menu" : "key")
        // Copies join the collection being viewed (a collection or the quick collection, U20-3).
        var joining: CollectionID?
        switch sources.library.source {
        case .collection(let id) where collections.snapshot.collection(id)?.kind == .manual: joining = id
        case .quickCollection: joining = collections.snapshot.quickCollectionID
        default: joining = nil
        }
        report(collections.createVirtualCopies(targets, joining: joining),
               done: targets.count == 1 ? "Created a virtual copy." : "Created \(targets.count) virtual copies.")
    }

    @objc func renameVirtualCopy(_ sender: Any?) {
        guard let sources, let collections, writable, let id = focusedPhoto else { return NSSound.beep() }
        Task { @MainActor in
            guard let record = await collections.variantRecords([id]).first, record.isVirtualCopy else {
                self.report("Only a virtual copy can be renamed.")
                return
            }
            sources.present(VariantRenameSheet(sources: sources, variant: id, current: record.label, fileName: record.fileName),
                            title: "Rename Virtual Copy", identifier: "variantRenameSheet")
        }
    }

    // MARK: Actions: stacks

    @objc func groupIntoStack(_ sender: Any?) {
        guard let library, let collections, writable, inLibrary else { return NSSound.beep() }
        let snapshot = library.selectionSnapshot()
        ledger("groupIntoStack", snapshot.variantIDs, source: "menu")
        report(collections.groupIntoStack(snapshot.variantIDs, top: snapshot.focused))
    }

    @objc func unstack(_ sender: Any?) {
        guard let library, let collections, writable, inLibrary else { return NSSound.beep() }
        let targets = library.selectionSnapshot().variantIDs
        ledger("unstack", targets, source: "menu")
        report(collections.unstack(targets))
    }

    @objc func removeFromStack(_ sender: Any?) {
        guard let library, let collections, writable, inLibrary else { return NSSound.beep() }
        let targets = library.selectionSnapshot().variantIDs
        ledger("removeFromStack", targets, source: "menu")
        report(collections.removeFromStack(targets))
    }

    @objc func toggleCollapse(_ sender: Any?) {
        _ = handle(.toggleCollapse, source: "menu")
    }

    @objc func moveToTop(_ sender: Any?) {
        _ = handle(.moveToTop, source: "menu")
    }

    @objc func moveUp(_ sender: Any?) {
        _ = handle(.moveUp, source: "menu")
    }

    @objc func moveDown(_ sender: Any?) {
        _ = handle(.moveDown, source: "menu")
    }

    @objc func selectStack(_ sender: Any?) {
        guard let id = focusedPhoto, inLibrary else { return NSSound.beep() }
        selectStack(of: id)
    }

    /// Select Stack: a collapsed stack is expanded first (its own view-state command), then every
    /// live member is selected, the top focused.
    func selectStack(of id: VariantID) {
        guard let collections, let library else { return NSSound.beep() }
        Task { @MainActor in
            guard let stack = await collections.stackMembers(of: id) else {
                self.report(StackRefusal.notStacked.message)
                return
            }
            self.ledger("selectStack", stack.members, source: "menu")
            // A collapsed stack shows its top alone: select once the expansion shows every member
            // (a flat view, filtered or a collection, already shows the members it holds).
            library.selectAfterReload(stack.members, activate: false, waitForAll: stack.collapsed && !library.stacksAreFlat)
            if stack.collapsed { self.report(collections.setStackCollapsed(of: id, collapsed: false)) }
        }
    }

    /// The plain stack keys (from the key router) and their menu items. True when consumed.
    func handle(_ action: WorkspaceKeyRouter.StackKeyAction, source: String = "key") -> Bool {
        guard let library, let collections, inLibrary, noSheet, let id = library.selection.focused else { return false }
        ledger("\(action)", [id], source: source)
        switch action {
        case .toggleCollapse: report(collections.setStackCollapsed(of: id, collapsed: nil))
        case .moveToTop: report(collections.moveToTopOfStack(id))
        case .moveUp: report(collections.moveInStack(id, by: -1))
        case .moveDown: report(collections.moveInStack(id, by: 1))
        }
        return true
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let identifier = menuItem.identifier?.rawValue, let library else { return false }
        let focused = library.selection.focused.flatMap { library.cachedDescriptor($0) }
        let stacked = focused?.stack?.isActive == true
        switch identifier {
        case Self.createCopyIdentifier:
            return writable && workspaces?.active != .export && !(sources?.frozenTargets().isEmpty ?? true)
        case Self.renameCopyIdentifier:
            let target = focusedPhoto.flatMap { library.cachedDescriptor($0) }
            return writable && target?.isVirtualCopy == true
        case Self.stackingIdentifier:
            return inLibrary
        case Self.groupIdentifier:
            return writable && inLibrary && library.selection.selectedCount >= 2
        case Self.unstackIdentifier, Self.removeFromStackIdentifier:
            return writable && inLibrary && library.selection.selectedCount >= 1
        case Self.collapseIdentifier:
            menuItem.title = focused?.stack?.collapsed == true ? "Expand Stack (S)" : "Collapse Stack (S)"
            return writable && inLibrary && stacked
        case Self.selectStackIdentifier, Self.moveToTopIdentifier, Self.moveUpIdentifier, Self.moveDownIdentifier:
            return writable && inLibrary && stacked
        default:
            return false
        }
    }
}

/// Photo ▸ Rename Virtual Copy…: the name is checked before the sheet closes; the catalog
/// re-checks it (unique among the photo's variants).
struct VariantRenameSheet: View {
    let sources: SourcesPanelController
    let variant: VariantID
    let current: String
    let fileName: String
    @State private var name: String
    @State private var problem: String?
    @FocusState private var focused: Bool

    init(sources: SourcesPanelController, variant: VariantID, current: String, fileName: String) {
        self.sources = sources
        self.variant = variant
        self.current = current
        self.fileName = fileName
        _name = State(initialValue: current)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Virtual copy of \(fileName)")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
            TextField("Copy name", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .focused($focused)
                .writingToolsBehavior(.disabled)
                .onSubmit(commit)
                .accessibilityIdentifier("variantRenameSheet.name")
                .accessibilityLabel("Copy name")
            Text("Exports of this copy are named “\(OutputNaming.variantStem(originalStem: (fileName as NSString).deletingPathExtension, variantLabel: VirtualCopyNames.normalized(name) ?? current))”.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem)
                    .font(Theme.secondaryFont)
                    .accessibilityIdentifier("variantRenameSheet.problem")
                    .accessibilityValue(problem)
            }
            HStack {
                Spacer()
                Button("Cancel") { sources.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("variantRenameSheet.cancel")
                Button("Rename", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("variantRenameSheet.confirm")
            }
        }
        .padding(16)
        .frame(width: 352)
        .onAppear { focused = true }
    }

    private func commit() {
        if let refusal = sources.collections.renameVirtualCopy(variant, to: name) {
            problem = refusal
            NSSound.beep()
        } else {
            sources.library.showFeedback("Renamed the virtual copy.")
            sources.dismissSheet()
        }
    }
}
