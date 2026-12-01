import AppKit
import Observation
import os
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Library grid state, owned by the composition root so it survives SwiftUI view rebuilds
/// and workspace switches (document 33: "Preserve scroll/selection when returning from
/// Develop"; S03 brief section 5).
///
/// - The displayed order is an ID snapshot from one indexed query; descriptors are fetched
///   only for visible/prefetch ranges into a bounded cache of 1,024 entries.
/// - Selection lives in ``LibrarySelectionModel`` as variant IDs; index paths are derived.
/// - Committed import chunks trigger a debounced (≤4 Hz) re-query and diff apply.
/// - S19a: the filter bar's state, Filters On/Off and the sort order are window UI state held
///   here (never catalog data). Each change asks the catalog for the filtered, sorted ID list on
///   the reader pool (a newer request supersedes an older one) and applies it as a diff, so the
///   selection keeps its IDs and drops only what is no longer displayed (C19-11). A saved flag,
///   rating, label or edit re-runs the query when the rule or the sort depends on it.
@MainActor
@Observable
final class LibraryController {
    static let descriptorCacheLimit = 1024
    static let reloadDebounce: Duration = .milliseconds(250)
    /// The filter text applies after this pause, or at once on Return (S19 brief section 4).
    static let textDebounce: Duration = .milliseconds(250)
    /// UI preferences (S19a). The rule is stored as its canonical bytes with the catalog it
    /// belongs to; a filter is never carried into another catalog.
    static let filterRuleKey = "TRLibraryFilterRule"
    static let filterCatalogKey = "TRLibraryFilterCatalog"
    static let filtersEnabledKey = "TRLibraryFiltersEnabled"
    static let sortKey = "TRLibrarySort"
    static let filterBarVisibleKey = "TRLibraryFilterBarVisible"
    static let thumbnailSideKey = "TRLibraryThumbnailSide"
    static let metadataBrowserVisibleKey = "TRLibraryMetadataBrowserVisible"

    private(set) var displayed = DisplayedOrder.empty
    private(set) var selection = LibrarySelectionModel()
    private(set) var support: LibrarySupport?
    private(set) var catalogSummary: CatalogSummary?
    /// A failure to read the Library, shown instead of the grid (never a silent empty grid).
    private(set) var loadError: String?
    /// The descriptor of the active variant (Develop placeholder), when cached.
    private(set) var activeDescriptor: VariantDescriptor?
    /// Bumped when descriptors arrive, so views that read the (unobserved) cache refresh.
    private(set) var descriptorRevision = 0
    /// True once a rendered (S04) thumbnail has been shown this session (footer note).
    private(set) var renderedThumbnailsSeen = false
    /// S19d-1: true once a rendered file's own preview ("file preview") has been shown this session.
    private(set) var filePreviewsSeen = false
    /// S05a: the 2 s footer feedback after a flag/rating/label ("Rated 50 photos: 3 stars").
    private(set) var metadataFeedback: String?
    /// S05a: bumped when a shown flag/rating/label changes (Quick Info refreshes).
    private(set) var metadataRevision = 0

    // S19a: filter bar, sort and view state.
    /// What the filter bar holds (shown even while Filters are off).
    private(set) var filter = LibraryFilterState()
    /// Filters On/Off (⌘L): off shows the whole source and keeps the bar's state.
    private(set) var filtersEnabled = true
    private(set) var sort = LibrarySort.standard
    /// `\` shows or hides the bar; a hidden bar keeps filtering.
    private(set) var filterBarVisible = true
    private(set) var source = LibrarySource.allPhotographs
    /// Photos in the source before the filter ("312 of 10,000 photos").
    private(set) var totalCount = 0
    /// True when the displayed list is the result of a filter rule.
    private(set) var displayedIsFiltered = false
    /// The sort order of the displayed list (the last applied request's).
    private(set) var displayedSort = LibrarySort.standard
    /// SHA-256 (hex) of the displayed variant IDs, 16 network-order bytes each, in displayed
    /// order (`library.displayedDigest`; the verifier's oracle V94 compares it). Empty only when
    /// no digester was injected (tests).
    private(set) var displayedDigest = ""
    /// A footer note about the saved filter ("could not be restored"), or nil.
    private(set) var filterNotice: String?
    /// Grid cell side in points (96–256; the footer slider).
    private(set) var thumbnailSide = Double(LibraryGridViewController.itemSide)
    /// Bumped by ⌘F: the filter bar gives the text field focus.
    private(set) var filterFocusRequest = 0
    /// "Metadata ▾": the column browser below the bar (a hidden browser keeps its selections).
    private(set) var metadataBrowserVisible = false
    /// Each column's values and counts under the filters to its left (Lightroom's cascade), read
    /// after every applied query while the browser is visible.
    private(set) var facets: [LibraryMetadataColumn: [LibraryFacetCount]] = [:]
    /// A column refused another value ("at most 12 values"), or nil.
    private(set) var metadataNotice: String?
    /// The displayed-order generation the column counts were read for (`library.facetsGeneration`;
    /// automation waits until it equals the displayed generation before reading counts).
    private(set) var facetsGeneration: Int64 = -1

    // S19b: sources (the Catalog, Folders and Collections panels).
    /// True when a saved flag, rating, label or edit can change which photos the source holds
    /// (a smart collection): the debounced re-query then runs as for a filter rule.
    private(set) var sourceDependsOnHeadState = false
    /// What the grid says when the source shows nothing ("This collection has no photos").
    private(set) var emptySourceText: String?
    /// A footer note about the shown source itself, or nil (ADR-115 area review finding 10b: a
    /// collection set with a smart collection inside whose rule cannot be read is partly shown).
    private(set) var sourceNotice: String?
    /// The name of the shown collection or folder (nil: the source's own name).
    private(set) var sourceName: String?

    @ObservationIgnored let thumbnails: ThumbnailLoader
    @ObservationIgnored var onOpenInDevelop: ((VariantID) -> Void)?
    /// S20c: ⌥-click on a stacked photo (Select Stack).
    @ObservationIgnored var onSelectStack: ((VariantID) -> Void)?
    /// S04: the Develop controller and filmstrip follow the active variant, the displayed
    /// order, arriving descriptors and selection changes (they share this state).
    @ObservationIgnored var onActiveChanged: ((VariantID?) -> Void)?
    @ObservationIgnored var onOrderApplied: ((DisplayedOrder) -> Void)?
    @ObservationIgnored var onDescriptorsArrived: ((Set<VariantID>) -> Void)?
    @ObservationIgnored var onSelectionChanged: (() -> Void)?
    /// S05a: the shown flag/rating/label of a variant (the durable path's prediction over the
    /// acknowledged descriptor value) and whether a command for it is still saving.
    @ObservationIgnored var metadataDisplay: ((VariantID, PhotoMetadata) -> PhotoMetadata)?
    @ObservationIgnored var metadataSaving: ((VariantID) -> Bool)?
    /// S05a: shown flags/ratings/labels changed (the Develop filmstrip refreshes its badges).
    @ObservationIgnored var onMetadataChanged: ((Set<VariantID>) -> Void)?
    /// S19b: the panels and commands of the Library's sources (set once by the composition root;
    /// the workspace view shows them).
    @ObservationIgnored var sources: SourcesPanelController?
    /// S19b: the grid mark of a photo in the target collection ("in Quick Collection"), or nil.
    @ObservationIgnored var collectionMark: ((VariantID) -> String?)?
    /// S19b: the photos a drag from the grid carries, frozen when the drag began.
    @ObservationIgnored private(set) var draggedVariants: [VariantID]?
    /// S19c: the right panel's Keywording, Keyword List and Metadata sections (owned by the
    /// composition root; the workspace view and the filter bar read it from here).
    @ObservationIgnored weak var metadataPanel: MetadataPanelController?
    /// S20d: the Library loupe (`E`, Space; `G` back), shown over the grid in the center region.
    @ObservationIgnored weak var loupe: LibraryLoupeController?
    @ObservationIgnored private var feedbackToken = 0
    @ObservationIgnored private var lastReportedActive: VariantID?
    /// The AppKit grid, created once and kept for the session so its scroll position
    /// survives workspace switches.
    @ObservationIgnored private(set) var grid: LibraryGridViewController!
    /// S19a: the Library's own bottom filmstrip (the same displayed order and selection).
    @ObservationIgnored private(set) var filmstrip: FilmstripViewController!
    @ObservationIgnored private let preferences: (any PreferenceStore)?
    @ObservationIgnored private let ruleCodec: (any LibraryRuleCodec)?
    @ObservationIgnored private let digester: (any ContentDigester)?
    /// uitest launches only: `libraryQuery` records (query and apply times, counts, digest).
    @ObservationIgnored private let ledger: FrameLedger?
    /// The request of the newest reload (a change that asks for the same list reads nothing).
    @ObservationIgnored private var requestedRequest: LibraryQueryRequest?
    @ObservationIgnored private var textToken = 0
    /// The newest facet read; an older, slower one never replaces it.
    @ObservationIgnored private var facetSerial = 0

    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private var descriptors = DescriptorCache(limit: LibraryController.descriptorCacheLimit)
    @ObservationIgnored private var pendingDescriptorIDs: Set<VariantID> = []
    @ObservationIgnored private var queuedDescriptorIDs: [VariantID] = []
    @ObservationIgnored private var descriptorFetchScheduled = false
    @ObservationIgnored private var reloadScheduled = false
    /// Variants whose Saved head moved (S05): their thumbnails are re-requested once the new
    /// descriptors (with the new head hash) arrive.
    @ObservationIgnored private var thumbnailRefreshAfterDescriptors: Set<VariantID> = []
    @ObservationIgnored private var generation: Int64 = 0
    /// Changes whenever the open catalog changes; results of older reads are discarded.
    @ObservationIgnored private var catalogEpoch = 0
    /// Increases for every reload request; only the newest reload's result is applied, so
    /// an older, slower read can never replace a newer order (review N2).
    @ObservationIgnored private var reloadSerial = 0
    /// S20c: photos to select once a re-query shows them (new copies, a stack's members), whether
    /// the first becomes active (⌘' in Develop), and whether every one must be shown first (Select
    /// Stack of a collapsed stack waits for its expansion).
    @ObservationIgnored private var pendingSelection: (ids: [VariantID], activate: Bool, waitForAll: Bool, expires: ContinuousClock.Instant)?

    init(
        sessions: CatalogSessionController, thumbnails: ThumbnailLoader, preferences: (any PreferenceStore)? = nil,
        ruleCodec: (any LibraryRuleCodec)? = nil, digester: (any ContentDigester)? = nil, ledger: FrameLedger? = nil
    ) {
        self.sessions = sessions
        self.thumbnails = thumbnails
        self.preferences = preferences
        self.ruleCodec = ruleCodec
        self.digester = digester
        self.ledger = ledger
        grid = LibraryGridViewController(controller: self)
        filmstrip = FilmstripViewController(library: self, context: .library)
        // Nothing is displayed yet: the digest of no IDs (never an empty accessibility value).
        displayedDigest = digest(of: [])
        grid.setDisplayedSummary(count: 0, digest: displayedDigest)
        if let ledger { grid.enableScrollMeter(ledger: ledger) }
        restoreViewPreferences()
        thumbnails.onRenderedThumbnail = { [weak self] in
            if self?.renderedThumbnailsSeen == false { self?.renderedThumbnailsSeen = true }
        }
        thumbnails.onFilePreview = { [weak self] in
            if self?.filePreviewsSeen == false { self?.filePreviewsSeen = true }
        }
    }

    /// The footer's thumbnail note (S03 wording until a rendered preview is shown).
    /// S19d-1: once a JPEG/HEIC/TIFF/PNG file's own preview is shown, the note says so (C19-6).
    var thumbnailNote: String {
        let base = renderedThumbnailsSeen ? "Thumbnails: rendered previews where available, else camera previews" : "Thumbnails: camera previews"
        return filePreviewsSeen ? base + "; file previews for JPEG, HEIC, TIFF and PNG files" : base
    }

    var photoCount: Int { displayed.count }

    /// "1 active / N selected" (document 02; brief section 5).
    var selectionStatus: String {
        "\(selection.focused == nil ? 0 : 1) active / \(selection.selectedCount) selected"
    }

    var focusedDescriptor: VariantDescriptor? {
        _ = descriptorRevision
        return selection.focused.flatMap { descriptors.peek($0) }
    }

    // MARK: Catalog lifecycle

    func catalogDidChange(_ summary: CatalogSummary?) {
        catalogSummary = summary
        catalogEpoch += 1
        descriptors.removeAll()
        pendingDescriptorIDs = []
        thumbnailRefreshAfterDescriptors = []
        queuedDescriptorIDs = []
        descriptorFetchScheduled = false
        thumbnails.reset()
        metadataFeedback = nil
        metadataRevision += 1
        selection.clear()
        lastReportedActive = nil
        activeDescriptor = nil
        loadError = nil
        support = nil
        requestedRequest = nil
        totalCount = 0
        displayedIsFiltered = false
        displayedSort = sort
        // S19b: a source belongs to one catalog; a newly opened catalog shows All Photographs.
        source = .allPhotographs
        sourceDependsOnHeadState = false
        emptySourceText = nil
        sourceNotice = nil
        sourceName = nil
        draggedVariants = nil
        restoreFilter(for: summary)
        facets = [:]
        facetsGeneration = -1
        metadataNotice = nil
        apply(DisplayedOrder(ids: [], generation: nextGeneration()))
        guard summary != nil else { return }
        Task { await self.reload() }
    }

    /// Debounced re-query after committed import chunks (≤4 Hz).
    func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task {
            try? await Task.sleep(for: Self.reloadDebounce)
            self.reloadScheduled = false
            await self.reload()
        }
    }

    func reload(cause: String = "reload") async {
        let epoch = catalogEpoch
        reloadSerial += 1
        let serial = reloadSerial
        let request = currentRequest
        requestedRequest = request
        guard let query = await sessions.currentStore?.libraryQuery, epoch == catalogEpoch else {
            if epoch == catalogEpoch { support = nil }
            return
        }
        support = query.librarySupport
        guard query.librarySupport == .supported else { return }
        do {
            // On the catalog's reader pool, never the main actor (S19 brief section 3.4).
            let started = ContinuousClock.now
            let querySignpost = AppSignposts.library.beginInterval("library.query")
            let result: LibraryQueryResult
            do {
                result = try await query.variantIDs(matching: request)
            } catch {
                AppSignposts.library.endInterval("library.query", querySignpost)
                throw error
            }
            AppSignposts.library.endInterval("library.query", querySignpost)
            let queried = ContinuousClock.now
            guard epoch == catalogEpoch, serial == reloadSerial else { return }
            loadError = nil
            totalCount = result.totalCount
            displayedIsFiltered = request.rule != nil
            displayedSort = request.sort
            // "reload" is the debounced live re-query (import chunks, saved head changes).
            let applySignpost = AppSignposts.library.beginInterval("library.apply")
            apply(DisplayedOrder(ids: result.variantIDs, generation: nextGeneration()), revealFocus: cause != "reload")
            AppSignposts.library.endInterval("library.apply", applySignpost)
            ledger?.record("libraryQuery", [
                "cause": cause, "queryMs": Self.milliseconds(queried - started), "applyMs": Self.milliseconds(ContinuousClock.now - queried),
                "displayed": result.variantIDs.count, "total": result.totalCount, "filtered": request.rule != nil,
                "sort": request.sort.storedValue, "digest": displayedDigest, "generation": Int(displayed.generation),
            ])
            if metadataBrowserVisible { refreshFacets() }
        } catch {
            guard epoch == catalogEpoch, serial == reloadSerial else { return }
            let typed = error as? PhotoError
            loadError = "The Library could not be read (\(typed?.code.rawValue ?? "error")). The catalog was not changed."
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    private func nextGeneration() -> Int64 {
        generation += 1
        return generation
    }

    /// `revealFocus`: after a filter or sort change the focused photo is scrolled into view in
    /// the grid and the strip (an import's live re-query never moves the scroll position).
    private func apply(_ order: DisplayedOrder, revealFocus: Bool = false) {
        let previous = displayed
        displayed = order
        displayedDigest = digest(of: order.ids)
        selection.reconcile(previous: previous, current: order)
        // Lease 12 (S21e real use, 2026-10-24: NSInternalInconsistencyException "indexPath (0,6) out of bounds" after ⌘'):
        // a pending selection (a new virtual copy) is applied before the grid and the strip take the new order, so their
        // items show it, but it is scrolled to only AFTER they hold that order; scrolling first asked the grid for an
        // item it did not have yet.
        let revealPending = applyPendingSelection(order, scroll: false)
        grid.apply(order)
        grid.setDisplayedSummary(count: order.count, digest: displayedDigest)
        filmstrip.apply(order)
        onOrderApplied?(order)
        refreshActiveDescriptor()
        reportActiveIfChanged()
        if revealFocus || revealPending, let focused = selection.focused {
            grid.scrollToVisible(focused)
            filmstrip.scrollToVisible(focused)
        }
    }

    /// SHA-256 over the IDs' 16 network-order bytes, concatenated in displayed order.
    private func digest(of ids: [VariantID]) -> String {
        guard let digester else { return "" }
        var data = Data(capacity: ids.count * VariantID.byteCount)
        for id in ids { data.append(contentsOf: id.networkOrderBytes) }
        return digester.sha256(of: data).hex
    }

    // MARK: Virtual copies and stacks (S20c)

    /// True when the grid shows stacks flat (every member by itself): a filter is active or the
    /// source is a collection, the quick collection or the previous import (U20-6; the catalog's
    /// `StackQueries.arranges` states the same rule).
    var stacksAreFlat: Bool {
        if displayedIsFiltered { return true }
        switch source {
        case .allPhotographs, .folder: return false
        case .quickCollection, .previousImport, .collection: return true
        }
    }

    /// The copy and stack badge of a photo (glyph and text, and its spoken form), from its
    /// acknowledged descriptor.
    func variantBadge(_ id: VariantID) -> VariantBadges.Badge? {
        guard let descriptor = descriptors.peek(id) else { return nil }
        return VariantBadges.badge(
            label: descriptor.variantLabel, isCopy: descriptor.isVirtualCopy, variantCount: descriptor.assetVariantCount, stack: descriptor.stack,
            flat: stacksAreFlat
        )
    }

    /// An S20c command was acknowledged: every cached descriptor is read again (a master's
    /// variant count and every member's stack badge may change), the source is asked again, and
    /// new copies are selected (the first one active when `activate`, as ⌘' does in Develop).
    func variantsChanged(select created: [VariantID] = [], activate: Bool = false) {
        if !created.isEmpty { selectAfterReload(created, activate: activate) }
        let cached = descriptors.ids
        descriptors.removeAll()
        pendingDescriptorIDs = []
        requestDescriptors(cached)
        sourceContentChanged()
    }

    /// Selects `ids` once a re-query displays them (within 10 s): any of them, or with `waitForAll`
    /// only once every one is displayed (a collapsed stack shows its top alone until expanded).
    func selectAfterReload(_ ids: [VariantID], activate: Bool, waitForAll: Bool = false) {
        pendingSelection = (ids, activate, waitForAll, ContinuousClock.now + .seconds(10))
        applyPendingSelection(displayed)
        if pendingSelection == nil { selectionChanged() }
    }

    /// Applies the pending selection when `order` shows it; true when it did. `scroll`: scroll the focused photo into
    /// view now (only when the grid and the strip already hold `order`).
    @discardableResult
    private func applyPendingSelection(_ order: DisplayedOrder, scroll: Bool = true) -> Bool {
        guard let pending = pendingSelection else { return false }
        guard ContinuousClock.now < pending.expires else {
            pendingSelection = nil
            return false
        }
        let shown: (VariantID) -> Bool = { order.index(of: $0) != nil }
        guard pending.waitForAll ? pending.ids.allSatisfy(shown) : pending.ids.contains(where: shown) else { return false }
        pendingSelection = nil
        selection.select(pending.ids, focus: pending.ids.first, activate: pending.activate, displayed: order)
        if scroll, let focused = selection.focused {
            grid.scrollToVisible(focused)
            filmstrip.scrollToVisible(focused)
        }
        return true
    }

    /// Hosted tests only: shows `ids` as the displayed order (the path a query result takes), without a catalog.
    func applyDisplayedOrderForTesting(_ ids: [VariantID]) {
        apply(DisplayedOrder(ids: ids, generation: nextGeneration()))
    }

    // MARK: Filter, sort and view state (S19a)

    /// What the grid asks the catalog for now.
    var currentRequest: LibraryQueryRequest {
        LibraryQueryRequest(source: source, rule: filtersEnabled ? filter.rule : nil, sort: sort)
    }

    /// "312 of 10,000 photos · filtered", "98 photos · filters off" (the bar holds a filter that
    /// ⌘L turned off), or "98 photos". Counts are grouped for the user's locale.
    var photoCountText: String {
        let shown = displayed.count.formatted()
        if displayedIsFiltered { return "\(shown) of \(totalCount.formatted()) photos · filtered" }
        return !filtersEnabled && !filter.isEmpty ? "\(shown) photos · filters off" : "\(shown) photos"
    }

    /// "Rating ≥ 3 · Red", "No filter", or "… (filters off)" (`library.filterSummary`).
    var filterSummary: String {
        filter.isEmpty || filtersEnabled ? filter.summary : filter.summary + " (filters off)"
    }

    /// True when the filter, not the catalog, is why nothing is displayed.
    var filterHidesEverything: Bool {
        displayedIsFiltered && displayed.count == 0 && totalCount > 0
    }

    func setFilterText(_ text: String) {
        guard text != filter.text else { return }
        let before = filter.effectiveText
        filter.text = text
        guard filter.effectiveText != before else { return }
        // Saved at once (a quit inside the pause must not bring an older text back); the query
        // waits for the pause.
        persistFilter()
        textToken += 1
        let token = textToken
        Task {
            try? await Task.sleep(for: Self.textDebounce)
            guard token == self.textToken else { return }
            self.filterChanged(cause: "text")
        }
    }

    /// Return in the filter field: apply now.
    func commitFilterText() {
        textToken += 1
        filterChanged(cause: "text")
    }

    func togglePick(_ pick: Pick) {
        if filter.picks.contains(pick) { filter.picks.remove(pick) } else { filter.picks.insert(pick) }
        filterChanged(cause: "flag")
    }

    /// A star: sets the rating to compare with; the same star again clears the rating filter.
    func setRating(_ rating: Rating?) {
        filter.rating = filter.rating == rating ? nil : rating
        filterChanged(cause: "rating")
    }

    func setRatingComparison(_ comparison: LibraryRatingComparison) {
        guard filter.ratingComparison != comparison else { return }
        filter.ratingComparison = comparison
        filterChanged(cause: "rating")
    }

    func toggleLabel(_ label: ColorLabel) {
        if filter.labels.contains(label) { filter.labels.remove(label) } else { filter.labels.insert(label) }
        filterChanged(cause: "label")
    }

    func setEdited(_ edited: LibraryEditedFilter) {
        guard filter.edited != edited else { return }
        filter.edited = edited
        filterChanged(cause: "edited")
    }

    /// S20c: the Virtual Copy attribute.
    func setCopies(_ copies: LibraryCopyFilter) {
        guard filter.copies != copies else { return }
        filter.copies = copies
        filterChanged(cause: "virtualCopy")
    }

    func setOfflineOnly(_ offlineOnly: Bool) {
        guard filter.offlineOnly != offlineOnly else { return }
        filter.offlineOnly = offlineOnly
        filterChanged(cause: "offline")
    }

    func toggleFileType(_ type: LibraryFileType) {
        if filter.fileTypes.contains(type) { filter.fileTypes.remove(type) } else { filter.fileTypes.insert(type) }
        filterChanged(cause: "fileType")
    }

    /// S19c: the Keyword List's arrow: photos that have one of these keywords (empty = any).
    /// A keyword filter set while Filters are off turns them on, so the arrow always shows its photos.
    func setKeywordFilter(_ keywords: Set<KeywordID>) {
        guard filter.keywords != keywords else { return }
        filter.keywords = keywords
        if !keywords.isEmpty { filtersEnabled = true }
        filterChanged(cause: "keyword")
    }

    /// The name the filter bar shows for a one-keyword filter, when the keyword list knows it.
    var keywordFilterName: String? {
        metadataPanel?.keywordFilterName()
    }

    /// Empties the bar (text, metadata columns and the keyword filter included).
    func clearFilter() {
        textToken += 1
        filter = LibraryFilterState()
        metadataNotice = nil
        filterChanged(cause: "clear")
    }

    // MARK: Metadata columns (S19a "Metadata ▾")

    /// Shows or hides the column browser (a hidden browser keeps filtering by its selections).
    func setMetadataBrowserVisible(_ visible: Bool) {
        guard metadataBrowserVisible != visible else { return }
        metadataBrowserVisible = visible
        preferences?.set(visible, forKey: Self.metadataBrowserVisibleKey)
        if visible { refreshFacets() } else { metadataNotice = nil }
    }

    /// A click (alone) or ⌘-click (`extend`) on a column value.
    func selectFacet(_ value: LibraryFacetValue, in column: LibraryMetadataColumn, extend: Bool) {
        guard filter.selectFacet(value, in: column, extend: extend) else {
            metadataNotice = "At most \(column.maximumSelection) values can be selected in \(column.displayName)."
            NSSound.beep()
            return
        }
        metadataNotice = nil
        filterChanged(cause: "metadata")
    }

    /// The column's "All" row: no selection in this column.
    func clearFacetColumn(_ column: LibraryMetadataColumn) {
        guard filter.metadata[column] != nil else { return }
        filter.metadata[column] = nil
        metadataNotice = nil
        filterChanged(cause: "metadata")
    }

    /// Reads every column's counts on the reader pool, left to right, each under the filters to
    /// its left (with Filters Off: the whole source). Signpost `library.facets`.
    func refreshFacets() {
        guard metadataBrowserVisible, catalogSummary != nil else { return }
        facetSerial += 1
        let serial = facetSerial
        let epoch = catalogEpoch
        let state = filter
        let enabled = filtersEnabled
        let source = self.source
        let generation = displayed.generation
        Task {
            guard let query = await self.sessions.currentStore?.libraryQuery, query.librarySupport == .supported,
                  serial == self.facetSerial, epoch == self.catalogEpoch
            else { return }
            let started = ContinuousClock.now
            let signpost = AppSignposts.library.beginInterval("library.facets")
            var read: [LibraryMetadataColumn: [LibraryFacetCount]] = [:]
            do {
                for column in LibraryMetadataColumn.allCases {
                    let request = LibraryFacetRequest(source: source, rule: enabled ? state.facetRule(for: column) : nil, column: column)
                    read[column] = try await query.facetCounts(matching: request)
                }
            } catch {
                AppSignposts.library.endInterval("library.facets", signpost)
                return
            }
            AppSignposts.library.endInterval("library.facets", signpost)
            guard serial == self.facetSerial, epoch == self.catalogEpoch else { return }
            self.facets = read
            self.facetsGeneration = generation
            self.ledger?.record("libraryFacets", [
                "ms": Self.milliseconds(ContinuousClock.now - started), "columns": read.count,
                "values": read.values.reduce(0) { $0 + $1.count }, "total": self.totalCount,
            ])
        }
    }

    /// Filters On/Off (⌘L). Off shows the whole source; the bar keeps its state.
    func setFiltersEnabled(_ enabled: Bool) {
        guard filtersEnabled != enabled else { return }
        filtersEnabled = enabled
        filterChanged(cause: enabled ? "filtersOn" : "filtersOff")
    }

    func setSort(key: LibrarySortKey) {
        guard sort.key != key else { return }
        sort.key = key
        filterChanged(cause: "sort")
    }

    func setSortAscending(_ ascending: Bool) {
        guard sort.ascending != ascending else { return }
        sort.ascending = ascending
        filterChanged(cause: "sort")
    }

    /// `\` in Library: show or hide the bar (a hidden bar keeps filtering; the footer says so).
    func setFilterBarVisible(_ visible: Bool) {
        guard filterBarVisible != visible else { return }
        filterBarVisible = visible
        preferences?.set(visible, forKey: Self.filterBarVisibleKey)
    }

    /// ⌘F: show the bar and focus its text field.
    func focusFilterText() {
        setFilterBarVisible(true)
        filterFocusRequest += 1
    }

    func setThumbnailSide(_ side: Double) {
        let clamped = min(max(side, Double(LibraryGridViewController.itemSideRange.lowerBound)), Double(LibraryGridViewController.itemSideRange.upperBound)).rounded()
        guard clamped != thumbnailSide else { return }
        thumbnailSide = clamped
        grid.setItemSide(CGFloat(clamped))
        preferences?.set(clamped, forKey: Self.thumbnailSideKey)
        if let focused = selection.focused { grid.scrollToVisible(focused) }
    }

    func dismissFilterNotice() {
        filterNotice = nil
    }

    private func filterChanged(cause: String) {
        persistFilter()
        guard catalogSummary != nil, currentRequest != requestedRequest else { return }
        Task { await self.reload(cause: cause) }
    }

    /// A saved flag, rating, label or edit can change the displayed list only when the applied
    /// rule or sort reads the head (S19a), or the source is a smart collection (S19b); then the
    /// debounced re-query runs.
    private func headStateChanged() {
        let request = currentRequest
        guard (request.rule?.dependsOnHeadState ?? false) || request.sort.key.dependsOnHeadState || sourceDependsOnHeadState else { return }
        scheduleReload()
    }

    // MARK: Sources (S19b)

    /// Shows another source. `dependsOnHeadState`: the source is a smart collection whose rule
    /// reads flags, ratings, labels or edits. `emptyText`: what the grid says when it holds nothing.
    func setSource(
        _ source: LibrarySource, name: String? = nil, dependsOnHeadState: Bool = false, emptyText: String? = nil, notice: String? = nil
    ) {
        let changed = source != self.source
        self.source = source
        sourceName = name
        sourceDependsOnHeadState = dependsOnHeadState
        emptySourceText = emptyText
        sourceNotice = notice
        guard changed, catalogSummary != nil else { return }
        Task { await self.reload(cause: "source") }
    }

    /// The source's photos may have changed (collection membership, a smart rule, Remove from
    /// Catalog or its undo): the same request is asked again at once.
    func sourceContentChanged() {
        guard catalogSummary != nil else { return }
        Task { await self.reload(cause: "sourceContent") }
    }

    /// Catalogued paths changed (a folder was renamed, moved or located): every cached descriptor
    /// is read again. Pixels did not change, so thumbnails stay; a photo that was offline asks
    /// for its thumbnail again.
    func locationsChanged() {
        let cached = descriptors.ids
        descriptors.removeAll()
        pendingDescriptorIDs = []
        thumbnailRefreshAfterDescriptors.formUnion(cached.filter { displayed.index(of: $0) != nil })
        requestDescriptors(cached)
        sourceContentChanged()
    }

    /// "Best", "2026-09 Lisbon", "Quick Collection", "All Photographs".
    var sourceTitle: String { sourceName ?? source.displayName }

    /// The photos of another request (a folder's photos for Remove from Catalog…), read on the
    /// catalog's reader pool; empty when it cannot be read.
    func variantIDs(for request: LibraryQueryRequest) async -> [VariantID] {
        guard let query = await sessions.currentStore?.libraryQuery else { return [] }
        return (try? await query.variantIDs(matching: request))?.variantIDs ?? []
    }

    /// True when the source (not the catalog, not the filter) is why nothing is displayed.
    var sourceIsEmpty: Bool {
        source != .allPhotographs && displayed.count == 0 && !filterHidesEverything
    }

    /// A drag began on `id` in the grid: it carries the selection when `id` is selected, else
    /// that photo alone. Frozen here; a later selection change does not alter the drag.
    func beginDrag(from id: VariantID) -> [VariantID] {
        let variants = selection.isSelected(id) ? selectionSnapshot().variantIDs : [id]
        draggedVariants = variants
        return variants
    }

    func endDrag() {
        draggedVariants = nil
    }

    /// Sort, Filters On/Off, bar visibility and thumbnail size: one set for the app.
    private func restoreViewPreferences() {
        guard let preferences else { return }
        if let stored = preferences.string(forKey: Self.sortKey), let restored = LibrarySort(storedValue: stored) { sort = restored }
        if preferences.object(forKey: Self.filtersEnabledKey) != nil { filtersEnabled = preferences.bool(forKey: Self.filtersEnabledKey) }
        if preferences.object(forKey: Self.filterBarVisibleKey) != nil { filterBarVisible = preferences.bool(forKey: Self.filterBarVisibleKey) }
        metadataBrowserVisible = preferences.bool(forKey: Self.metadataBrowserVisibleKey)
        if let side = preferences.object(forKey: Self.thumbnailSideKey) as? Double,
           LibraryGridViewController.itemSideRange.contains(CGFloat(side)) {
            thumbnailSide = side.rounded()
            grid.setItemSide(CGFloat(thumbnailSide))
        }
        displayedSort = sort
    }

    /// The filter saved for this catalog, strictly decoded; anything else starts empty.
    private func restoreFilter(for summary: CatalogSummary?) {
        textToken += 1
        filterNotice = nil
        filter = LibraryFilterState()
        guard let summary, let preferences, let ruleCodec else { return }
        switch LibraryFilterPersistence.restore(
            ruleBytes: preferences.data(forKey: Self.filterRuleKey), storedCatalogID: preferences.string(forKey: Self.filterCatalogKey),
            catalogID: summary.catalogID, codec: ruleCodec
        ) {
        case .none:
            break
        case .restored(let state):
            filter = state
        case .unreadable(let needsNewerBuild):
            filterNotice = needsNewerBuild
                ? "The saved filter needs a newer TruongRoom; no filter is applied."
                : "The saved filter could not be restored; no filter is applied."
            preferences.removeObject(forKey: Self.filterRuleKey)
            preferences.removeObject(forKey: Self.filterCatalogKey)
        }
    }

    private func persistFilter() {
        guard let preferences else { return }
        preferences.set(sort.storedValue, forKey: Self.sortKey)
        preferences.set(filtersEnabled, forKey: Self.filtersEnabledKey)
        guard let summary = catalogSummary, let ruleCodec else { return }
        if let bytes = LibraryFilterPersistence.ruleBytes(filter, codec: ruleCodec) {
            preferences.set(bytes, forKey: Self.filterRuleKey)
            preferences.set(summary.catalogID.description, forKey: Self.filterCatalogKey)
        } else {
            preferences.removeObject(forKey: Self.filterRuleKey)
            preferences.removeObject(forKey: Self.filterCatalogKey)
        }
    }

    // MARK: Descriptors (bounded cache)

    func descriptor(_ id: VariantID) -> VariantDescriptor? {
        descriptors.get(id)
    }

    /// Queues missing descriptors for visible/prefetch IDs; one query per main-actor turn
    /// fetches them all (at most the cache size), then refreshes those items.
    func requestDescriptors(_ ids: [VariantID]) {
        let missing = ids.filter { descriptors.peek($0) == nil && !pendingDescriptorIDs.contains($0) }
        guard !missing.isEmpty else { return }
        pendingDescriptorIDs.formUnion(missing)
        queuedDescriptorIDs.append(contentsOf: missing)
        guard !descriptorFetchScheduled else { return }
        descriptorFetchScheduled = true
        let epoch = catalogEpoch
        Task {
            // Let the other visible cells of this layout pass queue their IDs first.
            await Task.yield()
            let queued = self.queuedDescriptorIDs
            let batch = Array(queued.suffix(Self.descriptorCacheLimit))
            self.queuedDescriptorIDs = []
            self.descriptorFetchScheduled = false
            let fetched = (try? await sessions.currentStore?.libraryQuery?.variantDescriptors(for: batch)) ?? []
            guard epoch == catalogEpoch else { return }
            pendingDescriptorIDs.subtract(queued)
            for descriptor in fetched { descriptors.insert(descriptor) }
            descriptorRevision += 1
            let arrived = Set(fetched.map(\.variantID))
            grid.descriptorsArrived(arrived)
            filmstrip.descriptorsArrived(arrived)
            let refresh = thumbnailRefreshAfterDescriptors.intersection(arrived)
            if !refresh.isEmpty {
                thumbnailRefreshAfterDescriptors.subtract(refresh)
                grid.refreshThumbnails(refresh)
            }
            onDescriptorsArrived?(arrived)
            refreshActiveDescriptor()
        }
    }

    private func refreshActiveDescriptor() {
        activeDescriptor = selection.active.flatMap { descriptors.peek($0) }
        if let active = selection.active, activeDescriptor == nil { requestDescriptors([active]) }
    }

    // MARK: Saved heads (S05, D4-14)

    /// The persisted heads of these variants moved (an acknowledged edit, undo, redo or
    /// recovery): their descriptors are read again, so the grid looks up thumbnails by the
    /// new **Saved** head hash only. Unsaved or failed edits never reach the grid.
    /// S05a: a head move whose recipe hash is unchanged (a flag/rating/label step, or its undo)
    /// changes no pixels: its descriptor is read again without invalidating the thumbnail.
    func headsChanged(_ ids: Set<VariantID>, recipeHashes: [VariantID: SHA256Digest] = [:]) {
        guard !ids.isEmpty else { return }
        let metadataOnly = ids.filter { id in
            guard let hash = recipeHashes[id], let cached = descriptors.peek(id) else { return false }
            return cached.headRecipeHash == hash
        }
        let pixels = ids.subtracting(metadataOnly)
        refreshDescriptors(metadataOnly)
        headStateChanged()
        guard !pixels.isEmpty else { return }
        thumbnails.invalidate(pixels)
        for id in pixels { descriptors.remove(id) }
        pendingDescriptorIDs.subtract(pixels)
        let visible = pixels.filter { displayed.index(of: $0) != nil }
        thumbnailRefreshAfterDescriptors.formUnion(visible)
        requestDescriptors(Array(visible))
    }

    // MARK: Flags, ratings and labels (S05a)

    func cachedDescriptor(_ id: VariantID) -> VariantDescriptor? {
        descriptors.peek(id)
    }

    /// What the badges of `id` show: the prediction over the acknowledged descriptor value.
    func displayedMetadata(_ id: VariantID) -> PhotoMetadata {
        let acknowledged = descriptors.peek(id)?.metadata ?? .unmarked
        return metadataDisplay?(id, acknowledged) ?? acknowledged
    }

    func isMetadataSaving(_ id: VariantID) -> Bool {
        metadataSaving?(id) ?? false
    }

    /// Predicted or acknowledged flags/ratings/labels changed: visible badges refresh.
    func metadataChanged(_ ids: Set<VariantID>) {
        metadataRevision += 1
        grid.selectionChanged()
        filmstrip.metadataChanged()
        onMetadataChanged?(ids)
    }

    /// Re-reads cached descriptors of these variants (an acknowledged metadata-only head move:
    /// the recipe hash, and so every thumbnail and preview key, is unchanged; A9).
    func refreshDescriptors(_ ids: Set<VariantID>) {
        if !ids.isEmpty { headStateChanged() }
        let cached = ids.filter { descriptors.peek($0) != nil }
        guard !cached.isEmpty else { return }
        let epoch = catalogEpoch
        Task {
            let fetched = (try? await sessions.currentStore?.libraryQuery?.variantDescriptors(for: Array(cached))) ?? []
            guard epoch == catalogEpoch else { return }
            for descriptor in fetched where descriptors.peek(descriptor.variantID) != nil { descriptors.insert(descriptor) }
            descriptorRevision += 1
            metadataChanged(Set(fetched.map(\.variantID)))
        }
    }

    /// The footer feedback for 2 s.
    func showFeedback(_ text: String) {
        feedbackToken += 1
        let token = feedbackToken
        metadataFeedback = text
        Task {
            try? await Task.sleep(for: .seconds(PhotoMetadataController.feedbackSeconds))
            if token == self.feedbackToken { self.metadataFeedback = nil }
        }
    }

    /// Auto-advance after a flag/rating/label on a single photo: like → in the grid.
    func advanceAfterMetadata() {
        move(.right, extend: false, columns: grid.columns, visibleRows: grid.visibleRows)
    }

    // MARK: Selection commands (from the AppKit grid)

    func click(_ id: VariantID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift) {
            selection.shiftClick(id, displayed: displayed)
        } else if modifiers.contains(.command) {
            selection.commandClick(id, displayed: displayed)
        } else {
            selection.click(id)
        }
        selectionChanged()
    }

    func open(_ id: VariantID) {
        selection.open(id)
        selectionChanged()
        onOpenInDevelop?(id)
    }

    func openFocused() {
        guard let id = selection.activateFocused() else { return }
        selectionChanged()
        onOpenInDevelop?(id)
    }

    func move(_ move: LibrarySelectionModel.Move, extend: Bool, columns: Int, visibleRows: Int) {
        selection.move(move, extend: extend, columns: columns, visibleRows: visibleRows, displayed: displayed)
        selectionChanged()
        if let focused = selection.focused { grid.scrollToVisible(focused) }
    }

    func selectAll() {
        selection.selectAll(displayed: displayed)
        selectionChanged()
    }

    /// ⌘D (keymap pass, ADR-090.3): Library deselects every photo; Develop keeps only its active photo.
    func deselectAll(inDevelop: Bool) {
        if inDevelop { selection.selectOnlyActive(displayed: displayed) } else { selection.deselectAll() }
        selectionChanged()
        ledger?.record("selectionCommand", ["command": "deselectAll", "workspace": inDevelop ? "develop" : "library",
                                            "selected": selection.selectedCount])
    }

    /// ⌥⌘A (Select Flagged, ADR-090.3): asks the catalog for the source's picked photos on its reader pool
    /// (the Saved flags: a flag still being saved is not seen yet) and selects the displayed ones. Returns
    /// how many are selected, or nil when the catalog could not be read (nothing changes then).
    @discardableResult
    func selectFlagged() async -> Int? {
        let epoch = catalogEpoch
        let generation = displayed.generation
        let request = LibraryQueryRequest(source: source, rule: LibraryRule(match: .all, rules: [.condition(.pick(.picked))]), sort: sort)
        guard let query = await sessions.currentStore?.libraryQuery, query.librarySupport == .supported,
              let result = try? await query.variantIDs(matching: request), epoch == catalogEpoch
        else { return nil }
        // The displayed order may have been replaced meanwhile: the intersection is taken with the order shown now.
        let count = selection.selectFlagged(Set(result.variantIDs), displayed: displayed)
        selectionChanged()
        if let focused = selection.focused { grid.scrollToVisible(focused) }
        ledger?.record("selectionCommand", ["command": "selectFlagged", "selected": count, "picked": result.variantIDs.count,
                                            "generation": Int(displayed.generation), "queriedGeneration": Int(generation)])
        return count
    }

    /// The frozen selection a command would receive (documents 26/33).
    func selectionSnapshot() -> SelectionSnapshot {
        selection.snapshot(displayed: displayed)
    }

    // MARK: Develop navigation and filmstrip (S04)

    /// ←/→ in Develop: the next/previous photo in displayed order becomes the only
    /// selection and the active photo. Returns false at either end.
    @discardableResult
    func developStep(_ delta: Int) -> Bool {
        guard let current = selection.active ?? selection.focused, let index = displayed.index(of: current) else { return false }
        guard delta != 0, displayed.ids.indices.contains(index + delta) else { return false }
        // Steps are relative to the active photo; a plain step collapses any multi-selection
        // to the new photo, as the grid's plain arrows do.
        if selection.focused != current { selection.open(current) }
        for _ in 0..<abs(delta) {
            selection.move(delta > 0 ? .right : .left, extend: false, columns: 1, visibleRows: 1, displayed: displayed)
        }
        _ = selection.activateFocused()
        selectionChanged()
        return true
    }

    /// A filmstrip click: modifier clicks change the selection like the grid; a plain click
    /// makes the photo active (inside a multi-selection the selection is kept).
    func filmstripClick(_ id: VariantID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift) || modifiers.contains(.command) {
            click(id, modifiers: modifiers)
        } else {
            selection.open(id)
            selectionChanged()
        }
    }

    private func reportActiveIfChanged() {
        guard selection.active != lastReportedActive else { return }
        lastReportedActive = selection.active
        onActiveChanged?(selection.active)
    }

    private func selectionChanged() {
        grid.selectionChanged()
        filmstrip.selectionChanged()
        onSelectionChanged?()
        refreshActiveDescriptor()
        if let focused = selection.focused, descriptors.peek(focused) == nil { requestDescriptors([focused]) }
        reportActiveIfChanged()
    }
}

/// A small LRU keyed by variant ID (no live object per asset).
struct DescriptorCache {
    let limit: Int
    private var values: [VariantID: VariantDescriptor] = [:]
    private var order: [VariantID] = []

    init(limit: Int) {
        self.limit = limit
    }

    var count: Int { values.count }

    func peek(_ id: VariantID) -> VariantDescriptor? { values[id] }

    mutating func get(_ id: VariantID) -> VariantDescriptor? {
        guard let value = values[id] else { return nil }
        touch(id)
        return value
    }

    mutating func insert(_ descriptor: VariantDescriptor) {
        if values.updateValue(descriptor, forKey: descriptor.variantID) != nil {
            touch(descriptor.variantID)
        } else {
            order.append(descriptor.variantID)
        }
        while values.count > limit, !order.isEmpty {
            values[order.removeFirst()] = nil
        }
    }

    mutating func removeAll() {
        values = [:]
        order = []
    }

    /// The cached IDs, least recently used first.
    var ids: [VariantID] { order }

    mutating func remove(_ id: VariantID) {
        guard values.removeValue(forKey: id) != nil else { return }
        if let index = order.lastIndex(of: id) { order.remove(at: index) }
    }

    private mutating func touch(_ id: VariantID) {
        if let index = order.lastIndex(of: id) { order.remove(at: index) }
        order.append(id)
    }
}
