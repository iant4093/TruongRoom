import AppKit
import PhotoApplication
import PhotoDomain

/// The target of the Library filter and sort menu items (S19a; View ▸ Find ⌘F, Enable Filters
/// ⌘L, Show Filter Bar, Clear Filter, Sort ▸ …) and of the plain `\` key.
///
/// The menu bar is built before the composition root exists, so the items name this shared
/// target and the composition root attaches the controllers once. Every item validates against
/// the same rule: the Library workspace, a catalog open, no sheet. Items appear only because
/// they do something; outside that rule they are disabled, never silently ignored.
///
/// Lightroom Classic keeps Find and Enable Filters in its Library menu and Show Filter Bar and
/// Sort in View (as recalled; the keymap pass verifies). TruongRoom has no Library menu yet, so
/// all of them are in View.
@MainActor
final class LibraryMenuCommands: NSObject, NSMenuItemValidation {
    static let shared = LibraryMenuCommands()

    static let findIdentifier = "menu.view.findInLibrary"
    static let enableFiltersIdentifier = "menu.view.enableFilters"
    static let filterBarIdentifier = "menu.view.filterBar"
    static let clearFilterIdentifier = "menu.view.clearFilter"
    static let sortIdentifier = "menu.view.sort"
    static let sortKeyPrefix = "menu.view.sort.key."
    static let sortAscendingIdentifier = "menu.view.sort.ascending"
    static let sortDescendingIdentifier = "menu.view.sort.descending"

    private weak var library: LibraryController?
    private weak var workspaces: WorkspaceController?

    func attach(library: LibraryController, workspaces: WorkspaceController) {
        self.library = library
        self.workspaces = workspaces
    }

    /// The Library is showing an open catalog and no sheet is attached.
    var isAvailable: Bool {
        guard let library, let workspaces, workspaces.active == .library, library.catalogSummary != nil else { return false }
        return NSApp.mainWindow?.attachedSheet == nil
    }

    // MARK: Menu items (appended to View by MainMenu)

    func menuItems() -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, _ identifier: String, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { item.keyEquivalentModifierMask = [.command] }
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.target = self
            return item
        }
        let find = item("Find", #selector(findInLibrary(_:)), Self.findIdentifier, key: "f")
        find.toolTip = "Focus the Library filter text"
        let enable = item("Enable Filters", #selector(toggleFilters(_:)), Self.enableFiltersIdentifier, key: "l")
        // A plain key cannot be a key equivalent (it would fire while typing), so the title
        // carries it and the key router owns the key, as for the Photo menu (S05a C5a-5).
        let bar = item("Show Filter Bar (\\)", #selector(toggleFilterBar(_:)), Self.filterBarIdentifier)
        let clear = item("Clear Filter", #selector(clearFilter(_:)), Self.clearFilterIdentifier)
        let sortMenu = NSMenu(title: "Sort")
        for key in LibrarySortKey.allCases {
            sortMenu.addItem(item(key.displayName, #selector(selectSortKey(_:)), Self.sortKeyPrefix + key.rawValue))
        }
        sortMenu.addItem(.separator())
        sortMenu.addItem(item("Ascending", #selector(selectSortDirection(_:)), Self.sortAscendingIdentifier))
        sortMenu.addItem(item("Descending", #selector(selectSortDirection(_:)), Self.sortDescendingIdentifier))
        let sort = NSMenuItem(title: "Sort", action: nil, keyEquivalent: "")
        sort.identifier = NSUserInterfaceItemIdentifier(Self.sortIdentifier)
        sort.submenu = sortMenu
        return [find, enable, bar, clear, sort]
    }

    // MARK: Actions

    @objc func findInLibrary(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        library?.focusFilterText()
    }

    @objc func toggleFilters(_ sender: Any?) {
        guard isAvailable, let library else { return NSSound.beep() }
        library.setFiltersEnabled(!library.filtersEnabled)
    }

    @objc func toggleFilterBar(_ sender: Any?) {
        guard isAvailable, let library else { return NSSound.beep() }
        library.setFilterBarVisible(!library.filterBarVisible)
    }

    @objc func clearFilter(_ sender: Any?) {
        guard isAvailable else { return NSSound.beep() }
        library?.clearFilter()
    }

    @objc func selectSortKey(_ sender: Any?) {
        guard isAvailable, let identifier = (sender as? NSMenuItem)?.identifier?.rawValue, identifier.hasPrefix(Self.sortKeyPrefix),
              let key = LibrarySortKey(rawValue: String(identifier.dropFirst(Self.sortKeyPrefix.count)))
        else { return NSSound.beep() }
        library?.setSort(key: key)
    }

    @objc func selectSortDirection(_ sender: Any?) {
        guard isAvailable, let identifier = (sender as? NSMenuItem)?.identifier?.rawValue else { return NSSound.beep() }
        library?.setSortAscending(identifier == Self.sortAscendingIdentifier)
    }

    /// The plain `\` key in Library (from the key router, never while a text editor has focus):
    /// show or hide the filter bar. Returns true when the key was consumed. In Develop `\` stays
    /// free for before/after (document 02).
    func handleBackslash() -> Bool {
        guard isAvailable, let library else { return false }
        library.setFilterBarVisible(!library.filterBarVisible)
        return true
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let library, let identifier = menuItem.identifier?.rawValue else { return false }
        let available = isAvailable
        switch identifier {
        case Self.enableFiltersIdentifier:
            menuItem.state = library.filtersEnabled ? .on : .off
        case Self.filterBarIdentifier:
            menuItem.state = library.filterBarVisible ? .on : .off
        case Self.clearFilterIdentifier:
            return available && (!library.filter.isEmpty || !library.filter.text.isEmpty)
        case Self.sortAscendingIdentifier:
            menuItem.state = library.sort.ascending ? .on : .off
        case Self.sortDescendingIdentifier:
            menuItem.state = library.sort.ascending ? .off : .on
        default:
            if identifier.hasPrefix(Self.sortKeyPrefix) {
                menuItem.state = identifier == Self.sortKeyPrefix + library.sort.key.rawValue ? .on : .off
            }
        }
        return available
    }
}
