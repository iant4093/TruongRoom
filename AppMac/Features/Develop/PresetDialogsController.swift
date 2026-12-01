import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import UniformTypeIdentifiers

/// S22c: New Preset… (Develop ▸ New Preset… ⌘⇧N, and the Presets section's New Preset button),
/// Update with Current Settings… and Export… (a preset row's context menu), on top of
/// ``PresetAuthoringCoordinator`` (S22 brief section 10; documents 12, 32; ADR-059).
///
/// - New Preset and Update freeze the open photo's head recipe when the dialog opens and store
///   the checked settings as a native preset version in the shared library. The checklist lists
///   only what this build has (Exposure today) and the dialog says so in words.
/// - Export asks for the Lightroom-format bytes first. When settings would be left out, a sheet
///   lists them and the default export stops there; "Export Supported Settings Only…" is the
///   explicit second choice. The bytes are written to the file the user picks in the real save
///   panel (atomically), and a report sheet lists what was written and what was left out.
/// - The Lightroom round trip (import of our file into Lightroom) is NOT RUN (ADR-049.5); the
///   report sheet says that the format is Lightroom's but Lightroom's reading is untested.
@MainActor
@Observable
final class PresetDialogsController {
    struct ExportBlocked: Identifiable {
        let preset: PresetRecord
        let report: PresetExportReport
        var id: PresetID { preset.presetID }
    }

    struct ExportDone: Identifiable {
        let preset: PresetRecord
        let report: PresetExportReport
        let fileName: String
        let id = UUID()
    }

    let authoring: PresetAuthoringCoordinator
    var exportBlocked: ExportBlocked?
    var exportDone: ExportDone?

    @ObservationIgnored private let develop: DevelopController
    @ObservationIgnored private let panel: PresetsPanelController
    @ObservationIgnored private let workspaces: WorkspaceController
    @ObservationIgnored private let ledger: FrameLedger?

    init(authoring: PresetAuthoringCoordinator, develop: DevelopController, panel: PresetsPanelController, workspaces: WorkspaceController,
         ledger: FrameLedger?) {
        self.authoring = authoring
        self.develop = develop
        self.panel = panel
        self.workspaces = workspaces
        self.ledger = ledger
    }

    /// Why New Preset… is unavailable now, or nil (the menu item and the button use it).
    var newPresetBlockedReason: String? {
        if workspaces.active != .develop { return "New Preset… works in Develop." }
        if authoring.mode != nil || exportBlocked != nil || exportDone != nil { return "A preset dialog is open." }
        return authoring.newPresetBlockedReason(hasPhoto: develop.activeVariant != nil && develop.presetBaseRecipe != nil)
    }

    // MARK: New Preset / Update with Current Settings

    /// Develop ▸ New Preset… (⌘⇧N) and the Presets section's New Preset button.
    func newPreset() {
        if let reason = newPresetBlockedReason { return panel.showNotice(reason) }
        guard let recipe = develop.presetBaseRecipe else { return panel.showNotice("Open a photo to make a preset from its settings.") }
        panel.prepareForDialog()
        authoring.beginNewPreset(recipe: recipe)
        ledger?.record("presetDialog", ["state": "open", "mode": "create", "variant": develop.activeVariant?.description ?? "",
                                         "hundredths": recipe.exposure.hundredths])
    }

    /// A preset row's context menu: Update with Current Settings…
    func update(_ preset: PresetRecord) {
        guard develop.activeVariant != nil, let recipe = develop.presetBaseRecipe else {
            return panel.showNotice("Open a photo to update a preset with its settings.", about: preset)
        }
        guard authoring.mode == nil else { return }
        panel.prepareForDialog()
        Task {
            await authoring.beginUpdate(preset, recipe: recipe)
            ledger?.record("presetDialog", ["state": "open", "mode": "update", "preset": preset.presetID.description,
                                             "variant": develop.activeVariant?.description ?? "", "hundredths": recipe.exposure.hundredths])
        }
    }

    func cancelEditor() {
        authoring.cancel()
        ledger?.record("presetDialog", ["state": "cancel"])
    }

    func commitEditor() {
        guard authoring.commitBlockedReason == nil, let mode = authoring.mode else { return }
        let checked = authoring.checked.sorted()
        Task {
            guard let result = await authoring.commit() else {
                ledger?.record("presetDialog", ["state": "failed", "error": authoring.draftError ?? ""])
                return
            }
            let name = result.snapshot.preset(result.presetID)?.name ?? ""
            ledger?.record("presetAuthored", [
                "mode": Self.modeName(mode), "preset": result.presetID.description, "version": result.versionID?.description ?? "",
                "changed": result.changed, "items": checked,
            ])
            switch (mode, result.changed) {
            case (.create, _): panel.showNotice("Created the preset “\(name)”.")
            case (.update, true): panel.showNotice("Updated “\(name)” with the current settings. Its earlier version is kept.")
            case (.update, false): panel.showNotice("“\(name)” already has these settings; nothing was changed.")
            }
        }
    }

    private static func modeName(_ mode: PresetAuthoringCoordinator.Mode) -> String {
        switch mode {
        case .create: "create"
        case .update: "update"
        }
    }

    // MARK: Export

    /// A preset row's context menu: Export…
    func export(_ preset: PresetRecord) {
        panel.prepareForDialog()
        Task { await runExport(preset, mode: .full) }
    }

    /// The blocked sheet's "Export Supported Settings Only…".
    func exportSupportedOnly(_ blocked: ExportBlocked) {
        exportBlocked = nil
        ledger?.record("presetExportChoice", ["preset": blocked.preset.presetID.description, "mode": PresetExportMode.supportedOnly.rawValue])
        Task { await runExport(blocked.preset, mode: .supportedOnly) }
    }

    func cancelBlocked() {
        if let blocked = exportBlocked {
            ledger?.record("presetExportChoice", ["preset": blocked.preset.presetID.description, "mode": "cancel"])
        }
        exportBlocked = nil
    }

    private func runExport(_ preset: PresetRecord, mode: PresetExportMode) async {
        switch await authoring.export(preset, mode: mode) {
        case .failure(let error):
            panel.showNotice(PresetImportCoordinator.message(for: error), about: preset)
        case .success(.blocked(let report)):
            ledger?.record("presetExportBlocked", ["preset": preset.presetID.description, "mode": mode.rawValue,
                                                    "written": report.written.map(\.rowID), "omitted": report.omitted.map(\.path)])
            exportBlocked = ExportBlocked(preset: preset, report: report)
        case .success(.ready(let bytes, let fileName, let report)):
            save(bytes, suggested: fileName, preset: preset, report: report)
        }
    }

    /// The real save panel; the bytes are written atomically to the chosen file.
    private func save(_ bytes: Data, suggested fileName: String, preset: PresetRecord, report: PresetExportReport) {
        let savePanel = NSSavePanel()
        savePanel.identifier = NSUserInterfaceItemIdentifier("presets.exportSavePanel")
        savePanel.title = "Export Develop Preset"
        savePanel.message = "Saves a Lightroom-format .xmp develop preset"
        savePanel.nameFieldStringValue = fileName
        savePanel.allowedContentTypes = [UTType(filenameExtension: "xmp")].compactMap { $0 }
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false
        UITestPanels.prepare(savePanel)
        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = savePanel.url, UITestPanels.accepts(url) else {
                self.ledger?.record("presetExportSaved", ["preset": preset.presetID.description, "state": "cancelled"])
                return
            }
            do {
                try bytes.write(to: url, options: .atomic)
            } catch {
                self.panel.showNotice("The preset couldn't be saved there. Nothing was written.", about: preset)
                self.ledger?.record("presetExportSaved", ["preset": preset.presetID.description, "state": "failed"])
                return
            }
            // File name only, never the path (document 14).
            self.ledger?.record("presetExportSaved", [
                "preset": preset.presetID.description, "state": "saved", "file": url.lastPathComponent, "bytes": bytes.count,
                "verbatim": report.verbatim, "mode": report.mode.rawValue, "written": report.written.map(\.rowID),
                "omitted": report.omitted.map(\.path),
            ])
            self.exportDone = ExportDone(preset: preset, report: report, fileName: url.lastPathComponent)
        }
        if let window = develop.canvas.window ?? NSApp.mainWindow, window.attachedSheet == nil {
            savePanel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { finish(response) } }
        } else {
            finish(savePanel.runModal())
        }
    }
}
