import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Copy Settings (⇧⌘C), Paste Settings (⇧⌘V), Paste Settings from Previous (⌥⌘V), Sync
/// Settings (⇧⌘S), Reset (⇧⌘R), Reset Selected Settings… and Auto Tone (Each Photo), from the
/// Photo ▸ Develop Settings menu and its shortcuts (S20 brief sections 2.3–2.5; ADR-051).
///
/// - **Scope is frozen at the key press** (WF-03): in Develop, Paste and Reset act on the active
///   photo only; in Library, on the selection in displayed order. Sync acts on the selection
///   minus its source (the active, most-selected photo); Develop uses the filmstrip selection.
/// - **Sources are Saved heads.** A gesture in progress is ended with commit first; the source
///   revision is read from the catalog once its earlier commands are acknowledged.
/// - **No Auto Sync** (ADR-051 item 5): every sync is one explicit command. ⇧⌘S shows the sheet; ⌥⌘S
///   (Lightroom's "sync without the dialog", ADR-090.3) uses the remembered checklist instead.
/// - The settings clipboard lives in memory for one catalog session. The checklist is remembered
///   per catalog as a UI preference (never catalog data).
/// - Every command goes through `DurableEditController` (one batch, one Library undo entry);
///   this controller never touches the catalog.
@MainActor
@Observable
final class SyncSettingsController {
    enum Command: String, CaseIterable {
        /// `syncNow` (⌥⌘S, keymap pass ADR-090.3): Sync with the remembered checklist and no sheet.
        case copy, paste, pastePrevious, sync, syncNow, reset, resetSelected, resetToDefaults, autoToneEach, updateProcess

        /// `menu.develop.<command>` (the menu item's identifier).
        var menuIdentifier: String { "menu.develop.\(rawValue)" }
    }

    struct MenuState: Equatable {
        let enabled: Bool
        let title: String
        /// Why it is unavailable (shown as the item's help), or what it will do.
        let toolTip: String
        /// Another batch is still running: the item stays enabled so that choosing it (or its
        /// shortcut) says so in the batch bar instead of being dropped silently.
        var busy = false
    }

    struct Scope {
        let targets: [VariantID]
        let scope: BatchScope
    }

    static let checklistKeyPrefix = "TRSettingsChecklist."
    /// The newest develop batch the user was already told about in this catalog (its report in
    /// the session that ran it, or the interrupted notice once). A UI preference per catalog that
    /// only keeps the notice from repeating; whether a batch was interrupted is read from the
    /// catalog (ADR-061 item 4), never from a preference.
    static let reportedKeyPrefix = "TRSettingsBatchReported."
    static let noticeSeconds: Double = 6
    /// A clean report (nothing skipped or kept) leaves by itself after this long.
    static let cleanReportSeconds: Double = 6

    /// The settings clipboard of this catalog session (⌘⇧C), or nil.
    private(set) var clipboard: SettingsClipboard?
    /// UI-test launches with the labeled test Auto provider only (never a real Auto Tone).
    private(set) var testProviderLabel: String?
    /// A short line in the batch bar: a second batch was asked for while one is running.
    private(set) var notice: String?
    /// The newest develop batch of this catalog stopped before its end without a report (a
    /// catalog close, a quit or a crash): "… applied to N of M; interrupted by a catalog close,
    /// quit or crash; not resumed" (until dismissed; shown once per batch).
    private(set) var interruptedNotice: String?

    @ObservationIgnored let edits: DurableEditController
    @ObservationIgnored let autoTone: AutoToneBatchJob
    /// ADR-100.1 / ADR-101: Update to Current Process (set by the composition root).
    @ObservationIgnored var processUpdate: ProcessUpdateBatchJob?
    @ObservationIgnored private let library: LibraryController
    @ObservationIgnored private let workspaces: WorkspaceController
    @ObservationIgnored private weak var develop: DevelopController?
    @ObservationIgnored private let preferences: any PreferenceStore
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var sheetWindow: NSWindow?
    @ObservationIgnored private var catalogID: CatalogID?
    /// The photo that was active (most selected) before the current one: ⌥⌘V's source.
    @ObservationIgnored private var previousFocus: VariantID?
    @ObservationIgnored private var currentFocus: VariantID?
    @ObservationIgnored private var reportToken = 0
    @ObservationIgnored private var noticeToken = 0

    init(
        edits: DurableEditController, autoTone: AutoToneBatchJob, library: LibraryController, workspaces: WorkspaceController,
        develop: DevelopController?, preferences: any PreferenceStore, ledger: FrameLedger?
    ) {
        self.edits = edits
        self.autoTone = autoTone
        self.library = library
        self.workspaces = workspaces
        self.develop = develop
        self.preferences = preferences
        self.ledger = ledger
        if let ledger {
            autoTone.onEvent = { event in
                switch event {
                case let .started(batch, targets, provider):
                    ledger.record("autoToneStarted", ["batch": batch.description, "targets": targets.map(\.description), "count": targets.count,
                                                      "provider": provider])
                case let .item(batch, index, variant, status, reason, recipeHash, milliseconds):
                    ledger.record("autoToneItem", ["batch": batch.description, "index": index, "variant": variant.description, "status": status,
                                                   "reason": reason ?? "", "recipeHash": recipeHash?.hex ?? "", "analysisMs": milliseconds])
                case let .finished(batch, total, committed, cancelled, stopped, milliseconds):
                    ledger.record("autoToneFinished", ["batch": batch.description, "total": total, "committed": committed, "cancelled": cancelled,
                                                       "stopped": stopped, "ms": milliseconds])
                }
            }
        }
        observeReport()
    }

    // MARK: Catalog and focus

    func catalogDidChange(_ summary: CatalogSummary?) {
        dismissSheet()
        clipboard = nil
        previousFocus = nil
        currentFocus = nil
        notice = nil
        interruptedNotice = nil
        catalogID = summary?.catalogID
    }

    /// After a catalog opened (the edit path knows its store): a batch that was still running when
    /// the catalog closed, the app quit or crashed is never resumed; say how far it got. The batch
    /// and its progress are read from the catalog (its newest develop batch has fewer items than
    /// targets); the preference only records that this batch was already reported.
    func checkInterruptedBatch() async {
        let catalog = catalogID
        guard let key = reportedKey, let interrupted = await edits.interruptedDevelopBatch(), catalog == catalogID else { return }
        let batch = interrupted.batchID.description.lowercased()
        guard reportedBatch(key) != batch else { return }
        preferences.set(batch, forKey: key)
        ledger?.record("settingsInterrupted", ["batch": batch, "total": interrupted.total, "applied": interrupted.applied,
                                               "notice": interrupted.notice])
        interruptedNotice = interrupted.notice
    }

    func dismissInterruptedNotice() {
        interruptedNotice = nil
    }

    private var reportedKey: String? { catalogID.map { Self.reportedKeyPrefix + $0.description } }

    private func reportedBatch(_ key: String) -> String? {
        preferences.string(forKey: key)?.lowercased()
    }

    /// The batch's outcome was shown in this session: the next open does not report it again.
    private func markReported(_ batch: BatchID) {
        guard let key = reportedKey else { return }
        preferences.set(batch.description.lowercased(), forKey: key)
    }

    /// "Sync is still running (4,500 of 10,999). Wait for it to finish, or cancel it, before starting another."
    private func showBusyNotice() {
        let running = progress.map { "\($0.kind.reportName) is still running (\($0.done) of \($0.total))" } ?? "Another batch is still running"
        noticeToken += 1
        let token = noticeToken
        notice = "\(running). Wait for it to finish, or cancel it, before starting another."
        ledger?.record("settingsBusy", ["notice": notice ?? ""])
        NSSound.beep()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.noticeSeconds))
            guard let self, token == self.noticeToken else { return }
            self.notice = nil
        }
    }

    /// The active (most selected) photo changed: the one before it becomes ⌥⌘V's source.
    func focusChanged(_ id: VariantID?) {
        guard let id, id != currentFocus else { return }
        previousFocus = currentFocus
        currentFocus = id
    }

    func setTestProviderLabel(_ label: String?) {
        testProviderLabel = label
    }

    // MARK: Progress bar

    /// The running develop batch: a Paste / Sync / Reset, the Auto Tone job, or Update to Current Process (ADR-140 P6: its
    /// progress and Cancel are in the same bar; photos already updated stay updated, each one atomically, and the rest are
    /// left as they were).
    var progress: DevelopBatchProgress? { edits.developProgress ?? autoTone.progress ?? processUpdate?.progress }
    private var runningIsAutoTone: Bool { edits.developProgress == nil && autoTone.progress != nil }
    private var runningIsProcessUpdate: Bool { edits.developProgress == nil && autoTone.progress == nil && processUpdate?.progress != nil }
    var canPause: Bool { edits.developProgress?.phase == .running }
    var canResume: Bool { edits.developProgress?.phase == .paused }
    var canCancel: Bool {
        guard let progress else { return false }
        return progress.phase != .cancelling
    }

    func pause() {
        ledger?.record("settingsBatchControl", ["control": "pause", "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        edits.pauseDevelopBatch()
    }

    func resume() {
        ledger?.record("settingsBatchControl", ["control": "resume", "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        edits.resumeDevelopBatch()
    }

    func cancel() {
        ledger?.record("settingsBatchControl", ["control": "cancel", "autoTone": runningIsAutoTone, "processUpdate": runningIsProcessUpdate,
                                                "inputTs": NSApp.currentEvent?.timestamp ?? -1])
        if runningIsAutoTone {
            autoTone.cancel()
        } else if runningIsProcessUpdate {
            processUpdate?.cancel()
        } else {
            edits.cancelDevelopBatch()
        }
    }

    /// Quit or catalog close: a running batch (Paste / Sync / Reset, or Auto Tone) starts nothing
    /// more after what it is saving now. The photos it reached stay changed and the batch reads
    /// "applied to N of M"; it is not resumed, and the next open of the catalog says so. Nothing
    /// is discarded here.
    func prepareForClose() {
        dismissSheet()
        autoTone.requestStopForClose()
        edits.stopDevelopBatchForClose()
    }

    // MARK: Report

    /// A clean report dismisses itself; one that lists skipped or kept photos stays.
    private func observeReport() {
        withObservationTracking {
            _ = edits.developReport
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.reportChanged()
                    self.observeReport()
                }
            }
        }
    }

    private func reportChanged() {
        reportToken += 1
        guard let report = edits.developReport else { return }
        // The batch ended in this session (finished, cancelled or stopped with a report).
        markReported(report.batchID)
        ledger?.record("settingsReport", ["batch": report.batchID.description, "commandKind": report.kind.rawValue, "summary": report.summary,
                                          "value": report.accessibilityValue, "rows": report.rows.count])
        guard !report.needsAttention else { return }
        let token = reportToken
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.cleanReportSeconds))
            guard let self, token == self.reportToken, self.edits.developReport?.batchID == report.batchID else { return }
            self.edits.dismissDevelopReport()
        }
    }

    func dismissReport() {
        edits.dismissDevelopReport()
    }

    func showReportDetails(_ report: DevelopBatchReport) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        let library = self.library
        let view = SyncReportSheet(
            report: report, name: { library.descriptor($0)?.fileName },
            onCopyCSV: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report.csv, forType: .string)
            },
            onDone: { [weak self] in self?.dismissSheet() }
        )
        present(NSHostingController(rootView: view), title: "Settings Report", identifier: "syncReportSheet")
        ledger?.record("settingsReportDetails", ["batch": report.batchID.description, "rows": report.rows.count])
    }

    // MARK: Scope

    /// The photo whose saved settings a Copy or Sync takes: Develop's active photo, or the
    /// Library's most-selected photo.
    func sourceVariant(in workspace: Workspace) -> VariantID? {
        switch workspace {
        case .develop: develop?.activeVariant
        case .library: library.selection.focused
        case .export: nil
        }
    }

    /// Paste and Reset: Develop → the active photo only; Library → the selection in displayed order.
    func pasteScope(in workspace: Workspace) -> Scope? {
        switch workspace {
        case .develop:
            guard let active = develop?.activeVariant else { return nil }
            return Scope(targets: [active], scope: .active)
        case .library:
            let ids = library.selectionSnapshot().variantIDs
            return ids.isEmpty ? nil : Scope(targets: ids, scope: .selection)
        case .export:
            return nil
        }
    }

    /// Sync: the selection minus its source (Develop uses the filmstrip selection).
    func syncPlan(in workspace: Workspace) -> (source: VariantID, targets: [VariantID])? {
        guard let source = sourceVariant(in: workspace) else { return nil }
        let targets = library.selectionSnapshot().variantIDs.filter { $0 != source }
        return targets.isEmpty ? nil : (source, targets)
    }

    /// Auto Tone (each photo): the selection; with one photo (or in Develop without a multiple
    /// selection), that photo.
    func autoToneScope(in workspace: Workspace) -> Scope? {
        guard workspace != .export else { return nil }
        let ids = library.selectionSnapshot().variantIDs
        if ids.count > 1 { return Scope(targets: ids, scope: .selection) }
        return pasteScope(in: workspace)
    }

    // MARK: Menu state

    private var sheetAttached: Bool { window?.attachedSheet != nil }

    func menuState(_ command: Command) -> MenuState {
        let workspace = workspaces.active
        let blocked = sheetAttached ? "Finish the open dialog first" : (workspace == .export ? "Available in Library and Develop" : nil)
        switch command {
        case .copy:
            let title = "Copy Settings…"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            guard sourceVariant(in: workspace) != nil else { return MenuState(enabled: false, title: title, toolTip: "Select a photo first") }
            guard edits.isCatalogOpen, edits.isReady else { return MenuState(enabled: false, title: title, toolTip: "No catalog is open") }
            // Copying reads one photo's Saved settings: it works while a batch runs or is paused.
            return MenuState(enabled: true, title: title, toolTip: "Choose which saved settings of this photo to copy")
        case .paste:
            let title = clipboard?.menuTitle ?? "Paste Settings"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            guard clipboard != nil else { return MenuState(enabled: false, title: title, toolTip: "Nothing to paste: copy settings first (⇧⌘C)") }
            return applyState(title: title, scope: pasteScope(in: workspace), does: "Assigns the copied settings")
        case .pastePrevious:
            let title = "Paste Settings from Previous"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            guard let previous = previousFocus, previous != sourceVariant(in: workspace) else {
                return MenuState(enabled: false, title: title, toolTip: "No previous photo in this session")
            }
            let scope = sourceVariant(in: workspace).map { Scope(targets: [$0], scope: .active) }
            return applyState(title: title, scope: scope, does: "Assigns the previous photo's saved settings to this photo")
        case .sync:
            let title = "Sync Settings…"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            guard let plan = syncPlan(in: workspace) else {
                return MenuState(enabled: false, title: title, toolTip: "Select two or more photos: the active photo is the source")
            }
            return applyState(title: title, scope: Scope(targets: plan.targets, scope: .selection),
                              does: "Choose settings of the active photo to assign to the other \(plan.targets.count) selected")
        case .syncNow:
            let title = "Sync Settings (No Dialog)"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            guard let plan = syncPlan(in: workspace) else {
                return MenuState(enabled: false, title: title, toolTip: "Select two or more photos: the active photo is the source")
            }
            guard !checklist().checked.isEmpty else {
                return MenuState(enabled: false, title: title, toolTip: "No settings are checked: choose them with Sync Settings… (⇧⌘S)")
            }
            return applyState(title: title, scope: Scope(targets: plan.targets, scope: .selection),
                              does: "Assigns the active photo's settings checked in the last Sync, Copy or Reset dialog to the other "
                                  + "\(plan.targets.count) selected, without the dialog")
        case .reset:
            let title = "Reset"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            return applyState(title: title, scope: pasteScope(in: workspace), does: "Returns every develop setting to the import values")
        case .resetSelected:
            let title = "Reset Selected Settings…"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            return applyState(title: title, scope: pasteScope(in: workspace), does: "Choose which settings return to the import values")
        case .resetToDefaults:
            let title = "Reset to Defaults"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            return applyState(title: title, scope: pasteScope(in: workspace),
                              does: "Returns every develop setting to the neutral defaults, also on photos whose import used a sidecar's settings")
        case .autoToneEach:
            let title = "Auto Tone (Each Photo)"
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            // Unavailable until an Auto provider exists in the build: said, never faked.
            guard autoTone.hasProvider else { return MenuState(enabled: false, title: title, toolTip: AutoToneBatchJob.noProviderReason) }
            guard autoToneScope(in: workspace) != nil else { return MenuState(enabled: false, title: title, toolTip: "Select a photo first") }
            if edits.isDevelopBatchRunning || autoTone.isRunning {
                return MenuState(enabled: true, title: title, toolTip: "Another batch is still running: choosing this says so; nothing is changed",
                                 busy: true)
            }
            if let reason = autoTone.unavailableReason { return MenuState(enabled: false, title: title, toolTip: reason) }
            return MenuState(enabled: true, title: title, toolTip: "Analyzes each selected photo and sets its own Auto values (never a copy of one photo's)")
        case .updateProcess:
            let title = CurrentProcess.historyLabel
            if let blocked { return MenuState(enabled: false, title: title, toolTip: blocked) }
            guard let processUpdate else { return MenuState(enabled: false, title: title, toolTip: "Not available in this build") }
            if processUpdate.isRunning {
                return MenuState(enabled: true, title: title, toolTip: "Another batch is still running: choosing this says so; nothing is changed", busy: true)
            }
            return applyState(title: title, scope: pasteScope(in: workspace),
                              does: "Brings each photo to the current process (one history step each; photos already current are left as they are; the look may change)")
        }
    }

    private func applyState(title: String, scope: Scope?, does: String) -> MenuState {
        guard let scope, !scope.targets.isEmpty else { return MenuState(enabled: false, title: title, toolTip: "Select a photo first") }
        // One Paste / Sync / Reset / Auto Tone batch at a time: the item stays enabled and choosing
        // it says so in the batch bar (never a silent drop).
        if edits.isDevelopBatchRunning || autoTone.isRunning {
            return MenuState(enabled: true, title: title, toolTip: "Another batch is still running: choosing this says so; nothing is changed",
                             busy: true)
        }
        if let reason = edits.developBlockedReason { return MenuState(enabled: false, title: title, toolTip: reason) }
        return MenuState(enabled: true, title: title, toolTip: does)
    }

    // MARK: Commands

    func perform(_ command: Command) {
        let state = menuState(command)
        guard state.enabled else {
            ledger?.record("settingsCommand", ["command": command.rawValue, "outcome": "unavailable", "reason": state.toolTip])
            return NSSound.beep()
        }
        guard !state.busy else {
            ledger?.record("settingsCommand", ["command": command.rawValue, "outcome": "busy"])
            return showBusyNotice()
        }
        let workspace = workspaces.active
        // A gesture in progress ends with commit first, as ⌘Z and the rating keys do.
        if workspace == .develop { develop?.endInteractionWithCommit() }
        switch command {
        case .copy: copy(in: workspace)
        case .paste: paste(in: workspace)
        case .pastePrevious: pastePrevious(in: workspace)
        case .sync: sync(in: workspace)
        case .syncNow: syncNow(in: workspace)
        case .reset: reset(in: workspace, selected: false)
        case .resetSelected: reset(in: workspace, selected: true)
        case .resetToDefaults: resetToDefaults(in: workspace)
        case .autoToneEach: autoToneEach(in: workspace)
        case .updateProcess: updateProcess(in: workspace)
        }
    }

    /// ADR-100.1: Update to Current Process on the frozen scope (Develop: the active photo; Library: the selection).
    private func updateProcess(in workspace: Workspace) {
        guard let processUpdate, let scope = pasteScope(in: workspace) else { return NSSound.beep() }
        if processUpdate.start(targets: scope.targets, scope: scope.scope) == nil {
            ledger?.record("settingsCommand", ["command": Command.updateProcess.rawValue, "outcome": "unavailable",
                                               "reason": processUpdate.unavailableReason ?? ""])
            showBusyNotice()
        } else {
            ledger?.record("settingsCommand", ["command": Command.updateProcess.rawValue, "outcome": "started", "targets": scope.targets.count])
        }
    }

    private func name(of variant: VariantID) -> String {
        library.descriptor(variant)?.fileName ?? "this photo"
    }

    /// The photo's Saved head as a frozen source, or nil (said in the footer).
    private func savedSource(_ variant: VariantID) async -> SettingsSource? {
        switch await edits.savedSettingsSource(for: variant, displayName: library.descriptor(variant)?.fileName) {
        case .success(let source):
            return source
        case .failure(let error):
            ledger?.record("settingsCommand", ["command": "source", "outcome": "unreadable", "code": error.code.rawValue])
            library.showFeedback(error.code == .unsupportedOperation
                ? "These settings need a newer TruongRoom and cannot be copied" : "This photo's saved settings could not be read")
            NSSound.beep()
            return nil
        }
    }

    private func copy(in workspace: Workspace) {
        guard let variant = sourceVariant(in: workspace) else { return NSSound.beep() }
        Task { [weak self] in
            guard let self, let source = await self.savedSource(variant) else { return }
            let model = SettingsChecklistModel(mode: .copy(sourceName: self.name(of: variant)), checklist: self.checklist())
            model.onConfirm = { [weak self] items, memory in
                guard let self else { return }
                self.dismissSheet()
                self.remember(memory)
                self.clipboard = SettingsClipboard(source: source, items: items)
                self.ledger?.record("settingsCopied", ["variant": source.variantID.description, "revision": source.revisionID.description,
                                                      "recipeHash": source.recipeHash.hex, "items": items.sorted().map(\.rawValue)])
                self.library.showFeedback("Copied \(items.count == 1 ? "1 setting" : "\(items.count) settings") from \(self.name(of: variant))")
            }
            self.presentChecklist(model)
        }
    }

    /// History ▸ Copy Step Settings: the settings of one step of the active photo go to the
    /// clipboard with the remembered checklist's rows (no sheet; the step is the source).
    func copyStepSettings(revision: RevisionID) {
        guard let variant = develop?.activeVariant, !sheetAttached else { return NSSound.beep() }
        let displayName = library.descriptor(variant)?.fileName
        let items = checklist().checked
        guard !items.isEmpty else {
            library.showFeedback("No settings are checked: choose them with Copy Settings… (⇧⌘C)")
            return NSSound.beep()
        }
        Task { [weak self] in
            guard let self else { return }
            switch await self.edits.settingsSource(for: variant, revision: revision, displayName: displayName) {
            case .success(let source):
                self.clipboard = SettingsClipboard(source: source, items: items)
                self.ledger?.record("settingsCopied", ["variant": source.variantID.description, "revision": source.revisionID.description,
                                                      "recipeHash": source.recipeHash.hex, "items": items.sorted().map(\.rawValue), "step": true])
                self.library.showFeedback("Copied \(items.count == 1 ? "1 setting" : "\(items.count) settings") from that step of \(self.name(of: variant))")
            case .failure(let error):
                self.ledger?.record("settingsCommand", ["command": "copyStep", "outcome": "unreadable", "code": error.code.rawValue])
                self.library.showFeedback("That step's settings could not be read")
                NSSound.beep()
            }
        }
    }

    private func paste(in workspace: Workspace) {
        guard let clipboard, let scope = pasteScope(in: workspace) else { return NSSound.beep() }
        submit(DevelopBatchRequest(kind: .paste, items: clipboard.items, source: .revision(clipboard.source), targets: scope.targets,
                                   scope: scope.scope), command: .paste, workspace: workspace)
    }

    private func pastePrevious(in workspace: Workspace) {
        guard let previous = previousFocus, let target = sourceVariant(in: workspace), previous != target else { return NSSound.beep() }
        Task { [weak self] in
            // The previous photo's head at the time of the press, with the default rows.
            guard let self, let source = await self.savedSource(previous) else { return }
            self.submit(DevelopBatchRequest(kind: .pastePrevious, items: self.edits.settingsRegistry.defaultItemIDs, source: .revision(source),
                                            targets: [target], scope: .active), command: .pastePrevious, workspace: workspace)
        }
    }

    private func sync(in workspace: Workspace) {
        guard let plan = syncPlan(in: workspace) else { return NSSound.beep() }
        Task { [weak self] in
            guard let self, let source = await self.savedSource(plan.source) else { return }
            let model = SettingsChecklistModel(mode: .sync(sourceName: self.name(of: plan.source), targets: plan.targets.count),
                                               checklist: self.checklist())
            model.onConfirm = { [weak self] items, memory in
                guard let self else { return }
                self.dismissSheet()
                self.remember(memory)
                // The targets were frozen when ⇧⌘S was pressed; the selection may have changed since.
                self.submit(DevelopBatchRequest(kind: .sync, items: items, source: .revision(source), targets: plan.targets, scope: .selection),
                            command: .sync, workspace: workspace)
            }
            self.presentChecklist(model)
        }
    }

    /// ⌥⌘S: the sync of ⇧⌘S with the remembered checklist's rows (the dialog's memory, shared by Copy,
    /// Sync and Reset Selected), no sheet. Targets and source are frozen at the key press; one batch, one
    /// Library undo entry, one history step per target, as a sync from the sheet.
    private func syncNow(in workspace: Workspace) {
        guard let plan = syncPlan(in: workspace) else { return NSSound.beep() }
        let items = checklist().checked
        guard !items.isEmpty else {
            library.showFeedback("No settings are checked: choose them with Sync Settings… (⇧⌘S)")
            return NSSound.beep()
        }
        Task { [weak self] in
            guard let self, let source = await self.savedSource(plan.source) else { return }
            self.submit(DevelopBatchRequest(kind: .sync, items: items, source: .revision(source), targets: plan.targets, scope: .selection),
                        command: .syncNow, workspace: workspace)
        }
    }

    private func reset(in workspace: Workspace, selected: Bool) {
        guard let scope = pasteScope(in: workspace) else { return NSSound.beep() }
        guard selected else {
            // ⇧⌘R: every row (Crop included), back to each photo's own import baseline.
            submit(DevelopBatchRequest(kind: .reset, items: edits.settingsRegistry.allItemIDs, source: .baseline, targets: scope.targets,
                                       scope: scope.scope), command: .reset, workspace: workspace)
            return
        }
        let model = SettingsChecklistModel(mode: .reset(targets: scope.targets.count), checklist: checklist())
        model.onConfirm = { [weak self] items, memory in
            guard let self else { return }
            self.dismissSheet()
            self.remember(memory)
            self.submit(DevelopBatchRequest(kind: .reset, items: items, source: .baseline, targets: scope.targets, scope: scope.scope),
                        command: .resetSelected, workspace: workspace)
        }
        presentChecklist(model)
    }

    /// S22b Reset to Defaults: each target's neutral recipe (the decoder pin kept), one batch: one
    /// Library undo step, one history step "Reset to Defaults" per photo (ADR-049.3, ADR-051.1).
    private func resetToDefaults(in workspace: Workspace) {
        guard let scope = pasteScope(in: workspace) else { return NSSound.beep() }
        submit(DevelopBatchRequest(kind: .resetToDefaults, items: edits.settingsRegistry.allItemIDs, source: .defaults, targets: scope.targets,
                                   scope: scope.scope), command: .resetToDefaults, workspace: workspace)
    }

    private func autoToneEach(in workspace: Workspace) {
        guard let scope = autoToneScope(in: workspace) else { return NSSound.beep() }
        let batch = autoTone.start(targets: scope.targets, scope: scope.scope)
        ledger?.record("settingsCommand", ["command": Command.autoToneEach.rawValue, "workspace": workspace.rawValue,
                                           "targets": scope.targets.map(\.description), "count": scope.targets.count,
                                           "batch": batch?.description ?? "", "outcome": batch == nil ? "refused" : "started"])
        if batch == nil {
            library.showFeedback(autoTone.unavailableReason ?? "Auto Tone could not start")
            NSSound.beep()
        }
    }

    private func submit(_ request: DevelopBatchRequest, command: Command, workspace: Workspace) {
        let submission = edits.submitDevelopBatch(request)
        var fields: [String: any Sendable] = [
            "command": command.rawValue, "workspace": workspace.rawValue, "commandKind": request.kind.rawValue,
            "items": request.items.sorted().map(\.rawValue), "targets": request.targets.map(\.description), "count": request.targets.count,
            "scope": request.scope.rawValue,
        ]
        if case .revision(let source) = request.source {
            fields["sourceVariant"] = source.variantID.description
            fields["sourceRevision"] = source.revisionID.description
            fields["sourceRecipeHash"] = source.recipeHash.hex
        } else {
            fields["sourceKind"] = request.source.value.kind
        }
        switch submission {
        case .submitted(let ticket):
            fields["outcome"] = "submitted"
            fields["commandID"] = ticket.commandID.description
            fields["batch"] = ticket.batchID.description
            ledger?.record("settingsCommand", fields)
        case .refused(let reason):
            if reason == "batchRunning" {
                fields["outcome"] = "busy"
                ledger?.record("settingsCommand", fields)
                return showBusyNotice()
            }
            fields["outcome"] = "refused"
            fields["reason"] = reason
            ledger?.record("settingsCommand", fields)
            library.showFeedback(edits.developBlockedReason ?? "The settings were not applied")
            NSSound.beep()
        }
    }

    // MARK: Checklist (remembered per catalog)

    private var checklistKey: String? { catalogID.map { Self.checklistKeyPrefix + $0.description } }

    private func checklist() -> SettingsChecklist {
        var remembered: SettingsChecklistMemory?
        if let key = checklistKey, let data = preferences.data(forKey: key) {
            remembered = try? JSONDecoder().decode(SettingsChecklistMemory.self, from: data)
        }
        return SettingsChecklist(registry: edits.settingsRegistry, remembered: remembered)
    }

    private func remember(_ memory: SettingsChecklistMemory) {
        guard let key = checklistKey, let data = try? JSONEncoder().encode(memory) else { return }
        preferences.set(data, forKey: key)
    }

    // MARK: Sheets

    private func presentChecklist(_ model: SettingsChecklistModel) {
        guard window != nil, !sheetAttached else { return NSSound.beep() }
        model.onCancel = { [weak self] in
            self?.ledger?.record("settingsSheet", ["event": "cancelled"])
            self?.dismissSheet()
        }
        ledger?.record("settingsSheet", ["event": "opened", "title": model.title, "confirm": model.confirmTitle,
                                         "checked": model.checklist.checked.sorted().map(\.rawValue),
                                         "rows": model.groups.flatMap(\.items).map(\.id.rawValue)])
        present(NSHostingController(rootView: CopySettingsSheet(model: model)), title: model.title, identifier: "settingsSheet")
    }

    private func present(_ controller: NSViewController, title: String, identifier: String) {
        guard let window else { return }
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled]
        sheet.title = title
        sheet.setAccessibilityIdentifier(identifier)
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
    }

    func dismissSheet() {
        guard let sheet = sheetWindow else { return }
        window?.endSheet(sheet)
        sheetWindow = nil
    }
}
