import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The backup, restore, migration and storage-cleanup flows of the window (S05b brief section
/// 7; ADR-043): real NSOpenPanel/NSSavePanel sheets, nonmodal banners and actionable alerts.
/// All work runs in PhotoApplication (``BackupScheduler``, ``RestoreCoordinator``,
/// ``MigrationCoordinator``); this controller only presents.
@MainActor
final class BackupUIController {
    let scheduler: BackupScheduler
    let restore: RestoreCoordinator
    let migration: MigrationCoordinator
    let catalogs: CatalogController
    let ledger: FrameLedger?
    weak var window: NSWindow?
    private var settingsWindow: NSWindow?
    private var wizard: RestoreWizardController?

    init(scheduler: BackupScheduler, restore: RestoreCoordinator, migration: MigrationCoordinator, catalogs: CatalogController, ledger: FrameLedger?) {
        self.scheduler = scheduler
        self.restore = restore
        self.migration = migration
        self.catalogs = catalogs
        self.ledger = ledger
    }

    var canBackUp: Bool { scheduler.isAvailable && !scheduler.isRunning }
    var canOpenSettings: Bool { scheduler.isAvailable }

    // MARK: Catalog Settings ▸ Backup

    func presentSettings() {
        guard let window, window.attachedSheet == nil, scheduler.isAvailable else { return NSSound.beep() }
        let view = BackupSettingsView(scheduler: scheduler, controller: self) { [weak self] in self?.closeSettings() }
        let host = NSHostingController(rootView: view)
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Catalog Settings"
        sheet.setAccessibilityIdentifier("backupSettingsSheet")
        settingsWindow = sheet
        Task { await scheduler.reload() }
        window.beginSheet(sheet)
        ledger?.record("backupSettingsShown", [:])
    }

    func closeSettings() {
        guard let sheet = settingsWindow else { return }
        window?.endSheet(sheet)
        settingsWindow = nil
    }

    /// Choose… : a folder panel (directories, create allowed); the policy refuses network and
    /// cloud-synced folders; the same disk is allowed with a warning.
    func chooseDestination(then followUp: (@MainActor () -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("backup.destinationPanel")
        panel.title = "Choose Backup Location"
        panel.message = "Choose a folder on a local or external disk. " + BackupFailureText.originalsNote
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        UITestPanels.prepare(panel)
        let host = settingsWindow ?? window
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url, UITestPanels.accepts(url, backup: true) else { return }
            Task { @MainActor in
                if let error = await self.scheduler.chooseDestination(url) {
                    self.showError(error, title: "TruongRoom can’t back up to this folder.")
                } else {
                    followUp?()
                }
            }
        }
        if let host, host.isVisible {
            panel.beginSheetModal(for: host) { response in MainActor.assumeIsolated { handle(response) } }
        } else {
            handle(panel.runModal())
        }
    }

    // MARK: Back Up Now, banner actions

    func backUpNow() {
        guard scheduler.isAvailable else { return NSSound.beep() }
        if scheduler.settings?.destinationBookmark == nil {
            chooseDestination { [weak self] in self?.scheduler.backUpNow() }
        } else {
            scheduler.backUpNow()
        }
    }

    func perform(_ action: BackupScheduler.BannerAction) {
        ledger?.record("backupBannerAction", ["action": action.rawValue])
        switch action {
        case .backUpNow, .retry: backUpNow()
        case .settings: presentSettings()
        case .chooseAgain, .chooseLocation: chooseDestination()
        case .showInFinder: reveal(scheduler.history.first)
        }
    }

    func reveal(_ record: BackupRunRecord?) {
        guard let url = scheduler.revealURL(for: record) else { return NSSound.beep() }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Creation prompt (ADR-043 item 4)

    func askForDestinationAfterCreate(_ summary: CatalogSummary) {
        guard let window else { return }
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = "Where should TruongRoom back up “\(summary.displayName)”?"
                alert.informativeText = "Choose a folder on another disk if you can. " + BackupFailureText.originalsNote
                    + " You can choose later in Catalog Settings."
                alert.addButton(withTitle: "Choose Location…").setAccessibilityIdentifier("backupPrompt.choose")
                let skip = alert.addButton(withTitle: "Skip")
                skip.setAccessibilityIdentifier("backupPrompt.skip")
                skip.keyEquivalent = "\u{1b}"
                alert.window.setAccessibilityIdentifier("backupPrompt")
                alert.beginSheetModal(for: window) { response in
                    MainActor.assumeIsolated {
                        self.ledger?.record("backupPromptAnswered", ["choose": response == .alertFirstButtonReturn])
                        if response == .alertFirstButtonReturn { self.chooseDestination() }
                    }
                }
            }
        }
    }

    // MARK: Optimize Catalog Storage…

    func optimizeStorage() {
        guard scheduler.isAvailable else { return NSSound.beep() }
        Task { @MainActor in
            let result = await scheduler.optimizeStorage()
            let alert = NSAlert()
            alert.window.setAccessibilityIdentifier("optimizeStorage")
            switch result {
            case .success(let report):
                alert.messageText = "Catalog storage optimized."
                alert.informativeText = report.summary
            case .failure(let error):
                alert.messageText = "Catalog storage was not optimized."
                alert.informativeText = error.code == .resourceUnavailable
                    ? "Edits are still being saved. Try again in a moment." : BackupFailureText.message(for: error.code, detail: error.detail)
            }
            alert.addButton(withTitle: "OK").setAccessibilityIdentifier("optimizeStorage.ok")
            if let window, window.attachedSheet == nil {
                alert.beginSheetModal(for: window) { _ in }
            } else {
                alert.runModal()
            }
        }
    }

    // MARK: Restore

    func restoreFromBackup(preselected set: URL? = nil) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        let controller = RestoreWizardController(coordinator: restore, catalogs: catalogs, ledger: ledger, parent: window) { [weak self] in
            self?.wizard = nil
        }
        wizard = controller
        controller.present(preselected: set)
    }

    /// An open hit an incomplete package: if it is an interrupted restore, offer to remove that
    /// package only (brief section 3 step 5.5).
    func handleIncompleteCatalog(_ url: URL) async -> Bool {
        let restoreID = try? await restore.incompleteRestore(at: url)
        guard restoreID != nil else { return false }
        let alert = NSAlert()
        alert.messageText = "“\(url.deletingPathExtension().lastPathComponent)” is an incomplete restored catalog."
        alert.informativeText = "A restore into it was interrupted. TruongRoom can remove this unfinished package; "
            + "the backup it came from is not changed."
        alert.addButton(withTitle: "Remove Incomplete Catalog").setAccessibilityIdentifier("incompleteRestore.remove")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("incompleteRestore")
        guard alert.runModal() == .alertFirstButtonReturn else { return true }
        do {
            let report = try await restore.removeIncompleteRestore(at: url)
            ledger?.record("incompleteRestoreRemoved", ["files": report.removedFiles, "left": report.leftInPlace.count])
        } catch {
            showError(BackupRunnerErrors.typed(error), title: "The incomplete catalog could not be removed.")
        }
        return true
    }

    // MARK: Migration (section 4; ADR-043 item 5)

    func promptMigration(_ url: URL, scope: (any ScopedSourceAccess)?) {
        Task { @MainActor in
            let facts = try? await migration.inspect(url)
            let name = url.deletingPathExtension().lastPathComponent
            let alert = NSAlert()
            alert.messageText = MigrationPromptText.title(catalogName: name)
            alert.informativeText = MigrationPromptText.message(from: facts?.schemaVersion ?? 0, to: facts?.currentVersion ?? 5)
            alert.addButton(withTitle: "Back Up and Update…").setAccessibilityIdentifier("migrationPrompt.backUpAndUpdate")
            alert.addButton(withTitle: "Open Read-Only").setAccessibilityIdentifier("migrationPrompt.openReadOnly")
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.setAccessibilityIdentifier("migrationPrompt.cancel")
            cancel.keyEquivalent = "\u{1b}"
            alert.window.setAccessibilityIdentifier("migrationPrompt")
            ledger?.record("migrationPrompt", ["from": facts?.schemaVersion ?? 0, "to": facts?.currentVersion ?? 0])
            let response = await present(alert)
            switch response {
            case .alertFirstButtonReturn:
                chooseMigrationDestination(url, scope: scope)
            case .alertSecondButtonReturn:
                await catalogs.openCatalog(at: url, request: .readOnly(.migrationPending), scope: scope)
            default:
                if let scope { scope.end() }
            }
        }
    }

    private func chooseMigrationDestination(_ url: URL, scope: (any ScopedSourceAccess)?) {
        if let last = scheduler.lastUsedDestination(),
           case .success(let assessment) = scheduler.assessDestination(last.url, catalogPackage: url),
           !Self.isRefused(assessment) {
            runMigration(url, scope: scope, destination: last.url, display: last.display, bookmark: last.bookmark, destinationScope: last.scope)
            return
        }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("migration.destinationPanel")
        panel.title = "Choose Backup Location"
        panel.message = "The catalog is backed up here before it is updated. " + BackupFailureText.originalsNote
        panel.prompt = "Back Up and Update"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        UITestPanels.prepare(panel)
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let chosen = panel.url, UITestPanels.accepts(chosen, backup: true) else {
                scope?.end()
                return
            }
            switch self.scheduler.assessDestination(chosen, catalogPackage: url) {
            case .success(let assessment):
                if case .refused(let refusal) = assessment.verdict {
                    self.showError(PhotoError(.unsupportedOperation, detail: .backupDestinationRefused(refusal), safeDiagnostic: "refused"),
                                   title: "TruongRoom can’t back up to this folder.")
                    scope?.end()
                    return
                }
            case .failure(let error):
                self.showError(error, title: "TruongRoom can’t back up to this folder.")
                scope?.end()
                return
            }
            let bookmark = self.scheduler.rememberDestination(chosen)
            self.runMigration(url, scope: scope, destination: chosen, display: chosen.lastPathComponent, bookmark: bookmark, destinationScope: nil)
        }
        if let window, window.isVisible, window.attachedSheet == nil {
            panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { handle(response) } }
        } else {
            handle(panel.runModal())
        }
    }

    private static func isRefused(_ assessment: BackupDestinationAssessment) -> Bool {
        if case .refused = assessment.verdict { return true }
        return false
    }

    private func runMigration(
        _ url: URL, scope: (any ScopedSourceAccess)?, destination: URL, display: String, bookmark: Data?,
        destinationScope: (any ScopedSourceAccess)?
    ) {
        let sheet = MigrationProgressSheet()
        sheet.present(on: window)
        let cancel = BackupCancellation()
        ledger?.record("migrationStarted", [:])
        Task { @MainActor in
            defer { destinationScope?.end() }
            do {
                let outcome = try await migration.migrate(url, destination: destination, destinationDisplay: display, cancel: cancel) { phase, fraction in
                    Task { @MainActor in sheet.update(phase: phase, fraction: fraction) }
                }
                await sheet.dismiss()
                ledger?.record("migrationCompleted", [
                    "from": outcome.fromVersion, "to": outcome.toVersion, "backup": outcome.backup.backupID.description,
                    "sequence": outcome.backup.sourceSequence,
                ])
                await catalogs.openCatalog(at: url, request: .writable, scope: scope)
                if let bookmark { await scheduler.adoptDestinationIfUnset(bookmark: bookmark, display: display) }
            } catch {
                await sheet.dismiss()
                let typed = BackupRunnerErrors.typed(error)
                ledger?.record("migrationFailed", ["code": typed.code.rawValue, "diagnostic": typed.safeDiagnostic])
                await migrationFailed(url, scope: scope, error: typed)
            }
        }
    }

    private func migrationFailed(_ url: URL, scope: (any ScopedSourceAccess)?, error: PhotoError) async {
        let set = await migration.lastPreMigrationSet
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(url.deletingPathExtension().lastPathComponent)” was not updated."
        alert.informativeText = MigrationPromptText.failure(error) + "\n\nError: \(error.code.rawValue) · \(error.safeDiagnostic)"
        if set != nil {
            alert.addButton(withTitle: "Restore Backup to a New Location…").setAccessibilityIdentifier("migrationResult.restore")
        }
        alert.addButton(withTitle: "Open Read-Only").setAccessibilityIdentifier("migrationResult.openReadOnly")
        let ok = alert.addButton(withTitle: "OK")
        ok.setAccessibilityIdentifier("migrationResult.ok")
        ok.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("migrationResult")
        let response = await present(alert)
        let offset = set == nil ? 1 : 0
        switch response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + offset {
        case 0:
            scope?.end()
            restoreFromBackup(preselected: set)
        case 1:
            await catalogs.openCatalog(at: url, request: .readOnly(.migrationPending), scope: scope)
        default:
            scope?.end()
        }
    }

    // MARK: Helpers

    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window, window.isVisible, window.attachedSheet == nil else { return alert.runModal() }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in continuation.resume(returning: response) }
        }
    }

    func showError(_ error: PhotoError, title: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        let reason: String = if case .backupDestinationRefused(let refusal)? = error.detail {
            "Choose another folder: " + BackupFailureText.refusalText(refusal) + "."
        } else {
            BackupFailureText.message(for: error.code, detail: error.detail) + "."
        }
        alert.informativeText = reason + "\n\nError: \(error.code.rawValue) · \(error.safeDiagnostic)"
        alert.addButton(withTitle: "OK").setAccessibilityIdentifier("backupError.ok")
        alert.window.setAccessibilityIdentifier("backupError")
        if let host = settingsWindow ?? window, host.isVisible, host.attachedSheet == nil {
            alert.beginSheetModal(for: host) { _ in }
        } else {
            alert.runModal()
        }
    }
}

/// Typed errors for the UI (any error becomes a ``PhotoError``).
enum BackupRunnerErrors {
    static func typed(_ error: any Error) -> PhotoError {
        if let typed = error as? PhotoError { return typed }
        return PhotoError(.ioFailure, safeDiagnostic: "\(type(of: error))")
    }
}

/// The nonmodal progress of an update: Backing up → Verifying → Updating (brief section 7.5).
@MainActor
final class MigrationProgressSheet {
    private let panel: NSPanel
    private let label: NSTextField
    private let bar: NSProgressIndicator
    private weak var parent: NSWindow?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        panel.setAccessibilityIdentifier("migrationProgress")
        label = NSTextField(labelWithString: "Backing up…")
        label.setAccessibilityIdentifier("migrationProgress.text")
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.setAccessibilityIdentifier("migrationProgress.bar")
        let stack = NSStackView(views: [label, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        panel.contentView = stack
    }

    func present(on window: NSWindow?) {
        guard let window, window.isVisible, window.attachedSheet == nil else { return }
        parent = window
        window.beginSheet(panel)
    }

    func update(phase: MigrationCoordinator.Phase, fraction: Double) {
        let text = switch phase {
        case .backingUp: "Backing up… \(Int((fraction * 100).rounded()))%"
        case .verifying: "Verifying the backup…"
        case .updating: "Updating the catalog…"
        }
        label.stringValue = text
        label.setAccessibilityValue(phase.rawValue)
        bar.doubleValue = phase == .updating ? 1 : fraction
    }

    func dismiss() async {
        guard let parent else { return }
        parent.endSheet(panel)
        for _ in 0..<40 where parent.attachedSheet != nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}
