import AppKit
import PhotoApplication
import PhotoDomain
import QuartzCore

/// The virtualized Library grid (documents 25/33; S03 brief section 5): `NSCollectionView`
/// with a flow layout of fixed square cells, fed a diffable snapshot of variant IDs. Only
/// visible items exist; each asks the controller for its descriptor and thumbnail.
///
/// `NSCollectionView`'s own selection is never the source of truth: clicks and keys go to
/// ``LibraryController`` (IDs), and item appearance is derived from it.
@MainActor
final class LibraryGridViewController: NSObject, NSCollectionViewDelegate, NSCollectionViewPrefetching {
    /// The default cell side; the footer slider changes it within ``itemSideRange`` (S19a).
    static let itemSide: CGFloat = 160
    static let itemSideRange: ClosedRange<CGFloat> = 96...256
    static let spacing: CGFloat = 8
    static let insets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)

    let scrollView: NSScrollView
    let collectionView: GridCollectionView
    private unowned let controller: LibraryController
    private var dataSource: NSCollectionViewDiffableDataSource<Int, VariantID>!
    private let layout: NSCollectionViewFlowLayout
    /// The current cell side in points.
    private(set) var currentItemSide: CGFloat = LibraryGridViewController.itemSide
    /// Visible cells without a thumbnail or a request ask again (scroll, resize, dropped request).
    private lazy var rescan = VisibleThumbnailRescan { [weak self] in
        self?.updateQueueDemand()
        self?.requestMissingThumbnails()
    }

    init(controller: LibraryController) {
        self.controller = controller
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: Self.itemSide, height: Self.itemSide)
        layout.minimumInteritemSpacing = Self.spacing
        layout.minimumLineSpacing = Self.spacing
        layout.sectionInset = Self.insets
        let collection = GridCollectionView()
        collection.collectionViewLayout = layout
        collection.autoresizingMask = [.width]
        collection.isSelectable = false
        collection.backgroundColors = [.controlBackgroundColor]
        collection.setAccessibilityIdentifier("library.grid")
        collection.setAccessibilityLabel("Photo grid")
        collection.register(GridItem.self, forItemWithIdentifier: GridItem.identifier)
        collectionView = collection
        self.layout = layout
        let scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.drawsBackground = true
        scroll.setAccessibilityIdentifier("library.gridScroll")
        scrollView = scroll
        super.init()
        collection.grid = self
        collection.delegate = self
        collection.prefetchDataSource = self
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView
        )
        // A resize changes how many cells are visible: the loader's queue limit follows (S03 RU-6 round 2).
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled(_:)), name: NSView.frameDidChangeNotification, object: scroll.contentView
        )
        dataSource = NSCollectionViewDiffableDataSource<Int, VariantID>(collectionView: collection) { [weak self] view, indexPath, id in
            MainActor.assumeIsolated {
                let item = view.makeItem(withIdentifier: GridItem.identifier, for: indexPath)
                if let item = item as? GridItem { self?.configure(item, id: id) }
                return item
            }
        }
    }

    // MARK: Snapshot

    /// Applies a new displayed order (IDs only). Selection is re-derived from IDs, so
    /// inserted rows never shift it.
    func apply(_ order: DisplayedOrder) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, VariantID>()
        snapshot.appendSections([0])
        snapshot.appendItems(order.ids, toSection: 0)
        dataSource.apply(snapshot, animatingDifferences: false)
        refreshVisibleItems()
    }

    func selectionChanged() {
        refreshVisibleItems()
    }

    /// S19a: what exactly is displayed, for the verifier's oracle (V94): the number of displayed
    /// photos and the SHA-256 of their variant IDs in displayed order. The footer's
    /// `library.displayedDigest` carries the same digest when the grid is replaced by a message.
    func setDisplayedSummary(count: Int, digest: String) {
        collectionView.setAccessibilityValue("displayed=\(count) digest=\(digest)")
    }

    /// S19a: the thumbnail-size slider. Cells are square; thumbnails are decoded at up to 512 px
    /// (ThumbnailLoader), which covers 256 pt on a Retina display.
    func setItemSide(_ side: CGFloat) {
        let clamped = min(max(side, Self.itemSideRange.lowerBound), Self.itemSideRange.upperBound)
        guard clamped != currentItemSide else { return }
        currentItemSide = clamped
        layout.itemSize = NSSize(width: clamped, height: clamped)
        layout.invalidateLayout()
        refreshVisibleItems()
    }

    func descriptorsArrived(_ ids: Set<VariantID>) {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, let id = item.representedID, ids.contains(id) else { continue }
            configure(item, id: id)
        }
    }

    /// The accessibility label of the visible cell of `id` (integration tests), or nil.
    func accessibilityLabel(of id: VariantID) -> String? {
        collectionView.visibleItems().compactMap { $0 as? GridItem }.first { $0.representedID == id }?.view.accessibilityLabel()
    }

    /// Re-requests the thumbnails of these variants (a rendered preview of the saved head
    /// may now exist; S04). Cells keep their current image until the new one arrives.
    func refreshThumbnails(_ ids: Set<VariantID>) {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, let id = item.representedID, ids.contains(id),
                  let descriptor = controller.descriptor(id) else { continue }
            item.refreshThumbnail(descriptor, loader: controller.thumbnails)
        }
    }

    /// Scrolls the focused photo into view (no movement when it is already visible). Lease 12 (S19b RU-K): back from
    /// Develop the re-parented grid showed another part of the catalog, and the photo just edited was off screen;
    /// Lightroom's Grid keeps the current photo in view.
    func revealFocused() {
        guard let focused = controller.selection.focused else { return }
        scrollToVisible(focused)
    }

    func scrollToVisible(_ id: VariantID) {
        // The collection view must already hold the item (lease 12: asking for an index it does not have yet raises).
        guard let index = controller.displayed.index(of: id), collectionView.numberOfSections > 0,
              index < collectionView.numberOfItems(inSection: 0) else { return }
        let path = IndexPath(item: index, section: 0)
        collectionView.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
    }

    private func refreshVisibleItems() {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, let id = item.representedID else { continue }
            item.applyState(state(for: id))
        }
        updateQueueDemand()
        requestMissingThumbnails()
    }

    /// uitest launches only (S19a RU-9): frame pacing while the grid scrolls.
    private var scrollMeter: GridScrollMeter?

    /// Starts recording `gridScroll` ledger records (uitest launches only; a normal launch has
    /// no ledger and no meter).
    func enableScrollMeter(ledger: FrameLedger) {
        scrollMeter = GridScrollMeter(view: scrollView, ledger: ledger) { [weak self] in
            guard let self else { return [:] }
            return ["itemSide": Double(self.currentItemSide), "displayed": self.controller.displayed.count, "columns": self.columns]
        }
    }

    /// The grid's share of the shared loader's queue: visible cells plus two rows. The filmstrip
    /// declares its own share (one loader serves both; S03 RU-6 round 2).
    private func updateQueueDemand() {
        controller.thumbnails.setVisibleDemand(visibleCapacity + 2 * columns, for: self)
    }

    /// After scrolling or resizing settles, visible cells whose request was dropped ask again.
    @objc private func scrolled(_ notification: Notification) {
        scrollMeter?.scrolled()
        rescan.schedule()
    }

    private func requestMissingThumbnails() {
        for item in collectionView.visibleItems() {
            guard let item = item as? GridItem, item.needsThumbnailRequest, let id = item.representedID,
                  let descriptor = controller.descriptor(id) else { continue }
            item.apply(descriptor, loader: controller.thumbnails)
        }
    }

    private func state(for id: VariantID) -> GridItem.State {
        GridItem.State(
            selected: controller.selection.isSelected(id), focused: controller.selection.focused == id,
            active: controller.selection.active == id,
            // S05a: badges once the descriptor (acknowledged values) or a prediction exists.
            metadata: controller.cachedDescriptor(id) != nil || controller.isMetadataSaving(id) ? controller.displayedMetadata(id) : nil,
            saving: controller.isMetadataSaving(id), collectionMark: controller.collectionMark?(id),
            variantBadge: controller.variantBadge(id)
        )
    }

    // MARK: Items

    private func configure(_ item: GridItem, id: VariantID) {
        if item.representedID != id {
            item.prepareForNewVariant(id, loader: controller.thumbnails)
        }
        item.onThumbnailDropped = { [weak self] in self?.rescan.schedule() }
        item.applyState(state(for: id))
        if let descriptor = controller.descriptor(id) {
            item.apply(descriptor, loader: controller.thumbnails)
        } else {
            controller.requestDescriptors([id])
        }
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let ids = indexPaths.compactMap { controller.displayed.ids[safe: $0.item] }
        controller.requestDescriptors(ids)
    }

    // MARK: Geometry for keyboard paging

    var columns: Int {
        let width = collectionView.bounds.width - Self.insets.left - Self.insets.right
        return max(1, Int((width + Self.spacing) / (currentItemSide + Self.spacing)))
    }

    var visibleRows: Int {
        max(1, Int((scrollView.contentView.bounds.height + Self.spacing) / (currentItemSide + Self.spacing)))
    }

    private var visibleCapacity: Int { columns * (visibleRows + 1) }

    // MARK: Input from GridCollectionView

    func clicked(at point: NSPoint, event: NSEvent) {
        guard let path = collectionView.indexPathForItem(at: point), let id = controller.displayed.ids[safe: path.item] else {
            return
        }
        if event.clickCount >= 2 {
            controller.open(id)
        } else if event.modifierFlags.intersection([.command, .shift, .control, .option]) == [.option],
                  controller.variantBadge(id) != nil, controller.cachedDescriptor(id)?.stack?.isActive == true {
            // S20c: ⌥-click on a stacked photo is Select Stack (U20-6).
            controller.click(id, modifiers: [])
            controller.onSelectStack?(id)
        } else {
            controller.click(id, modifiers: event.modifierFlags)
        }
    }

    /// Returns true when the key was handled.
    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let extend = flags == [.shift]
        guard flags.isEmpty || extend else { return false }
        let move: LibrarySelectionModel.Move
        switch event.keyCode {
        case 123: move = .left
        case 124: move = .right
        case 126: move = .up
        case 125: move = .down
        case 116: move = .pageUp
        case 121: move = .pageDown
        case 115: move = .home
        case 119: move = .end
        case 36, 76: // Return, keypad Enter
            guard !extend else { return false }
            controller.openFocused()
            return true
        default:
            return false
        }
        controller.move(move, extend: extend, columns: columns, visibleRows: visibleRows)
        return true
    }

    func selectAll() {
        controller.selectAll()
    }

    // MARK: Dragging photos onto a collection (S19b)

    /// The pasteboard text of a photo drag (a marker only: the photos travel in the controller's
    /// frozen ``LibraryController/draggedVariants``; the drag never leaves the application).
    static let dragText = "TruongRoom photos"

    /// A plain press on an already selected photo of a multi-selection keeps the selection until
    /// the button is released, so the whole selection can be dragged.
    func pressKeepsSelection(at point: NSPoint, event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags.isEmpty, event.clickCount == 1, let path = collectionView.indexPathForItem(at: point),
              let id = controller.displayed.ids[safe: path.item]
        else { return false }
        return controller.selection.isSelected(id) && controller.selection.selectedCount > 1
    }

    /// The dragging item of a drag that began on the photo at `point`, or nil when no photo is there.
    func dragItem(at point: NSPoint) -> NSDraggingItem? {
        guard let path = collectionView.indexPathForItem(at: point), let id = controller.displayed.ids[safe: path.item] else { return nil }
        let variants = controller.beginDrag(from: id)
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(Self.dragText, forType: .string)
        let item = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let frame = collectionView.frameForItem(at: path.item)
        let side = min(frame.width, 96)
        item.setDraggingFrame(
            NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side), contents: Self.dragImage(count: variants.count, side: side)
        )
        return item
    }

    /// "3 photos" on a rounded tile (the drag never shows a photo that is not being dragged).
    static func dragImage(count: Int, side: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.controlAccentColor.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8).fill()
            let text = count == 1 ? "1 photo" : "\(count) photos"
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
            return true
        }
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        controller.endDrag()
    }
}

/// The collection view: routes mouse, keys and ⌘A (Edit ▸ Select All sends `selectAll:`)
/// to the ID-based selection instead of `NSCollectionView`'s index selection.
final class GridCollectionView: NSCollectionView {
    weak var grid: LibraryGridViewController?
    /// S19b: the press a drag may start from, and a click held back until the button is released.
    private var pressPoint: NSPoint?
    private var pressEvent: NSEvent?
    private var clickDeferred = false
    private var dragStarted = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        pressPoint = point
        pressEvent = event
        dragStarted = false
        if grid?.pressKeepsSelection(at: point, event: event) == true {
            clickDeferred = true
            return
        }
        clickDeferred = false
        grid?.clicked(at: point, event: event)
    }

    /// A drag of at least 4 pt from a photo starts a drag session of the frozen photos (within
    /// the application only: onto a collection in the left panel).
    override func mouseDragged(with event: NSEvent) {
        guard !dragStarted, let origin = pressPoint, let pressEvent else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - origin.x, point.y - origin.y) >= 4, let item = grid?.dragItem(at: origin) else { return }
        dragStarted = true
        clickDeferred = false
        setDraggingSourceOperationMask(.copy, forLocal: true)
        setDraggingSourceOperationMask([], forLocal: false)
        beginDraggingSession(with: [item], event: pressEvent, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if clickDeferred, !dragStarted, let pressEvent, let origin = pressPoint {
            grid?.clicked(at: origin, event: pressEvent)
        }
        pressPoint = nil
        pressEvent = nil
        clickDeferred = false
        dragStarted = false
    }

    override func keyDown(with event: NSEvent) {
        if grid?.handleKey(event) != true { super.keyDown(with: event) }
    }

    override func selectAll(_ sender: Any?) {
        grid?.selectAll()
    }
}

/// NSCollectionView disables Select All itself when `isSelectable` is false (observed S03
/// ui-run-2: ⌘A did nothing), so the grid validates it: ⌘A always selects every photo.
extension GridCollectionView: NSMenuItemValidation, NSUserInterfaceValidations {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        validateUserInterfaceItem(menuItem)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(selectAll(_:)) { return grid != nil }
        return responds(to: action)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Frame pacing of the Library grid while it scrolls, for automated real-use runs only (S19a
/// RU-9; S19 brief section 3.4 "scroll frame interval p95 with hitch count"). While the clip view
/// keeps moving, a display link on the main run loop is sampled: the intervals between its
/// callbacks are the display's refresh period when the main thread keeps up, and a multiple of it
/// when a callback was missed (a hitch). 0.5 s after the last movement one `gridScroll` ledger
/// record is written: frames, p50/p95/max interval, hitches (> 1.5 refresh periods) and the
/// longest interval. This measures main-thread pacing, not GPU presentation times.
@MainActor
final class GridScrollMeter: NSObject {
    static let settle: CFTimeInterval = 0.5
    static let maximumSamples = 36_000

    private let ledger: FrameLedger
    private weak var view: NSView?
    private let context: () -> [String: any Sendable]
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var lastScroll: CFTimeInterval = 0
    private var started: CFTimeInterval = 0
    private var refreshPeriod: CFTimeInterval = 0
    private var intervals: [Double] = []

    init(view: NSView, ledger: FrameLedger, context: @escaping () -> [String: any Sendable]) {
        self.view = view
        self.ledger = ledger
        self.context = context
    }

    func scrolled() {
        lastScroll = CACurrentMediaTime()
        guard link == nil, let view, view.window != nil else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        started = lastScroll
        lastTimestamp = 0
        intervals = []
    }

    @objc private func tick(_ link: CADisplayLink) {
        if lastTimestamp > 0 { intervals.append((link.timestamp - lastTimestamp) * 1000) }
        lastTimestamp = link.timestamp
        refreshPeriod = link.duration
        if CACurrentMediaTime() - lastScroll > Self.settle || intervals.count >= Self.maximumSamples { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        // The settle time after the last movement is not scrolling.
        let scrolling = intervals.dropLast(Int((Self.settle / max(refreshPeriod, 0.001)).rounded(.down)))
        guard scrolling.count >= 5 else { return }
        let sorted = scrolling.sorted()
        let period = refreshPeriod * 1000
        var fields = context()
        fields["frames"] = sorted.count
        fields["p50Ms"] = sorted[sorted.count / 2]
        fields["p95Ms"] = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        fields["maxMs"] = sorted[sorted.count - 1]
        fields["refreshPeriodMs"] = period
        fields["hitches"] = sorted.filter { $0 > period * 1.5 }.count
        fields["durationMs"] = (lastScroll - started) * 1000
        fields["measure"] = "display-link callback intervals on the main run loop"
        ledger.record("gridScroll", fields)
    }
}
