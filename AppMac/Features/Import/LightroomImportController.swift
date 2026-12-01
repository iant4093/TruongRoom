import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// What ``LightroomImportController`` asks of the import: ``LightroomImportCoordinator`` in the app. ADR-129 item 6: a
/// seam so the hosted race test (B1ILightroomImportSummaryRaceTests) can deliver events and answer summary reads in the
/// order a real run showed; the requirements are the coordinator's own commands, unchanged.
protocol LightroomImportCoordinating: Actor {
    func events() -> AsyncStream<LightroomImportEvent>
    func start(_ request: LightroomImportRequest) async throws -> LightroomImportID
    func cancel(importID: LightroomImportID) async throws -> LightroomImportSummary
    func discard(importID: LightroomImportID) async throws -> LightroomImportSummary
    func resume(importID: LightroomImportID, folders: LightroomResumeFolderPolicy) async throws -> LightroomResumeOutcome
    func reconcileAfterOpen() async -> [LightroomImportSummary]
    func stopForClose() async
    func summary(importID: LightroomImportID) async throws -> LightroomImportSummary?
    func recentImports(limit: Int) async throws -> [LightroomImportSummary]
    func reportCSV(importID: LightroomImportID) async throws -> String
}

extension LightroomImportCoordinator: LightroomImportCoordinating {}

/// The Lightroom import itself (S23b; WF-22; ADR-050): its progress sheet, Cancel, the final
/// report with Save as CSV…, and Resume after a cancel, a crash or a relaunch (File ▸ Resume
/// Lightroom Import…). Presentation only: the work runs in ``LightroomImportCoordinator`` off the
/// main actor, one window of ≤32 photos per writer transaction; the grid reloads per window.
///
/// Follow-up round 2 (app item 1): the import is not window-modal. The sheet (a window-modal sheet
/// while it is shown) has Hide; once hidden, the import goes on and the Library's Import panel
/// (``LightroomImportPanelView``) shows its progress with Cancel, Show, Resume, Discard (with the same
/// confirmation words) and the folder-not-connected choice, so the Library can be browsed meanwhile.
/// Cancel is live only once Start (or Resume) has returned the running job: before that there is no
/// job to cancel, and an earlier import's ID is never cancelled in its place.
///
/// Status values the UI tests read: `lrImport.status` = `idle | running | completed | cancelled
/// | interrupted | failed`, `lrImport.progress` = "Window k of n · m photos", `lrImport.summary` =
/// `imported=… skipped=… offline=… masks=… collections=… keywords=… history=… snapshots=… stacks=…
/// outcome.<o>=…`. Ledger records (UI-test launches only): `lightroomImport` with `event` started,
/// window, finished, cancelled, resumed, failed, csvSaved (counts and IDs only, no names or paths).
@MainActor
@Observable
final class LightroomImportController {
    enum Phase: Equatable {
        case idle
        case running
        case finished
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var summary: LightroomImportSummary?
    private(set) var progressText = ""
    private(set) var savedReportName: String?
    private(set) var notice: String?
    /// The newest import of this catalog that can be resumed (interrupted or cancelled).
    private(set) var resumable: LightroomImportSummary?
    /// Follow-up round 2 (item 1): Resume stopped because a folder to read originals from is not connected. The sheet
    /// shows the choice (connect it and Resume, or continue and import the remaining photos as offline); any other view
    /// can show the same typed value.
    private(set) var folderChoice: LightroomResumeFolderChoice?
    private(set) var catalogWritable = false
    /// The sheet is on screen (the panel offers Show while it is hidden).
    private(set) var sheetShown = false
    /// Start or Resume returned the running job: Cancel has something to cancel (follow-up round 2, app item 1).
    private(set) var jobReady = false
    /// Cancel was clicked; the runner stops at its next window boundary.
    private(set) var cancelRequested = false

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var onCommitted: (() -> Void)?
    /// S23c: *Remove Imported Photos…* from the final sheet (ADR-050.4).
    @ObservationIgnored weak var locateOriginal: LocateOriginalController?
    @ObservationIgnored private let coordinator: any LightroomImportCoordinating
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var sheetWindow: NSWindow?
    @ObservationIgnored private var importID: LightroomImportID?
    /// The Lightroom catalog's own folder per import started in this session (Save Report refuses it; app item 2).
    @ObservationIgnored private var catalogFolders: [LightroomImportID: URL] = [:]
    @ObservationIgnored private var listener: Task<Void, Never>?

    init(coordinator: any LightroomImportCoordinating, ledger: FrameLedger?) {
        self.coordinator = coordinator
        self.ledger = ledger
        listener = Task { [weak self] in
            for await event in await coordinator.events() {
                self?.handle(event)
            }
        }
    }

    var isPresented: Bool { sheetWindow != nil }
    var isRunning: Bool { phase == .running }
    /// File ▸ Resume Lightroom Import… is enabled.
    var canResume: Bool { catalogWritable && !isRunning && resumable != nil }
    /// The preview's Import button is enabled.
    var canStart: Bool { catalogWritable && !isRunning }
    /// Cancel is live once the running job exists (never while Start or Resume is still preparing it).
    var canCancel: Bool { isRunning && jobReady && importID != nil && !cancelRequested }
    /// The Library's Import panel shows this import (running, stopped and not yet dismissed, or resumable).
    var hasPanelContent: Bool { phase != .idle || resumable != nil }

    var statusValue: String {
        switch phase {
        case .idle: return "idle"
        case .running: return "running"
        case .failed: return "failed"
        case .finished: return summary?.jobState ?? "idle"
        }
    }

    var statusText: String {
        switch phase {
        case .idle: return ""
        case .running: return progressText.isEmpty ? "Importing from Lightroom…" : progressText
        case .failed(let message): return message
        case .finished: return summary.map(LightroomImportProgressText.state) ?? ""
        }
    }

    /// Every count in one value (for the UI tests and VoiceOver).
    var summaryValue: String {
        guard let summary else { return "" }
        var parts = [
            "imported=\(summary.importedVariants)", "skipped=\(summary.skippedTotal)", "offline=\(summary.offlineAssets)", "masks=\(summary.masksPending)",
            "collections=\(summary.collections)", "keywords=\(summary.keywords)", "history=\(summary.historyRows)", "snapshots=\(summary.snapshots)",
            "stacks=\(summary.stacks)", "phase=\(summary.phase.rawValue)", "generation=\(summary.generation)",
        ]
        parts += LightroomPhotoOutcome.allCases.map { "outcome.\($0.rawValue)=\(summary.outcomes[$0] ?? 0)" }
        parts += summary.skipped.sorted { $0.key.rawValue < $1.key.rawValue }.map { "skipped.\($0.key.rawValue)=\($0.value)" }
        return parts.joined(separator: ";")
    }

    // MARK: Catalog

    func catalogDidChange(_ summary: CatalogSummary?) {
        catalogWritable = summary?.mode.isWritable == true && (summary?.schemaVersion.rawValue ?? 0) >= 13
        resumable = nil
        folderChoice = nil
        // A hidden sheet's import (shown in the Import panel) belongs to the catalog that was open: put it away too.
        if !isRunning { closeSheet() }
        guard summary != nil else { return }
        Task {
            let imports = await coordinator.reconcileAfterOpen()
            self.resumable = imports.first { $0.canResume }
        }
    }

    // MARK: Start, cancel, resume

    func start(_ request: LightroomImportRequest) {
        guard canStart else { return }
        phase = .running
        progressText = "Making a private copy of the catalog…"
        summary = nil
        savedReportName = nil
        notice = nil
        folderChoice = nil
        // No job yet: an earlier import's ID must not be the one Cancel acts on.
        importID = nil
        jobReady = false
        cancelRequested = false
        presentSheet()
        ledger?.record("lightroomImport", ["event": "startRequested", "roots": request.options.roots.count, "labels": request.options.labelMapping.count])
        let catalogFolder = request.catalogURL.deletingLastPathComponent()
        Task {
            do {
                let id = try await coordinator.start(request)
                self.importID = id
                self.catalogFolders[id] = catalogFolder
                // ADR-129 item 6: a short import can finish (or fail) before Start returns here; its final state stands.
                if self.phase == .running { self.jobReady = true }
                let read = try await coordinator.summary(importID: id)
                self.applyRunningSummary(read, of: id)
                self.ledger?.record("lightroomImport", ["event": "started", "import": id.description, "job": read?.jobID.description ?? ""])
            } catch {
                self.fail(error)
            }
        }
    }

    func cancel() {
        guard canCancel, let importID else { return }
        cancelRequested = true
        progressText = "Stopping after the current window…"
        ledger?.record("lightroomImport", ["event": "cancelRequested", "import": importID.description, "from": sheetShown ? "sheet" : "panel"])
        Task {
            do {
                let summary = try await coordinator.cancel(importID: importID)
                self.finish(summary)
            } catch {
                self.fail(error)
            }
        }
    }

    /// Batch B1-I (orchestrator decision 4): an unfinished import (cancelled or interrupted) can be discarded,
    /// as S03's import jobs can: it never resumes, its staged copy of the Lightroom catalog is removed at once,
    /// and the photos it committed stay (Remove Imported Photos… removes them). The Lightroom folder is not touched.
    var canDiscard: Bool { catalogWritable && !isRunning && discardTarget != nil }

    private var discardTarget: LightroomImportSummary? {
        if let summary, summary.canDiscard { return summary }
        if let resumable, resumable.canDiscard { return resumable }
        return nil
    }

    func discard() {
        guard canDiscard, let target = discardTarget else { return }
        ledger?.record("lightroomImport", ["event": "discardRequested", "import": target.importID.description, "generation": target.generation])
        Task {
            do {
                // The coordinator publishes the discarded summary (`finish` shows it and records the event).
                _ = try await coordinator.discard(importID: target.importID)
                self.resumable = nil
            } catch {
                self.fail(error)
            }
        }
    }

    /// Resume; when a folder to read originals from is not connected this stops with ``folderChoice`` (nothing changes).
    /// `presenting` false: from the Library's Import panel, the import goes on there without the sheet.
    func resume(presenting: Bool = true) {
        resume(folders: .stopWhenNotConnected, presenting: presenting)
    }

    /// The choice's second option: "Continue and import the remaining N photos as offline" (recorded per photo).
    func continueResumeOffline(presenting: Bool = true) {
        guard let choice = folderChoice else { return }
        resume(folders: choice.continuePolicy, presenting: presenting)
    }

    private func resume(folders: LightroomResumeFolderPolicy, presenting: Bool) {
        guard let target = resumable ?? (summary?.canResume == true ? summary : nil), catalogWritable, !isRunning else { return }
        importID = target.importID
        jobReady = false
        cancelRequested = false
        summary = target
        phase = .running
        progressText = "Resuming…"
        notice = nil
        folderChoice = nil
        if presenting { presentSheet() }
        // The roots the user accepted to import offline (Lightroom root ids): the run's recorded choice, which the
        // independent oracle is given (lr_import_oracle.py --resume-choice; follow-up round 2).
        let offlineRoots: [Int64]
        if case .importOffline(let roots) = folders { offlineRoots = roots.sorted() } else { offlineRoots = [] }
        let offline = offlineRoots.count
        ledger?.record("lightroomImport", ["event": "resumeRequested", "import": target.importID.description, "generation": target.generation,
                                            "offlineFolders": offline, "offlineRoots": offlineRoots, "from": presenting ? "sheet" : "panel"])
        Task {
            do {
                switch try await coordinator.resume(importID: target.importID, folders: folders) {
                case .resumed:
                    self.resumable = nil
                    self.jobReady = true
                    self.ledger?.record("lightroomImport", ["event": "resumed", "import": target.importID.description, "offlineFolders": offline,
                                                            "offlineRoots": offlineRoots])
                case .foldersNotConnected(let choice):
                    // Nothing changed: the import stays resumable; the sheet shows the choice.
                    let read = (try? await self.coordinator.summary(importID: target.importID)) ?? target
                    // ADR-129 item 6: shown only if this resume is still the controller's state after the read.
                    if self.phase == .running, self.importID == target.importID {
                        self.summary = read
                        self.folderChoice = choice
                        self.phase = .finished
                    }
                    self.ledger?.record("lightroomImport", ["event": "foldersNotConnected", "import": target.importID.description,
                                                            "folders": choice.folders.count, "roots": choice.folders.map(\.lrRootID),
                                                            "remaining": choice.remainingPhotos])
                }
            } catch {
                self.fail(error)
            }
        }
    }

    /// File ▸ Resume Lightroom Import…: shows the interrupted import with its Resume button.
    func showResumable() {
        guard let target = resumable else { return }
        importID = target.importID
        summary = target
        phase = .finished
        presentSheet()
    }

    /// Quit or catalog change: the runner stops at a window boundary; the import stays resumable.
    func stopForClose() async {
        await coordinator.stopForClose()
    }

    // MARK: Events

    private func handle(_ event: LightroomImportEvent) {
        switch event {
        case .progress(let progress):
            guard progress.importID == importID || importID == nil else { return }
            progressText = progress.window > 0
                ? LightroomImportProgressText.window(progress.window, of: progress.windows, photos: progress.photosDone)
                : LightroomImportProgressText.phase(progress.phase) + "…"
            if progress.window > 0 {
                ledger?.record("lightroomImport", ["event": "window", "import": progress.importID.description, "window": progress.window,
                                                    "phase": progress.phase.rawValue, "photosDone": progress.photosDone])
            }
            let id = progress.importID
            Task {
                let read = try? await self.coordinator.summary(importID: id)
                self.applyRunningSummary(read, of: id)
            }
        case .committed:
            onCommitted?()
        case .finished(let summary):
            finish(summary)
        case .failed(_, let error):
            fail(error)
        }
    }

    /// ADR-129 item 6 (S23b round 2): a summary read taken while import `id` was running is shown only if it still is.
    /// The read is asynchronous: one started at the last window (or by Start) can return after ``finish(_:)`` showed the
    /// completed or cancelled summary (RU-1: the last progress event 0.12 ms before the finish), and must not put the
    /// running state back (`lrImport.status` read `running` for a completed import). Nor may an earlier import's read
    /// replace a newer import's state.
    private func applyRunningSummary(_ read: LightroomImportSummary?, of id: LightroomImportID) {
        guard phase == .running, importID == id else { return }
        summary = read
    }

    private func finish(_ summary: LightroomImportSummary) {
        self.summary = summary
        phase = .finished
        jobReady = false
        cancelRequested = false
        if summary.canResume { resumable = summary } else if summary.isTerminal || summary.discarded { resumable = nil }
        onCommitted?()
        ledger?.record("lightroomImport", [
            "event": summary.jobState == "completed" ? "finished" : (summary.discarded ? "discarded" : summary.jobState), "import": summary.importID.description,
            "imported": summary.importedVariants, "skipped": summary.skippedTotal, "offline": summary.offlineAssets, "masks": summary.masksPending,
            "generation": summary.generation, "phase": summary.phase.rawValue,
        ])
    }

    private func fail(_ error: any Error) {
        let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "Lightroom import failed: \(type(of: error))")
        phase = .failed(LightroomImportText.message(for: typed))
        jobReady = false
        cancelRequested = false
        ledger?.record("lightroomImport", ["event": "failed", "code": typed.code.rawValue])
        let failedID = importID
        Task {
            if let failedID {
                let read = try? await self.coordinator.summary(importID: failedID)
                // ADR-129 item 6: only while this failure is still shown (a new Start or Resume may have begun meanwhile).
                if case .failed = self.phase, self.importID == failedID { self.summary = read }
            }
            let imports = (try? await self.coordinator.recentImports(limit: 20)) ?? []
            self.resumable = imports.first { $0.canResume || $0.jobState == "running" }
        }
    }

    // MARK: Sheet

    private func presentSheet() {
        guard sheetWindow == nil, let window else { return }
        let hosting = NSHostingController(rootView: LightroomImportProgressSheet(controller: self))
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled, .resizable]
        sheet.title = "Import from Lightroom"
        sheet.setAccessibilityIdentifier("lightroomImportProgressSheet")
        sheetWindow = sheet
        sheetShown = true
        window.beginSheet(sheet) { _ in }
    }

    /// Show (from the Library's Import panel): the sheet again, with the running import or its report.
    func showSheet() {
        guard phase != .idle || resumable != nil else { return }
        if phase == .idle, let resumable {
            importID = resumable.importID
            summary = resumable
            phase = .finished
        }
        presentSheet()
        ledger?.record("lightroomImport", ["event": "sheetShown", "running": isRunning])
    }

    /// Hide: the sheet goes, nothing else changes. The import goes on; the Library's Import panel shows it with
    /// Cancel, Show, Resume and Discard, so the window is free for the Library meanwhile.
    func hideSheet() {
        guard let sheet = sheetWindow else { return }
        window?.endSheet(sheet)
        sheetWindow = nil
        sheetShown = false
        ledger?.record("lightroomImport", ["event": "sheetHidden", "running": isRunning])
    }

    /// Close (sheet) or Done (panel): the import's state is put away; a resumable import stays resumable.
    func closeSheet() {
        if let sheet = sheetWindow {
            window?.endSheet(sheet)
            sheetWindow = nil
            sheetShown = false
        }
        folderChoice = nil
        if !isRunning { phase = .idle }
    }

    // MARK: Remove Imported Photos… (S23c)

    /// Offered once the import stopped (finished, cancelled or interrupted) with photos committed.
    var canRemoveImported: Bool {
        !isRunning && catalogWritable && (summary?.importedVariants ?? 0) > 0 && locateOriginal != nil
    }

    func removeImportedPhotos() {
        guard canRemoveImported, let summary else { return }
        locateOriginal?.removeImportedPhotos(summary, from: sheetWindow)
    }

    // MARK: CSV

    func saveReport() {
        guard let sheet = sheetWindow, let summary else { return }
        let catalogFolder = catalogFolders[summary.importID]
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomImport.reportPanel")
        panel.title = "Save Import Report as CSV"
        panel.prompt = "Save"
        panel.nameFieldStringValue = LightroomImportReportCSV.suggestedFileName(for: summary)
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: sheet) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
                // Follow-up round 2 (app item 2): never inside the Lightroom catalog's folder or a .lrdata package.
                if LightroomReportDestination.isRefused(url, catalogFolder: catalogFolder, catalogFileName: summary.intent.catalogFileName) {
                    self.savedReportName = nil
                    self.notice = LightroomReportDestination.refusal
                    self.ledger?.record("lightroomImport", ["event": "csvRefused"])
                    return
                }
                Task {
                    do {
                        let text = try await self.coordinator.reportCSV(importID: summary.importID)
                        try Data(text.utf8).write(to: url, options: .atomic) // lightroom-report-save-allowlist (the user's Save panel choice)
                        self.savedReportName = url.lastPathComponent
                        self.notice = nil
                        self.ledger?.record("lightroomImport", ["event": "csvSaved", "bytes": text.utf8.count])
                    } catch {
                        self.savedReportName = nil
                        self.notice = "The report could not be saved there. Choose another folder."
                    }
                }
            }
        }
    }
}
