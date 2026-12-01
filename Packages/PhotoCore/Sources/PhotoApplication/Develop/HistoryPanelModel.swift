import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// What a History-panel row is, for its glyph and its accessibility text (never color only).
public enum HistoryRowKind: String, Sendable, Hashable {
    /// The import baseline.
    case importBaseline = "import"
    /// A develop edit (one gesture).
    case edit
    /// A metadata step: a flag, rating or label (ADR-041: in Develop a rating is a step of the
    /// photo's history), or S19c's title, caption, copyright or keyword change of the photo. Both
    /// are `metadata` events; the row's label says which ("Rating 3 Stars", "Add Keyword …").
    case metadata
    case snapshotApply = "snapshot.apply"
    /// A gesture restored after TruongRoom quit unexpectedly (ADR-040 item 2).
    case recovered
    /// S20b × S20c: a virtual copy's first step (its source's Saved head).
    case virtualCopy = "variant.create"
    /// An action written by a newer build.
    case other

    public init(_ row: HistoryRow) {
        switch row.action {
        case .importBaseline: self = .importBaseline
        case .edit: self = .edit
        case .metadata: self = .metadata
        case .snapshotApply: self = .snapshotApply
        case .recover: self = .recovered
        case .variantCreate: self = .virtualCopy
        case .undo, .redo, .none: self = .other
        }
    }

    /// The words VoiceOver adds after the label.
    public var spokenName: String {
        switch self {
        case .importBaseline: "import step"
        case .edit: "edit step"
        case .metadata: "metadata step"
        case .snapshotApply: "snapshot step"
        case .recovered: "recovered step"
        case .virtualCopy: "virtual copy step"
        case .other: "step"
        }
    }
}

/// One row as the History panel shows it.
public struct HistoryPanelRow: Sendable, Hashable, Identifiable {
    public let revisionID: RevisionID
    public let label: String
    /// The changed number when the step is a single field ("+0.70"), else empty.
    public let valueText: String
    public let kind: HistoryRowKind
    public let state: HistoryRowState

    public init(revisionID: RevisionID, label: String, valueText: String, kind: HistoryRowKind, state: HistoryRowState) {
        self.revisionID = revisionID
        self.label = label
        self.valueText = valueText
        self.kind = kind
        self.state = state
    }

    public var id: RevisionID { revisionID }
    public var isCurrent: Bool { state == .current }
    public var isUndone: Bool {
        if case .undone = state { return true }
        return false
    }

    /// "Exposure +0.70, edit step, undone step": the label, the value, what the step is and
    /// where it is relative to the head (documents 02/33: never color or brightness only).
    public var accessibilityLabel: String {
        var parts = [valueText.isEmpty ? label : "\(label) \(valueText)", kind.spokenName]
        switch state {
        case .undone: parts.append("undone step")
        case .current: parts.append("current step")
        case .past: break
        }
        return parts.joined(separator: ", ")
    }

    /// `rev=<uuid> state=<undone|current|past> kind=<kind> steps=<n>` (the UI tests and the
    /// independent ancestry check read it).
    public var accessibilityValue: String {
        "rev=\(revisionID) state=\(state.name) kind=\(kind.rawValue) steps=\(state.distance)"
    }

    /// What a click does, in words (the row's help and accessibility hint).
    public var actionHint: String {
        switch state {
        case .current: "This is the photo's current step"
        case .past(let steps):
            "Go back to this step (as ⌘Z \(steps == 1 ? "once" : "\(steps) times")); later steps dim and return with ⇧⌘Z until you make a new edit"
        case .undone(let steps):
            "Bring this undone step back (as ⇧⌘Z \(steps == 1 ? "once" : "\(steps) times"))"
        }
    }
}

/// The History and Snapshots panels' state for Develop's active photo (S20b; S20 brief section
/// 3). It shows the **persisted** history: the head's path (newest first) with the undone steps
/// above it, and the photo's snapshots. It reads through ``DurableEditController`` on the
/// catalog's reader pool (never synchronously on the main actor), 200 path rows per page, and
/// reads again whenever the controller's ``DurableEditController/historyRevision`` or
/// ``DurableEditController/snapshotsRevision`` changes (an acknowledged command, a recovery, a
/// discard). Pending commands are not rows: a click queues its command and the panel shows the
/// result once it is durably acknowledged.
@MainActor
@Observable
public final class HistoryPanelModel {
    public private(set) var variantID: VariantID?
    /// Undone steps (newest first), then the head, then older steps down to the loaded page end.
    public private(set) var rows: [HistoryPanelRow] = []
    /// Undone steps beyond the listed ones (``HistoryPanelLimits/maximumUndoneRows``).
    public private(set) var hiddenUndoneCount = 0
    /// More of the path can be loaded (``loadMore()``).
    public private(set) var hasMore = false
    public private(set) var isLoading = false
    /// Why the history could not be read, in words; nil otherwise.
    public private(set) var loadError: String?
    public private(set) var head: RevisionID?
    public private(set) var generation: Int64?
    public private(set) var snapshots: [SnapshotRecord] = []
    public private(set) var snapshotsError: String?
    /// Increases with every applied history load (tests wait on it).
    public private(set) var loadCount = 0
    /// Seconds the last first-page read took, store call to rows (measured, not claimed; the
    /// proposed budget is 50 ms p95 at 500 steps).
    public private(set) var lastLoadSeconds: Double?

    @ObservationIgnored private let edits: DurableEditController
    @ObservationIgnored private let now: @Sendable () -> Double
    @ObservationIgnored private var next: HistoryCursor?
    @ObservationIgnored private var historySerial = 0
    @ObservationIgnored private var snapshotSerial = 0
    @ObservationIgnored private var loadingMore = false
    /// Called after every applied history load: rows, the page's read seconds and whether it was
    /// a first page (the app's uitest ledger).
    @ObservationIgnored public var onLoaded: ((_ rows: Int, _ seconds: Double, _ firstPage: Bool) -> Void)?

    public init(
        edits: DurableEditController,
        now: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    ) {
        self.edits = edits
        self.now = now
        observeHistory()
        observeSnapshots()
    }

    /// Develop's active photo changed: both panels start again for it.
    public func setActive(_ variantID: VariantID?) {
        guard variantID != self.variantID else { return }
        self.variantID = variantID
        rows = []
        snapshots = []
        hiddenUndoneCount = 0
        hasMore = false
        next = nil
        head = nil
        generation = nil
        loadError = nil
        snapshotsError = nil
        reloadHistory()
        reloadSnapshots()
    }

    /// `variant=<uuid> gen=<n> head=<uuid> rows=<n> undone=<n> hidden=<n> more=<bool> loading=<bool>`.
    public var accessibilityValue: String {
        guard let variantID else { return "variant=none" }
        let undone = rows.filter(\.isUndone).count
        return "variant=\(variantID) gen=\(generation.map { String($0) } ?? "none") head=\(head?.description ?? "none") rows=\(rows.count) "
            + "undone=\(undone) hidden=\(hiddenUndoneCount) more=\(hasMore) loading=\(isLoading)"
    }

    /// `variant=<uuid> count=<n>`.
    public var snapshotsAccessibilityValue: String {
        guard let variantID else { return "variant=none" }
        return "variant=\(variantID) count=\(snapshots.count)"
    }

    // MARK: History

    /// Reads the first page again (the head, the undone steps and the newest path rows).
    public func reloadHistory() {
        historySerial += 1
        loadingMore = false
        guard let variantID else {
            isLoading = false
            return
        }
        let serial = historySerial
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            // Launch recovery first: a "Recovered" step must be in the first read (ADR-040 item 2).
            await self.edits.waitUntilReady()
            guard serial == self.historySerial else { return }
            let started = self.now()
            do {
                let page = try await self.edits.historyPage(for: variantID)
                let described = await Self.describe(page.undone + page.path, assetID: page.assetID, codec: self.edits.recipeCodec)
                guard serial == self.historySerial, variantID == self.variantID else { return }
                self.rows = described
                self.hiddenUndoneCount = page.hiddenUndoneCount
                self.next = page.next
                self.hasMore = page.next != nil
                self.head = page.head
                self.generation = page.generation.rawValue
                self.loadError = nil
                self.applied(rows: described.count, since: started, firstPage: true)
            } catch {
                guard serial == self.historySerial, variantID == self.variantID else { return }
                self.rows = []
                self.hasMore = false
                self.next = nil
                self.loadError = Self.message(error, what: "history")
                self.isLoading = false
            }
        }
    }

    /// Appends the next page of the path (the panel calls it when its last row appears).
    public func loadMore() {
        guard let variantID, let cursor = next, !loadingMore, !isLoading else { return }
        loadingMore = true
        let serial = historySerial
        Task { [weak self] in
            guard let self else { return }
            let started = self.now()
            do {
                let page = try await self.edits.historyPage(for: variantID, from: cursor)
                guard serial == self.historySerial, variantID == self.variantID else { return }
                // The head moved between the pages: the whole panel reads again.
                guard page.head == self.head, page.generation.rawValue == self.generation else {
                    self.reloadHistory()
                    return
                }
                let described = await Self.describe(page.path, assetID: page.assetID, codec: self.edits.recipeCodec)
                guard serial == self.historySerial, variantID == self.variantID else { return }
                self.rows += described
                self.next = page.next
                self.hasMore = page.next != nil
                self.loadingMore = false
                self.applied(rows: described.count, since: started, firstPage: false)
            } catch {
                guard serial == self.historySerial else { return }
                self.loadingMore = false
                self.loadError = Self.message(error, what: "history")
            }
        }
    }

    private func applied(rows count: Int, since started: Double, firstPage: Bool) {
        let seconds = now() - started
        if firstPage { lastLoadSeconds = seconds }
        isLoading = false
        loadCount += 1
        onLoaded?(count, seconds, firstPage)
    }

    /// Labels, kinds and the value column, computed off the main actor (the strict decode of each
    /// small recipe).
    nonisolated static func describe(_ rows: [HistoryRow], assetID: AssetID, codec: any RecipeCodec) async -> [HistoryPanelRow] {
        await Task.detached(priority: .userInitiated) {
            rows.map { row in
                let kind = HistoryRowKind(row)
                return HistoryPanelRow(revisionID: row.revisionID, label: row.label, valueText: valueText(row, kind: kind, assetID: assetID, codec: codec),
                                       kind: kind, state: row.state)
            }
        }.value
    }

    /// The value of a single-field step: an Exposure edit (or its recovery) shows the exposure
    /// the step left ("+0.70"). Other steps carry their value in the label ("Rating 3 Stars").
    nonisolated static func valueText(_ row: HistoryRow, kind: HistoryRowKind, assetID: AssetID, codec: any RecipeCodec) -> String {
        guard kind == .edit || kind == .recovered, let bytes = row.recipe else { return "" }
        let exposureLabel = EditPatch.setExposure(.zero).historyLabel
        guard row.label == exposureLabel || row.label == HistoryLabels.recovered(exposureLabel),
              let recipe = try? codec.decode(bytes, ownerAssetID: assetID, context: .read)
        else { return "" }
        return recipe.exposure.displayText
    }

    // MARK: Snapshots

    public func reloadSnapshots() {
        snapshotSerial += 1
        guard let variantID else { return }
        let serial = snapshotSerial
        Task { [weak self] in
            guard let self else { return }
            await self.edits.waitUntilReady()
            guard serial == self.snapshotSerial else { return }
            do {
                let list = try await self.edits.snapshots(for: variantID)
                guard serial == self.snapshotSerial, variantID == self.variantID else { return }
                self.snapshots = list
                self.snapshotsError = nil
            } catch {
                guard serial == self.snapshotSerial, variantID == self.variantID else { return }
                self.snapshots = []
                self.snapshotsError = Self.message(error, what: "snapshots")
            }
        }
    }

    // MARK: Observation of the durable command path

    private func observeHistory() {
        withObservationTracking {
            _ = edits.historyRevision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reloadHistory()
                self.observeHistory()
            }
        }
    }

    private func observeSnapshots() {
        withObservationTracking {
            _ = edits.snapshotsRevision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reloadSnapshots()
                self.observeSnapshots()
            }
        }
    }

    private static func message(_ error: any Error, what: String) -> String {
        let code = (error as? PhotoError)?.code.rawValue ?? "error"
        return "This photo's \(what) could not be read (\(code))"
    }
}
