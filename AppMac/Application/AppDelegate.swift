import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Application entry object: builds the composition root, menu bar, main window and
/// keyboard routing. No network, telemetry or background work is started.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) var composition: CompositionRoot?
    private(set) var mainWindowController: MainWindowController?
    private var keyRouter: WorkspaceKeyRouter?
    private var openRecentMenu: OpenRecentMenu?
    private var isTerminating = false
    /// The user chose "Quit Without Saving" after the catalog could not close cleanly: the
    /// next terminate quits without closing (SQLite replays the WAL at the next open; the
    /// writer lock is released by the OS when the process ends).
    private var quitWithoutClosing = false
    /// S06 (ADR-045 item 4): the user chose "Stop and Quit" and the export runner has stopped.
    private var exportStopped = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Dark appearance by default (document 33); a selectable light appearance comes later.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = MainMenu.build()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let composition = CompositionRoot()
        self.composition = composition
        // ADR-157: no network here; only removes a disk image an earlier run downloaded.
        if CompositionRoot.uiTestSuite == nil { URLSessionUpdateTransport.clearStaleDownloads() }
        // Batch B1-F: ⌘N is New Snapshot… in Develop and New Collection… elsewhere (AppKit keeps one item per shortcut).
        let workspaces = composition.workspaceController
        MainMenu.assignCommandN(in: NSApp.mainMenu, developActive: workspaces.active == .develop)
        workspaces.addObserver { _ in MainMenu.assignCommandN(in: NSApp.mainMenu, developActive: workspaces.active == .develop) }

        let windowController = MainWindowController(
            workspaceController: composition.workspaceController,
            catalogController: composition.catalogController,
            libraryController: composition.libraryController,
            importController: composition.importController,
            developController: composition.developController,
            backupUI: composition.backupUI,
            exportController: composition.exportController,
            previewController: composition.previewController,
            diagnostics: composition.diagnostics
        )
        mainWindowController = windowController
        composition.catalogController.window = windowController.window
        composition.importController.window = windowController.window
        composition.syncDialog.window = windowController.window
        composition.backupUI.window = windowController.window
        composition.sourcesController.window = windowController.window
        composition.syncController.window = windowController.window
        composition.lightroomImport.window = windowController.window
        composition.lightroomImporter.window = windowController.window
        composition.locateOriginal.window = windowController.window
        let recentMenu = OpenRecentMenu(catalogs: composition.catalogController)
        openRecentMenu = recentMenu
        NSApp.mainMenu?.item(withTitle: "File")?.submenu?
            .items.first { $0.identifier?.rawValue == MainMenu.openRecentIdentifier }?
            .submenu?.delegate = recentMenu
        windowController.showWindow(nil)
        // Start with no text field focused so plain workspace keys work immediately.
        windowController.window?.makeFirstResponder(nil)

        if let window = windowController.window {
            let router = WorkspaceKeyRouter(
                controller: composition.workspaceController, window: window, develop: composition.developController,
                metadata: composition.metadataController, sources: composition.sourcesController, loupe: composition.loupeController
            )
            router.install()
            keyRouter = router
        }
        NSApp.activate()
        // AppKit inserts its standard Edit items after launch; strip Writing Tools once
        // that has happened (EditMenuSanitizer also runs on every menu update).
        DispatchQueue.main.async {
            if let edit = NSApp.mainMenu?.item(withTitle: "Edit")?.submenu {
                EditMenuSanitizer.removeWritingTools(from: edit)
            }
            composition.catalogController.reopenMostRecentAtLaunch(preferences: composition.preferences)
            composition.catalogController.presentFirstRunChooserIfNeeded(preferences: composition.preferences)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        keyRouter?.uninstall()
        // S23a: a Lightroom preview's private staged copy never outlives the app.
        composition?.lightroomImport.closeForQuit()
        composition?.developController.ledger?.record("terminate", [:])
        composition?.developController.ledger?.flush()
        composition?.flushDiagnostics()
    }

    /// Quit (S05, ADR-040 item 3): any active gesture ends with commit; with commands pending,
    /// a sheet says "Saving N edits…" and the app waits up to 10 s, then offers Retry / Quit
    /// Without Saving / Cancel. Once everything is acknowledged the catalog closes: a running
    /// import stops cooperatively (left `interrupted`), the database close checkpoints the WAL
    /// and the writer lock is released. A failed close keeps the lock and offers the same
    /// choices. Nothing is labeled Saved that was not durably acknowledged.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let develop = composition?.developController
        let ledger = develop?.ledger
        if quitWithoutClosing {
            ledger?.record("terminateWithoutClose", [:])
            ledger?.flush()
            return .terminateNow
        }
        develop?.endInteractionWithCommit()
        // S06 (ADR-045 item 4, U6-7): an export in progress asks "Stop and Quit" first. Stopping
        // leaves the job Interrupted (Resume at the next launch); finished files stay.
        if !exportStopped, let export = composition?.exportController, export.hasActiveJob, !isTerminating {
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { self.askStopExportAndQuit(export) }
            }
            return .terminateCancel
        }
        // S20a: a running Auto Tone job stops before its next photo and a paused batch resumes,
        // so "Saving…" can finish; photos already saved stay saved. Only after the export
        // question: Cancel there must leave a running batch untouched (Stop and Quit comes back here).
        composition?.syncController.prepareForClose()
        ledger?.record("shouldTerminate", [
            "pending": develop?.edits.pendingCount ?? 0, "failed": develop?.edits.failure != nil, "terminating": isTerminating,
            "sheet": mainWindowController?.window?.attachedSheet != nil,
        ])
        if let develop, !isTerminating, develop.edits.pendingCount > 0 || develop.edits.failure != nil {
            let window = mainWindowController?.window
            Task { @MainActor in
                if await develop.prepareForCatalogClose(window: window, quitting: true) {
                    // Not from inside this main-actor job: `terminateLater` spins a nested run
                    // loop in which no other main-actor job could run (S04 RU-9). A run-loop
                    // perform starts it outside any job.
                    RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
                }
            }
            return .terminateCancel
        }
        guard let catalogs = composition?.catalogController, catalogs.summary != nil, !isTerminating else {
            return .terminateNow
        }
        isTerminating = true
        ledger?.record("terminateLater", [:])
        Task { @MainActor in
            let closed = await catalogs.closeCatalog()
            ledger?.record(closed ? "catalogClosedForQuit" : "catalogCloseFailedForQuit", [:])
            ledger?.flush()
            if closed {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            // The WAL checkpoint failed: the catalog stays open and locked. Cancel this
            // termination, then ask outside the terminate run loop.
            self.isTerminating = false
            NSApp.reply(toApplicationShouldTerminate: false)
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { self.askAfterFailedClose() }
            }
        }
        return .terminateLater
    }

    /// "Export in progress (4 of 12). Stop and Quit / Cancel" (S06 brief 5; U6-7).
    private func askStopExportAndQuit(_ export: ExportController) {
        let running = export.runningJob ?? export.jobs.first { $0.state == .queued }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if let running {
            alert.messageText = "Export in progress (\(running.counts.succeeded) of \(running.counts.outputs))."
        } else {
            alert.messageText = "Export in progress."
        }
        alert.informativeText = "Stop and Quit keeps the finished files. The export shows as Interrupted next time, with Resume."
        alert.addButton(withTitle: "Stop and Quit").setAccessibilityIdentifier("quit.export.stop")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("quit.export.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("quit.exportAlert")
        let response = alert.runModal()
        composition?.developController.ledger?.record("exportQuitAlert", ["response": response.rawValue])
        guard response == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            await export.stopForQuit()
            self.exportStopped = true
            RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
    }

    /// The catalog could not be closed cleanly at quit (for example the disk is full during
    /// the closing WAL checkpoint): Retry / Quit Without Saving / Cancel.
    private func askAfterFailedClose() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The catalog could not be closed cleanly."
        alert.informativeText = "Everything already saved is kept (the catalog's journal replays it at the next open). "
            + "Free some disk space and choose Retry, or quit without closing."
        alert.addButton(withTitle: "Retry").setAccessibilityIdentifier("quit.alert.retry")
        let without = alert.addButton(withTitle: "Quit Without Saving")
        without.setAccessibilityIdentifier("quit.alert.withoutSaving")
        without.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("quit.alert.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("quit.alert")
        let response = alert.runModal()
        composition?.developController.ledger?.record("closeFailedAlert", ["response": response.rawValue])
        switch response {
        case .alertFirstButtonReturn:
            NSApp.terminate(nil)
        case .alertSecondButtonReturn:
            quitWithoutClosing = true
            NSApp.terminate(nil)
        default:
            break
        }
    }

    // MARK: Edit ▸ Undo / Redo (S05: the active photo's persisted history, ADR-040 item 1)

    /// A focused text editor keeps its own undo, but only when it has something to undo
    /// (or redo); otherwise Edit ▸ Undo falls through to the photo's history (the Exposure
    /// value field allows no typing undo, so it never hides the history; S05 review must-fix 1).
    private func editingTextView(undo: Bool) -> NSTextView? {
        guard let textView = mainWindowController?.window?.firstResponder as? NSTextView,
              textView.isEditable || textView.isFieldEditor,
              let manager = textView.undoManager, undo ? manager.canUndo : manager.canRedo
        else { return nil }
        return textView
    }

    @objc func undoEdit(_ sender: Any?) {
        if let textView = editingTextView(undo: true) {
            textView.undoManager?.undo()
            return
        }
        switch composition?.workspaceController.active {
        case .develop:
            // S20c (brief section 4.2): at a virtual copy's first step, ⌘Z undoes its creation (the
            // Library op) while the copy has no later step; otherwise the copy's own history.
            if developUndoesCopyCreation {
                composition?.developController.ledger?.record("libraryUndoRequested", ["from": "develop.copyCreation"])
                composition?.sourcesController.collections.undo()
                return
            }
            composition?.developController.undoEdit()
        case .library:
            // S05a (ADR-041 item 1): the newest flag/rating/label batch as one unit. S19b (ADR-048
            // item 1): one Library list, so the top may also be a collection or Remove from
            // Catalog command; the sources controller reads the top and undoes what is there.
            composition?.developController.ledger?.record("libraryUndoRequested", [:])
            composition?.sourcesController.collections.undo()
        default:
            NSSound.beep()
        }
    }

    /// True in Develop when the active photo is a virtual copy at its first step whose creation is
    /// on top of the Library undo list (one copy made by that op).
    private var developUndoesCopyCreation: Bool {
        guard let composition, let active = composition.developController.activeVariant,
              !composition.developController.undoMenuStep.enabled,
              case .op(let op)? = composition.sourcesController.collections.undoTops.undo
        else { return false }
        return op.kind == LibraryOpKind.variantCreate && op.payload.variant == active
    }

    @objc func redoEdit(_ sender: Any?) {
        if let textView = editingTextView(undo: false) {
            textView.undoManager?.redo()
            return
        }
        switch composition?.workspaceController.active {
        case .develop:
            composition?.developController.redoEdit()
        case .library:
            composition?.developController.ledger?.record("libraryRedoRequested", [:])
            composition?.sourcesController.collections.redo()
        default:
            NSSound.beep()
        }
    }

    // MARK: Photo ▸ Set Flag / Set Rating / Set Color Label / Auto Advance (S05a, C5a-5)

    @objc func setPhotoMetadata(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let identifier = item.identifier?.rawValue,
              let value = MainMenu.metadataValue(forIdentifier: identifier)
        else { return NSSound.beep() }
        composition?.metadataController.setMenuValue(value)
    }

    /// Photo ▸ Set Flag / Set Rating ▸ Increase, Decrease, Cycle (keymap pass, ADR-090.3): the same
    /// relative commands as ⌘↑, ⌘↓, backtick, `]` and `[` (the key router owns those keys).
    @objc func stepPhotoMetadata(_ sender: Any?) {
        guard let identifier = (sender as? NSMenuItem)?.identifier?.rawValue, let command = MainMenu.metadataStep(forIdentifier: identifier),
              let metadata = composition?.metadataController
        else { return NSSound.beep() }
        metadata.apply(command, advance: metadata.autoAdvance, source: "menu")
    }

    // MARK: Selection (keymap pass, ADR-090.3: Edit ▸ Select None ⌘D, Select Flagged ⌥⌘A)

    @objc func selectNone(_ sender: Any?) {
        guard let composition, canChangeSelection(in: composition.workspaceController.active) else { return NSSound.beep() }
        let develop = composition.workspaceController.active == .develop
        if develop { composition.developController.endInteractionWithCommit() }
        composition.libraryController.deselectAll(inDevelop: develop)
    }

    @objc func selectFlaggedPhotos(_ sender: Any?) {
        guard let composition, composition.workspaceController.active == .library, canChangeSelection(in: .library) else { return NSSound.beep() }
        let library = composition.libraryController
        Task { @MainActor in
            guard let count = await library.selectFlagged() else {
                library.showFeedback("The flagged photos could not be read")
                return NSSound.beep()
            }
            library.showFeedback(count == 0 ? "No flagged photos are shown" : "Selected \(count) flagged photo\(count == 1 ? "" : "s")")
        }
    }

    /// Library or Develop with an open catalog, no sheet, and no text editor with focus (it keeps ⌘D).
    private func canChangeSelection(in workspace: Workspace) -> Bool {
        workspace != .export && composition?.libraryController.catalogSummary != nil && mainWindowController?.window?.attachedSheet == nil
            && !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
    }

    /// Develop ▸ New Snapshot… (⌘N; S20b): a snapshot of the active photo's current settings.
    @objc func newSnapshot(_ sender: Any?) {
        guard composition?.workspaceController.active == .develop else { return NSSound.beep() }
        composition?.developController.newSnapshot()
    }

    /// Photo ▸ Build Previews (S07): rendered previews (1024 and 256 px) for the selection, in the
    /// background (a frozen selection scope; progress in the Library footer).
    @objc func buildPreviews(_ sender: Any?) {
        composition?.previewController.buildForSelection()
    }

    /// S04b: Photo ▸ Develop Settings ▸ Update to Current Apple RAW Decoder….
    @objc func updateRawDecoder(_ sender: Any?) {
        composition?.decoderUpgradeController.run(window: mainWindowController?.window)
    }

    // MARK: Photo ▸ Develop Settings (S20a: Copy ⇧⌘C, Paste ⇧⌘V, Paste from Previous ⌥⌘V, Sync ⇧⌘S,
    // Reset ⇧⌘R, Reset Selected Settings…, Auto Tone (Each Photo))

    /// The command of a Develop Settings menu item, from its identifier (`menu.develop.<command>`).
    private func developSettingsCommand(_ sender: Any?) -> SyncSettingsController.Command? {
        guard let identifier = (sender as? NSMenuItem)?.identifier?.rawValue, identifier.hasPrefix("menu.develop.") else { return nil }
        return SyncSettingsController.Command(rawValue: String(identifier.dropFirst("menu.develop.".count)))
    }

    @objc func performDevelopSettingsCommand(_ sender: Any?) {
        guard let command = developSettingsCommand(sender), let sync = composition?.syncController else { return NSSound.beep() }
        // A focused text editor keeps ⇧⌘V and friends out of the photo commands.
        guard !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder) else { return NSSound.beep() }
        sync.perform(command)
    }

    /// S17b: Apply Lens Defaults to Selected / Update Lens Corrections to Current Database (one
    /// Library batch over the frozen selection; each photo resolved for itself).
    @objc func performLensBatchCommand(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let job = composition?.lensBatchJob, let library = composition?.libraryController else {
            return NSSound.beep()
        }
        let targets = library.selectionSnapshot().variantIDs
        let mode: LensDefaultsBatchJob.Mode = item.identifier?.rawValue == "menu.develop.lensUpdate" ? .update : .defaults
        if job.start(mode, targets: targets, scope: .selection) == nil { NSSound.beep() }
    }

    /// S18b: Photo ▸ Develop Settings ▸ Apply Camera Default to Selected (one Library batch over the
    /// frozen selection; each photo gets its own camera's default look, or is skipped with the reason).
    @objc func applyCameraDefaultToSelected(_ sender: Any?) {
        guard let job = composition?.cameraDefaultsJob, let library = composition?.libraryController else { return NSSound.beep() }
        if job.start(targets: library.selectionSnapshot().variantIDs, scope: .selection) == nil { NSSound.beep() }
    }

    /// S18b: Settings ▸ Camera Defaults….
    @objc func showCameraDefaults(_ sender: Any?) {
        composition?.cameraDefaultsUI.present(on: mainWindowController?.window)
    }

    /// ADR-142: Settings ▸ Lens Profiles….
    @objc func showLensProfiles(_ sender: Any?) {
        composition?.lensProfilesUI.present(on: mainWindowController?.window)
    }

    @objc func toggleAutoAdvance(_ sender: Any?) {
        guard let metadata = composition?.metadataController else { return }
        metadata.autoAdvance.toggle()
    }

    // MARK: Catalog commands (File ▸ New Catalog…, Open Catalog… ⌘O, Open Recent)

    @objc func newCatalog(_ sender: Any?) {
        composition?.catalogController.newCatalog()
    }

    @objc func openCatalog(_ sender: Any?) {
        composition?.catalogController.openCatalogWithPanel()
    }

    // MARK: Catalog backup (S05b: File ▸ Catalog Settings… ⌥⌘, / Back Up Catalog Now (no shortcut) /
    // Restore Catalog from Backup… / Optimize Catalog Storage…)

    @objc func showCatalogSettings(_ sender: Any?) {
        composition?.backupUI.presentSettings()
    }

    @objc func backUpCatalogNow(_ sender: Any?) {
        composition?.backupUI.backUpNow()
    }

    @objc func restoreCatalogFromBackup(_ sender: Any?) {
        composition?.backupUI.restoreFromBackup()
    }

    @objc func optimizeCatalogStorage(_ sender: Any?) {
        composition?.backupUI.optimizeStorage()
    }

    // MARK: Lightroom catalog import preview (S23a: File ▸ Import Lightroom Catalog…)

    @objc func importLightroomCatalog(_ sender: Any?) {
        composition?.lightroomImport.begin()
    }

    /// S23b: File ▸ Resume Lightroom Import… shows the interrupted or cancelled import with Resume.
    @objc func resumeLightroomImport(_ sender: Any?) {
        composition?.lightroomImporter.showResumable()
    }

    /// S23c: File ▸ Lightroom Imports… (offline folders to relink; Remove Imported Photos…).
    @objc func showLightroomImports(_ sender: Any?) {
        composition?.locateOriginal.showImports()
    }

    /// S23c: Photo ▸ Locate Original… for the focused offline Lightroom photo.
    @objc func locateOriginal(_ sender: Any?) {
        guard let descriptor = composition?.libraryController.focusedDescriptor else { return }
        composition?.locateOriginal.locateOriginal(descriptor)
    }

    // MARK: Import (File ▸ Import Photos… ⌘⇧I)

    @objc func importPhotos(_ sender: Any?) {
        composition?.workspaceController.activate(.library, source: .menuCommand)
        composition?.importController.presentSheet()
    }

    // MARK: Develop presets (S22a: File ▸ Import Develop Presets…)

    @objc func importDevelopPresets(_ sender: Any?) {
        composition?.workspaceController.activate(.develop, source: .menuCommand)
        composition?.presetsPanel.importWithPanel()
    }

    // MARK: Develop presets (S22c: Develop ▸ New Preset… ⌘⇧N)

    @objc func newDevelopPreset(_ sender: Any?) {
        composition?.presetDialogs.newPreset()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Single-window app: closing the main window quits, as in Lightroom Classic.
        true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    // MARK: Workspace commands (View menu ⌥⌘1/2/3, File ▸ Export… ⌘⇧E)

    @objc func showLibraryWorkspace(_ sender: Any?) {
        composition?.workspaceController.activate(.library, source: .menuCommand)
    }

    @objc func showDevelopWorkspace(_ sender: Any?) {
        composition?.workspaceController.activate(.develop, source: .menuCommand)
    }

    /// Opens the Export workspace. It never starts an export job.
    @objc func showExportWorkspace(_ sender: Any?) {
        composition?.workspaceController.activate(.export, source: .menuCommand)
    }

    /// File ▸ Export… ⌘⇧E (S06, C6-14): the selection-scoped Export command. It opens Export and
    /// visibly replaces the draft with the current selection; it never starts an export job.
    @objc func exportSelection(_ sender: Any?) {
        composition?.workspaceController.activate(.export, source: .menuCommand)
        composition?.exportController.useCurrentSelection()
    }

    // MARK: Develop zoom (View ▸ Zoom In ⌘= / Zoom Out ⌘-; Z toggles, document 02)

    @objc func zoomToActualPixels(_ sender: Any?) {
        // S20d: in the Library loupe ⌘= / ⌘- zoom the loupe.
        if let loupe = composition?.loupeController, loupe.metadataTarget != nil {
            return loupe.viewer.setZoom(.actualPixels, center: .center, timestamp: NSApp.currentEvent?.timestamp)
        }
        composition?.developController.setZoom(.actualPixels, center: .center, timestamp: NSApp.currentEvent?.timestamp)
    }

    @objc func zoomToFit(_ sender: Any?) {
        if let loupe = composition?.loupeController, loupe.metadataTarget != nil {
            return loupe.viewer.setZoom(.fit, center: .center, timestamp: NSApp.currentEvent?.timestamp)
        }
        composition?.developController.setZoom(.fit, center: .center, timestamp: NSApp.currentEvent?.timestamp)
    }

    // MARK: Develop tone (S09: Photo ▸ Develop Settings ▸ Auto Tone ⌘U; View ▸ Show Clipping, J)

    @objc func autoTone(_ sender: Any?) {
        composition?.developController.autoTone(source: "menu")
    }

    @objc func toggleClippingIndicators(_ sender: Any?) {
        composition?.developController.toggleClipIndicators(source: "menu")
    }

    // MARK: Develop white balance (S08: Photo ▸ Develop Settings ▸ Auto White Balance ⇧⌘U, White Balance Selector, W)

    /// Never reached while the item is disabled (ADR-046 item 4); the controller refuses with the reason.
    @objc func autoWhiteBalance(_ sender: Any?) {
        composition?.developController.autoWhiteBalance(source: "menu")
    }

    @objc func toggleWhiteBalanceSelector(_ sender: Any?) {
        composition?.developController.toggleWhiteBalancePicker(source: "menu")
    }

    // MARK: Develop color (S10: Photo ▸ Develop Settings ▸ Black & White, V; View ▸ Target Adjustment
    // ⌥⇧⌘N/H/S/L/G; View ▸ Basic Panel ⌘1, Color Mixer Panel ⌘3)

    @objc func toggleTreatment(_ sender: Any?) {
        composition?.developController.toggleTreatment(source: "menu")
    }

    /// Enters the item's targeted mode (again: leaves the tool); "None" leaves it.
    @objc func setTargetAdjustment(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let identifier = item.identifier?.rawValue, let develop = composition?.developController
        else { return NSSound.beep() }
        if let mode = MainMenu.targetedMode(forIdentifier: identifier) {
            develop.toggleTargeted(mode, source: "menu")
        } else {
            develop.setTargetedMode(nil, source: "menu")
        }
    }

    @objc func showDevelopPanel(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let panel = MainMenu.developPanel(forIdentifier: item.identifier?.rawValue ?? "")
        else { return }
        composition?.developController.focusPanel(panel, source: "menu")
    }

    // MARK: Crop and geometry (S16: Photo ▸ Rotate Left ⌘[ / Rotate Right ⌘] / Flip; Develop Settings ▸ Crop (R), Reset Crop ⌥⌘R)

    @objc func rotateLeft(_ sender: Any?) { turn(.rotateLeft) }
    @objc func rotateRight(_ sender: Any?) { turn(.rotateRight) }
    @objc func flipHorizontal(_ sender: Any?) { turn(.flipHorizontal) }
    @objc func flipVertical(_ sender: Any?) { turn(.flipVertical) }

    /// Develop: the active photo (one history step, or part of an open crop session).
    /// Library: the frozen selection as one batch (one Library undo step).
    private func turn(_ turn: LibraryTurn) {
        guard let composition else { return }
        switch composition.workspaceController.active {
        case .develop:
            let develop = composition.developController
            switch turn {
            case .rotateLeft: develop.rotate(clockwise: false, source: "menu")
            case .rotateRight: develop.rotate(clockwise: true, source: "menu")
            case .flipHorizontal: develop.flip(.horizontal, source: "menu")
            case .flipVertical: develop.flip(.vertical, source: "menu")
            }
        case .library:
            let snapshot = composition.libraryController.selectionSnapshot()
            if let reason = composition.libraryTurns.blockedReason(targetCount: snapshot.count) {
                composition.libraryController.showFeedback(reason)
                return NSSound.beep()
            }
            composition.developController.ledger?.record("libraryTurn", ["turn": turn.rawValue, "count": snapshot.count])
            if composition.libraryTurns.perform(turn, selection: snapshot) {
                composition.libraryController.showFeedback(turn.feedback(count: snapshot.count))
            } else {
                NSSound.beep()
            }
        case .export:
            NSSound.beep()
        }
    }

    @objc func toggleCropTool(_ sender: Any?) {
        guard let composition else { return }
        switch composition.workspaceController.active {
        case .develop: composition.developController.toggleCropTool(source: "menu")
        case .library: composition.developController.enterCropToolFromLibrary()
        case .export: NSSound.beep()
        }
    }

    @objc func resetCrop(_ sender: Any?) {
        composition?.developController.resetCrop(source: "menu")
    }

    /// Photo ▸ Develop Settings ▸ Crop to Original ⌥⇧⌘R (keymap pass, ADR-090.3).
    @objc func cropToOriginal(_ sender: Any?) {
        guard composition?.workspaceController.active == .develop else { return NSSound.beep() }
        composition?.developController.cropToOriginal(source: "menu")
    }

    /// Whether a geometry menu item can act now; the reason becomes its tooltip when it cannot.
    private func validateGeometry(_ menuItem: NSMenuItem, active: Workspace) -> Bool {
        guard let composition, mainWindowController?.window?.attachedSheet == nil,
              !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
        else { return false }
        let develop = composition.developController
        switch menuItem.action {
        case #selector(toggleCropTool(_:)):
            menuItem.state = develop.cropTool.isActive ? .on : .off
            if active == .library { return composition.libraryController.selection.focused != nil }
            let reason = develop.cropTool.isActive ? nil : develop.cropToolBlockedReason
            menuItem.toolTip = reason ?? "Crop and straighten. Return or R applies, Esc cancels."
            return active == .develop && reason == nil
        case #selector(resetCrop(_:)):
            return active == .develop && develop.hasCrop && (develop.cropTool.isActive || develop.cropToolBlockedReason == nil)
        case #selector(cropToOriginal(_:)):
            return active == .develop && develop.canCropToOriginal && (develop.cropTool.isActive || develop.cropToolBlockedReason == nil)
        default:
            switch active {
            case .develop:
                let reason = develop.cropTool.isActive ? nil : develop.cropToolBlockedReason
                menuItem.toolTip = reason?.replacingOccurrences(of: "Crop", with: menuItem.title)
                return reason == nil
            case .library:
                let reason = composition.libraryTurns.blockedReason(targetCount: composition.libraryController.selection.selectedCount)
                menuItem.toolTip = reason
                return reason == nil
            case .export:
                return false
            }
        }
    }

    @objc func showAboutPanel(_ sender: Any?) {
        let identity = composition?.buildIdentity
        let lines = [
            "Not affiliated with or endorsed by Adobe.",
            "MIT License.",
            "Build \(identity?.shortCommit ?? BuildIdentity.unknown) · \(identity?.configuration ?? BuildIdentity.unknown)"
                + " · \(identity?.gitTreeState ?? BuildIdentity.unknown)",
        ]
        let credits = NSAttributedString(
            string: lines.joined(separator: "\n"),
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    /// TruongRoom ▸ Check for Updates… (ADR-157): only on click; under a UI-test launch it does nothing.
    @objc func checkForUpdates(_ sender: Any?) {
        UpdateSheetController.shared.begin(from: mainWindowController?.window, uiTestSuite: CompositionRoot.uiTestSuite)
    }

    /// About ▸ Acknowledgements… (S21a): the third-party notices and license texts bundled in
    /// `Contents/Resources/Licenses`, and which optional encoders this build lacks.
    @objc func showAcknowledgements(_ sender: Any?) {
        let missing = ExportFormat.allCases.compactMap { composition?.exportController.formatUnavailableReason($0) }
        AcknowledgementsWindowController.shared.show(missingEncoders: missing)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(showAcknowledgements(_:)) { return true }
        if menuItem.action == #selector(checkForUpdates(_:)) { return mainWindowController?.window?.attachedSheet == nil }
        guard let active = composition?.workspaceController.active else { return true }
        switch menuItem.action {
        case #selector(newCatalog(_:)), #selector(openCatalog(_:)):
            // No second panel while a catalog operation or sheet is in progress.
            return composition?.catalogController.isBusy == false && mainWindowController?.window?.attachedSheet == nil
        case #selector(showCatalogSettings(_:)), #selector(optimizeCatalogStorage(_:)):
            return composition?.backupUI.canOpenSettings == true && mainWindowController?.window?.attachedSheet == nil
        case #selector(backUpCatalogNow(_:)):
            return composition?.backupUI.canBackUp == true && mainWindowController?.window?.attachedSheet == nil
        case #selector(restoreCatalogFromBackup(_:)):
            // Restore never needs an open catalog (it creates a new one).
            return composition?.catalogController.isBusy == false && mainWindowController?.window?.attachedSheet == nil
        case #selector(importLightroomCatalog(_:)):
            // The preview needs no open catalog (it writes to none); one preview at a time, and
            // not while a Lightroom import runs (S23b).
            return composition?.lightroomImport.canBegin == true && composition?.catalogController.isBusy == false
                && composition?.lightroomImporter.isRunning == false && mainWindowController?.window?.attachedSheet == nil
        case #selector(resumeLightroomImport(_:)):
            return composition?.lightroomImporter.canResume == true && composition?.catalogController.isBusy == false
                && mainWindowController?.window?.attachedSheet == nil
        case #selector(showLightroomImports(_:)):
            // S23c: a writable schema-14 catalog, no import running, no sheet.
            return composition?.locateOriginal.canShowImports == true && composition?.lightroomImporter.isRunning == false
                && composition?.catalogController.isBusy == false && mainWindowController?.window?.attachedSheet == nil
        case #selector(locateOriginal(_:)):
            // S23c: the focused photo is an offline Lightroom original (its grid badge says so).
            return composition?.locateOriginal.canLocate(composition?.libraryController.focusedDescriptor) == true
                && composition?.lightroomImporter.isRunning == false && mainWindowController?.window?.attachedSheet == nil
        case #selector(importPhotos(_:)):
            // Writable v2 catalog, no running import, no sheet (read-only catalogs cannot import).
            return composition?.importController.canImport == true && composition?.catalogController.isBusy == false
                && mainWindowController?.window?.attachedSheet == nil
        case #selector(newDevelopPreset(_:)):
            // Develop with an open photo, a loaded library, no preset dialog and no other sheet.
            return composition?.presetDialogs.newPresetBlockedReason == nil && mainWindowController?.window?.attachedSheet == nil
        case #selector(importDevelopPresets(_:)):
            // The shared preset library must be loaded and no import or sheet in progress.
            return composition?.presetsPanel.library.importBlockedReason == nil && mainWindowController?.window?.attachedSheet == nil
        case #selector(showLibraryWorkspace(_:)):
            menuItem.state = active == .library ? .on : .off
        case #selector(showDevelopWorkspace(_:)):
            menuItem.state = active == .develop ? .on : .off
        case #selector(showExportWorkspace(_:)) where menuItem.identifier?.rawValue == "menu.view.export":
            menuItem.state = active == .export ? .on : .off
        case #selector(zoomToActualPixels(_:)):
            if active == .library, let loupe = composition?.loupeController, loupe.isVisible {
                return loupe.viewer.zoomAllowed && loupe.viewer.zoom == .fit
            }
            return active == .develop && composition?.developController.zoomAllowed == true
                && composition?.developController.zoom == .fit
        case #selector(zoomToFit(_:)):
            if active == .library, let loupe = composition?.loupeController, loupe.isVisible {
                return loupe.viewer.zoom == .actualPixels
            }
            return active == .develop && composition?.developController.zoom == .actualPixels
        case #selector(undoEdit(_:)), #selector(redoEdit(_:)):
            let isUndo = menuItem.action == #selector(undoEdit(_:))
            if let textView = editingTextView(undo: isUndo) {
                let manager = textView.undoManager
                menuItem.title = isUndo ? (manager?.undoMenuItemTitle ?? "Undo") : (manager?.redoMenuItemTitle ?? "Redo")
                return isUndo ? manager?.canUndo == true : manager?.canRedo == true
            }
            // Library: the newest flag/rating/label batch (S05a); Export never edits.
            guard active != .export, let develop = composition?.developController, let collections = composition?.sourcesController.collections,
                  let edits = composition?.editController, mainWindowController?.window?.attachedSheet == nil
            else {
                menuItem.title = isUndo ? "Undo" : "Redo"
                return false
            }
            // Library: the top of the one Library list (S19b). A catalog without collections
            // (an older format, read-only) has only S05a's batches.
            let libraryStep = collections.isAvailable
                ? (isUndo ? collections.undoStep() : collections.redoStep())
                : (isUndo ? edits.libraryUndoStep() : edits.libraryRedoStep())
            var step = active == .library ? libraryStep : (isUndo ? develop.undoMenuStep : develop.redoMenuStep)
            if active == .develop, isUndo, developUndoesCopyCreation { step = HistoryMenuStep(enabled: true, title: "Undo Create Virtual Copy") }
            menuItem.title = step.title
            return step.enabled
        case #selector(setPhotoMetadata(_:)):
            // The same rules as the keys: Library or Develop, not while a sheet is attached or a
            // text editor has focus, and only when the change can be saved.
            guard mainWindowController?.window?.attachedSheet == nil,
                  !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
            else { return false }
            return composition?.metadataController.canApply(in: active) == true
        case #selector(newSnapshot(_:)):
            // ⌘N is New Snapshot only in Develop, with an open photo whose changes can be saved,
            // no sheet and no text being edited.
            return active == .develop && mainWindowController?.window?.attachedSheet == nil
                && !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
                && composition?.developController.canCreateSnapshot == true
        case #selector(toggleAutoAdvance(_:)):
            menuItem.state = composition?.metadataController.autoAdvance == true ? .on : .off
            return true
        case #selector(autoTone(_:)):
            // Develop's active photo only (C-17: per-photo Auto on a selection is S20), when it can
            // be analyzed and its edit can be saved; never while a sheet or a text editor is up.
            return active == .develop && mainWindowController?.window?.attachedSheet == nil
                && !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
                && composition?.developController.autoToneDisabledReason == nil
        case #selector(toggleClippingIndicators(_:)):
            menuItem.state = composition?.developController.clipIndicatorsOn == true ? .on : .off
            return active == .develop
        case #selector(autoWhiteBalance(_:)):
            // S08: visible, disabled, with the reason (never a working-looking no-op).
            menuItem.toolTip = composition?.developController.autoWhiteBalanceDisabledReason ?? menuItem.toolTip
            return active == .develop && composition?.developController.autoWhiteBalanceDisabledReason == nil
        case #selector(toggleWhiteBalanceSelector(_:)):
            // Enabled when the selector can be used (the single flag and the photo's state decide),
            // or to leave picker mode; otherwise disabled with the reason.
            guard let develop = composition?.developController else { return false }
            menuItem.state = develop.whiteBalancePickerActive ? .on : .off
            menuItem.toolTip = develop.whiteBalancePickerDisabledReason
                ?? "In Develop, click a neutral gray or white area of the photo to set the white balance"
            return active == .develop && mainWindowController?.window?.attachedSheet == nil
                && !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
                && (develop.whiteBalancePickerActive || develop.whiteBalancePickerDisabledReason == nil)
        case #selector(toggleTreatment(_:)):
            // S10: Develop's active photo only, when its edit can be saved; never while a sheet or a
            // text editor is up (the same rule as the `V` key).
            menuItem.state = composition?.developController.treatment == .grayscale ? .on : .off
            return active == .develop && mainWindowController?.window?.attachedSheet == nil
                && !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
                && composition?.developController.treatmentDisabledReason == nil
        case #selector(setTargetAdjustment(_:)):
            // S10: a mode of the other treatment is not offered; "None" only while the tool is on.
            guard let develop = composition?.developController else { return false }
            let mode = MainMenu.targetedMode(forIdentifier: menuItem.identifier?.rawValue ?? "")
            menuItem.state = develop.targetedMode == mode ? .on : .off
            guard active == .develop, mainWindowController?.window?.attachedSheet == nil else { return false }
            if let mode { return develop.targetedDisabledReason(mode) == nil }
            return develop.targetedMode != nil
        case #selector(showDevelopPanel(_:)):
            return active == .develop
        case #selector(rotateLeft(_:)), #selector(rotateRight(_:)), #selector(flipHorizontal(_:)), #selector(flipVertical(_:)),
             #selector(toggleCropTool(_:)), #selector(resetCrop(_:)), #selector(cropToOriginal(_:)):
            return validateGeometry(menuItem, active: active)
        case #selector(stepPhotoMetadata(_:)):
            guard mainWindowController?.window?.attachedSheet == nil,
                  !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
            else { return false }
            return composition?.metadataController.canApply(in: active) == true
        case #selector(selectNone(_:)):
            return canChangeSelection(in: active)
        case #selector(selectFlaggedPhotos(_:)):
            return active == .library && canChangeSelection(in: active)
        case #selector(buildPreviews(_:)):
            return active != .export && mainWindowController?.window?.attachedSheet == nil
                && composition?.previewController.canBuildForSelection == true
        case #selector(updateRawDecoder(_:)):
            // S04b: enabled only when there is something to update, with the reason otherwise.
            let reason = composition?.decoderUpgradeController.disabledReason(in: active)
            menuItem.toolTip = reason ?? "Re-pins photos edited with an older Apple RAW decoder to their file's current decoder (one history step each; the look may change)"
            return reason == nil && mainWindowController?.window?.attachedSheet == nil
        case #selector(applyCameraDefaultToSelected(_:)):
            guard let job = composition?.cameraDefaultsJob, let library = composition?.libraryController else { return false }
            let count = library.selectionSnapshot().variantIDs.count
            menuItem.toolTip = job.unavailableReason ?? (count == 0 ? "Select photos first"
                : "Each selected photo gets the default look of its own camera, set in Camera Defaults (one undo step)")
            return job.unavailableReason == nil && count > 0
        case #selector(showCameraDefaults(_:)):
            return composition?.cameraDefaultsUI.canPresent == true && mainWindowController?.window?.attachedSheet == nil
        case #selector(showLensProfiles(_:)):
            return composition?.lensProfilesUI.canPresent == true && mainWindowController?.window?.attachedSheet == nil
        case #selector(performLensBatchCommand(_:)):
            guard let job = composition?.lensBatchJob, let library = composition?.libraryController else { return false }
            let count = library.selectionSnapshot().variantIDs.count
            menuItem.toolTip = job.unavailableReason ?? (count == 0 ? "Select photos first" : "Each selected photo gets its own lens rule or exact match, resolved for it (one undo step)")
            return job.unavailableReason == nil && count > 0
        case #selector(performDevelopSettingsCommand(_:)):
            // The title names what would be pasted; the help says why an item is unavailable
            // (an empty clipboard, no Auto provider in this build, a running batch, …).
            guard let command = developSettingsCommand(menuItem), let sync = composition?.syncController else { return false }
            let state = sync.menuState(command)
            menuItem.title = state.title
            menuItem.toolTip = state.toolTip
            return state.enabled && !WorkspaceKeyRouter.isTextEditing(mainWindowController?.window?.firstResponder)
        default:
            break
        }
        return true
    }
}
