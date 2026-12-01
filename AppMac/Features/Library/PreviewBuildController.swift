import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Background preview building in the Library (S07 brief section 3; ADR-044 items 1–2): the footer
/// line "Building previews 34/98 · Pause · Cancel", grid cells switching from "camera preview" to
/// "rendered preview" as previews arrive (reloads throttled to ≤ 4 Hz), Photo ▸ Build Previews for
/// a selection, and the ledger records of the uitest runs. Progress comes from the coordinator,
/// which counts it from the cache itself (never a stored counter).
@MainActor
@Observable
final class PreviewBuildController {
    static let refreshInterval: Duration = .milliseconds(250)

    private(set) var progress = PreviewBuildProgress.idle
    /// Cancel acknowledged in this many milliseconds (shown to the tests, logged).
    private(set) var lastCancelAckMilliseconds: Double?

    @ObservationIgnored private let coordinator: PreviewBuildCoordinator
    @ObservationIgnored private let library: LibraryController
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var pendingRefresh: Set<VariantID> = []
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var catalogWritable = false

    init(coordinator: PreviewBuildCoordinator, library: LibraryController, ledger: FrameLedger?) {
        self.coordinator = coordinator
        self.library = library
        self.ledger = ledger
        listener = Task { [weak self] in
            let stream = await coordinator.events()
            for await event in stream {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    // MARK: Footer

    var isVisible: Bool { progress.phase != .idle }
    var text: String { progress.text }
    /// The line at its widest for this job (every photo counted): the footer reserves this width, so
    /// Pause and Cancel do not move under the pointer while the count grows.
    var widestText: String {
        PreviewBuildProgress(jobID: progress.jobID, phase: progress.phase, done: progress.total, total: progress.total,
                             built: progress.built, skipped: progress.skipped, waitReason: progress.waitReason).text
    }
    var canPause: Bool { progress.phase == .building || progress.phase == .waiting }
    var canResume: Bool { progress.phase == .paused }
    var canCancel: Bool { [.building, .waiting, .paused, .cacheFull].contains(progress.phase) }
    var canRetry: Bool { progress.phase == .cacheFull }

    func pause() {
        ledger?.record("previewCommand", ["command": "pause", "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        Task { try? await coordinator.pause() }
    }

    func resume() {
        ledger?.record("previewCommand", ["command": "resume", "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        Task { try? await coordinator.resume() }
    }

    func cancel() {
        ledger?.record("previewCommand", ["command": "cancel", "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        Task { try? await coordinator.cancel() }
    }

    func retry() {
        ledger?.record("previewCommand", ["command": "retry", "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        Task { try? await coordinator.retry() }
    }

    // MARK: Photo ▸ Build Previews

    var canBuildForSelection: Bool {
        catalogWritable && (library.selection.selectedCount > 0 || library.selection.active != nil)
    }

    func buildForSelection() {
        var ids = library.selectionSnapshot().variantIDs
        if ids.isEmpty, let active = library.selection.active { ids = [active] }
        guard !ids.isEmpty else { return NSSound.beep() }
        ledger?.record("previewCommand", ["command": "buildSelection", "count": ids.count])
        Task { _ = try? await coordinator.buildPreviews(for: ids) }
    }

    // MARK: Catalog

    func catalogDidChange(_ summary: CatalogSummary?) {
        progress = .idle
        pendingRefresh = []
        catalogWritable = summary?.mode.isWritable == true
        guard summary != nil else { return }
        Task { await coordinator.reconcileAfterOpen() }
    }

    // MARK: Events

    private func handle(_ event: PreviewBuildEvent) {
        switch event {
        case .progress(let value):
            let changed = value.phase != progress.phase
            progress = value
            if changed || value.done == value.total {
                ledger?.record("previewProgress", ["phase": value.phase.rawValue, "done": value.done, "total": value.total,
                                                   "built": value.built, "skipped": value.skipped, "job": value.jobID?.description ?? "none",
                                                   "wait": value.waitReason ?? ""])
            }
        case .built(let ids):
            pendingRefresh.formUnion(ids)
            scheduleRefresh()
        case let .item(job, variant, outcome, bytes, milliseconds):
            ledger?.record("previewItem", ["job": job.description, "variant": variant.description, "outcome": outcome.rawValue,
                                           "bytes": bytes, "ms": milliseconds])
        case let .cacheFull(job, cacheBytes, quotaBytes):
            ledger?.record("previewCacheFull", ["job": job.description, "cacheBytes": cacheBytes, "quotaBytes": quotaBytes])
        case let .cancelAcknowledged(job, milliseconds):
            lastCancelAckMilliseconds = milliseconds
            ledger?.record("previewCancelAcked", ["job": job.description, "ms": milliseconds])
        }
    }

    /// Rendered thumbnails replace camera previews in the grid, at most 4 times a second.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: Self.refreshInterval)
            refreshScheduled = false
            let ids = pendingRefresh
            pendingRefresh = []
            guard !ids.isEmpty else { return }
            library.thumbnails.invalidate(ids)
            library.grid.refreshThumbnails(ids)
            ledger?.record("previewGridRefresh", ["count": ids.count])
        }
    }
}
