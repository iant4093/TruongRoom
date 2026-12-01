import AppKit

/// Rebuilds File ▸ Open Recent from ``RecentCatalogs`` each time the menu opens.
@MainActor
final class OpenRecentMenu: NSObject, NSMenuDelegate {
    private let catalogs: CatalogController

    init(catalogs: CatalogController) {
        self.catalogs = catalogs
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let entries = catalogs.recents.entries
        for entry in entries {
            let missing = catalogs.recents.isMissing(entry)
            let title = missing ? "\(entry.menuTitle) (missing)" : entry.menuTitle
            let item = NSMenuItem(title: title, action: #selector(openRecent(_:)), keyEquivalent: "")
            if missing { item.toolTip = "This catalog can’t be found. Choose it to remove it from the list." }
            item.target = self
            item.representedObject = entry.id.uuidString
            menu.addItem(item)
        }
        if !entries.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem(
            title: "Clear Menu", action: entries.isEmpty ? nil : #selector(clearMenu(_:)), keyEquivalent: ""
        )
        clear.target = entries.isEmpty ? nil : self
        clear.identifier = NSUserInterfaceItemIdentifier("menu.file.openRecent.clear")
        menu.addItem(clear)
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, let id = UUID(uuidString: text) else { return }
        catalogs.openRecent(id: id)
    }

    @objc private func clearMenu(_ sender: NSMenuItem) {
        catalogs.clearRecents()
    }
}
