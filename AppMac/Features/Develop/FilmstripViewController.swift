import AppKit
import PhotoApplication
import PhotoDomain

/// The Develop filmstrip (S04 brief section 6): a separate horizontal `NSCollectionView`,
/// one row in the 100 pt bottom region, sharing the Library's displayed order, selection
/// model, descriptor cache and thumbnail loader (not the grid's view: one NSView cannot
/// have two parents). Only visible items exist.
///
/// A plain click makes the photo active (inside a multi-selection the selection is kept);
/// ⌘/⇧-clicks change the selection like the grid. The active cell stays visible. Tier C
/// photos carry an "Unsupported" badge once inspected.
///
/// S19a: the Library workspace has its own instance (`context: .library`; one NSView cannot have
/// two parents). It shows the same displayed (filtered, sorted) order. There a click selects
/// like the grid, a double-click or Return opens Develop, ←/→ move the focus, ⌘A selects every
/// displayed photo, and the focused photo stays visible.
@MainActor
final class FilmstripViewController: NSObject, NSCollectionViewDelegate, NSCollectionViewPrefetching {
    /// Which workspace the strip belongs to (accessibility identifiers and click behavior).
    enum Context {
        case develop
        case library

        var collectionIdentifier: String {
            switch self {
            case .develop: "develop.filmstrip.collection"
            case .library: "library.filmstrip.collection"
            }
        }

        var scrollIdentifier: String {
            switch self {
            case .develop: "develop.filmstripScroll"
            case .library: "library.filmstripScroll"
            }
        }

        /// "filmstrip.item.<variant>" in Develop (S04), "library.filmstrip.item.<variant>" in Library.
        var itemPrefix: String {
            switch self {
            case .develop: "filmstrip.item."
            case .library: "library.filmstrip.item."
            }
        }
    }

    static let itemSide: CGFloat = 84
    static let spacing: CGFloat = 6
    static let itemIdentifier = NSUserInterfaceItemIdentifier("app.truongroom.filmstrip.item")

    let scrollView: NSScrollView
    let collectionView: FilmstripCollectionView
    let context: Context
    private unowned let library: LibraryController
    private var dataSource: NSCollectionViewDiffableDataSource<Int, VariantID>!
    /// Variants the provider cannot decode (badge "Unsupported").
    private(set) var unsupported: Set<VariantID> = []
    /// Visible cells without a thumbnail or a request ask again (scroll, resize, dropped request;
    /// S03 RU-6 round 2: before, only a selection change re-asked here).
    private lazy var rescan = VisibleThumbnailRescan { [weak self] in
        self?.updateQueueDemand()
        self?.requestMissingThumbnails()
    }

    init(library: LibraryController, context: Context = .develop) {
        self.library = library
        self.context = context
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: Self.itemSide, height: Self.itemSide)
        layout.minimumInteritemSpacing = Self.spacing
        layout.minimumLineSpacing = Self.spacing
        layout.sectionInset = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        let collection = FilmstripCollectionView()
        collection.collectionViewLayout = layout
        collection.isSelectable = false
        collection.backgroundColors = [.windowBackgroundColor]
        collection.setAccessibilityIdentifier(context.collectionIdentifier)
        collection.setAccessibilityLabel("Filmstrip")
        collection.register(GridItem.self, forItemWithIdentifier: Self.itemIdentifier)
        collectionView = collection
        let scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.setAccessibilityIdentifier(context.scrollIdentifier)
        scrollView = scroll
        super.init()
        collection.filmstrip = self
        collection.delegate = self
        collection.prefetchDataSource = self
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(scrolledOrResized(_:)), name: name, object: scroll.contentView)
        }
        dataSource = NSCollectionViewDiffableDataSource<Int, VariantID>(collectionView: collection) { [weak self] view, indexPath, id in
            MainActor.assumeIsolated {
                let item = view.makeItem(withIdentifier: Self.itemIdentifier, for: indexPath)
                if let item = item as? GridItem { self?.configure(item, id: id) }
                return item
            }
        }
    }

    func apply(_ order: DisplayedOrder) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, VariantID>()
        snapshot.appendSections([0])
        snapshot.appendItems(order.ids, toSection: 0)
        dataSource.apply(snapshot, animatingDifferences: false)
        refreshVisibleItems()
    }

    func selectionChanged() {
        refreshVisibleItems()
        if let followed { scrollToVisible(followed) }
    }

    /// The photo the strip keeps in view: Develop's active photo, or the Library's focused photo.
    private var followed: VariantID? {
        switch context {
        case .develop: library.selection.active
        case .library: library.selection.focused
        }
    }

    func descriptorsArrived(_ ids: Set<VariantID>) {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, let id = item.representedID, ids.contains(id) else { continue }
            configure(item, id: id)
        }
    }

    func markUnsupported(_ id: VariantID, _ isUnsupported: Bool) {
        if isUnsupported { unsupported.insert(id) } else { unsupported.remove(id) }
        refreshVisibleItems()
    }

    func resetBadges() {
        unsupported = []
        refreshVisibleItems()
    }

    /// Keeps the active photo and its immediate neighbors in view. `scrollToItems` never
    /// scrolled this strip (run 3 ledger: clip x stayed 0 while the active index passed the
    /// sixteenth visible item), so the strip scrolls its clip view itself from the layout's
    /// item frames: when the active item or a neighbor is outside the visible part, the
    /// active item is centered (clamped to the document).
    func scrollToVisible(_ id: VariantID) {
        guard let index = library.displayed.index(of: id), let layout = collectionView.collectionViewLayout,
              collectionView.numberOfSections > 0, index < collectionView.numberOfItems(inSection: 0) else { return }
        let count = min(library.displayed.ids.count, collectionView.numberOfItems(inSection: 0))
        let frames = [index - 1, index, index + 1].filter { $0 >= 0 && $0 < count }
            .compactMap { layout.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame }
        guard let active = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame, !frames.isEmpty else { return }
        let wanted = frames.dropFirst().reduce(frames[0]) { $0.union($1) }
        let clip = scrollView.contentView
        let visible = clip.bounds
        guard wanted.minX < visible.minX || wanted.maxX > visible.maxX else { return }
        let documentWidth = collectionView.frame.width
        let x = min(max(0, active.midX - visible.width / 2), max(0, documentWidth - visible.width))
        clip.scroll(to: NSPoint(x: x, y: visible.minY))
        scrollView.reflectScrolledClipView(clip)
    }

    /// uitest ledger: the strip's geometry and the items that exist now (evidence for RU-2/4/5/8).
    func visibleSummary() -> [String: any Sendable] {
        let items = collectionView.visibleItems().compactMap { $0 as? GridItem }
        let ids = items.compactMap { $0.representedID?.description }
        let active = library.selection.active?.description
        let clip = scrollView.contentView.bounds
        return [
            "visibleItems": ids.count, "activeVisible": active.map { ids.contains($0) } ?? false,
            "activeIndex": library.selection.active.flatMap { library.displayed.index(of: $0) } ?? -1,
            "count": library.displayed.ids.count, "clipX": Double(clip.minX), "clipWidth": Double(clip.width),
            "documentWidth": Double(collectionView.frame.width), "inWindow": scrollView.window != nil,
            "itemIdentifiers": items.prefix(3).map { $0.view.accessibilityIdentifier() },
        ]
    }

    /// Called when the strip joins a window or changes size (entering Develop).
    func scrollActiveIntoView() {
        if let followed { scrollToVisible(followed) }
    }

    private func refreshVisibleItems() {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, let id = item.representedID else { continue }
            item.applyState(state(for: id))
            item.setBadge(unsupported.contains(id) ? "Unsupported" : nil)
        }
        updateQueueDemand()
        requestMissingThumbnails()
    }

    private func requestMissingThumbnails() {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, item.needsThumbnailRequest, let id = item.representedID,
                  let descriptor = library.descriptor(id) else { continue }
            item.apply(descriptor, loader: library.thumbnails)
        }
    }

    /// The strip's share of the loader's queue (shared with the grid): the cells across its
    /// width plus two on each side; nothing while it is not in a window.
    private func updateQueueDemand() {
        let width = scrollView.window == nil ? 0 : scrollView.contentView.bounds.width
        let visible = Int((width / (Self.itemSide + Self.spacing)).rounded(.up))
        library.thumbnails.setVisibleDemand(visible == 0 ? 0 : visible + 4, for: self)
    }

    @objc private func scrolledOrResized(_ notification: Notification) {
        rescan.schedule()
    }

    private func state(for id: VariantID) -> GridItem.State {
        GridItem.State(
            selected: library.selection.isSelected(id), focused: library.selection.focused == id,
            active: library.selection.active == id,
            metadata: library.cachedDescriptor(id) != nil || library.isMetadataSaving(id) ? library.displayedMetadata(id) : nil,
            saving: library.isMetadataSaving(id), compact: true, variantBadge: library.variantBadge(id)
        )
    }

    /// Flags/ratings/labels changed: visible badges refresh (S05a).
    func metadataChanged() {
        refreshVisibleItems()
    }

    /// The accessibility label of the visible cell of `id` (integration tests), or nil.
    func accessibilityLabel(of id: VariantID) -> String? {
        collectionView.visibleItems().compactMap { $0 as? GridItem }.first { $0.representedID == id }?.view.accessibilityLabel()
    }

    private func configure(_ item: GridItem, id: VariantID) {
        if item.representedID != id {
            item.prepareForNewVariant(id, loader: library.thumbnails)
            item.accessibilityPrefix = context.itemPrefix
        }
        item.onThumbnailDropped = { [weak self] in self?.rescan.schedule() }
        item.applyState(state(for: id))
        item.setBadge(unsupported.contains(id) ? "Unsupported" : nil)
        if let descriptor = library.descriptor(id) {
            item.apply(descriptor, loader: library.thumbnails)
        } else {
            library.requestDescriptors([id])
        }
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        library.requestDescriptors(indexPaths.compactMap { library.displayed.ids[safe: $0.item] })
    }

    func clicked(at point: NSPoint, event: NSEvent) {
        guard let path = collectionView.indexPathForItem(at: point), let id = library.displayed.ids[safe: path.item] else { return }
        switch context {
        case .develop:
            library.filmstripClick(id, modifiers: event.modifierFlags)
        case .library:
            // The Library strip selects exactly like the grid (S19a).
            if event.clickCount >= 2 {
                library.open(id)
            } else {
                library.click(id, modifiers: event.modifierFlags)
            }
        }
    }

    /// Library strip only: ←/→ (with Shift: extend), Home/End and Return, like one grid row.
    /// Returns true when the key was handled. In Develop the key router owns ←/→.
    func handleKey(_ event: NSEvent) -> Bool {
        guard context == .library else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let extend = flags == [.shift]
        guard flags.isEmpty || extend else { return false }
        let move: LibrarySelectionModel.Move
        switch event.keyCode {
        case 123: move = .left
        case 124: move = .right
        case 115: move = .home
        case 119: move = .end
        case 36, 76: // Return, keypad Enter
            guard !extend else { return false }
            library.openFocused()
            return true
        default:
            return false
        }
        library.move(move, extend: extend, columns: 1, visibleRows: 1)
        return true
    }

    func selectAll() {
        library.selectAll()
    }
}

/// Routes clicks to the ID-based selection (never NSCollectionView's own selection).
final class FilmstripCollectionView: NSCollectionView {
    weak var filmstrip: FilmstripViewController?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // After the first layout pass, so the item frames exist.
        DispatchQueue.main.async { [weak self] in self?.filmstrip?.scrollActiveIntoView() }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        filmstrip?.clicked(at: convert(event.locationInWindow, from: nil), event: event)
    }

    /// Develop: ←/→ are routed by the Develop key router (photo navigation); other keys go up
    /// the chain. Library (S19a): the strip moves the focus itself.
    override func keyDown(with event: NSEvent) {
        if filmstrip?.handleKey(event) == true { return }
        nextResponder?.keyDown(with: event)
    }

    /// Library strip: ⌘A selects every displayed photo (the ID selection, not NSCollectionView's).
    override func selectAll(_ sender: Any?) {
        guard filmstrip?.context == .library else { return }
        filmstrip?.selectAll()
    }
}

/// NSCollectionView disables Select All itself when `isSelectable` is false (S03 ui-run-2), so
/// the Library strip validates it; the Develop strip keeps it disabled, as before.
extension FilmstripCollectionView: NSMenuItemValidation, NSUserInterfaceValidations {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        validateUserInterfaceItem(menuItem)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(selectAll(_:)) { return filmstrip?.context == .library }
        return responds(to: action)
    }
}
