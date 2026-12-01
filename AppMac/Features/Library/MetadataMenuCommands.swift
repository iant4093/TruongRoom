import AppKit
import PhotoApplication
import PhotoDomain

/// The target of the Metadata menu (S19c; S19 brief section 4): Add Keywords ⌘K (focus the
/// Keywording field), New Keyword… and Edit Metadata Templates….
///
/// The menu bar is built before the composition root exists, so the items name this shared
/// target and the composition root attaches the controllers once (the arrangement of
/// ``LibraryMenuCommands``). Every item validates against one rule: the Library workspace, an
/// open catalog that can store keywords and metadata, no sheet. Outside it the items are
/// disabled, never silently ignored.
///
/// Lightroom Classic has a Metadata menu with its keywording commands and ⌘K (as recalled; the
/// keymap pass verifies, document 02).
@MainActor
final class MetadataMenuCommands: NSObject, NSMenuItemValidation {
    static let shared = MetadataMenuCommands()

    static let menuIdentifier = "menu.metadata"
    static let addKeywordsIdentifier = "menu.metadata.addKeywords"
    static let newKeywordIdentifier = "menu.metadata.newKeyword"
    static let templatesIdentifier = "menu.metadata.templates"

    private weak var panel: MetadataPanelController?
    private weak var workspaces: WorkspaceController?

    func attach(panel: MetadataPanelController, workspaces: WorkspaceController) {
        self.panel = panel
        self.workspaces = workspaces
    }

    /// The Library shows an open catalog whose keywords and metadata can change, and no sheet is attached.
    var isAvailable: Bool {
        guard let panel, let workspaces, workspaces.active == .library, panel.blockedReason == nil else { return false }
        return NSApp.mainWindow?.attachedSheet == nil
    }

    func menu() -> NSMenu {
        let menu = NSMenu(title: "Metadata")
        menu.autoenablesItems = true
        func item(_ title: String, _ action: Selector, _ identifier: String, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { item.keyEquivalentModifierMask = [.command] }
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.target = self
            return item
        }
        let add = item("Add Keywords…", #selector(addKeywords(_:)), Self.addKeywordsIdentifier, key: "k")
        add.toolTip = "Type keywords for the selected photos in the Keywording panel"
        menu.addItem(add)
        menu.addItem(item("New Keyword…", #selector(newKeyword(_:)), Self.newKeywordIdentifier))
        menu.addItem(.separator())
        menu.addItem(item("Edit Metadata Templates…", #selector(editTemplates(_:)), Self.templatesIdentifier))
        return menu
    }

    @objc func addKeywords(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        panel?.focusKeywording()
    }

    @objc func newKeyword(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        panel?.keywordSheet = KeywordSheetState(mode: .new(parent: nil))
    }

    @objc func editTemplates(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        panel?.templateSheetShown = true
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        isAvailable
    }
}
