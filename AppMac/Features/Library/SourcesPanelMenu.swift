import AppKit
import PhotoApplication
import PhotoDomain

/// The Library menu (S19b; S19 brief section 4; document 02): collections, the quick and target
/// collections, Include Photos from Subfolders and Remove from Catalog. The menu bar is built
/// before the composition root exists, so the items name this shared target and the composition
/// root attaches the controller once (as ``LibraryMenuCommands`` does for View).
///
/// Keys (Lightroom defaults as recalled; the keymap pass verifies them):
/// - ⌘N New Collection… in Library only (in Develop ⌘N stays free for New Snapshot, document 02);
/// - ⌘B Show Quick Collection, ⌘⇧B Clear Quick Collection;
/// - `B` (target collection) and Delete are plain keys: a plain key cannot be a key equivalent
///   (it would fire while typing), so the titles carry them and the key router owns the keys;
/// - ⌥⌘B Save Quick Collection… (Lightroom's key). Orchestrator decision 2026-10-03 (INT-2,
///   rehearsal item 2): Lightroom muscle memory wins, so File ▸ Back Up Catalog Now (S05b) has
///   no shortcut.
///
/// Synchronize Folder… (S19d) works on the selected folder source; with another source selected it
/// is disabled (the Folders context menu offers it per folder).
@MainActor
final class SourcesPanelMenu: NSObject, NSMenuItemValidation {
    static let shared = SourcesPanelMenu()

    static let newCollectionIdentifier = "menu.library.newCollection"
    static let newSmartCollectionIdentifier = "menu.library.newSmartCollection"
    static let newCollectionSetIdentifier = "menu.library.newCollectionSet"
    static let addToTargetIdentifier = "menu.library.addToTarget"
    static let showQuickIdentifier = "menu.library.showQuickCollection"
    static let saveQuickIdentifier = "menu.library.saveQuickCollection"
    static let clearQuickIdentifier = "menu.library.clearQuickCollection"
    static let quickAsTargetIdentifier = "menu.library.quickCollectionAsTarget"
    static let includeSubfoldersIdentifier = "menu.library.includeSubfolders"
    static let synchronizeFolderIdentifier = "menu.library.synchronizeFolder"
    static let removeFromCatalogIdentifier = "menu.library.removeFromCatalog"

    private weak var sources: SourcesPanelController?
    private weak var workspaces: WorkspaceController?

    func attach(sources: SourcesPanelController, workspaces: WorkspaceController) {
        self.sources = sources
        self.workspaces = workspaces
    }

    // MARK: Menu

    func libraryMenu() -> NSMenu {
        func item(_ title: String, _ action: Selector?, _ identifier: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.target = self
            return item
        }
        let menu = NSMenu(title: "Library")
        menu.autoenablesItems = true
        menu.addItem(item("New Collection…", #selector(newCollection(_:)), Self.newCollectionIdentifier, key: "n"))
        menu.addItem(item("New Smart Collection…", #selector(newSmartCollection(_:)), Self.newSmartCollectionIdentifier))
        menu.addItem(item("New Collection Set…", #selector(newCollectionSet(_:)), Self.newCollectionSetIdentifier))
        menu.addItem(.separator())
        let addToTarget = item("Add to Target Collection (B)", #selector(addToTarget(_:)), Self.addToTargetIdentifier)
        // Keymap pass (ADR-090.3): ⇧B does the same, then moves to the next photo (a plain key, so the key
        // router owns it and the tooltip names it).
        addToTarget.toolTip = "Adds the selected photos to the target collection, or removes them (B). Shift-B also moves to the next photo."
        menu.addItem(addToTarget)
        menu.addItem(item("Show Quick Collection", #selector(showQuickCollection(_:)), Self.showQuickIdentifier, key: "b"))
        menu.addItem(item("Save Quick Collection…", #selector(saveQuickCollection(_:)), Self.saveQuickIdentifier, key: "b", modifiers: [.command, .option]))
        menu.addItem(item("Clear Quick Collection", #selector(clearQuickCollection(_:)), Self.clearQuickIdentifier, key: "b", modifiers: [.command, .shift]))
        menu.addItem(item("Set Quick Collection as Target", #selector(quickCollectionAsTarget(_:)), Self.quickAsTargetIdentifier))
        menu.addItem(.separator())
        menu.addItem(item("Include Photos from Subfolders", #selector(toggleIncludeSubfolders(_:)), Self.includeSubfoldersIdentifier))
        let synchronize = item("Synchronize Folder…", #selector(synchronizeFolder(_:)), Self.synchronizeFolderIdentifier)
        synchronize.toolTip = "Finds files added or removed outside TruongRoom in the selected folder."
        menu.addItem(synchronize)
        menu.addItem(.separator())
        let remove = item("Remove from Catalog… (Delete)", #selector(removeFromCatalog(_:)), Self.removeFromCatalogIdentifier)
        remove.toolTip = "Removes the selected photos from the catalog. Files stay on disk."
        menu.addItem(remove)
        return menu
    }

    // MARK: Availability

    /// A catalog with collections is open and no sheet is attached.
    private var isAvailable: Bool {
        guard let sources, sources.collections.isAvailable else { return false }
        return NSApp.mainWindow?.attachedSheet == nil
    }

    private var inLibrary: Bool { workspaces?.active == .library }

    private var notTyping: Bool {
        !WorkspaceKeyRouter.isTextEditing(NSApp.mainWindow?.firstResponder)
    }

    // MARK: Actions

    @objc func newCollection(_ sender: Any?) {
        guard isAvailable, inLibrary else { return NSSound.beep() }
        sources?.presentCreate(.manual)
    }

    @objc func newSmartCollection(_ sender: Any?) {
        guard isAvailable, inLibrary else { return NSSound.beep() }
        sources?.presentCreate(.smart)
    }

    @objc func newCollectionSet(_ sender: Any?) {
        guard isAvailable, inLibrary else { return NSSound.beep() }
        sources?.presentCreate(.set)
    }

    @objc func addToTarget(_ sender: Any?) {
        guard isAvailable, workspaces?.active != .export else { return NSSound.beep() }
        sources?.toggleTarget(source: "menu")
    }

    @objc func showQuickCollection(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        sources?.showQuickCollection()
    }

    @objc func saveQuickCollection(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        sources?.presentSaveQuickCollection()
    }

    @objc func clearQuickCollection(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        sources?.clearQuickCollection()
    }

    @objc func quickCollectionAsTarget(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        sources?.setTarget(nil)
    }

    @objc func synchronizeFolder(_ sender: Any?) {
        guard isAvailable, inLibrary, let sources, let folder = sources.selectedFolder else { return NSSound.beep() }
        sources.synchronizeFolder(root: folder.root, path: folder.path)
    }

    @objc func toggleIncludeSubfolders(_ sender: Any?) {
        guard let sources else { return NSSound.beep() }
        sources.setIncludeSubfolders(!sources.includeSubfolders)
    }

    @objc func removeFromCatalog(_ sender: Any?) {
        guard isAvailable, workspaces?.active != .export else { return NSSound.beep() }
        sources?.removeSelectionFromCatalog()
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let sources, let identifier = menuItem.identifier?.rawValue else { return false }
        let collections = sources.collections
        let writable = isAvailable && collections.blockedReason == nil
        switch identifier {
        case Self.newCollectionIdentifier, Self.newSmartCollectionIdentifier, Self.newCollectionSetIdentifier:
            return writable && inLibrary
        case Self.addToTargetIdentifier:
            let target = collections.snapshot.targetName
            menuItem.title = collections.snapshot.targetID == nil ? "Add to Quick Collection (B)" : "Add to Target Collection “\(target)” (B)"
            return writable && notTyping && workspaces?.active != .export && !sources.frozenTargets().isEmpty
        case Self.showQuickIdentifier:
            return isAvailable
        case Self.saveQuickIdentifier, Self.clearQuickIdentifier:
            return writable && collections.snapshot.quickCount > 0
        case Self.quickAsTargetIdentifier:
            menuItem.state = collections.snapshot.targetID == nil ? .on : .off
            return writable && collections.snapshot.targetID != nil
        case Self.includeSubfoldersIdentifier:
            menuItem.state = sources.includeSubfolders ? .on : .off
            return true
        case Self.synchronizeFolderIdentifier:
            return writable && inLibrary && sources.selectedFolder != nil && sources.onSynchronizeFolder != nil
        case Self.removeFromCatalogIdentifier:
            return writable && notTyping && workspaces?.active != .export && !sources.frozenTargets().isEmpty
        default:
            return false
        }
    }
}
