import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// The Library loupe (S20d; S20 brief section 6.2; ADR-051 item 4; document 33 line 28).
///
/// - `E` (Library grid or Develop) and Space (Library grid) show the focused photo large in the
///   Library's center; `G` returns to the grid with the selection kept and the scroll position kept
///   (the grid only scrolls when the loupe moved to a photo that is out of view). Double-click and
///   Return keep opening Develop (U20-4).
/// - It shows the photo's **Saved** settings only (D4-14, S05 brief): the head revision as the catalog
///   has it, never a pending, recovering or failed Develop edit. A newly Saved head is shown once it
///   is acknowledged.
/// - ← / → step through the Library's display order (filters, sort, stacks), `Z` (and Space, a click)
///   toggles Fit / 100 % through the same full-resolution path as Develop, `D` opens Develop on the
///   shown photo. Flag, rating and label keys act on the shown photo only.
/// - Nothing here writes to the catalog, history, a recipe or an export (D3). Its visibility is
///   window UI state (not persisted).
@MainActor
@Observable
final class LibraryLoupeController {
    /// The loupe is shown in place of the grid (Library window state).
    private(set) var isVisible = false
    private(set) var displayedVariant: VariantID?
    /// "IMG_0042.CR3" or "IMG_0042.CR3 · Copy 1".
    private(set) var fileName = ""

    @ObservationIgnored let viewer: PhotoViewerController
    @ObservationIgnored private let library: LibraryController
    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private let workspaces: WorkspaceController
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var openSerial = 0
    /// The focused photo when the loupe opened (G scrolls the grid only when it changed since).
    @ObservationIgnored private var focusedAtOpen: VariantID?

    init(viewer: PhotoViewerController, library: LibraryController, sessions: CatalogSessionController, workspaces: WorkspaceController,
         ledger: FrameLedger?) {
        self.viewer = viewer
        self.library = library
        self.sessions = sessions
        self.workspaces = workspaces
        self.ledger = ledger
    }

    /// The photo flag, rating and label keys act on while the loupe is shown (nil: the grid's rules).
    var metadataTarget: VariantID? {
        isVisible && workspaces.active == .library ? displayedVariant : nil
    }

    // MARK: Keys and commands

    /// A loupe key (from the key router; never in a text field). Returns true when consumed.
    @discardableResult
    func handle(_ action: LoupeKeyAction, source: String) -> Bool {
        switch action {
        case .open:
            return open(source: source)
        case .close:
            guard isVisible else { return false }
            close(source: source)
            return true
        case .toggleZoom:
            guard isVisible else { return false }
            guard viewer.zoomAllowed else {
                NSSound.beep()
                return true
            }
            viewer.toggleZoom(timestamp: NSApp.currentEvent?.timestamp)
            return true
        case .previous, .next:
            guard isVisible else { return false }
            let moved = step(action == .next ? 1 : -1)
            if !moved { NSSound.beep() }
            return true
        case .develop:
            guard isVisible else { return false }
            ledger?.record("loupeDevelop", ["variant": displayedVariant?.description ?? "none"])
            // Develop opens on the shown photo (it becomes the active one), as Return does in the grid.
            library.openFocused()
            return true
        }
    }

    /// Why the loupe cannot open now, or nil.
    var openBlockedReason: String? {
        guard workspaces.active != .export else { return "The loupe is in Library and Develop" }
        guard library.catalogSummary != nil, library.support == .supported else { return "Open a catalog first" }
        guard library.selection.focused ?? library.selection.active != nil else { return "Select a photo first" }
        return nil
    }

    /// `E`, Space or View ▸ Loupe: the focused photo (from Develop: its active photo) in the loupe.
    @discardableResult
    func open(source: String) -> Bool {
        if let reason = openBlockedReason {
            ledger?.record("loupeRefused", ["reason": reason, "source": source])
            NSSound.beep()
            return true
        }
        let fromDevelop = workspaces.active == .develop
        let target = fromDevelop ? (library.selection.active ?? library.selection.focused) : (library.selection.focused ?? library.selection.active)
        guard let target else { return false }
        focusedAtOpen = library.selection.focused
        let wasVisible = isVisible
        isVisible = true
        ledger?.record("loupeOpen", ["variant": target.description, "source": source, "from": fromDevelop ? "develop" : "library",
                                     "selected": library.selection.selectedCount])
        // The photo first (its record is read asynchronously), then the viewer is shown: from Develop
        // by the workspace observer (``workspaceDidChange(to:)``), which then finds it already chosen.
        if !wasVisible || displayedVariant != target { show(target, cause: source) }
        if fromDevelop {
            workspaces.activate(.library, source: .keyboardShortcut)
        } else {
            viewer.setVisible(true)
        }
        focusCanvas()
        return true
    }

    /// `G` (or View ▸ Grid): back to the grid. The selection is untouched; the grid scrolls only when
    /// the loupe moved the focus to another photo.
    func close(source: String) {
        guard isVisible else { return }
        isVisible = false
        viewer.setVisible(false)
        refreshRenderedThumbnails()
        let focused = library.selection.focused
        ledger?.record("loupeClose", ["variant": displayedVariant?.description ?? "none", "source": source,
                                      "focusMoved": focused != focusedAtOpen, "selected": library.selection.selectedCount])
        if let focused, focused != focusedAtOpen { library.grid.scrollToVisible(focused) }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.library.grid.collectionView.window else { return }
            window.makeFirstResponder(self.library.grid.collectionView)
        }
    }

    /// ← / →: the previous / next photo in Library display order (it becomes the only selection,
    /// as the grid's plain arrows do). False at either end.
    private func step(_ delta: Int) -> Bool {
        guard let current = displayedVariant ?? library.selection.focused, let index = library.displayed.index(of: current),
              library.displayed.ids.indices.contains(index + delta)
        else { return false }
        library.move(delta > 0 ? .right : .left, extend: false, columns: 1, visibleRows: 1)
        ledger?.record("loupeStep", ["delta": delta, "from": current.description, "to": library.selection.focused?.description ?? "none"])
        return true
    }

    // MARK: Links

    func workspaceDidChange(to workspace: Workspace) {
        let shown = isVisible && workspace == .library
        if !shown, viewer.isVisible { refreshRenderedThumbnails() }
        viewer.setVisible(shown)
        guard shown else { return }
        viewer.reassertPins()
        if let focused = library.selection.focused, focused != displayedVariant { show(focused, cause: "workspace") }
        focusCanvas()
    }

    /// The Library selection changed: the loupe follows the focused photo.
    func selectionChanged() {
        guard isVisible, workspaces.active == .library, let focused = library.selection.focused, focused != displayedVariant else { return }
        show(focused, cause: "selection")
    }

    /// Saved heads moved (an acknowledged edit, undo, batch, metadata): the shown photo is read again
    /// and rendered again only when its Saved recipe changed.
    func headsChanged(_ variants: Set<VariantID>) {
        guard isVisible, let shown = displayedVariant, variants.contains(shown) else { return }
        let serial = openSerial
        Task { [weak self] in
            guard let self, let query = await self.sessions.currentStore?.developQuery,
                  let record = try? await query.developSource(for: shown), self.openSerial == serial, self.displayedVariant == shown
            else { return }
            guard record.headRecipeHash != self.viewer.record?.headRecipeHash else { return }
            self.present(record, cause: "savedHead")
        }
    }

    func descriptorsArrived(_ ids: Set<VariantID>) {
        if let shown = displayedVariant, ids.contains(shown), let name = library.descriptor(shown)?.displayName { fileName = name }
    }

    func catalogDidChange() {
        openSerial += 1
        isVisible = false
        displayedVariant = nil
        fileName = ""
        viewer.setVisible(false)
        viewer.catalogDidChange()
    }

    // MARK: Showing

    private func show(_ id: VariantID, cause: String) {
        displayedVariant = id
        fileName = library.descriptor(id)?.displayName ?? ""
        // ADR-115 review E/F finding 6: the name and the flag/rating/label target are this photo's now,
        // so the previous photo's frame leaves the canvas now, not after this photo's record is read.
        // Orchestrator 2026-11-02: and this photo's own grid thumbnail shows at once, labeled "Loading…".
        let (image, kind) = DevelopController.thumbnail(library.thumbnails.cachedOutcome(id))
        viewer.photoChanged(to: id, thumbnail: image.flatMap { image in kind.map { (image: image, kind: $0) } })
        openSerial += 1
        let serial = openSerial
        Task { [weak self] in
            guard let self, let query = await self.sessions.currentStore?.developQuery else { return }
            let record = try? await query.developSource(for: id)
            guard self.openSerial == serial, self.displayedVariant == id else { return }
            guard let record else {
                self.viewer.clear(state: .missing)
                return
            }
            self.present(record, cause: cause)
            var neighbors: [DevelopSourceRecord] = []
            for neighbor in PrefetchPolicy.neighbors(of: id, in: self.library.displayed) {
                if let found = try? await query.developSource(for: neighbor) { neighbors.append(found) }
            }
            guard self.openSerial == serial else { return }
            self.viewer.setNeighbors(neighbors)
        }
    }

    /// The Saved head: the record's own recipe and stored hash (a rejected head renders nothing; the
    /// coordinator reports it as needing a newer build).
    private func present(_ record: DevelopSourceRecord, cause: String) {
        viewer.show(record: record, values: record.recipe?.values ?? .identity, recipeHash: record.headRecipeHash,
                    catalogID: library.catalogSummary?.catalogID, timestamp: NSApp.currentEvent?.timestamp, cause: cause)
    }

    /// Rendered previews stored while the loupe was shown replace camera previews in the grid.
    private func refreshRenderedThumbnails() {
        let rendered = viewer.takeRenderedThisSession()
        guard !rendered.isEmpty else { return }
        library.thumbnails.invalidate(rendered)
        library.grid.refreshThumbnails(rendered)
    }

    private func focusCanvas() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, let window = self.viewer.canvas.window else { return }
            window.makeFirstResponder(self.viewer.canvas)
        }
    }

    /// `active=… shown=… visible=… file=…` (no visible text; the UI tests read it).
    var accessibilityValue: String {
        "visible=\(isVisible ? "yes" : "no") shown=\(displayedVariant?.description ?? "none") "
            + "focused=\(library.selection.focused?.description ?? "none") selected=\(library.selection.selectedCount)"
    }
}
