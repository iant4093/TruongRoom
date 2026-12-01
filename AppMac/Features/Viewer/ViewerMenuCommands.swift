import AppKit
import PhotoApplication
import PhotoDomain

/// The target of the View menu's loupe and before/after items (S20d). The menu bar is built before
/// the composition root exists, so the items name this shared target and the composition root
/// attaches the controllers once (the S19a pattern). The plain keys (`E`, `G`, `\`, Y, ⌥Y, ⇧Y) are
/// carried in the titles; the key router owns them, so they never fire in a text field. Every item is
/// disabled, with the reason as its tooltip, where it would do nothing.
@MainActor
final class ViewerMenuCommands: NSObject, NSMenuItemValidation {
    static let shared = ViewerMenuCommands()

    static let loupeIdentifier = "menu.view.loupe"
    static let gridIdentifier = "menu.view.grid"
    static let beforeAfterIdentifier = "menu.view.beforeAfter"
    static let beforeAfterPrefix = "menu.view.beforeAfter."
    static let beforeBaselineIdentifier = "menu.view.beforeAfter.useImport"

    private weak var loupe: LibraryLoupeController?
    private weak var develop: DevelopController?
    private weak var workspaces: WorkspaceController?

    func attach(loupe: LibraryLoupeController, develop: DevelopController, workspaces: WorkspaceController) {
        self.loupe = loupe
        self.develop = develop
        self.workspaces = workspaces
    }

    // MARK: Menu items (appended to View by MainMenu)

    func menuItems() -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, _ identifier: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.target = self
            return item
        }
        let loupe = item("Loupe (E)", #selector(showLoupe(_:)), Self.loupeIdentifier)
        loupe.toolTip = "Show the selected photo large in Library (its saved settings)"
        let grid = item("Grid (G)", #selector(showGrid(_:)), Self.gridIdentifier)
        let modes = NSMenu(title: "Before/After")
        for mode in BeforeAfterMode.allCases {
            modes.addItem(item(mode.menuTitle, #selector(selectBeforeAfter(_:)), Self.beforeAfterPrefix + mode.rawValue))
        }
        modes.addItem(.separator())
        let baseline = item("Use Import as Before", #selector(useImportAsBefore(_:)), Self.beforeBaselineIdentifier)
        baseline.toolTip = "Compare with the photo's import settings again (after Set as Before on a snapshot or step)"
        modes.addItem(baseline)
        let beforeAfter = NSMenuItem(title: modes.title, action: nil, keyEquivalent: "")
        beforeAfter.identifier = NSUserInterfaceItemIdentifier(Self.beforeAfterIdentifier)
        beforeAfter.submenu = modes
        return [.separator(), loupe, grid, beforeAfter]
    }

    // MARK: Actions

    @objc func showLoupe(_ sender: Any?) {
        guard let loupe else { return NSSound.beep() }
        if workspaces?.active == .develop { develop?.endInteractionWithCommit() }
        loupe.open(source: "menu")
    }

    @objc func showGrid(_ sender: Any?) {
        guard let loupe, loupe.isVisible, workspaces?.active == .library else { return NSSound.beep() }
        loupe.close(source: "menu")
    }

    @objc func selectBeforeAfter(_ sender: Any?) {
        guard let develop, workspaces?.active == .develop, let identifier = (sender as? NSMenuItem)?.identifier?.rawValue,
              identifier.hasPrefix(Self.beforeAfterPrefix),
              let mode = BeforeAfterMode(rawValue: String(identifier.dropFirst(Self.beforeAfterPrefix.count)))
        else { return NSSound.beep() }
        develop.beforeAfter.setMode(mode, source: "menu")
    }

    @objc func useImportAsBefore(_ sender: Any?) {
        guard let develop, workspaces?.active == .develop, let variant = develop.activeVariant, develop.beforeAfter.setAsBeforeBlockedReason == nil
        else { return NSSound.beep() }
        develop.beforeAfter.setBefore(.importBaseline, for: variant, source: "menu")
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let identifier = menuItem.identifier?.rawValue, let workspaces else { return false }
        let noSheet = NSApp.mainWindow?.attachedSheet == nil
        switch identifier {
        case Self.loupeIdentifier:
            let reason = loupe?.openBlockedReason
            menuItem.toolTip = reason ?? "Show the selected photo large in Library (its saved settings)"
            menuItem.state = loupe?.isVisible == true && workspaces.active == .library ? .on : .off
            return noSheet && reason == nil
        case Self.gridIdentifier:
            return noSheet && workspaces.active == .library && loupe?.isVisible == true
        case Self.beforeBaselineIdentifier:
            guard let develop, workspaces.active == .develop else { return false }
            // Batch B1-H: unavailable while the crop tool is open, with the reason as its help.
            let blocked = develop.beforeAfter.setAsBeforeBlockedReason
            menuItem.toolTip = blocked ?? "Compare with the photo's import settings again (after Set as Before on a snapshot or step)"
            return noSheet && blocked == nil && develop.beforeAfter.beforeSource(for: develop.activeVariant) != .importBaseline
        default:
            guard identifier.hasPrefix(Self.beforeAfterPrefix), let develop,
                  let mode = BeforeAfterMode(rawValue: String(identifier.dropFirst(Self.beforeAfterPrefix.count)))
            else { return false }
            menuItem.state = develop.beforeAfter.mode == mode ? .on : .off
            guard workspaces.active == .develop, noSheet else { return false }
            if mode == .off { return true }
            menuItem.toolTip = develop.beforeAfter.blockedReason
            return develop.beforeAfter.blockedReason == nil
        }
    }
}
