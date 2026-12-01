import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

extension NSToolbarItem.Identifier {
    static let catalogName = NSToolbarItem.Identifier("app.truongroom.toolbar.catalogName")
    static let workspaceSwitcher = NSToolbarItem.Identifier("app.truongroom.toolbar.workspaceSwitcher")
    static let status = NSToolbarItem.Identifier("app.truongroom.toolbar.status")
    static let backupStatus = NSToolbarItem.Identifier("app.truongroom.toolbar.backupStatus")
}

/// The single main window: unified toolbar with Library | Develop | Export in stable
/// positions, a catalog-name placeholder and a compact save/jobs status area, and the
/// SwiftUI workspace content below (document 33).
@MainActor
final class MainWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    static let frameAutosaveName = "TruongRoomMainWindow"

    let workspaceController: WorkspaceController
    let catalogController: CatalogController
    let libraryController: LibraryController
    let importController: ImportController
    let developController: DevelopController
    /// S05b: the backup chip and banner flows.
    let backupUI: BackupUIController
    /// S06: the Export workspace (its running job joins the toolbar's Jobs text).
    let exportController: ExportController
    /// S07: background preview building and test-only diagnostics labels.
    let previewController: PreviewBuildController
    let diagnostics: DiagnosticsStatus
    private var exportJobsText = ""
    let workspaceSwitcher: NSSegmentedControl
    /// "Nothing to save" / "Saving…" / "Saved" / "Save failed" (S05; documents 26/33).
    private var saveText = "Nothing to save"
    /// `saved seq=<n> rev=<uuid>` and friends: the exact acknowledged revision.
    private var saveValue = "idle"
    private var jobsText = "No jobs"
    /// Toolbar save/jobs status ("Nothing to save · No jobs", "Importing 34/98").
    let statusLabel: NSTextField
    /// Toolbar catalog name ("No catalog open" or the package name).
    let catalogNameLabel: NSTextField
    /// "Read-only" badge next to the catalog name; hidden for writable sessions.
    let readOnlyBadge: NSTextField

    init(
        workspaceController: WorkspaceController, catalogController: CatalogController,
        libraryController: LibraryController, importController: ImportController, developController: DevelopController,
        backupUI: BackupUIController, exportController: ExportController, previewController: PreviewBuildController,
        diagnostics: DiagnosticsStatus
    ) {
        self.workspaceController = workspaceController
        self.catalogController = catalogController
        self.libraryController = libraryController
        self.importController = importController
        self.developController = developController
        self.backupUI = backupUI
        self.exportController = exportController
        self.previewController = previewController
        self.diagnostics = diagnostics
        statusLabel = Self.statusLabel(
            "Nothing to save · No jobs",
            identifier: "toolbar.status",
            accessibilityLabel: "Save status: nothing to save. Jobs: none."
        )
        let nameLabel = Self.statusLabel(
            "No catalog open", identifier: "toolbar.catalogName", accessibilityLabel: "Catalog: none open"
        )
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        catalogNameLabel = nameLabel
        let badge = Self.statusLabel("Read-only", identifier: "toolbar.readOnlyBadge", accessibilityLabel: "Read-only catalog")
        badge.textColor = .systemOrange
        badge.isHidden = true
        readOnlyBadge = badge

        let labels = Workspace.allCases.map(Self.title(for:))
        let switcher = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
        switcher.role = .tabs
        switcher.setAccessibilityIdentifier("workspaceSwitcher")
        switcher.setAccessibilityLabel("Workspace")
        for workspace in Workspace.allCases {
            switcher.setToolTip(Self.toolTip(for: workspace), forSegment: workspace.position)
        }
        self.workspaceSwitcher = switcher

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: LayoutMetrics.defaultWindowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TruongRoom"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.setAccessibilityIdentifier("mainWindow")

        let hostingView = NSHostingView(
            rootView: WorkspaceContainerView(
                controller: workspaceController, catalog: catalogController, library: libraryController,
                imports: importController, develop: developController, backup: backupUI, export: exportController,
                previews: previewController, diagnostics: diagnostics
            )
        )
        // Only the minimum size flows from SwiftUI to the window; the window never resizes
        // itself to fit content.
        hostingView.sizingOptions = [.minSize]
        window.contentView = hostingView

        super.init(window: window)

        switcher.target = self
        switcher.action = #selector(switcherChanged(_:))
        window.delegate = self

        let toolbar = NSToolbar(identifier: "app.truongroom.mainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [.workspaceSwitcher]
        window.toolbar = toolbar

        applyInitialFrame(to: window)
        syncSwitcher()

        workspaceController.addObserver { [weak self] change in
            self?.workspaceDidChange(change)
        }
        catalogController.addObserver { [weak self] summary in
            self?.catalogDidChange(summary)
        }
        importController.onStatusChange = { [weak self] jobs, _ in
            guard let self else { return }
            self.jobsText = jobs
            self.updateStatusLabel()
        }
        exportController.window = window
        exportController.onJobsChanged = { [weak self] text in
            guard let self else { return }
            self.exportJobsText = text
            self.updateStatusLabel()
        }
        developController.onSaveStateChanged = { [weak self] state in
            guard let self else { return }
            self.saveText = state.text
            self.saveValue = state.accessibilityValue
            self.updateStatusLabel()
        }
        // The canvas learns its screen's color space once it is in the window.
        developController.updateDisplaySpace()
    }

    private func updateStatusLabel() {
        // S06: a running export joins the import status ("Importing 34/98 · Exporting 4/12").
        let jobs: String
        if exportJobsText.isEmpty {
            jobs = jobsText
        } else {
            jobs = jobsText == "No jobs" ? exportJobsText : "\(jobsText) · \(exportJobsText)"
        }
        statusLabel.stringValue = "\(saveText) · \(jobs)"
        statusLabel.setAccessibilityLabel("Save status: \(saveText.lowercased()). Jobs: \(jobs).")
        statusLabel.setAccessibilityHelp(saveValue)
    }

    /// Shows the open catalog's name and, for read-only sessions, the Read-only badge
    /// (document 33: the top bar carries the catalog name).
    private func catalogDidChange(_ summary: CatalogSummary?) {
        guard let summary else {
            catalogNameLabel.stringValue = "No catalog open"
            catalogNameLabel.setAccessibilityLabel("Catalog: none open")
            readOnlyBadge.isHidden = true
            window?.title = "TruongRoom"
            return
        }
        catalogNameLabel.stringValue = summary.displayName
        let readOnly = !summary.mode.isWritable
        catalogNameLabel.setAccessibilityLabel("Catalog: \(summary.displayName)\(readOnly ? ", read-only" : "")")
        readOnlyBadge.isHidden = !readOnly
        readOnlyBadge.toolTip = readOnly ? Self.readOnlyExplanation(summary.mode) : nil
        window?.title = "\(summary.displayName) — TruongRoom"
    }

    static func readOnlyExplanation(_ mode: CatalogAccessMode) -> String {
        guard case .readOnly(let reason) = mode else { return "" }
        switch reason {
        case .openInAnotherProcess: return "Another TruongRoom process has this catalog open for editing."
        case .newerCatalog: return "A newer version of TruongRoom created this catalog."
        case .migrationPending: return "This catalog needs a format upgrade, which requires a verified backup first."
        case .readOnlyVolume: return "The catalog is on a read-only volume."
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MainWindowController is created in code")
    }

    static func title(for workspace: Workspace) -> String {
        switch workspace {
        case .library: "Library"
        case .develop: "Develop"
        case .export: "Export"
        }
    }

    static func toolTip(for workspace: Workspace) -> String {
        switch workspace {
        case .library: "Library (G, ⌥⌘1)"
        case .develop: "Develop (D, ⌥⌘2)"
        case .export: "Export (⌘⇧E, ⌥⌘3)"
        }
    }

    /// Default 1440×900 frame centered on the screen, unless a saved frame exists.
    private func applyInitialFrame(to window: NSWindow) {
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(origin: .zero, size: LayoutMetrics.defaultWindowSize)
        let size = CGSize(
            width: min(LayoutMetrics.defaultWindowSize.width, visible.width),
            height: min(LayoutMetrics.defaultWindowSize.height, visible.height)
        )
        let origin = CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        window.setFrame(NSRect(origin: origin, size: size), display: false)
        _ = window.setFrameUsingName(Self.frameAutosaveName)
        // ADR-153 item 11: a UI-test run reads a saved frame (its launch argument) but saves none in the app's own preferences.
        if CompositionRoot.uiTestSuite == nil { window.setFrameAutosaveName(Self.frameAutosaveName) }
    }

    @objc private func switcherChanged(_ sender: NSSegmentedControl) {
        guard let workspace = Workspace(position: sender.selectedSegment) else { return }
        workspaceController.activate(workspace, source: .switcher)
    }

    private func workspaceDidChange(_ change: WorkspaceSwitch) {
        syncSwitcher()
        guard change.changedWorkspace, let window else { return }
        // A text field in the outgoing workspace disappears; end its editing session so the
        // field editor does not keep keyboard focus in the new workspace.
        if window.firstResponder is NSText {
            window.makeFirstResponder(nil)
        }
    }

    private func syncSwitcher() {
        workspaceSwitcher.selectedSegment = workspaceController.active.position
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.catalogName, .flexibleSpace, .workspaceSwitcher, .flexibleSpace, .backupStatus, .status]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case .workspaceSwitcher:
            item.label = "Workspace"
            item.view = workspaceSwitcher
            item.visibilityPriority = .high
        case .catalogName:
            item.label = "Catalog"
            let stack = NSStackView(views: [catalogNameLabel, readOnlyBadge])
            stack.orientation = .horizontal
            stack.spacing = 6
            stack.detachesHiddenViews = true
            item.view = stack
            item.isBordered = false
        case .status:
            item.label = "Status"
            item.view = statusLabel
            item.isBordered = false
        case .backupStatus:
            // S05b: "Backing up… 42%" with Cancel, separate from Saving/Saved (brief section 7.2).
            item.label = "Backup"
            item.view = BackupStatusChipView(scheduler: backupUI.scheduler)
            item.isBordered = false
        default:
            return nil
        }
        return item
    }

    private static func statusLabel(_ text: String, identifier: String, accessibilityLabel: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityIdentifier(identifier)
        label.setAccessibilityLabel(accessibilityLabel)
        return label
    }
}
